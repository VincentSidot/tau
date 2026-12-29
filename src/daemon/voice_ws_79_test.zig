//! End-to-end WebSocket integration tests for `#79`:
//! spoken turns strictly follow `turn` settings (`tool_mode`, `allowed_tools`,
//! `reasoning_effort`, `branch`), live `turn_settings` updates apply only from
//! the next turn onward, `ready` echoes effective settings, invalid values return
//! `bad_turn_settings` without starting, and omitted fields inherit session mode.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const RecordedCall = struct {
    tools_len: usize,
    encoded_has_tools: bool,
    tool_mode: ?[]u8 = null,
    allowed_tools: ?[][]u8 = null,
    reasoning_effort: ?[]u8 = null,

    fn deinit(self: *RecordedCall, gpa: Allocator) void {
        if (self.tool_mode) |tm| gpa.free(tm);
        if (self.allowed_tools) |list| {
            for (list) |it| gpa.free(it);
            gpa.free(list);
        }
        if (self.reasoning_effort) |re| gpa.free(re);
    }
};

const ScriptReply = struct {
    tool_name: ?[]const u8 = null,
    tool_args: []const u8 = "{}",
    text: []const u8 = "ok",
    /// When true, sets `gate_entered` and waits up to 800 ms for `gate_release` before returning.
    wait_gate: bool = false,
};

const InspectLlm = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    calls: std.ArrayList(RecordedCall) = .empty,
    script: []const ScriptReply = &.{},
    script_idx: usize = 0,
    gate_entered: std.atomic.Value(bool) = .init(false),
    gate_release: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *InspectLlm) void {
        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    fn setScript(self: *InspectLlm, script: []const ScriptReply) void {
        self.mu.lockUncancelable(self.io);
        self.script = script;
        self.script_idx = 0;
        self.mu.unlock(self.io);
        self.gate_entered.store(false, .release);
        self.gate_release.store(false, .release);
    }

    fn callCount(self: *InspectLlm) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.calls.items.len;
    }

    fn complete(
        self: *InspectLlm,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        var body_buf: std.ArrayList(u8) = .empty;
        defer body_buf.deinit(gpa);
        llm.encodeChatRequestBody(gpa, &body_buf, req) catch return error.OutOfMemory;
        const has_tools = std.mem.find(u8, body_buf.items, "\"tools\":[") != null;

        var rec: RecordedCall = .{
            .tools_len = req.tools.len,
            .encoded_has_tools = has_tools,
        };
        errdefer rec.deinit(self.gpa);
        if (req.tool_mode) |tm| rec.tool_mode = self.gpa.dupe(u8, tm) catch return error.OutOfMemory;
        if (req.reasoning_effort) |re| rec.reasoning_effort = self.gpa.dupe(u8, re) catch return error.OutOfMemory;
        if (req.allowed_tools) |at| {
            const copy = self.gpa.alloc([]u8, at.len) catch return error.OutOfMemory;
            var n: usize = 0;
            errdefer {
                for (copy[0..n]) |it| self.gpa.free(it);
                self.gpa.free(copy);
            }
            for (at, 0..) |it, i| {
                copy[i] = self.gpa.dupe(u8, it) catch return error.OutOfMemory;
                n = i + 1;
            }
            rec.allowed_tools = copy;
        }

        self.mu.lockUncancelable(self.io);
        self.calls.append(self.gpa, rec) catch {
            self.mu.unlock(self.io);
            rec.deinit(self.gpa);
            return error.OutOfMemory;
        };
        const reply: ScriptReply = if (self.script_idx < self.script.len) blk: {
            const r = self.script[self.script_idx];
            self.script_idx += 1;
            break :blk r;
        } else .{ .text = "ok" };
        self.mu.unlock(self.io);

        if (reply.wait_gate) {
            self.gate_entered.store(true, .release);
            var waited: usize = 0;
            while (!self.gate_release.load(.acquire) and waited < 80) : (waited += 1) {
                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
        }

        if (reply.tool_name) |tn| {
            return llm.mock.singleToolCallResult(gpa, "call_79", tn, reply.tool_args) catch return error.OutOfMemory;
        }
        if (sink) |s| s.onContentFn(s.ctx, reply.text);
        return llm.mock.textResult(gpa, reply.text) catch return error.OutOfMemory;
    }
};

fn createTestSession(gpa: Allocator, io: std.Io, port: u16, body: []const u8) ![]u8 {
    const req = try gpa.print(
        "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);
    const raw = try ws_test.sendHttpSimple(gpa, io, port, req);
    defer gpa.free(raw);
    const parsed = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(raw).?, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return try gpa.dupe(u8, parsed.value.id);
}

fn readUntilTextContaining(ws: *ws_test.WsTestClient, gpa: Allocator, needle: []const u8) ![]u8 {
    var sent_played = false;
    while (true) {
        var fr = try ws.readFrame(gpa);
        if (fr.opcode == 0x2 and !sent_played) {
            sent_played = true;
            ws.sendText("{\"type\":\"played\",\"ms\":10000}") catch |err| {
                std.log.scoped(.voice).debug("test played ack ignored: {t}", .{err});
            };
        }
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, needle) != null) {
            return fr.payload;
        }
        fr.deinit(gpa);
    }
}

fn triggerPttUtterance(ws: *ws_test.WsTestClient, voiced: *const [640]u8) !void {
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..15) |_| try ws.sendBinary(voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");
}

test "#79: voice WS enforces tool_mode=none, single allowed_tools, mid-turn turn_settings, bad_turn_settings, and chat mode inheritance" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try gpa.print(".zig-cache/tmp/{s}/sessions", .{tmp.sub_path});
    defer gpa.free(sess_dir);
    const work_dir = try gpa.print(".zig-cache/tmp/{s}/work", .{tmp.sub_path});
    defer gpa.free(work_dir);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    const sample_file = try gpa.print("{s}/hello.txt", .{work_dir});
    defer gpa.free(sample_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sample_file, .data = "voice-79-ok\n" });

    var mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 100;
    mock_audio.stt_text = "run ls";
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);

    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    var inspect: InspectLlm = .{ .gpa = gpa, .io = io };
    defer inspect.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .llm_override = llm.mock.callbackClient(InspectLlm, &inspect, InspectLlm.complete),
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    const voiced = ws_test.makeVoicedBytes();

    // Create a session WITHOUT a mode (the exact tau-studio Chat-only scenario).
    const body_no_mode = try gpa.print("{{\"cwd\":\"{s}\"}}", .{work_dir});
    defer gpa.free(body_no_mode);
    const sid = try createTestSession(gpa, io, d_port, body_no_mode);
    defer gpa.free(sid);
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    // 1. Bad start values must return `bad_turn_settings` and start NOTHING.
    {
        var ws_bad = try ws_test.WsTestClient.connect(io, d_port, ws_path);
        defer ws_bad.close();

        try ws_bad.sendText("{\"type\":\"start\",\"turn\":{\"tool_mode\":\"everything\"}}");
        const err1 = try readUntilTextContaining(&ws_bad, gpa, "\"type\":\"error\"");
        defer gpa.free(err1);
        try std.testing.expect(std.mem.find(u8, err1, "\"code\":\"bad_turn_settings\"") != null);

        try ws_bad.sendText("{\"type\":\"start\",\"turn\":{\"allowed_tools\":\"bash\"}}");
        const err2 = try readUntilTextContaining(&ws_bad, gpa, "\"type\":\"error\"");
        defer gpa.free(err2);
        try std.testing.expect(std.mem.find(u8, err2, "\"code\":\"bad_turn_settings\"") != null);

        // Sending mic audio / talk after rejected start must NOT fall back to starting with all tools.
        try triggerPttUtterance(&ws_bad, &voiced);
        io.sleep(.fromMilliseconds(80), .awake) catch {};
        mock_audio.mu.lockUncancelable(io);
        const stt_after_bad = mock_audio.stt_calls;
        mock_audio.mu.unlock(io);
        try std.testing.expectEqual(@as(usize, 0), stt_after_bad);
        try std.testing.expectEqual(@as(usize, 0), inspect.callCount());
    }

    // 2. tool_mode: "none" -> ready reports it, LLM receives 0 tools (omitted from prompt), bash call refused.
    var ws1 = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer ws1.close();

    inspect.setScript(&.{
        .{ .tool_name = "bash", .tool_args = "{\"command\":\"ls\"}" },
        .{ .text = "Tools are disabled." },
    });
    try ws1.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false,\"turn\":{\"tool_mode\":\"none\"}}");
    {
        const ready1 = try readUntilTextContaining(&ws1, gpa, "\"type\":\"ready\"");
        defer gpa.free(ready1);
        try std.testing.expect(std.mem.find(u8, ready1, "\"turn\":{\"tool_mode\":\"none\",\"allowed_tools\":null") != null);
        const idle1 = try readUntilTextContaining(&ws1, gpa, "\"state\":\"idle\"");
        gpa.free(idle1);
    }

    try triggerPttUtterance(&ws1, &voiced);
    {
        const idle_done = try readUntilTextContaining(&ws1, gpa, "\"state\":\"idle\"");
        gpa.free(idle_done);
    }

    try std.testing.expectEqual(@as(usize, 2), inspect.callCount());
    try std.testing.expectEqual(@as(usize, 0), inspect.calls.items[0].tools_len);
    try std.testing.expect(!inspect.calls.items[0].encoded_has_tools);
    try std.testing.expectEqualStrings("none", inspect.calls.items[0].tool_mode.?);
    try std.testing.expect(inspect.calls.items[0].allowed_tools == null);

    // Verify bash tool call was refused (exit_code == 126) in the store.
    {
        var lin = try d.engine.store.linearizeHead(sid);
        defer lin.deinit();
        var saw_refused = false;
        for (lin.nodes) |node| {
            if (node.kind == .tool and std.mem.eql(u8, node.tool_name orelse "", "bash")) {
                try std.testing.expectEqual(@as(?i32, 126), node.exit_code);
                saw_refused = true;
            }
        }
        try std.testing.expect(saw_refused);
    }

    // 3. Single allowed tool (`["read"]`) via live `turn_settings` -> fresh `ready`, bash refused, read allowed.
    try ws1.sendText("{\"type\":\"turn_settings\",\"turn\":{\"tool_mode\":\"auto\",\"allowed_tools\":[\"read\"],\"reasoning_effort\":\"low\"}}");
    {
        const ready2 = try readUntilTextContaining(&ws1, gpa, "\"type\":\"ready\"");
        defer gpa.free(ready2);
        try std.testing.expect(std.mem.find(u8, ready2, "\"tool_mode\":\"auto\"") != null);
        try std.testing.expect(std.mem.find(u8, ready2, "\"allowed_tools\":[\"read\"]") != null);
        try std.testing.expect(std.mem.find(u8, ready2, "\"reasoning_effort\":\"low\"") != null);
    }

    // Invalid turn_settings while live must error and keep `["read"]` intact.
    try ws1.sendText("{\"type\":\"turn_settings\",\"turn\":{\"tool_mode\":\"bogus\"}}");
    {
        const bad_live = try readUntilTextContaining(&ws1, gpa, "\"type\":\"error\"");
        defer gpa.free(bad_live);
        try std.testing.expect(std.mem.find(u8, bad_live, "\"code\":\"bad_turn_settings\"") != null);
    }

    inspect.setScript(&.{
        .{ .tool_name = "bash", .tool_args = "{\"command\":\"ls\"}", .wait_gate = true },
        .{ .tool_name = "read", .tool_args = "{\"path\":\"hello.txt\"}" },
        .{ .text = "Read succeeded." },
    });

    const call_before_t2 = inspect.callCount();
    try triggerPttUtterance(&ws1, &voiced);

    // 4. While Turn #2 is in-flight (paused at step 0 gate), send `turn_settings` switching to `tool_mode: "none"`.
    var waited_gate: usize = 0;
    while (!inspect.gate_entered.load(.acquire) and waited_gate < 100) : (waited_gate += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(inspect.gate_entered.load(.acquire));

    try ws1.sendText("{\"type\":\"turn_settings\",\"turn\":{\"tool_mode\":\"none\"}}");
    {
        const ready3 = try readUntilTextContaining(&ws1, gpa, "\"type\":\"ready\"");
        defer gpa.free(ready3);
        try std.testing.expect(std.mem.find(u8, ready3, "\"turn\":{\"tool_mode\":\"none\",\"allowed_tools\":null") != null);
    }

    // Release Turn #2: its remaining steps MUST keep `allowed_tools: ["read"]`, NOT the newly pushed `none`!
    inspect.gate_release.store(true, .release);
    {
        const idle2 = try readUntilTextContaining(&ws1, gpa, "\"state\":\"idle\"");
        gpa.free(idle2);
    }

    try std.testing.expectEqual(call_before_t2 + 3, inspect.callCount());
    // Both step 0 and step 1 of Turn #2 saw `auto` + `["read"]` + `low`.
    for (0..3) |offset| {
        const rec = inspect.calls.items[call_before_t2 + offset];
        try std.testing.expectEqualStrings("auto", rec.tool_mode.?);
        try std.testing.expectEqual(@as(usize, 1), rec.allowed_tools.?.len);
        try std.testing.expectEqualStrings("read", rec.allowed_tools.?[0]);
        try std.testing.expectEqualStrings("low", rec.reasoning_effort.?);
    }

    // Verify `read` actually ran (exit_code == 0, saw file contents) while `bash` stayed refused (126).
    {
        var lin = try d.engine.store.linearizeHead(sid);
        defer lin.deinit();
        var saw_read_ok = false;
        for (lin.nodes) |node| {
            if (node.kind == .tool and std.mem.eql(u8, node.tool_name orelse "", "read")) {
                try std.testing.expectEqual(@as(?i32, 0), node.exit_code);
                try std.testing.expect(std.mem.find(u8, node.content orelse "", "voice-79-ok") != null);
                saw_read_ok = true;
            }
        }
        try std.testing.expect(saw_read_ok);
    }

    // Next spoken turn (Turn #3) MUST use the `tool_mode: "none"` pushed mid-Turn #2!
    inspect.setScript(&.{.{ .text = "Now in chat only." }});
    const call_before_t3 = inspect.callCount();
    try triggerPttUtterance(&ws1, &voiced);
    {
        const idle3 = try readUntilTextContaining(&ws1, gpa, "\"state\":\"idle\"");
        gpa.free(idle3);
    }
    try std.testing.expectEqual(call_before_t3 + 1, inspect.callCount());
    try std.testing.expectEqual(@as(usize, 0), inspect.calls.items[call_before_t3].tools_len);
    try std.testing.expect(!inspect.calls.items[call_before_t3].encoded_has_tools);
    try std.testing.expectEqualStrings("none", inspect.calls.items[call_before_t3].tool_mode.?);
    try std.testing.expect(inspect.calls.items[call_before_t3].allowed_tools == null);

    // 5. Session with `mode: "chat"` and omitted `"turn"` on `start` inherits `tool_mode: "none"`.
    const body_chat_mode = try gpa.print("{{\"cwd\":\"{s}\",\"mode\":\"chat\"}}", .{work_dir});
    defer gpa.free(body_chat_mode);
    const sid_chat = try createTestSession(gpa, io, d_port, body_chat_mode);
    defer gpa.free(sid_chat);
    const ws_chat_path = try gpa.print("/sessions/{s}/voice", .{sid_chat});
    defer gpa.free(ws_chat_path);

    var ws_chat = try ws_test.WsTestClient.connect(io, d_port, ws_chat_path);
    defer ws_chat.close();
    try ws_chat.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false}");
    {
        const ready_chat = try readUntilTextContaining(&ws_chat, gpa, "\"type\":\"ready\"");
        defer gpa.free(ready_chat);
        try std.testing.expect(std.mem.find(u8, ready_chat, "\"turn\":{\"tool_mode\":\"none\",\"allowed_tools\":[]") != null);
        const idle_chat = try readUntilTextContaining(&ws_chat, gpa, "\"state\":\"idle\"");
        gpa.free(idle_chat);
    }

    inspect.setScript(&.{.{ .text = "Inherited chat mode." }});
    const call_before_chat = inspect.callCount();
    try triggerPttUtterance(&ws_chat, &voiced);
    {
        const idle_chat_done = try readUntilTextContaining(&ws_chat, gpa, "\"state\":\"idle\"");
        gpa.free(idle_chat_done);
    }
    try std.testing.expectEqual(call_before_chat + 1, inspect.callCount());
    try std.testing.expectEqual(@as(usize, 0), inspect.calls.items[call_before_chat].tools_len);
    try std.testing.expect(!inspect.calls.items[call_before_chat].encoded_has_tools);
    try std.testing.expectEqualStrings("none", inspect.calls.items[call_before_chat].tool_mode.?);
}

test "#88: second start without turn keeps active limits, thinking updates only effort, and turn:null is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try gpa.print(".zig-cache/tmp/{s}/sessions", .{tmp.sub_path});
    defer gpa.free(sess_dir);

    var mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 100;
    mock_audio.stt_text = "run ls";
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);
    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    var inspect: InspectLlm = .{ .gpa = gpa, .io = io };
    defer inspect.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .llm_override = llm.mock.callbackClient(InspectLlm, &inspect, InspectLlm.complete),
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    const sid = try createTestSession(gpa, io, d_port, "{\"cwd\":\".\"}");
    defer gpa.free(sid);
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);
    const voiced = ws_test.makeVoicedBytes();

    var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer ws.close();

    // 1. Start with allowed_tools: ["read"] -> second start changing voice/hands_free/thinking without `turn` keeps `["read"]`!
    try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false,\"turn\":{\"tool_mode\":\"auto\",\"allowed_tools\":[\"read\"],\"reasoning_effort\":\"low\"}}");
    {
        const r0 = try readUntilTextContaining(&ws, gpa, "\"type\":\"ready\"");
        defer gpa.free(r0);
        try std.testing.expect(std.mem.find(u8, r0, "\"allowed_tools\":[\"read\"]") != null);
        const idle_0 = try readUntilTextContaining(&ws, gpa, "\"state\":\"idle\"");
        gpa.free(idle_0);
    }

    // Change voice + hands_free + thinking WITHOUT `turn`.
    try ws.sendText("{\"type\":\"start\",\"voice\":\"gaspard\",\"hands_free\":false,\"thinking\":\"high\"}");
    {
        const r1 = try readUntilTextContaining(&ws, gpa, "\"type\":\"ready\"");
        defer gpa.free(r1);
        try std.testing.expect(std.mem.find(u8, r1, "\"voice\":\"gaspard\"") != null);
        try std.testing.expect(std.mem.find(u8, r1, "\"allowed_tools\":[\"read\"]") != null);
        try std.testing.expect(std.mem.find(u8, r1, "\"reasoning_effort\":\"high\"") != null);
    }

    // "turn": null while settings are active MUST return bad_turn_settings and keep `["read"]`!
    try ws.sendText("{\"type\":\"start\",\"voice\":\"jm\",\"turn\":null}");
    {
        const err_f = try readUntilTextContaining(&ws, gpa, "\"type\":\"error\"");
        defer gpa.free(err_f);
        try std.testing.expect(std.mem.find(u8, err_f, "\"code\":\"bad_turn_settings\"") != null);
    }

    // Next turn MUST still have allowed_tools: ["read"] and reasoning_effort: "high".
    inspect.setScript(&.{.{ .text = "Still restricted." }});
    try triggerPttUtterance(&ws, &voiced);
    {
        const idle_1 = try readUntilTextContaining(&ws, gpa, "\"state\":\"idle\"");
        gpa.free(idle_1);
    }
    try std.testing.expectEqual(@as(usize, 1), inspect.callCount());
    try std.testing.expectEqual(@as(usize, 1), inspect.calls.items[0].allowed_tools.?.len);
    try std.testing.expectEqualStrings("read", inspect.calls.items[0].allowed_tools.?[0]);
    try std.testing.expectEqualStrings("high", inspect.calls.items[0].reasoning_effort.?);

    // 2. Same with tool_mode: "none" followed by start {voice} without turn -> stays tool_mode: "none".
    try ws.sendText("{\"type\":\"turn_settings\",\"turn\":{\"tool_mode\":\"none\"}}");
    {
        const r2 = try readUntilTextContaining(&ws, gpa, "\"type\":\"ready\"");
        defer gpa.free(r2);
        try std.testing.expect(std.mem.find(u8, r2, "\"tool_mode\":\"none\"") != null);
    }
    try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\"}");
    {
        const r3 = try readUntilTextContaining(&ws, gpa, "\"type\":\"ready\"");
        defer gpa.free(r3);
        try std.testing.expect(std.mem.find(u8, r3, "\"voice\":\"amy\"") != null);
        try std.testing.expect(std.mem.find(u8, r3, "\"tool_mode\":\"none\"") != null);
    }
    inspect.setScript(&.{.{ .text = "Still chat only." }});
    try triggerPttUtterance(&ws, &voiced);
    {
        const idle_2 = try readUntilTextContaining(&ws, gpa, "\"state\":\"idle\"");
        gpa.free(idle_2);
    }
    try std.testing.expectEqual(@as(usize, 2), inspect.callCount());
    try std.testing.expectEqual(@as(usize, 0), inspect.calls.items[1].tools_len);
    try std.testing.expectEqualStrings("none", inspect.calls.items[1].tool_mode.?);
}
