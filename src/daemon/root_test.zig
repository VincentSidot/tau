//! End-to-end HTTP/1.1 + SSE unit tests for `daemon.Daemon` and `daemon.Embedded`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

const log = std.log.scoped(.daemon);
const Allocator = std.mem.Allocator;
const Daemon = daemon_mod.Daemon;
const Embedded = daemon_mod.Embedded;

test "daemon serves session create, SSE turn over MockClient, and health over Unix socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sock_path = "/tmp/tau-m1-daemon-test.sock";
    const store_dir = "/tmp/tau-m1-daemon-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const replies = [_]llm.MockReply{.{ .content = "Hello from mock daemon!" }};
    var mock: llm.MockClient = .{ .replies = &replies };

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne(); // POST /sessions
            _ = daemon.serveOne(); // POST /sessions/:id/turns
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Create session
    const create_raw = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\"}");
    defer gpa.free(create_raw);
    const create_body = test_http.bodyOf(create_raw) orelse return error.TestUnexpectedResult;
    const parsed = try std.json.parseFromSlice(protocol.SessionSummary, gpa, create_body, .{});
    defer parsed.deinit();
    const sid_owned = try gpa.dupe(u8, parsed.value.id);
    defer gpa.free(sid_owned);

    // 2. Run SSE turn on created session
    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid_owned});
    defer gpa.free(turn_path);
    const turn_raw = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"Ping\"}");
    defer gpa.free(turn_raw);
    try std.testing.expect(std.mem.find(u8, turn_raw, "Hello from mock daemon!") != null);
    try std.testing.expect(std.mem.find(u8, turn_raw, "\"type\":\"turn_done\"") != null);

    srv_thread.join();
}

test "daemon supports PATCH /sessions/:id/heard, GET /tasks, and GET /sessions/:id/events" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sock_path = "/tmp/tau-voice-daemon-test.sock";
    const store_dir = "/tmp/tau-voice-daemon-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const delegate_calls = [_]protocol.ToolCall{.{
        .id = "c_del",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Check status\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &delegate_calls, .match_reasoning = "none" },
        .{ .content = "Bonjour voici la longue reponse vocale.", .match_reasoning = "none" },
        .{ .content = "Status green.", .match_reasoning = "high" },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne(); // POST /sessions (persona)
            _ = daemon.serveOne(); // POST /sessions/:id/turns
            _ = daemon.serveOne(); // PATCH /sessions/:id/heard
            _ = daemon.serveOne(); // GET /tasks
            _ = daemon.serveOne(); // GET /sessions/:id/events
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Create session with `persona`
    const create_raw = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\",\"persona\":\"Tu es Jarvis.\"}");
    defer gpa.free(create_raw);
    const parsed_sum = try std.json.parseFromSlice(
        protocol.SessionSummary,
        gpa,
        test_http.bodyOf(create_raw) orelse return error.TestUnexpectedResult,
        .{},
    );
    defer parsed_sum.deinit();
    const sid_owned = try gpa.dupe(u8, parsed_sum.value.id);
    defer gpa.free(sid_owned);

    // 2. Run turn that spawns delegate_async
    {
        const path = try gpa.print("/sessions/{s}/turns", .{sid_owned});
        defer gpa.free(path);
        const raw = try test_http.postJson(gpa, io, ua, path, "{\"content\":\"Check\",\"reasoning_effort\":\"none\"}");
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"type\":\"turn_done\"") != null);
    }

    // 3. PATCH /sessions/:id/heard
    {
        const path = try gpa.print("/sessions/{s}/heard", .{sid_owned});
        defer gpa.free(path);
        const raw = try test_http.request(gpa, io, ua, "PATCH", path, "application/json", "{\"heard_bytes\":13}");
        defer gpa.free(raw);
        const parsed = try std.json.parseFromSlice(
            protocol.HeardResponse,
            gpa,
            test_http.bodyOf(raw) orelse return error.TestUnexpectedResult,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 13), parsed.value.heard_bytes);
        try std.testing.expect(parsed.value.truncated);
    }

    try std.testing.expect(d.engine.tasks.waitUntilDone("t-1", 2000));

    // 4. GET /tasks
    {
        const raw = try test_http.get(gpa, io, ua, "/tasks");
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "Status green.") != null);
    }

    // 5. GET /sessions/:id/events?wait_ms=100
    {
        const path = try gpa.print("/sessions/{s}/events?wait_ms=100", .{sid_owned});
        defer gpa.free(path);
        const raw = try test_http.get(gpa, io, ua, path);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"type\":\"task_done\"") != null);
        try std.testing.expect(std.mem.find(u8, raw, "Status green.") != null);
    }

    srv_thread.join();
}

test "Daemon relays /v1/audio/transcriptions and streaming /v1/audio/speech to upstream neutrino" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    const up_thread = try std.Thread.spawn(.{}, struct {
        fn drainReqHead(sr: *std.Io.Reader) void {
            var tail: [4]u8 = .{ 0, 0, 0, 0 };
            var n: usize = 0;
            while (n < 4096) : (n += 1) {
                const b = sr.takeByte() catch return;
                tail[0] = tail[1];
                tail[1] = tail[2];
                tail[2] = tail[3];
                tail[3] = b;
                if (std.mem.eql(u8, &tail, "\r\n\r\n")) return;
            }
        }

        fn serveReply(srv: *std.Io.net.Server, io_inst: std.Io, resp: []const u8) void {
            if (srv.accept(io_inst)) |s| {
                defer s.close(io_inst);
                var rbuf: [2048]u8 = undefined;
                var sr = s.reader(io_inst, &rbuf);
                drainReqHead(&sr.interface);
                var wbuf: [512]u8 = undefined;
                var sw = s.writer(io_inst, &wbuf);
                sw.interface.writeAll(resp) catch return;
                sw.interface.flush() catch return;
            } else |err| {
                log.warn("mock upstream accept failed: {t}", .{err});
            }
        }

        fn run(srv: *std.Io.net.Server, io_inst: std.Io) void {
            serveReply(srv, io_inst, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 23\r\nConnection: close\r\n\r\n{\"text\":\"Bonjour tau!\"}");
            serveReply(srv, io_inst, "HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\nABCD\r\n4\r\nEFGH\r\n0\r\n\r\n");
            const body_dec = "{\"preset\":\"eou\",\"probability\":0.91,\"noul_logit\":2.3,\"elapsed_ms\":9.7}";
            var resp_buf: [256]u8 = undefined;
            const resp = std.mem.print(
                &resp_buf,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ body_dec.len, body_dec },
            ) catch return;
            serveReply(srv, io_inst, resp);
        }
    }.run, .{ &up_srv, io });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_dir = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(base_dir);
    // Keep Unix socket path short (< 108 bytes sun_path limit even inside deeply nested worktrees).
    const sock_path = "/tmp/tau-audio-relay-test.sock";
    const store_dir = try gpa.print("{s}/sessions", .{base_dir});
    defer gpa.free(store_dir);

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .neutrino_url = up_url,
    });
    defer d.deinit();

    const d_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne(); // /v1/audio/transcriptions?mood=true
            _ = daemon.serveOne(); // /v1/audio/speech
            _ = daemon.serveOne(); // /v1/audio/decide?preset=eou
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const wav_stub = "RIFF\x00\x00\x00\x00WAVE";

    // 1. POST /v1/audio/transcriptions?mood=true
    {
        const raw = try test_http.request(gpa, io, ua, "POST", "/v1/audio/transcriptions?mood=true", "audio/wav", wav_stub);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "Bonjour tau!") != null);
    }

    // 2. POST /v1/audio/speech (streaming PCM relay)
    {
        const raw = try test_http.postJson(gpa, io, ua, "/v1/audio/speech", "{\"input\":\"Salut\",\"response_format\":\"pcm\"}");
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "audio/pcm") != null);
        try std.testing.expect(std.mem.find(u8, raw, "ABCD") != null);
        try std.testing.expect(std.mem.find(u8, raw, "EFGH") != null);
    }

    // 3. POST /v1/audio/decide?preset=eou
    {
        const raw = try test_http.request(gpa, io, ua, "POST", "/v1/audio/decide?preset=eou", "audio/wav", wav_stub);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"preset\":\"eou\"") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"probability\":0.91") != null);
    }

    d_thread.join();
    up_thread.join();
}

test "Embedded starts ephemeral in-process daemon, serves /health, and cleans up socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-embedded-test-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch {};

    const replies = [_]llm.MockReply{.{ .content = "ok" }};
    var mock: llm.MockClient = .{ .replies = &replies };

    var emb = try Embedded.start(gpa, io, store_dir, null, "http://127.0.0.1:8081", mock.client());
    const sock_copy = try gpa.dupe(u8, emb.socketPath());
    defer gpa.free(sock_copy);

    {
        const ua = try std.Io.net.UnixAddress.init(emb.socketPath());
        const resp = try test_http.get(gpa, io, ua, "/health");
        defer gpa.free(resp);
        try std.testing.expect(std.mem.find(u8, resp, "200 OK") != null);
        try std.testing.expect(std.mem.find(u8, resp, "\"status\":\"ok\"") != null);
    }

    emb.deinit();

    const stat_res = std.Io.Dir.cwd().statFile(io, sock_copy, .{});
    try std.testing.expectError(error.FileNotFound, stat_res);
}

test "daemon client_tools HTTP+SSE: collision 400, live /tool_result + 409/404, and timeout 124" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-client-tools-daemon-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const call_emu = [_]protocol.ToolCall{.{ .id = "call_emu_1", .name = "emu_step", .arguments = "{\"buttons\":[\"A\"]}" }};
    const call_slow = [_]protocol.ToolCall{.{ .id = "call_slow_1", .name = "fast_timeout", .arguments = "{}" }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &call_emu },
        .{ .content = "Emulator stepped!" },
        .{ .tool_calls = &call_slow },
        .{ .content = "Handled timeout." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };

    var emb = try Embedded.start(gpa, io, store_dir, null, "http://127.0.0.1:8081", mock.client());
    defer emb.deinit();

    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());

    // 1. Collisions with host tool (`bash`) and reserved builtin (`delegate_async`) return 400.
    {
        const r1 = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\",\"client_tools\":[{\"name\":\"bash\",\"description\":\"x\"}]}");
        defer gpa.free(r1);
        try std.testing.expect(std.mem.find(u8, r1, "400 Bad Request") != null);

        const r2 = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\",\"client_tools\":[{\"name\":\"delegate_async\",\"description\":\"x\"}]}");
        defer gpa.free(r2);
        try std.testing.expect(std.mem.find(u8, r2, "400 Bad Request") != null);
    }

    // 2. Create session with object `parameters`, `timeout_ms: 0`, and `timeout_ms: 60`.
    const create_body =
        \\{"cwd":"/tmp","client_tools":[
        \\  {"name":"emu_step","description":"Step GBA","parameters":{"type":"object","properties":{"buttons":{"type":"array"}}},"timeout_ms":0},
        \\  {"name":"fast_timeout","description":"Times out","timeout_ms":60}
        \\]}
    ;
    const create_resp = try test_http.postJson(gpa, io, ua, "/sessions", create_body);
    defer gpa.free(create_resp);
    try std.testing.expect(std.mem.find(u8, create_resp, "201 Created") != null);
    const parsed_sum = try std.json.parseFromSlice(
        protocol.SessionSummary,
        gpa,
        test_http.bodyOf(create_resp).?,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed_sum.deinit();
    const sid = parsed_sum.value.id;

    // 3. Unknown call_id on /tool_result returns 404.
    const tr_path = try gpa.print("/sessions/{s}/tool_result", .{sid});
    defer gpa.free(tr_path);
    {
        const r404 = try test_http.postJson(gpa, io, ua, tr_path, "{\"call_id\":\"nope\",\"output\":\"x\"}");
        defer gpa.free(r404);
        try std.testing.expect(std.mem.find(u8, r404, "404 Not Found") != null);
    }

    // 4. Live turn: frontend posts /tool_result while SSE turn waits on timeout_ms=0.
    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    const Responder = struct {
        alloc: Allocator,
        io_inst: std.Io,
        addr: std.Io.net.UnixAddress,
        path: []const u8,
        got_200: bool = false,

        fn run(self: *@This()) void {
            var attempts: u32 = 0;
            while (attempts < 40) : (attempts += 1) {
                self.io_inst.sleep(.fromMilliseconds(15), .awake) catch break;
                const resp = test_http.postJson(
                    self.alloc,
                    self.io_inst,
                    self.addr,
                    self.path,
                    "{\"call_id\":\"call_emu_1\",\"output\":\"Route 101\",\"images\":[\"data:image/png;base64,AAAA\"],\"exit_code\":0}",
                ) catch continue;
                defer self.alloc.free(resp);
                if (std.mem.find(u8, resp, "200 OK") != null) {
                    self.got_200 = true;
                    break;
                }
            }
        }
    };
    var responder: Responder = .{ .alloc = gpa, .io_inst = io, .addr = ua, .path = tr_path };
    const r_thread = try std.Thread.spawn(.{}, Responder.run, .{&responder});
    const turn1_sse = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"Press A\"}");
    defer gpa.free(turn1_sse);
    r_thread.join();

    try std.testing.expect(responder.got_200);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"type\":\"tool_call_request\"") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"call_id\":\"call_emu_1\"") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"timeout_ms\":0") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"type\":\"tool_end\"") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "Emulator stepped!") != null);

    // 5. Timeout test: fast_timeout (60 ms) resolves synthetically with exit_code 124.
    const turn2_sse = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"Run slow tool\"}");
    defer gpa.free(turn2_sse);
    try std.testing.expect(std.mem.find(u8, turn2_sse, "\"call_id\":\"call_slow_1\"") != null);
    try std.testing.expect(std.mem.find(u8, turn2_sse, "\"exit_code\":124") != null);
    try std.testing.expect(std.mem.find(u8, turn2_sse, "Handled timeout.") != null);
}

test "Daemon.registerActiveTurn returns SessionBusy while running, and hands off cleanly when cancelling" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "handoff.sock" });
    defer gpa.free(sock_path);
    const sess_dir = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "sessions" });
    defer gpa.free(sess_dir);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = "http://127.0.0.1:8081",
    });
    defer d.deinit();

    var flag1 = std.atomic.Value(bool).init(false);
    var flag2 = std.atomic.Value(bool).init(false);
    try d.registerActiveTurn("s-handoff", &flag1);

    // 1. Non-cancelled active turn rejects immediately with SessionBusy.
    try std.testing.expectError(error.SessionBusy, d.registerActiveTurn("s-handoff", &flag2));

    // 2. Once marked cancelling, a concurrent send-now waits on `turn_cond` and takes over cleanly.
    flag1.store(true, .release);
    const Unwinder = struct {
        d: *daemon_mod.Daemon,
        io_inst: std.Io,
        fn run(self: @This()) void {
            self.io_inst.sleep(.fromMilliseconds(30), .awake) catch {};
            self.d.unregisterActiveTurn("s-handoff");
        }
    };
    const t = try std.Thread.spawn(.{}, Unwinder.run, .{Unwinder{ .d = &d, .io_inst = io }});
    try d.registerActiveTurn("s-handoff", &flag2);
    t.join();
    d.unregisterActiveTurn("s-handoff");
}

test "daemon --private session runs turns strictly in RAM, stays hidden from GET /sessions, and evicts on DELETE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "priv.sock" });
    defer gpa.free(sock_path);
    const sess_dir = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "sessions" });
    defer gpa.free(sess_dir);

    const replies = [_]llm.MockReply{.{ .content = "Private reply." }};
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = "http://127.0.0.1:8081",
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const ServerCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..4) |_| _ = self.d.serveOne();
        }
    };
    const srv = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .d = &d }});
    defer srv.join();

    // 1. POST /sessions with `"private": true` -> returns `p-...` with `"private":true`.
    const create_req = try gpa.print("{{\"cwd\":\"{s}\",\"private\":true}}", .{tmp_abs});
    defer gpa.free(create_req);
    const create_resp = try test_http.postJson(gpa, io, ua, "/sessions", create_req);
    defer gpa.free(create_resp);
    const create_body = test_http.bodyOf(create_resp) orelse return error.TestUnexpectedResult;
    const parsed_sum = try std.json.parseFromSlice(protocol.SessionSummary, gpa, create_body, .{ .ignore_unknown_fields = true });
    defer parsed_sum.deinit();
    try std.testing.expect(protocol.isPrivateSessionId(parsed_sum.value.id));
    try std.testing.expect(parsed_sum.value.private);

    // 2. GET /sessions omits private sessions and zero files exist on disk.
    const ls_resp = try test_http.get(gpa, io, ua, "/sessions");
    defer gpa.free(ls_resp);
    try std.testing.expect(std.mem.find(u8, ls_resp, parsed_sum.value.id) == null);

    // 3. Turn works normally in RAM.
    const turn_path = try gpa.print("/sessions/{s}/turns", .{parsed_sum.value.id});
    defer gpa.free(turn_path);
    const turn_resp = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"Hello private\"}");
    defer gpa.free(turn_resp);
    try std.testing.expect(std.mem.find(u8, turn_resp, "Private reply.") != null);

    var sdir = try std.Io.Dir.cwd().openDir(io, sess_dir, .{ .iterate = true });
    defer sdir.close(io);
    var sit = sdir.iterate();
    try std.testing.expect((try sit.next(io)) == null);

    // 4. DELETE /sessions/:id removes RAM session and evicts KV namespace.
    const del_path = try gpa.print("/sessions/{s}", .{parsed_sum.value.id});
    defer gpa.free(del_path);
    const del_resp = try test_http.request(gpa, io, ua, "DELETE", del_path, null, null);
    defer gpa.free(del_resp);
    try std.testing.expect(std.mem.find(u8, del_resp, "200 OK") != null);
    try std.testing.expectError(error.SessionNotFound, d.engine.store.loadRefs(parsed_sum.value.id));
}

test "daemon model catalog & hot-swap routes: GET /models, POST /models/load (200/409/404), POST /models/unload" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "models.sock" });
    defer gpa.free(sock_path);
    const sess_dir = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "sessions" });
    defer gpa.free(sess_dir);

    var mock: llm.MockClient = .{
        .io = io,
        .replies = &.{},
        .models_json =
        \\{"data":[{"id":"qwen4-35b-a3b","architecture":"qwen4_moe","max_model_len":262144,"capabilities":{"vision":true},"status":{"value":"unloaded"}},{"id":"nemochonk-nano-95b-a7b","architecture":"nemochonk","max_model_len":131072,"capabilities":{"vision":true},"vram_mib":20480,"status":{"value":"loaded"}}]}
        ,
    };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const ServerCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..7) |_| _ = self.d.serveOne();
        }
    };
    const srv = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .d = &d }});
    defer srv.join();

    // 1. Create a session so we can verify refs.model updates on load.
    const create_req = try gpa.print("{{\"cwd\":\"{s}\"}}", .{tmp_abs});
    defer gpa.free(create_req);
    const create_resp = try test_http.postJson(gpa, io, ua, "/sessions", create_req);
    defer gpa.free(create_resp);
    const parsed_sum = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(create_resp).?, .{ .ignore_unknown_fields = true });
    defer parsed_sum.deinit();
    const sid = parsed_sum.value.id;

    // 2. GET /models returns parsed presets and active_model.
    const list_resp = try test_http.get(gpa, io, ua, "/models");
    defer gpa.free(list_resp);
    try std.testing.expect(std.mem.find(u8, list_resp, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, list_resp, "\"active_model\":\"nemochonk-nano-95b-a7b\"") != null);
    try std.testing.expect(std.mem.find(u8, list_resp, "\"id\":\"qwen4-35b-a3b\"") != null);

    // 3. POST /models/load succeeds and updates session refs.model + daemon active_model.
    const load_body = try gpa.print("{{\"model\":\"qwen4-35b-a3b\",\"session_id\":\"{s}\"}}", .{sid});
    defer gpa.free(load_body);
    const load_resp = try test_http.postJson(gpa, io, ua, "/models/load", load_body);
    defer gpa.free(load_resp);
    try std.testing.expect(std.mem.find(u8, load_resp, "200 OK") != null);
    try std.testing.expectEqual(@as(u32, 1), mock.model_loads_seen.load(.acquire));
    var refs = try d.engine.store.loadRefs(sid);
    defer refs.deinit();
    try std.testing.expectEqualStrings("qwen4-35b-a3b", refs.refs.model);

    // 4. Mid-turn swap without force returns 409 Conflict.
    var active_flag = std.atomic.Value(bool).init(false);
    try d.registerActiveTurn(sid, &active_flag);
    const busy_resp = try test_http.postJson(gpa, io, ua, "/models/load", "{\"model\":\"nemochonk-nano-95b-a7b\"}");
    defer gpa.free(busy_resp);
    try std.testing.expect(std.mem.find(u8, busy_resp, "409 Conflict") != null);
    try std.testing.expect(!active_flag.load(.acquire));

    // 5. Mid-turn swap WITH force=true cancels active turn and succeeds.
    const force_resp = try test_http.postJson(gpa, io, ua, "/models/load", "{\"model\":\"nemochonk-nano-95b-a7b\",\"force\":true}");
    defer gpa.free(force_resp);
    try std.testing.expect(std.mem.find(u8, force_resp, "200 OK") != null);
    try std.testing.expect(active_flag.load(.acquire));
    d.unregisterActiveTurn(sid);

    // 6. Unknown preset maps ModelNotFound -> 404 Not Found.
    mock.load_model_err = error.ModelNotFound;
    const err404_resp = try test_http.postJson(gpa, io, ua, "/models/load", "{\"model\":\"ghost-model\"}");
    defer gpa.free(err404_resp);
    try std.testing.expect(std.mem.find(u8, err404_resp, "404 Not Found") != null);
    mock.load_model_err = null;

    // 7. POST /models/unload succeeds and sets daemon active model to "none".
    const unload_resp = try test_http.postJson(gpa, io, ua, "/models/unload", "{}");
    defer gpa.free(unload_resp);
    try std.testing.expect(std.mem.find(u8, unload_resp, "200 OK") != null);
    try std.testing.expectEqual(@as(u32, 1), mock.model_unloads_seen.load(.acquire));
    var abuf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("none", d.activeModelSlice(&abuf).?);
}

test "daemon autonomy HTTP routes: /sessions/:id/crons CRUD & /sessions/:id/loop SSE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "auto.sock" });
    defer gpa.free(sock_path);
    const sess_dir = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "sessions" });
    defer gpa.free(sess_dir);

    const tc_done = [_]protocol.ToolCall{.{
        .id = "c1",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/done {:summary \\\"ok\\\"})\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &tc_done },
        .{ .content = "Loop finished cleanly." },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const ServerCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..7) |_| _ = self.d.serveOne();
        }
    };
    const srv = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .d = &d }});
    defer srv.join();

    // 1. Create session.
    const create_req = try gpa.print("{{\"cwd\":\"{s}\"}}", .{tmp_abs});
    defer gpa.free(create_req);
    const create_resp = try test_http.postJson(gpa, io, ua, "/sessions", create_req);
    defer gpa.free(create_resp);
    const parsed_sum = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(create_resp).?, .{ .ignore_unknown_fields = true });
    defer parsed_sum.deinit();
    const sid = parsed_sum.value.id;

    // 2. POST /sessions/:id/crons -> 201 Created.
    const crons_path = try gpa.print("/sessions/{s}/crons", .{sid});
    defer gpa.free(crons_path);
    const c_resp = try test_http.postJson(gpa, io, ua, crons_path, "{\"id\":\"watch-1\",\"every_sec\":30,\"mode\":\"eval\",\"code\":\"(cron/self)\"}");
    defer gpa.free(c_resp);
    try std.testing.expect(std.mem.find(u8, c_resp, "201 Created") != null);

    // 3. GET /sessions/:id/crons lists watch-1.
    const l_resp = try test_http.get(gpa, io, ua, crons_path);
    defer gpa.free(l_resp);
    try std.testing.expect(std.mem.find(u8, l_resp, "\"id\":\"watch-1\"") != null);

    // 4. PATCH /sessions/:id/crons/watch-1 mutates every_sec & status.
    const job_path = try gpa.print("/sessions/{s}/crons/watch-1", .{sid});
    defer gpa.free(job_path);
    const p_resp = try test_http.request(gpa, io, ua, "PATCH", job_path, "application/json", "{\"every_sec\":60,\"status\":\"paused\"}");
    defer gpa.free(p_resp);
    try std.testing.expect(std.mem.find(u8, p_resp, "\"every_sec\":60") != null);
    try std.testing.expect(std.mem.find(u8, p_resp, "\"status\":\"paused\"") != null);

    // 5. DELETE /sessions/:id/crons/watch-1 removes it.
    const d_resp = try test_http.request(gpa, io, ua, "DELETE", job_path, null, null);
    defer gpa.free(d_resp);
    try std.testing.expect(std.mem.find(u8, d_resp, "200 OK") != null);

    // 6. POST /sessions/:id/loop streams SSE until (loop/done) and GET /sessions/:id/loop reports done.
    const loop_path = try gpa.print("/sessions/{s}/loop", .{sid});
    defer gpa.free(loop_path);
    const lp_resp = try test_http.postJson(gpa, io, ua, loop_path, "{\"goal\":\"Finish task\",\"max_iters\":3}");
    defer gpa.free(lp_resp);
    try std.testing.expect(std.mem.find(u8, lp_resp, "Loop finished cleanly.") != null);
    try std.testing.expect(std.mem.find(u8, lp_resp, "[loop done after 1/3 iter(s)]: ok") != null);

    const ls_resp = try test_http.get(gpa, io, ua, loop_path);
    defer gpa.free(ls_resp);
    try std.testing.expect(std.mem.find(u8, ls_resp, "\"status\":\"done\"") != null);
}

test "Daemon externalizes turn images to sidecar media and serves GET /sessions/:id/media/:file (#31)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/media.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    const replies = [_]llm.MockReply{.{ .content = "I see a 1x1 pixel." }};
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const ServerCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..5) |_| _ = self.d.serveOne();
        }
    };
    const srv = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .d = &d }});
    defer srv.join();

    // 1. Create session.
    const create_req = try gpa.print("{{\"cwd\":\"{s}\"}}", .{tmp_abs});
    defer gpa.free(create_req);
    const create_resp = try test_http.postJson(gpa, io, ua, "/sessions", create_req);
    defer gpa.free(create_resp);
    const parsed_sum = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(create_resp).?, .{ .ignore_unknown_fields = true });
    defer parsed_sum.deinit();
    const sid = parsed_sum.value.id;

    // 2. Submit turn with an inline PNG data URI.
    const turns_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turns_path);
    const turn_resp = try test_http.postJson(
        gpa,
        io,
        ua,
        turns_path,
        "{\"content\":\"Inspect\",\"images\":[\"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=\"]}",
    );
    defer gpa.free(turn_resp);
    try std.testing.expect(std.mem.find(u8, turn_resp, "I see a 1x1 pixel.") != null);

    // 3. GET /sessions/:id returns compact `media:<sha256>.png` ref instead of raw base64.
    const sess_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(sess_path);
    const detail_resp = try test_http.get(gpa, io, ua, sess_path);
    defer gpa.free(detail_resp);
    const detail = try std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, test_http.bodyOf(detail_resp).?, .{ .ignore_unknown_fields = true });
    defer detail.deinit();
    const ref_uri = detail.value.nodes[2].images[0];
    try std.testing.expect(std.mem.startsWith(u8, ref_uri, "media:"));
    const fname = ref_uri["media:".len..];

    // 4. GET /sessions/:id/media/<fname> serves the PNG with immutable cache headers.
    const media_path = try gpa.print("/sessions/{s}/media/{s}", .{ sid, fname });
    defer gpa.free(media_path);
    const m_resp = try test_http.get(gpa, io, ua, media_path);
    defer gpa.free(m_resp);
    try std.testing.expect(std.mem.find(u8, m_resp, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, m_resp, "image/png") != null);
    try std.testing.expect(std.mem.startsWith(u8, test_http.bodyOf(m_resp).?, "\x89PNG"));

    // 5. Path traversal is rejected with 400.
    const bad_path = try gpa.print("/sessions/{s}/media/..%2Fsecret.png", .{sid});
    defer gpa.free(bad_path);
    const b_resp = try test_http.get(gpa, io, ua, bad_path);
    defer gpa.free(b_resp);
    try std.testing.expect(std.mem.find(u8, b_resp, "400 Bad Request") != null);
}

test "Daemon POST /mcp/:name/reload refreshes instructions for next new session only (#62)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const tau_dir = try gpa.print("{s}/.tau", .{tmp_abs});
    defer gpa.free(tau_dir);
    try std.Io.Dir.cwd().createDirPath(io, tau_dir);

    const rev_file = try gpa.print("{s}/rev.txt", .{tmp_abs});
    defer gpa.free(rev_file);
    const write_f = struct {
        fn run(io_: std.Io, p: []const u8, body: []const u8) !void {
            var f = try std.Io.Dir.cwd().createFile(io_, p, .{ .truncate = true });
            defer f.close(io_);
            var buf: [2048]u8 = undefined;
            var wr = f.writer(io_, &buf);
            try wr.interface.writeAll(body);
            try wr.interface.flush();
        }
    }.run;
    try write_f(io, rev_file, "v1");

    const mock_sh = try gpa.print("{s}/kerr_reload.sh", .{tmp_abs});
    defer gpa.free(mock_sh);
    const script = try gpa.print(
        \\#!/bin/sh
        \\while IFS= read -r line; do
        \\  v=$(cat '{s}')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s%s%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05","instructions":"Guide ' "$v" '"}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[]}}}}\n'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{rev_file});
    defer gpa.free(script);
    try write_f(io, mock_sh, script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const mcp_zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{
        \\            .name = "kerr",
        \\            .exec = .{{ "/bin/sh", "{s}" }},
        \\            .mode = .eval,
        \\            .scope = .global,
        \\        }},
        \\    }},
        \\}}
        \\
    , .{mock_sh});
    defer gpa.free(mcp_zon);
    try write_f(io, mcp_zon_path, mcp_zon);

    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    const replies = [_]llm.MockReply{
        .{ .content = "Answer 1" },
        .{ .content = "Answer 2" },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const ServerCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..7) |_| _ = self.d.serveOne();
        }
    };
    const srv = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .d = &d }});
    defer srv.join();

    // 1. Session 1 gets Guide v1.
    const create_req = try gpa.print("{{\"cwd\":\"{s}\"}}", .{tmp_abs});
    defer gpa.free(create_req);
    const c1 = try test_http.postJson(gpa, io, ua, "/sessions", create_req);
    defer gpa.free(c1);
    const p1 = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(c1).?, .{ .ignore_unknown_fields = true });
    defer p1.deinit();
    const t1_path = try gpa.print("/sessions/{s}/turns", .{p1.value.id});
    defer gpa.free(t1_path);
    const t1_resp = try test_http.postJson(gpa, io, ua, t1_path, "{\"content\":\"Hi 1\"}");
    defer gpa.free(t1_resp);

    // 2. Update server instructions to v2 and POST /mcp/kerr/reload.
    try write_f(io, rev_file, "v2");
    const rel_resp = try test_http.postJson(gpa, io, ua, "/mcp/kerr/reload", "{}");
    defer gpa.free(rel_resp);
    try std.testing.expect(std.mem.find(u8, rel_resp, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, rel_resp, "\"marked\":1") != null);

    // 3. Session 2 gets Guide v2.
    const c2 = try test_http.postJson(gpa, io, ua, "/sessions", create_req);
    defer gpa.free(c2);
    const p2 = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(c2).?, .{ .ignore_unknown_fields = true });
    defer p2.deinit();
    const t2_path = try gpa.print("/sessions/{s}/turns", .{p2.value.id});
    defer gpa.free(t2_path);
    const t2_resp = try test_http.postJson(gpa, io, ua, t2_path, "{\"content\":\"Hi 2\"}");
    defer gpa.free(t2_resp);

    // 4. Inspect both sessions via GET /sessions/:id.
    const g1_path = try gpa.print("/sessions/{s}", .{p1.value.id});
    defer gpa.free(g1_path);
    const g1_resp = try test_http.get(gpa, io, ua, g1_path);
    defer gpa.free(g1_resp);
    try std.testing.expect(std.mem.find(u8, g1_resp, "Guide v1") != null);
    try std.testing.expect(std.mem.find(u8, g1_resp, "Guide v2") == null);

    const g2_path = try gpa.print("/sessions/{s}", .{p2.value.id});
    defer gpa.free(g2_path);
    const g2_resp = try test_http.get(gpa, io, ua, g2_path);
    defer gpa.free(g2_resp);
    try std.testing.expect(std.mem.find(u8, g2_resp, "Guide v2") != null);
    try std.testing.expect(std.mem.find(u8, g2_resp, "Guide v1") == null);
}
