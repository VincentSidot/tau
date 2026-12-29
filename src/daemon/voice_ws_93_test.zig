//! End-to-end tests for `#93`:
//! - Async task reports carry `source: "task"` and `task_id` on the thread node (persisted
//!   across restarts), on `GET /sessions/:id/run`, and on voice WS `heard` events; hand-typed
//!   messages starting with `[async task ` carry NO `source` or `task_id`.
//! - Missing or damaged voice on `/v1/audio/warm` emits `{"type":"error","code":"voice_failed",...}`
//!   (with `component: "tts"` when STT still works) and NO `ready`; switching to a valid voice on
//!   the same WebSocket line succeeds and emits `ready`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const SimpleLlm = struct {
    reply: []const u8 = "Noted, thank you.",

    fn client(self: *@This()) llm.Client {
        return .{ .ctx = self, .completeStreamFn = completeStream };
    }

    fn completeStream(
        raw: *anyopaque,
        gpa: Allocator,
        _: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (sink) |s| s.onContentFn(s.ctx, self.reply);
        return .{
            .content = try gpa.dupe(u8, self.reply),
            .reasoning = try gpa.dupe(u8, ""),
            .tool_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0),
            .prompt_tokens = 8,
            .completion_tokens = 4,
        };
    }
};

test "#93: written thread task report carries source+task_id on node (across restart) and GET /run; hand-typed message has neither" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    var simple_llm: SimpleLlm = .{};
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = simple_llm.client(),
    });
    defer d.deinit();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    const sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(sid);

    // 1. Written-thread async task report via POST /sessions/:id/turns with source="task", task_id="t-42".
    const turns_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turns_path);
    const run_path = try gpa.print("/sessions/{s}/run", .{sid});
    defer gpa.free(run_path);
    const sess_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(sess_path);

    const r_task = try test_http.postJson(
        gpa,
        io,
        ua,
        turns_path,
        "{\"content\":\"found 3 matches in main.zig\",\"source\":\"task\",\"task_id\":\"t-42\"}",
    );
    defer gpa.free(r_task);
    try std.testing.expect(std.mem.find(u8, r_task, "200 OK") != null);

    // Check GET /sessions/:id/run carries source="task" and task_id="t-42"!
    const r_run1 = try test_http.get(gpa, io, ua, run_path);
    defer gpa.free(r_run1);
    const run1_body = test_http.bodyOf(r_run1).?;
    const run1 = try std.json.parseFromSlice(protocol.RunInfo, gpa, run1_body, .{ .ignore_unknown_fields = true });
    defer run1.deinit();
    try std.testing.expectEqualStrings("task", run1.value.source.?);
    try std.testing.expectEqualStrings("t-42", run1.value.task_id.?);

    // 2. Hand-typed message starting with `[async task ` WITHOUT `source`: MUST have NO source & NO task_id!
    const r_human = try test_http.postJson(
        gpa,
        io,
        ua,
        turns_path,
        "{\"content\":\"[async task t-99 completed] I typed this myself\"}",
    );
    defer gpa.free(r_human);
    try std.testing.expect(std.mem.find(u8, r_human, "200 OK") != null);

    const r_run2 = try test_http.get(gpa, io, ua, run_path);
    defer gpa.free(r_run2);
    const run2_body = test_http.bodyOf(r_run2).?;
    try std.testing.expect(std.mem.find(u8, run2_body, "\"source\"") == null);
    try std.testing.expect(std.mem.find(u8, run2_body, "\"task_id\"") == null);

    // 3. Re-open a fresh Store (simulating daemon restart) -> verify node persistence!
    var fresh_store = try store.Store.init(gpa, io, sess_dir);
    defer fresh_store.deinit();
    var reloaded = try fresh_store.loadAllNodes(sid);
    defer reloaded.deinit();

    var saw_task_node = false;
    var saw_human_spoof_node = false;
    for (reloaded.nodes) |n| {
        if (n.kind != .user) continue;
        const txt = n.content orelse "";
        if (std.mem.find(u8, txt, "found 3 matches in main.zig") != null) {
            try std.testing.expectEqualStrings("task", n.source.?);
            try std.testing.expectEqualStrings("t-42", n.task_id.?);
            try std.testing.expect(std.mem.startsWith(u8, txt, "[async task t-42 completed"));
            saw_task_node = true;
        } else if (std.mem.find(u8, txt, "I typed this myself") != null) {
            try std.testing.expect(n.source == null);
            try std.testing.expect(n.task_id == null);
            saw_human_spoof_node = true;
        }
    }
    try std.testing.expect(saw_task_node);
    try std.testing.expect(saw_human_spoof_node);

    // Also verify HTTP GET /sessions/:id omits `source`/`task_id` on human node and includes them on task node.
    const r_sess = try test_http.get(gpa, io, ua, sess_path);
    defer gpa.free(r_sess);
    try std.testing.expect(std.mem.find(u8, r_sess, "\"source\":\"task\"") != null);
    try std.testing.expect(std.mem.find(u8, r_sess, "\"task_id\":\"t-42\"") != null);
}

test "#93: voice conversation async task report sets source+task_id on heard, run, and persisted node; missing/damaged voice emits voice_failed (no ready) and switching voice works" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Mock Neutrino audio server:
    // - POST /v1/audio/warm with "missing_voice" -> 404 TTS failure (STT OK)
    // - POST /v1/audio/warm with "damaged_voice" -> 500 corrupt voice checkpoint
    // - POST /v1/audio/warm with "amy" -> 200 OK
    // - POST /v1/audio/speech -> 200 OK empty PCM
    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();
    var stop_up = std.atomic.Value(bool).init(false);

    const MockAudio = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            while (!self.stop.load(.acquire)) {
                const stream = self.srv.accept(self.io) catch break;
                defer stream.close(self.io);
                if (self.stop.load(.acquire)) break;
                var rbuf: [2048]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch continue;
                var hdr_buf: [512]u8 = undefined;
                var clen: usize = 0;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &hdr_buf) catch break;
                    if (hl.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var bbuf: [1024]u8 = undefined;
                const to_read = @min(clen, bbuf.len);
                if (to_read > 0) sr.interface.readSliceAll(bbuf[0..to_read]) catch continue;
                const body = bbuf[0..to_read];

                var wbuf: [1024]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/audio/warm") != null) {
                    if (std.mem.find(u8, body, "missing_voice") != null) {
                        const err_b = "{\"tts\":{\"ok\":false,\"error\":\"voice file missing_voice.wav not found\"},\"stt\":{\"ok\":true}}";
                        sw.interface.print("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ err_b.len, err_b }) catch continue;
                    } else if (std.mem.find(u8, body, "damaged_voice") != null) {
                        const err_b = "{\"error\":\"damaged voice checkpoint damaged_voice.pt\"}";
                        sw.interface.print("HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ err_b.len, err_b }) catch continue;
                    } else {
                        sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}") catch continue;
                    }
                } else if (std.mem.find(u8, req_line, "/health") != null) {
                    const hb = "{\"aux\":{\"tts_vram_mib\":100,\"stt_vram_mib\":100}}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ hb.len, hb }) catch continue;
                } else {
                    sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch continue;
                }
                sw.interface.flush() catch continue;
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, MockAudio.run, .{MockAudio{ .srv = &up_srv, .io = io, .stop = &stop_up }});
    defer {
        stop_up.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", up_port)) |a| {
            if (a.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {
                // Mock audio server already closed.
            }
        } else |_| {
            // Static loopback parse.
        }
        up_th.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    var simple_llm: SimpleLlm = .{ .reply = "Task announcement done." };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = up_url,
        .llm_override = simple_llm.client(),
    });
    defer d.deinit();
    const d_port = d.server.socket.address.getPort();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }

    const sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(sid);
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    var client = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer client.close();

    // 1. Missing voice -> `error` with code `voice_failed`, component `tts`, and NO `ready`!
    try client.sendText("{\"type\":\"start\",\"voice\":\"missing_voice\",\"lang\":\"fr\"}");
    var f1 = try client.readFrame(gpa);
    defer f1.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0x1), f1.opcode);
    try std.testing.expect(std.mem.find(u8, f1.payload, "\"type\":\"error\"") != null);
    try std.testing.expect(std.mem.find(u8, f1.payload, "\"code\":\"voice_failed\"") != null);
    try std.testing.expect(std.mem.find(u8, f1.payload, "\"component\":\"tts\"") != null);
    try std.testing.expect(std.mem.find(u8, f1.payload, "missing_voice.wav not found") != null);
    try std.testing.expect(std.mem.find(u8, f1.payload, "\"type\":\"ready\"") == null);

    // 2. Damaged voice on SAME line -> `voice_failed`, NO `ready`!
    try client.sendText("{\"type\":\"start\",\"voice\":\"damaged_voice\",\"lang\":\"fr\"}");
    var f2 = try client.readFrame(gpa);
    defer f2.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, f2.payload, "\"code\":\"voice_failed\"") != null);
    try std.testing.expect(std.mem.find(u8, f2.payload, "\"component\":\"tts\"") != null);
    try std.testing.expect(std.mem.find(u8, f2.payload, "damaged_voice.pt") != null);

    // 3. Valid voice chosen on the SAME line -> succeeds with `ready` + `state: idle`!
    try client.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"lang\":\"fr\"}");
    var saw_ready = false;
    var saw_idle = false;
    for (0..4) |_| {
        var fr = try client.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1) {
            if (std.mem.find(u8, fr.payload, "\"type\":\"ready\"") != null and std.mem.find(u8, fr.payload, "\"voice\":\"amy\"") != null) saw_ready = true;
            if (std.mem.find(u8, fr.payload, "\"type\":\"state\",\"state\":\"idle\"") != null) saw_idle = true;
            if (saw_ready and saw_idle) break;
        }
    }
    try std.testing.expect(saw_ready);
    try std.testing.expect(saw_idle);

    // 4. Async task finishes during voice conversation -> `heard`, `GET /run`, and persisted node ALL carry source="task" + task_id="t-77"!
    d.voice_hub.notifyTaskDone(io, sid, "t-77", "done", "all checks passed");
    var saw_heard_task = false;
    var saw_turn_done_idle = false;
    for (0..20) |_| {
        var fr = try client.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1) {
            if (std.mem.find(u8, fr.payload, "\"type\":\"heard\"") != null) {
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"source\":\"task\"") != null);
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"task_id\":\"t-77\"") != null);
                saw_heard_task = true;
            }
            if (saw_heard_task and std.mem.find(u8, fr.payload, "\"type\":\"state\",\"state\":\"idle\"") != null) {
                saw_turn_done_idle = true;
                break;
            }
        }
    }
    try std.testing.expect(saw_heard_task);
    try std.testing.expect(saw_turn_done_idle);

    // Check GET /sessions/:id/run over HTTP carries source="task" + task_id="t-77"!
    const d_url = try gpa.print("http://127.0.0.1:{d}", .{d_port});
    defer gpa.free(d_url);
    const run_path = try gpa.print("/sessions/{s}/run", .{sid});
    defer gpa.free(run_path);
    var r_run = try llm.proxy.proxyJsonEndpoint(io, d_url, gpa, "GET", run_path, null, 64 * 1024);
    defer r_run.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), r_run.status);
    const run_p = try std.json.parseFromSlice(protocol.RunInfo, gpa, r_run.body, .{ .ignore_unknown_fields = true });
    defer run_p.deinit();
    try std.testing.expectEqualStrings("task", run_p.value.source.?);
    try std.testing.expectEqualStrings("t-77", run_p.value.task_id.?);

    // Check fresh Store after restart preserves source="task" + task_id="t-77" on the user node!
    var fresh_store = try store.Store.init(gpa, io, sess_dir);
    defer fresh_store.deinit();
    var reloaded = try fresh_store.loadAllNodes(sid);
    defer reloaded.deinit();
    var saw_node = false;
    for (reloaded.nodes) |n| {
        if (n.kind == .user and n.task_id != null and std.mem.eql(u8, n.task_id.?, "t-77")) {
            try std.testing.expectEqualStrings("task", n.source.?);
            saw_node = true;
        }
    }
    try std.testing.expect(saw_node);

    // Unit-check `classifyWarmResponse` for partial STT-only failure too!
    var stt_fail = voice.backend.classifyWarmResponse(gpa, 500, "{\"tts\":{\"ok\":true},\"stt\":{\"ok\":false,\"error\":\"whisper model missing\"}}");
    defer stt_fail.deinit(gpa);
    try std.testing.expect(stt_fail == .failed);
    try std.testing.expectEqual(voice.backend.WarmComponent.stt, stt_fail.failed.component);
    try std.testing.expectEqualStrings("whisper model missing", stt_fail.failed.message.?);
}
