//! End-to-end tests for `#100`: per-session stream progress from Neutrino `#188`,
//! no `/v1/metrics` polling, multi-session isolation, multi-step tool turns with `step`,
//! mid-turn joiners receiving current progress first (never replayed one by one or persisted),
//! older Neutrino silence, sub-agent `task_id`, and Voice WebSocket `progress` frames.

const std = @import("std");
const protocol = @import("protocol");
const daemon_mod = @import("root.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const MockNeutrino = struct {
    gpa: Allocator,
    io: std.Io,
    srv: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    saw_include_progress: std.atomic.Value(bool) = .init(false),
    saw_metrics_poll: std.atomic.Value(bool) = .init(false),
    /// When `true`, behaves like an older Neutrino ignoring `include_progress` (no progress chunks).
    legacy_mode: std.atomic.Value(bool) = .init(false),
    /// When `true`, pauses mid-prefill until `release_gate` turns true so a mid-turn joiner can attach.
    hold_prefill: std.atomic.Value(bool) = .init(false),
    prefill_entered: std.atomic.Value(bool) = .init(false),
    release_gate: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(gpa: Allocator, io: std.Io) !*MockNeutrino {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const srv = try addr.listen(io, .{ .reuse_address = true });
        const self = try gpa.create(MockNeutrino);
        self.* = .{ .gpa = gpa, .io = io, .srv = srv };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    fn port(self: *const MockNeutrino) u16 {
        return self.srv.socket.address.getPort();
    }

    fn deinit(self: *MockNeutrino) void {
        self.stop.store(true, .release);
        self.release_gate.store(true, .release);
        _ = std.posix.system.shutdown(self.srv.socket.handle, std.posix.SHUT.RDWR);
        if (self.thread) |t| t.join();
        self.srv.deinit(self.io);
        self.gpa.destroy(self);
    }

    fn serveLoop(self: *MockNeutrino) void {
        var workers: [8]?std.Thread = @splat(null);
        var widx: usize = 0;
        while (!self.stop.load(.acquire)) {
            const conn = self.srv.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                conn.close(self.io);
                break;
            }
            const slot = widx % workers.len;
            widx += 1;
            if (workers[slot]) |old| old.join();
            workers[slot] = std.Thread.spawn(.{}, handleConn, .{ self, conn }) catch blk: {
                handleConn(self, conn);
                break :blk null;
            };
        }
        for (workers) |th_opt| if (th_opt) |th| th.join();
    }

    fn handleConn(self: *MockNeutrino, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        var rbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        const req_line = protocol.wire.readLineAlloc(self.gpa, &sr.interface) catch return;
        defer self.gpa.free(req_line);

        var content_len: usize = 0;
        while (true) {
            const hl = protocol.wire.readLineAlloc(self.gpa, &sr.interface) catch return;
            defer self.gpa.free(hl);
            if (hl.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                const v = std.mem.trim(u8, hl["content-length:".len..], " \t");
                content_len = std.fmt.parseInt(usize, v, 10) catch 0;
            }
        }
        var body: []u8 = &.{};
        if (content_len > 0 and content_len <= 1024 * 1024) {
            body = self.gpa.alloc(u8, content_len) catch return;
            sr.interface.readSliceAll(body) catch {
                self.gpa.free(body);
                return;
            };
        }
        defer if (body.len > 0) self.gpa.free(body);

        var wbuf: [4096]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);

        if (std.mem.find(u8, req_line, "/v1/metrics") != null) {
            self.saw_metrics_poll.store(true, .release);
            writeHttpSimple(&sw.interface, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n", "{}");
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/audio/warm") != null) {
            writeHttpSimple(&sw.interface, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 16\r\nConnection: close\r\n\r\n", "{\"ready\":true}\r\n");
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/audio/transcriptions") != null) {
            writeJsonResp(&sw.interface, "{\"text\":\"hello voice\"}");
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/audio/decide") != null) {
            writeJsonResp(&sw.interface, "{\"probability\":0.95,\"noul_logit\":3.0,\"elapsed_ms\":4.0}");
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/audio/speech") != null) {
            const pcm: [640]u8 = @splat(0);
            var h: [256]u8 = undefined;
            const hdr = std.mem.print(&h, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{pcm.len}) catch return;
            writeHttpSimple(&sw.interface, hdr, &pcm);
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/capabilities") != null) {
            writeJsonResp(&sw.interface, "{\"max_ctx\":32768}");
            return;
        }
        if (std.mem.find(u8, req_line, "/health") != null) {
            writeJsonResp(&sw.interface, "{\"ok\":true,\"aux\":{\"stt_vram_mib\":500,\"tts_vram_mib\":500}}");
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/chat/completions") == null) {
            writeHttpSimple(&sw.interface, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "");
            return;
        }

        if (std.mem.find(u8, body, "\"include_progress\":true") != null) {
            self.saw_include_progress.store(true, .release);
        }

        const is_legacy = self.legacy_mode.load(.acquire);
        const is_tool_scenario = std.mem.find(u8, body, "RUN_TOOL_NOW") != null;
        const already_has_tool_result = std.mem.find(u8, body, "\"role\":\"tool\"") != null;
        const is_sess_a = std.mem.find(u8, body, "TAG_SESSION_A") != null;
        const is_sess_b = std.mem.find(u8, body, "TAG_SESSION_B") != null;
        const has_image = std.mem.find(u8, body, "image_url") != null;

        sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return;
        sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"},\"finish_reason\":null}]}\n\n") catch return;
        sw.interface.flush() catch return;

        if (!is_legacy) {
            if (has_image) {
                sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[],\"progress\":{\"stage\":\"vision\",\"done\":1,\"total\":1,\"unit\":\"images\",\"cached\":0,\"elapsed_ms\":120,\"stage_ms\":100,\"tps\":0}}\n\n") catch return;
                sw.interface.flush() catch return;
            }
            if (is_sess_a) {
                sw.interface.writeAll("data: {\"id\":\"chatcmpl-a\",\"choices\":[],\"progress\":{\"stage\":\"prefill\",\"done\":111,\"total\":222,\"unit\":\"tokens\",\"cached\":10,\"elapsed_ms\":200,\"stage_ms\":80,\"tps\":0,\"detail\":\"sess-a\"}}\n\n") catch return;
                sw.interface.flush() catch return;
                self.io.sleep(.fromMilliseconds(60), .awake) catch return;
            } else if (is_sess_b) {
                sw.interface.writeAll("data: {\"id\":\"chatcmpl-b\",\"choices\":[],\"progress\":{\"stage\":\"prefill\",\"done\":333,\"total\":444,\"unit\":\"tokens\",\"cached\":20,\"elapsed_ms\":210,\"stage_ms\":90,\"tps\":0,\"detail\":\"sess-b\"}}\n\n") catch return;
                sw.interface.flush() catch return;
                self.io.sleep(.fromMilliseconds(60), .awake) catch return;
            } else {
                const p_done: u32 = if (already_has_tool_result) 900 else 512;
                const p_tot: u32 = if (already_has_tool_result) 900 else 1024;
                var pbuf: [320]u8 = undefined;
                const pline = std.mem.print(
                    &pbuf,
                    "data: {{\"id\":\"chatcmpl-1\",\"choices\":[],\"progress\":{{\"stage\":\"prefill\",\"done\":{d},\"total\":{d},\"unit\":\"tokens\",\"cached\":64,\"elapsed_ms\":300,\"stage_ms\":180,\"tps\":0}}}}\n\n",
                    .{ p_done, p_tot },
                ) catch return;
                sw.interface.writeAll(pline) catch return;
                sw.interface.flush() catch return;
            }

            if (self.hold_prefill.load(.acquire)) {
                self.prefill_entered.store(true, .release);
                var waited: u32 = 0;
                while (!self.release_gate.load(.acquire) and waited < 3000) : (waited += 10) {
                    self.io.sleep(.fromMilliseconds(10), .awake) catch break;
                }
            }

            sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[],\"progress\":{\"stage\":\"decode\",\"done\":4,\"total\":0,\"unit\":\"tokens\",\"cached\":64,\"elapsed_ms\":420,\"stage_ms\":120,\"tps\":88.5}}\n\n") catch return;
            sw.interface.flush() catch return;
        }

        if (is_tool_scenario and !already_has_tool_result) {
            sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"cmd\\\":\\\"echo hi\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n") catch return;
        } else {
            sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"think\"},\"finish_reason\":null}]}\n\n") catch return;
            sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done answer\"},\"finish_reason\":\"stop\"}]}\n\n") catch return;
        }
        sw.interface.writeAll("data: {\"id\":\"chatcmpl-1\",\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":8}}\n\ndata: [DONE]\n\n") catch return;
        sw.interface.flush() catch return;
    }

    fn writeHttpSimple(w: *std.Io.Writer, hdr: []const u8, body: []const u8) void {
        w.writeAll(hdr) catch return;
        if (body.len > 0) w.writeAll(body) catch return;
        w.flush() catch return;
    }

    fn writeJsonResp(w: *std.Io.Writer, json: []const u8) void {
        var h: [256]u8 = undefined;
        const hdr = std.mem.print(&h, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{json.len}) catch return;
        writeHttpSimple(w, hdr, json);
    }
};

fn createSession(gpa: Allocator, io: std.Io, port: u16, cwd: []const u8) ![]u8 {
    const body = try gpa.print("{{\"cwd\":\"{s}\",\"model\":\"qwen4-35b-a3b\"}}", .{cwd});
    defer gpa.free(body);
    const req = try gpa.print(
        "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);
    const raw = try ws_test.sendHttpSimple(gpa, io, port, req);
    defer gpa.free(raw);
    const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.InvalidResponse;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw[sep + 4 ..], .{});
    defer parsed.deinit();
    return try gpa.dupe(u8, parsed.value.object.get("id").?.string);
}

test "#100: stream progress (vision->prefill->decode), multi-session isolation, step 2 after tool, mid-turn joiner first frame, legacy silence, voice WS progress, and sub-agent task_id" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);

    var neu = try MockNeutrino.start(gpa, io);
    defer neu.deinit();
    const neu_url = try gpa.print("http://127.0.0.1:{d}", .{neu.port()});
    defer gpa.free(neu_url);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sessions_dir,
        .neutrino_url = neu_url,
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    // 1. Picture turn: vision -> prefill -> decode in that exact order, each before matching text,
    //    `include_progress: true` sent, zero `/v1/metrics` polling, and NO progress persisted in JSONL!
    const sid1 = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid1);
    {
        const body = "{\"content\":\"describe photo\",\"images\":[\"data:image/png;base64,iVBORw0KGgo=\"]}";
        const req = try gpa.print(
            "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid1, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);

        const p_vis = std.mem.find(u8, raw, "\"stage\":\"vision\"") orelse return error.MissingVision;
        const p_pre = std.mem.find(u8, raw, "\"stage\":\"prefill\"") orelse return error.MissingPrefill;
        const p_dec = std.mem.find(u8, raw, "\"stage\":\"decode\"") orelse return error.MissingDecode;
        const p_txt = std.mem.find(u8, raw, "\"type\":\"delta\"") orelse return error.MissingDelta;
        try std.testing.expect(p_vis < p_pre);
        try std.testing.expect(p_pre < p_dec);
        try std.testing.expect(p_dec < p_txt);
        // Legacy fields preserved for existing UIs.
        try std.testing.expect(std.mem.find(u8, raw, "\"prefill_done\":512") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"prefill_total\":1024") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"tps\":88.5") != null);
        try std.testing.expect(neu.saw_include_progress.load(.acquire));
        try std.testing.expect(!neu.saw_metrics_poll.load(.acquire));

        // Progress is NOT stored in the session JSONL thread.
        const jsonl_path = try gpa.print("{s}/{s}.jsonl", .{ sessions_dir, sid1 });
        defer gpa.free(jsonl_path);
        const jsonl = try std.Io.Dir.cwd().readFileAlloc(io, jsonl_path, gpa, .limited(256 * 1024));
        defer gpa.free(jsonl);
        try std.testing.expect(std.mem.find(u8, jsonl, "\"type\":\"progress\"") == null);
    }

    // 2. Two concurrent sessions never mix progress!
    const sid_a = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_a);
    const sid_b = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_b);
    {
        const Job = struct {
            gpa: Allocator,
            io: std.Io,
            port: u16,
            sid: []const u8,
            tag: []const u8,
            out: ?[]u8 = null,
            fn run(j: *@This()) void {
                const body = j.gpa.print("{{\"content\":\"{s}\"}}", .{j.tag}) catch return;
                defer j.gpa.free(body);
                const req = j.gpa.print(
                    "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ j.sid, body.len, body },
                ) catch return;
                defer j.gpa.free(req);
                j.out = ws_test.sendHttpSimple(j.gpa, j.io, j.port, req) catch null;
            }
        };
        var ja: Job = .{ .gpa = gpa, .io = io, .port = d_port, .sid = sid_a, .tag = "TAG_SESSION_A" };
        var jb: Job = .{ .gpa = gpa, .io = io, .port = d_port, .sid = sid_b, .tag = "TAG_SESSION_B" };
        const ta = try std.Thread.spawn(.{}, Job.run, .{&ja});
        const tb = try std.Thread.spawn(.{}, Job.run, .{&jb});
        ta.join();
        tb.join();
        defer if (ja.out) |o| gpa.free(o);
        defer if (jb.out) |o| gpa.free(o);
        try std.testing.expect(std.mem.find(u8, ja.out.?, "\"detail\":\"sess-a\"") != null);
        try std.testing.expect(std.mem.find(u8, ja.out.?, "\"detail\":\"sess-b\"") == null);
        try std.testing.expect(std.mem.find(u8, jb.out.?, "\"detail\":\"sess-b\"") != null);
        try std.testing.expect(std.mem.find(u8, jb.out.?, "\"detail\":\"sess-a\"") == null);
    }

    // 3. Multi-step turn with tool call: step 1 AND step 2 (reading tool result) both emit progress with `step`!
    const sid_tool = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_tool);
    {
        const body = "{\"content\":\"RUN_TOOL_NOW\",\"approvals\":\"auto\"}";
        const req = try gpa.print(
            "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid_tool, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"step\":1") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"step\":2") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"done\":900") != null);
    }

    // 4. Mid-turn joiner during `prefill` receives current `prefill` progress FIRST!
    const sid_join = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_join);
    {
        neu.hold_prefill.store(true, .release);
        neu.prefill_entered.store(false, .release);
        neu.release_gate.store(false, .release);

        const Starter = struct {
            gpa: Allocator,
            io: std.Io,
            port: u16,
            sid: []const u8,
            raw: ?[]u8 = null,
            fn run(s: *@This()) void {
                const body = "{\"content\":\"hold me\",\"detach\":true}";
                const r = s.gpa.print(
                    "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ s.sid, body.len, body },
                ) catch return;
                defer s.gpa.free(r);
                s.raw = ws_test.sendHttpSimple(s.gpa, s.io, s.port, r) catch null;
            }
        };
        var st_job: Starter = .{ .gpa = gpa, .io = io, .port = d_port, .sid = sid_join };
        const st_th = try std.Thread.spawn(.{}, Starter.run, .{&st_job});

        var waited: u32 = 0;
        while (!neu.prefill_entered.load(.acquire) and waited < 2000) : (waited += 10) {
            io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        try std.testing.expect(neu.prefill_entered.load(.acquire));
        io.sleep(.fromMilliseconds(40), .awake) catch return;

        // Join via `GET /sessions/:id/events`: hears current `prefill` immediately!
        const ev_req = try gpa.print("GET /sessions/{s}/events?wait_ms=100 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{sid_join});
        defer gpa.free(ev_req);
        const ev_raw = try ws_test.sendHttpSimple(gpa, io, d_port, ev_req);
        defer gpa.free(ev_raw);
        try std.testing.expect(std.mem.find(u8, ev_raw, "\"type\":\"progress\"") != null);
        try std.testing.expect(std.mem.find(u8, ev_raw, "\"stage\":\"prefill\"") != null);

        // Also join via `GET /sessions/:id/run/events`: first SSE data frame is current `prefill`!
        const Joiner = struct {
            gpa: Allocator,
            io: std.Io,
            port: u16,
            sid: []const u8,
            raw: ?[]u8 = null,
            fn run(j: *@This()) void {
                const r = j.gpa.print("GET /sessions/{s}/run/events?after=0 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{j.sid}) catch return;
                defer j.gpa.free(r);
                j.raw = ws_test.sendHttpSimple(j.gpa, j.io, j.port, r) catch null;
            }
        };
        var jr: Joiner = .{ .gpa = gpa, .io = io, .port = d_port, .sid = sid_join };
        const jth = try std.Thread.spawn(.{}, Joiner.run, .{&jr});
        io.sleep(.fromMilliseconds(50), .awake) catch return;
        neu.release_gate.store(true, .release);
        neu.hold_prefill.store(false, .release);
        jth.join();
        st_th.join();
        defer if (st_job.raw) |o| gpa.free(o);
        defer if (jr.raw) |o| gpa.free(o);
        const first_data = std.mem.find(u8, jr.raw.?, "data: ") orelse return error.MissingData;
        const first_frame_end = std.mem.findPos(u8, jr.raw.?, first_data, "\n\n") orelse jr.raw.?.len;
        const first_prog = std.mem.find(u8, jr.raw.?, "\"stage\":\"prefill\"") orelse return error.MissingJoinProgress;
        try std.testing.expect(first_prog > first_data and first_prog < first_frame_end);
    }

    // 5. Legacy Neutrino (ignores `include_progress`): ZERO `progress` events, turn succeeds identically!
    const sid_old = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_old);
    {
        neu.legacy_mode.store(true, .release);
        defer neu.legacy_mode.store(false, .release);

        const body = "{\"content\":\"legacy check\"}";
        const req = try gpa.print(
            "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid_old, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"type\":\"progress\"") == null);
        try std.testing.expect(std.mem.find(u8, raw, "done answer") != null);
    }

    // 6. Voice WebSocket receives `{"type":"progress", ...}` frames live during a spoken turn!
    const sid_v = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_v);
    {
        const ws_path = try gpa.print("/sessions/{s}/voice", .{sid_v});
        defer gpa.free(ws_path);
        var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
        defer ws.close();

        try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false,\"turn\":{\"tool_mode\":\"none\"}}");
        while (true) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
        }

        const voiced = ws_test.makeVoicedBytes();
        try ws.sendText("{\"type\":\"talk\",\"on\":true}");
        for (0..15) |_| try ws.sendBinary(&voiced);
        try ws.sendText("{\"type\":\"talk\",\"on\":false}");

        var saw_ws_progress = false;
        var acked = false;
        while (true) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"type\":\"progress\"") != null) {
                saw_ws_progress = true;
            }
            if (fr.opcode == 0x2 and !acked) {
                acked = true;
                try ws.sendText("{\"type\":\"played\",\"ms\":5000}");
            }
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
        }
        try std.testing.expect(saw_ws_progress);
    }

    // 7. Sub-agent (`task_id`) emits `progress` tagged with `task_id` on `GET /sessions/:id/events`!
    const sid_sub = try createSession(gpa, io, d_port, root_path);
    defer gpa.free(sid_sub);
    {
        neu.hold_prefill.store(true, .release);
        neu.prefill_entered.store(false, .release);
        neu.release_gate.store(false, .release);

        const tid = try d.engine.tasks.spawn(&d.engine, sid_sub, "Inspect docs", &.{}, "low", 2, d.activeLlmClient());
        defer gpa.free(tid);

        var waited: u32 = 0;
        while (!neu.prefill_entered.load(.acquire) and waited < 2000) : (waited += 10) {
            io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        io.sleep(.fromMilliseconds(30), .awake) catch return;

        const ev_req = try gpa.print("GET /sessions/{s}/events?wait_ms=100 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{sid_sub});
        defer gpa.free(ev_req);
        const ev_raw = try ws_test.sendHttpSimple(gpa, io, d_port, ev_req);
        defer gpa.free(ev_raw);
        const expected_tid = try gpa.print("\"task_id\":\"{s}\"", .{tid});
        defer gpa.free(expected_tid);
        try std.testing.expect(std.mem.find(u8, ev_raw, "\"type\":\"progress\"") != null);
        try std.testing.expect(std.mem.find(u8, ev_raw, expected_tid) != null);

        neu.release_gate.store(true, .release);
        neu.hold_prefill.store(false, .release);
        _ = d.engine.tasks.cancel(tid);
    }
}
