//! End-to-end integration tests for `#126`:
//! - `voices.zon` hot-reload on `GET /voices` and WS `ready` (absent, valid,
//!   not-offered, broken retention, live edit without restart).
//! - `GET /voices` returns `"effects":[{"id":"robot","label":"Robotic"}]`.
//! - `start` `"effect":"robot"|"none"|absent|unknown`, echoed in `ready`, and
//!   live switching mid-conversation.
//! - `effect: none` leaves PCM bytes untouched; `effect: robot` matches
//!   `voice.robot.RobotFilter` + 40 ms tail on BOTH `/sessions/:id/voice` and
//!   `POST /v1/audio/speech`.
//! - Cut mid-sentence clears DSP state so the next silent answer has zero residue.
//! - `played` and `sent_ms` agree with the 40 ms tail included.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

/// Deterministic mock Neutrino audio server with configurable per-request PCM payloads.
const CustomMockAudio = struct {
    io: std.Io,
    server: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    next_pcm: []const u8,
    chunk_delay_ms: u32 = 0,
    chunk_size: usize = 4096,

    fn start(io: std.Io, initial_pcm: []const u8) !*CustomMockAudio {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const srv = try addr.listen(io, .{ .reuse_address = true });
        const self = try std.testing.allocator.create(CustomMockAudio);
        self.* = .{ .io = io, .server = srv, .next_pcm = initial_pcm };
        return self;
    }

    fn port(self: *const CustomMockAudio) u16 {
        return self.server.socket.address.getPort();
    }

    fn setNextPcm(self: *CustomMockAudio, pcm: []const u8, chunk_size: usize, chunk_delay_ms: u32) void {
        self.mu.lockUncancelable(self.io);
        self.next_pcm = pcm;
        self.chunk_size = chunk_size;
        self.chunk_delay_ms = chunk_delay_ms;
        self.mu.unlock(self.io);
    }

    fn stopAndDestroy(self: *CustomMockAudio, th: std.Thread) void {
        self.stop.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", self.port())) |addr| {
            if (addr.connect(self.io, .{ .mode = .stream })) |c| c.close(self.io) else |_| {
                // Listener may already have closed.
            }
        } else |_| {
            // Static loopback address never fails.
        }
        th.join();
        self.server.deinit(self.io);
        std.testing.allocator.destroy(self);
    }

    fn runLoop(self: *CustomMockAudio) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.server.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                conn.close(self.io);
                break;
            }
            self.handleConn(conn);
            conn.close(self.io);
        }
    }

    fn handleConn(self: *CustomMockAudio, conn: std.Io.net.Stream) void {
        var rbuf: [4096]u8 = undefined;
        var sr = conn.reader(self.io, &rbuf);

        var req_line_buf: [512]u8 = undefined;
        const req_line = protocol.wire.readLineBuf(&sr.interface, &req_line_buf) catch return;

        var hdr_buf: [512]u8 = undefined;
        var content_len: usize = 0;
        while (true) {
            const line = protocol.wire.readLineBuf(&sr.interface, &hdr_buf) catch return;
            if (line.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                content_len = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
            }
        }
        var drain: [2048]u8 = undefined;
        var rem = content_len;
        while (rem > 0) {
            const want = @min(rem, drain.len);
            const n = sr.interface.readSliceShort(drain[0..want]) catch break;
            if (n == 0) break;
            rem -= n;
        }

        const fd = conn.socket.handle;
        if (std.mem.find(u8, req_line, "GET /health") != null) {
            _ = protocol.wire.writeAllRawFd(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 42\r\nConnection: close\r\n\r\n{\"aux\":{\"stt_vram_mib\":10,\"tts_vram_mib\":10}}");
        } else if (std.mem.find(u8, req_line, "/v1/audio/warm") != null) {
            _ = protocol.wire.writeAllRawFd(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}");
        } else if (std.mem.find(u8, req_line, "/v1/audio/transcriptions") != null) {
            const resp = "{\"text\":\"bonjour\"}";
            var hbuf: [256]u8 = undefined;
            const h = std.mem.print(&hbuf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{resp.len}) catch return;
            _ = protocol.wire.writeAllRawFd(fd, h);
            _ = protocol.wire.writeAllRawFd(fd, resp);
        } else if (std.mem.find(u8, req_line, "/v1/audio/speech/stream") != null) {
            _ = protocol.wire.writeAllRawFd(fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else if (std.mem.find(u8, req_line, "/v1/audio/speech") != null) {
            self.mu.lockUncancelable(self.io);
            const pcm = self.next_pcm;
            const csz = self.chunk_size;
            const delay = self.chunk_delay_ms;
            self.mu.unlock(self.io);

            var hbuf: [256]u8 = undefined;
            const h = std.mem.print(&hbuf, "HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{pcm.len}) catch return;
            if (!protocol.wire.writeAllRawFd(fd, h)) return;

            var pos: usize = 0;
            while (pos < pcm.len and !self.stop.load(.acquire)) {
                const end = @min(pcm.len, pos + csz);
                if (!protocol.wire.writeAllRawFd(fd, pcm[pos..end])) break;
                pos = end;
                if (delay > 0 and pos < pcm.len) {
                    self.io.sleep(.fromMilliseconds(delay), .awake) catch break;
                }
            }
        } else {
            _ = protocol.wire.writeAllRawFd(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
        }
    }
};

fn makeTonePcm(gpa: Allocator, n_samples: usize) ![]u8 {
    const out = try gpa.alloc(u8, n_samples * 2);
    for (0..n_samples) |i| {
        const t = @as(f64, @floatFromInt(i)) / 24000.0;
        const v = 0.40 * @sin(2.0 * std.math.pi * 330.0 * t) + 0.25 * @sin(2.0 * std.math.pi * 1320.0 * t);
        const s: i16 = @intFromFloat(@round(v * 32767.0));
        std.mem.writeInt(i16, out[i * 2 .. i * 2 + 2][0..2], s, .little);
    }
    return out;
}

fn createSession(gpa: Allocator, io: std.Io, port: u16) ![]u8 {
    const body = "{\"cwd\":\".\",\"mode\":\"chat\"}";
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

fn readUntilReady(gpa: Allocator, ws: *ws_test.WsTestClient) ![]u8 {
    while (true) {
        var fr = try ws.readFrame(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"type\":\"ready\"") != null) {
            return fr.payload;
        }
        fr.deinit(gpa);
    }
}

fn waitUntilIdleAndCollectPcm(gpa: Allocator, ws: *ws_test.WsTestClient, pcm_out: *std.ArrayList(u8), report_played: bool) !void {
    var saw_speaking = false;
    while (true) {
        var fr = try ws.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x2) {
            try pcm_out.appendSlice(gpa, fr.payload);
            if (report_played) {
                const ms = (pcm_out.items.len / 2) * 1000 / 24000;
                var pbuf: [64]u8 = undefined;
                const pmsg = try std.mem.print(&pbuf, "{{\"type\":\"played\",\"ms\":{d}}}", .{ms});
                try ws.sendText(pmsg);
            }
        } else if (fr.opcode == 0x1) {
            if (std.mem.find(u8, fr.payload, "\"state\":\"speaking\"") != null) saw_speaking = true;
            if (saw_speaking and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) return;
        }
    }
}

test "#126: voices.zon hot-reload, GET /voices effects, effect none/robot/unknown, cut reset, and played/sent_ms with tail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_dir);
    const sess_dir = try gpa.print("{s}/sessions", .{root_dir});
    defer gpa.free(sess_dir);
    const cfg_dir = try gpa.print("{s}/config", .{root_dir});
    defer gpa.free(cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    const voices_zon = try gpa.print("{s}/voices.zon", .{cfg_dir});
    defer gpa.free(voices_zon);

    // 1000 ms (24,000 samples = 48,000 bytes) synthetic speech-like tone.
    const tone_1s = try makeTonePcm(gpa, 24_000);
    defer gpa.free(tone_1s);
    const silence_200ms = try gpa.alloc(u8, 4_800 * 2);
    defer gpa.free(silence_200ms);
    @memset(silence_200ms, 0);

    var mock_audio = try CustomMockAudio.start(io, tone_1s);
    const audio_th = try std.Thread.spawn(.{}, CustomMockAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);

    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    // Four single-clause 3-word replies so each turn emits exactly 1 TTS chunk.
    const single_clause = "alpha0123456789 beta0123456789 gamma0123456789";
    var mock_llm: llm.MockClient = .{
        .replies = &.{
            .{ .content = single_clause },
            .{ .content = single_clause },
            .{ .content = single_clause },
            .{ .content = single_clause },
        },
    };

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .neutrino_url = neutrino_url,
        .llm_override = mock_llm.client(),
        .auto_title = false,
        .auto_warm = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    // 1. voices.zon absent -> built-in 6 voices (including siwis, jessica, albion) + robot effect.
    {
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, "GET /voices HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        defer gpa.free(raw);
        const body = test_http.bodyOf(raw).?;
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"amy\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"siwis\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"jessica\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"albion\",\"lang\":\"en\",\"label\":\"Albion\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"effects\":[{\"id\":\"robot\",\"label\":\"Robotic\"}]") != null);
    }

    // 2. Write valid voices.zon (with offered=false entry) -> GET /voices & WS ready match.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = voices_zon,
        .data =
        \\.{
        \\    .voices = .{
        \\        .{ .id = "amy", .label = "Amy", .lang = "fr", .offered = true },
        \\        .{ .id = "secret", .label = "Secret", .lang = "fr", .offered = false },
        \\        .{ .id = "albion", .label = "Albion", .lang = "en", .offered = true },
        \\    },
        \\}
        ,
    });
    {
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, "GET /voices HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        defer gpa.free(raw);
        const body = test_http.bodyOf(raw).?;
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"amy\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"albion\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"secret\"") == null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"siwis\"") == null);
    }

    // 3. Break voices.zon while running -> last good list stays in use (NOT built-in!).
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = voices_zon, .data = "not valid zon {{{{" });
    {
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, "GET /voices HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        defer gpa.free(raw);
        const body = test_http.bodyOf(raw).?;
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"amy\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"albion\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"id\":\"siwis\"") == null);
    }

    // 4. Edit voices.zon while running -> picks up new list immediately.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = voices_zon,
        .data =
        \\.{
        \\    .voices = .{
        \\        .{ .id = "albion", .label = "Albion", .lang = "en", .offered = true },
        \\    },
        \\}
        ,
    });

    const sid = try createSession(gpa, io, d_port);
    defer gpa.free(sid);
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer ws.close();

    // 5. Initial start without effect -> defaults to "none", ready uses live voices.zon list.
    try ws.sendText("{\"type\":\"start\",\"voice\":\"albion\",\"hands_free\":false}");
    {
        const ready = try readUntilReady(gpa, &ws);
        defer gpa.free(ready);
        try std.testing.expect(std.mem.find(u8, ready, "\"id\":\"albion\"") != null);
        try std.testing.expect(std.mem.find(u8, ready, "\"id\":\"amy\"") == null);
        try std.testing.expect(std.mem.find(u8, ready, "\"effect\":\"none\"") != null);
    }
    // Drain initial idle frame.
    {
        var fr = try ws.readFrame(gpa);
        defer fr.deinit(gpa);
        try std.testing.expect(std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null);
    }

    // 6. Unknown effect -> maps to "none", never an error.
    try ws.sendText("{\"type\":\"start\",\"effect\":\"chipmunk\"}");
    {
        const ready = try readUntilReady(gpa, &ws);
        defer gpa.free(ready);
        try std.testing.expect(std.mem.find(u8, ready, "\"effect\":\"none\"") != null);
    }

    // 7. Turn #1 with effect=none -> PCM bytes are 100% untouched.
    const voiced = ws_test.makeVoicedBytes();
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..12) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");
    var pcm_none: std.ArrayList(u8) = .empty;
    defer pcm_none.deinit(gpa);
    try waitUntilIdleAndCollectPcm(gpa, &ws, &pcm_none, true);
    try std.testing.expectEqualSlices(u8, tone_1s, pcm_none.items);

    // 8. Switch to effect=robot, then send start WITHOUT effect -> absent means no change!
    try ws.sendText("{\"type\":\"start\",\"effect\":\"robot\"}");
    {
        const ready = try readUntilReady(gpa, &ws);
        defer gpa.free(ready);
        try std.testing.expect(std.mem.find(u8, ready, "\"effect\":\"robot\"") != null);
    }
    try ws.sendText("{\"type\":\"start\",\"voice\":\"albion\"}");
    {
        const ready = try readUntilReady(gpa, &ws);
        defer gpa.free(ready);
        try std.testing.expect(std.mem.find(u8, ready, "\"effect\":\"robot\"") != null);
    }

    // Reference robotic output for tone_1s + 40 ms tail.
    const expected_robot = try gpa.alloc(u8, tone_1s.len + voice.robot.tail_bytes);
    defer gpa.free(expected_robot);
    {
        var ref_fx: voice.robot.RobotFilter = .{};
        const n1 = ref_fx.processPcm16LeBytes(tone_1s, expected_robot);
        const n2 = ref_fx.flushTailPcm16LeBytes(expected_robot[n1..]);
        try std.testing.expectEqual(expected_robot.len, n1 + n2);
    }

    // 9. Turn #2 with effect=robot: verify exact samples + 40 ms tail AND played/sent_ms agreement!
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..12) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");

    var pcm_robot: std.ArrayList(u8) = .empty;
    defer pcm_robot.deinit(gpa);
    while (pcm_robot.items.len < expected_robot.len) {
        var fr = try ws.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x2) {
            try pcm_robot.appendSlice(gpa, fr.payload);
        } else if (fr.opcode == 0x1) {
            // Must NOT return to idle before we report played reaching sent_ms (1040 ms).
            if (pcm_robot.items.len > 0) {
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"state\":\"idle\"") == null);
            }
        }
    }
    try std.testing.expectEqualSlices(u8, expected_robot, pcm_robot.items);

    // Report played=900 ms (< 1040 - 80 = 960 ms): must still be speaking; then played=1040 ms -> idle!
    try ws.sendText("{\"type\":\"played\",\"ms\":900}");
    try io.sleep(.fromMilliseconds(40), .awake);
    try ws.sendText("{\"type\":\"played\",\"ms\":1040}");
    {
        var got_idle = false;
        while (!got_idle) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) {
                got_idle = true;
            }
        }
    }

    // 10. Direct HTTP POST /v1/audio/speech with effect=robot uses the exact same code!
    {
        const sbody = "{\"input\":\"bonjour\",\"voice\":\"albion\",\"response_format\":\"pcm\",\"effect\":\"robot\"}";
        const sreq = try gpa.print(
            "POST /v1/audio/speech HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sbody.len, sbody },
        );
        defer gpa.free(sreq);
        const sraw = try ws_test.sendHttpSimple(gpa, io, d_port, sreq);
        defer gpa.free(sraw);
        const raw_body = test_http.bodyOf(sraw).?;
        const decoded = try decodeChunkedOrRaw(gpa, sraw, raw_body);
        defer gpa.free(decoded);
        try std.testing.expectEqualSlices(u8, expected_robot, decoded);
    }

    // 11. Cut mid-sentence while robotic filter has hot delay lines -> next silent answer has zero residue!
    mock_audio.setNextPcm(tone_1s, 1024, 15);
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..12) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");
    // Wait until at least one robotic PCM frame arrives, then send stop (cut mid-sentence).
    var got_first_chunk = false;
    while (!got_first_chunk) {
        var fr = try ws.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x2 and fr.payload.len > 0) got_first_chunk = true;
    }
    try ws.sendText("{\"type\":\"stop\"}");
    {
        var saw_cut_idle = false;
        while (!saw_cut_idle) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) {
                saw_cut_idle = true;
            }
        }
    }

    // Next answer is pure silence -> must output strictly all zeros (zero residue from cut sentence).
    mock_audio.setNextPcm(silence_200ms, 4096, 0);
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..12) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");
    var pcm_after_cut: std.ArrayList(u8) = .empty;
    defer pcm_after_cut.deinit(gpa);
    try waitUntilIdleAndCollectPcm(gpa, &ws, &pcm_after_cut, true);
    try std.testing.expectEqual(silence_200ms.len + voice.robot.tail_bytes, pcm_after_cut.items.len);
    for (pcm_after_cut.items) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
}

fn decodeChunkedOrRaw(gpa: Allocator, full_resp: []const u8, body: []const u8) ![]u8 {
    if (std.mem.find(u8, full_resp, "transfer-encoding: chunked") == null and
        std.mem.find(u8, full_resp, "Transfer-Encoding: chunked") == null)
    {
        return gpa.dupe(u8, body);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < body.len) {
        const crlf = std.mem.findPos(u8, body, pos, "\r\n") orelse break;
        const size_str = std.mem.trim(u8, body[pos..crlf], " \t");
        const sz = std.fmt.parseInt(usize, size_str, 16) catch break;
        pos = crlf + 2;
        if (sz == 0) break;
        const end = @min(body.len, pos + sz);
        try out.appendSlice(gpa, body[pos..end]);
        pos = @min(body.len, end + 2);
    }
    return out.toOwnedSlice(gpa);
}
