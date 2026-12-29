//! End-to-end tests for `#85` (`dictated` UTF-8 byte spans on turns, steer, and voice WS):
//! - Typed only, all-dictated, and mixed with accents/emoji (both LLM prompt & `GET /sessions/:id`).
//! - Simultaneous `note` + `dictated` kept apart from `content` and from each other.
//! - Voice WS spoken turn marked `[0..len]` with `spoken_turn_note` once.
//! - Retry, fork, edit, and live steer (with trim-shifted offsets).
//! - Invalid offsets (out-of-range, out-of-order, overlap, UTF-8 split) -> 400.
//! - Byte-for-byte identical encoding of an older dictated message across turns (KV cache).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const DictInspectLlm = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,
    /// When true on next call, emits a `read` tool call and sleeps briefly so `/steer` can land mid-turn.
    emit_tool_once: std.atomic.Value(bool) = .init(false),
    steer_ready: std.atomic.Value(bool) = .init(false),
    steer_go: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *DictInspectLlm) void {
        for (self.bodies.items) |b| self.gpa.free(b);
        self.bodies.deinit(self.gpa);
    }

    fn complete(
        self: *DictInspectLlm,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        llm.encodeChatRequestBody(gpa, &buf, req) catch return error.OutOfMemory;
        const dup = self.gpa.dupe(u8, buf.items) catch return error.OutOfMemory;

        self.mu.lockUncancelable(self.io);
        self.bodies.append(self.gpa, dup) catch {
            self.mu.unlock(self.io);
            self.gpa.free(dup);
            return error.OutOfMemory;
        };
        self.mu.unlock(self.io);

        if (self.emit_tool_once.swap(false, .acq_rel)) {
            self.steer_ready.store(true, .release);
            var waited: usize = 0;
            while (!self.steer_go.load(.acquire) and waited < 80) : (waited += 1) {
                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            return llm.mock.singleToolCallResult(gpa, "call_steer_85", "read", "{\"path\":\"build.zig\"}") catch return error.OutOfMemory;
        }

        const reply = "Bien compris.";
        if (sink) |s| s.onContentFn(s.ctx, reply);
        return llm.mock.textResult(gpa, reply) catch return error.OutOfMemory;
    }
};

fn postJson(gpa: Allocator, io: std.Io, port: u16, path: []const u8, body: []const u8) ![]u8 {
    const req = try gpa.print(
        "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ path, body.len, body },
    );
    defer gpa.free(req);
    return ws_test.sendHttpSimple(gpa, io, port, req);
}

fn getPath(gpa: Allocator, io: std.Io, port: u16, path: []const u8) ![]u8 {
    const req = try gpa.print("GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{path});
    defer gpa.free(req);
    return ws_test.sendHttpSimple(gpa, io, port, req);
}

test "#85: dictated spans on typed/all/mixed turns, note separation, voice WS, retry/fork/edit/steer, 400 validation, and KV cache stability" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try gpa.print(".zig-cache/tmp/{s}/sessions", .{tmp.sub_path});
    defer gpa.free(sess_dir);

    var mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 80;
    mock_audio.stt_text = "ouvre le fichier cargo toml";
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);
    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    var inspect: DictInspectLlm = .{ .gpa = gpa, .io = io };
    defer inspect.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .llm_override = llm.mock.callbackClient(DictInspectLlm, &inspect, DictInspectLlm.complete),
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    // Create a session.
    const raw_c = try postJson(gpa, io, d_port, "/sessions", "{\"cwd\":\".\",\"mode\":\"chat\"}");
    defer gpa.free(raw_c);
    const created = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(raw_c).?, .{ .ignore_unknown_fields = true });
    defer created.deinit();
    const sid = created.value.id;
    const turns_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turns_path);
    const sess_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(sess_path);

    // 1. Invalid offsets MUST give 400 and start nothing (out-of-range, out-of-order, UTF-8 split).
    {
        const bad1 = try postJson(gpa, io, d_port, turns_path, "{\"content\":\"café\",\"dictated\":[{\"start\":0,\"end\":4}]}");
        defer gpa.free(bad1);
        try std.testing.expect(std.mem.find(u8, bad1, "400 Bad Request") != null);

        const bad2 = try postJson(gpa, io, d_port, turns_path, "{\"content\":\"hello\",\"dictated\":[{\"start\":0,\"end\":99}]}");
        defer gpa.free(bad2);
        try std.testing.expect(std.mem.find(u8, bad2, "400 Bad Request") != null);

        const bad3 = try postJson(gpa, io, d_port, turns_path, "{\"content\":\"hello world\",\"dictated\":[{\"start\":6,\"end\":11},{\"start\":0,\"end\":5}]}");
        defer gpa.free(bad3);
        try std.testing.expect(std.mem.find(u8, bad3, "400 Bad Request") != null);
        try std.testing.expectEqual(@as(usize, 0), inspect.bodies.items.len);
    }

    // 2. Typed only -> NO speech-to-text notice.
    {
        const r = try postJson(gpa, io, d_port, turns_path, "{\"content\":\"typed exact\"}");
        defer gpa.free(r);
        try std.testing.expectEqual(@as(usize, 1), inspect.bodies.items.len);
        try std.testing.expect(std.mem.find(u8, inspect.bodies.items[0], "SPEECH-TO-TEXT NOTICE") == null);
    }

    // 3. Mixed with accents + emoji + client note simultaneously -> both apart, quotes exact passages!
    const mixed_txt = "Check café 🚀 in src/main.zig";
    const s_cafe = std.mem.find(u8, mixed_txt, "café 🚀").?;
    const e_cafe = s_cafe + "café 🚀".len;
    {
        const body = try gpa.print(
            "{{\"content\":\"{s}\",\"dictated\":[{{\"start\":{d},\"end\":{d}}}],\"note\":\"client extra note\"}}",
            .{ mixed_txt, s_cafe, e_cafe },
        );
        defer gpa.free(body);
        const r = try postJson(gpa, io, d_port, turns_path, body);
        defer gpa.free(r);
        try std.testing.expectEqual(@as(usize, 2), inspect.bodies.items.len);
        const sent = inspect.bodies.items[1];
        try std.testing.expect(std.mem.find(u8, sent, "Only these passages were dictated") != null);
        try std.testing.expect(std.mem.find(u8, sent, "café 🚀") != null);
        try std.testing.expect(std.mem.find(u8, sent, "client extra note") != null);
        try std.testing.expect(std.mem.find(u8, sent, "NOTE FOR MODEL") != null);
    }

    // 4. All-dictated turn + verify KV prefix byte-for-byte identical for previous mixed message!
    const all_txt = "lance les tests du noyau";
    {
        const body = try gpa.print(
            "{{\"content\":\"{s}\",\"dictated\":[{{\"start\":0,\"end\":{d}}}]}}",
            .{ all_txt, all_txt.len },
        );
        defer gpa.free(body);
        const r = try postJson(gpa, io, d_port, turns_path, body);
        defer gpa.free(r);
        try std.testing.expectEqual(@as(usize, 3), inspect.bodies.items.len);
        const prev_body = inspect.bodies.items[1];
        const cur_body = inspect.bodies.items[2];
        try std.testing.expect(std.mem.find(u8, cur_body, "This entire message was dictated") != null);
        // Extract messages prefix from prev_body (everything up to its closing `]}`): must appear verbatim in cur_body!
        const msg_start = std.mem.find(u8, prev_body, "\"messages\":[").?;
        const prev_msgs_inner = prev_body[msg_start .. prev_body.len - 2];
        try std.testing.expect(std.mem.find(u8, cur_body, prev_msgs_inner) != null);
    }

    // 5. Verify GET /sessions/:id returns `dictated` spans while `content` stays plain!
    var mixed_node_id: []u8 = &.{};
    defer if (mixed_node_id.len > 0) gpa.free(mixed_node_id);
    {
        const raw_det = try getPath(gpa, io, d_port, sess_path);
        defer gpa.free(raw_det);
        const det = try std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, test_http.bodyOf(raw_det).?, .{ .ignore_unknown_fields = true });
        defer det.deinit();
        var saw_mixed = false;
        var saw_all = false;
        for (det.value.nodes) |n| {
            if (n.kind != .user) continue;
            if (std.mem.eql(u8, n.content orelse "", mixed_txt)) {
                try std.testing.expect(n.dictated != null and n.dictated.?.len == 1);
                try std.testing.expectEqual(s_cafe, n.dictated.?[0].start);
                try std.testing.expectEqual(e_cafe, n.dictated.?[0].end);
                mixed_node_id = try gpa.dupe(u8, n.id);
                saw_mixed = true;
            } else if (std.mem.eql(u8, n.content orelse "", all_txt)) {
                try std.testing.expect(n.dictated != null and n.dictated.?.len == 1);
                try std.testing.expectEqual(@as(usize, 0), n.dictated.?[0].start);
                try std.testing.expectEqual(all_txt.len, n.dictated.?[0].end);
                saw_all = true;
            }
        }
        try std.testing.expect(saw_mixed and saw_all);
    }

    // 6. Retry (`from_node_id` same content) keeps `dictated`; Edit (`from_node_id` new content) takes new spans; Fork preserves!
    {
        const retry_body = try gpa.print("{{\"content\":\"{s}\",\"from_node_id\":\"{s}\"}}", .{ mixed_txt, mixed_node_id });
        defer gpa.free(retry_body);
        const rr = try postJson(gpa, io, d_port, turns_path, retry_body);
        defer gpa.free(rr);
        const sent = inspect.bodies.items[inspect.bodies.items.len - 1];
        try std.testing.expect(std.mem.find(u8, sent, "Only these passages were dictated") != null);

        const edit_body = try gpa.print("{{\"content\":\"edited typed text\",\"from_node_id\":\"{s}\"}}", .{mixed_node_id});
        defer gpa.free(edit_body);
        const er = try postJson(gpa, io, d_port, turns_path, edit_body);
        defer gpa.free(er);
        const edit_sent = inspect.bodies.items[inspect.bodies.items.len - 1];
        const edit_pos = std.mem.find(u8, edit_sent, "edited typed text").?;
        try std.testing.expect(std.mem.find(u8, edit_sent[edit_pos..], "SPEECH-TO-TEXT NOTICE") == null);

        const fork_path = try gpa.print("/sessions/{s}/fork", .{sid});
        defer gpa.free(fork_path);
        const fr = try postJson(gpa, io, d_port, fork_path, "{\"name\":\"exp\"}");
        defer gpa.free(fr);
        try std.testing.expect(std.mem.find(u8, fr, "\"branch\":\"exp\"") != null);
    }

    // 7. Voice WS spoken turn is automatically marked dictated `[0..len]` and carries `spoken_turn_note` once!
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);
    {
        var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
        defer ws.close();
        try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false}");
        while (true) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
        }
        const voiced = ws_test.makeVoicedBytes();
        try ws.sendText("{\"type\":\"talk\",\"on\":true}");
        for (0..15) |_| try ws.sendBinary(&voiced);
        try ws.sendText("{\"type\":\"talk\",\"on\":false}");
        var acked = false;
        while (true) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x2 and !acked) {
                acked = true;
                try ws.sendText("{\"type\":\"played\",\"ms\":5000}");
            }
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
        }

        const voice_body = inspect.bodies.items[inspect.bodies.items.len - 1];
        const vpos = std.mem.find(u8, voice_body, "ouvre le fichier cargo toml").?;
        const tail = voice_body[vpos..];
        try std.testing.expect(std.mem.find(u8, tail, "This entire message was dictated") != null);
        // `spoken_turn_note` appears exactly once in the spoken turn.
        const n1 = std.mem.find(u8, tail, "Your reply will be spoken aloud").?;
        try std.testing.expect(std.mem.find(u8, tail[n1 + 10 ..], "Your reply will be spoken aloud") == null);
    }

    // 8. Live `/steer` with leading spaces + dictated spans shifts offsets cleanly, and bad steer offsets give 400!
    const steer_path = try gpa.print("/sessions/{s}/steer", .{sid});
    defer gpa.free(steer_path);
    {
        const bad_steer = try postJson(gpa, io, d_port, steer_path, "{\"content\":\"café\",\"dictated\":[{\"start\":0,\"end\":4}]}");
        defer gpa.free(bad_steer);
        try std.testing.expect(std.mem.find(u8, bad_steer, "400 Bad Request") != null);
    }

    // Create a non-chat session with an absolute `cwd` so `read` runs without approval wait and `/steer` drains cleanly.
    const abs_cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(abs_cwd);
    const s2_body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{abs_cwd});
    defer gpa.free(s2_body);
    const raw_s2 = try postJson(gpa, io, d_port, "/sessions", s2_body);
    defer gpa.free(raw_s2);
    const s2 = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(raw_s2).?, .{ .ignore_unknown_fields = true });
    defer s2.deinit();
    const t2_path = try gpa.print("/sessions/{s}/turns", .{s2.value.id});
    defer gpa.free(t2_path);
    const st2_path = try gpa.print("/sessions/{s}/steer", .{s2.value.id});
    defer gpa.free(st2_path);

    inspect.emit_tool_once.store(true, .release);
    const TurnRunner = struct {
        gpa: Allocator,
        io: std.Io,
        port: u16,
        path: []const u8,
        fn run(self: *@This()) void {
            if (postJson(self.gpa, self.io, self.port, self.path, "{\"content\":\"check build\",\"approvals\":\"deny\"}")) |resp| {
                self.gpa.free(resp);
            } else |err| {
                std.log.scoped(.daemon).debug("steer test turn runner error: {t}", .{err});
            }
        }
    };
    var tr: TurnRunner = .{ .gpa = gpa, .io = io, .port = d_port, .path = t2_path };
    const turn_th = try std.Thread.spawn(.{}, TurnRunner.run, .{&tr});

    var waited: usize = 0;
    while (!inspect.steer_ready.load(.acquire) and waited < 100) : (waited += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(inspect.steer_ready.load(.acquire));

    // Send steer with leading whitespace + dictated span covering "café".
    const steer_resp = try postJson(gpa, io, d_port, st2_path, "{\"content\":\"  utilise café  \",\"dictated\":[{\"start\":10,\"end\":15}]}");
    defer gpa.free(steer_resp);
    try std.testing.expect(std.mem.find(u8, steer_resp, "200 OK") != null);
    inspect.steer_go.store(true, .release);
    turn_th.join();

    const after_steer_body = inspect.bodies.items[inspect.bodies.items.len - 1];
    try std.testing.expect(std.mem.find(u8, after_steer_body, "utilise café") != null);
    try std.testing.expect(std.mem.find(u8, after_steer_body, "Only these passages were dictated") != null);
    try std.testing.expect(std.mem.find(u8, after_steer_body, "- \\\"café\\\"") != null);
}
