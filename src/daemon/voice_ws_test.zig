//! End-to-end WebSocket integration tests for `GET /sessions/:id/voice` and `GET /voices` (`#77`).
//!
//! Uses a real RFC 6455 WebSocket client (no browser) against an embedded `Daemon`
//! + simulated loopback Neutrino audio server + `llm.MockClient`:
//! - `GET /voices` returns the canonical voice catalog with language.
//! - Recorded sentence -> transcript (`heard`), states in order, `turn`, `say`, 24 kHz PCM sound.
//! - `"ok"` backchannel during speaking does NOT cut.
//! - Real interruption cuts immediately (`cut`) and post-cut `played` sets exact `heard_bytes`.
//! - Push-to-talk only (`hands_free: false`) never asks Jev `eou`.
//! - Second connection to same session replaces the first and notifies `"replaced"`.
//! - Warming OOM returns `{"type":"error","code":"insufficient_memory",...}`.
//! - Dropping the WS mid-turn lets the turn finish as a written turn in the session thread.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

const Allocator = std.mem.Allocator;

/// One decoded RFC 6455 WebSocket frame used by voice WS integration tests.
pub const WsFrame = struct {
    opcode: u4,
    payload: []u8,

    /// Frees the frame payload.
    pub fn deinit(self: *WsFrame, gpa: Allocator) void {
        gpa.free(self.payload);
    }
};

/// Minimal RFC 6455 client for end-to-end voice WebSocket tests.
pub const WsTestClient = struct {
    io: std.Io,
    stream: std.Io.net.Stream,

    /// Connects and completes the HTTP 101 WebSocket upgrade handshake.
    pub fn connect(io: std.Io, port: u16, path: []const u8) anyerror!WsTestClient {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);

        var req_buf: [512]u8 = undefined;
        const req = try std.mem.print(
            &req_buf,
            "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ path, port },
        );
        if (!protocol.wire.writeAllRawFd(stream.socket.handle, req)) return error.WriteFailed;

        // Read HTTP 101 response header byte-by-byte so zero WS frame bytes are consumed.
        var hdr: [1024]u8 = undefined;
        var hlen: usize = 0;
        while (hlen < hdr.len) {
            var b: [1]u8 = undefined;
            if (!protocol.wire.readExactRawFd(stream.socket.handle, &b)) return error.ReadFailed;
            hdr[hlen] = b[0];
            hlen += 1;
            if (hlen >= 4 and std.mem.eql(u8, hdr[hlen - 4 .. hlen], "\r\n\r\n")) break;
        }
        if (std.mem.find(u8, hdr[0..hlen], " 101 ") == null) return error.UpgradeRejected;
        return .{ .io = io, .stream = stream };
    }

    /// Closes the underlying TCP socket.
    pub fn close(self: *WsTestClient) void {
        self.stream.close(self.io);
    }

    /// Writes one client-masked RFC 6455 frame.
    pub fn sendFrame(self: *WsTestClient, opcode: u4, payload: []const u8) error{WriteFailed}!void {
        const fd = self.stream.socket.handle;
        const mask = [4]u8{ 0x37, 0xFA, 0x21, 0x3D };
        var hdr: [14]u8 = undefined;
        hdr[0] = 0x80 | @as(u8, opcode);
        var hlen: usize = 2;
        if (payload.len <= 125) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xFFFF) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            hlen = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
            hlen = 10;
        }
        @memcpy(hdr[hlen .. hlen + 4], &mask);
        hlen += 4;
        if (!protocol.wire.writeAllRawFd(fd, hdr[0..hlen])) return error.WriteFailed;

        var masked_chunk: [1024]u8 = undefined;
        var off: usize = 0;
        while (off < payload.len) {
            const n = @min(masked_chunk.len, payload.len - off);
            for (0..n) |i| {
                masked_chunk[i] = payload[off + i] ^ mask[(off + i) % 4];
            }
            if (!protocol.wire.writeAllRawFd(fd, masked_chunk[0..n])) return error.WriteFailed;
            off += n;
        }
    }

    /// Sends a JSON/UTF-8 text frame.
    pub fn sendText(self: *WsTestClient, text: []const u8) error{WriteFailed}!void {
        try self.sendFrame(0x1, text);
    }

    /// Sends a binary PCM frame.
    pub fn sendBinary(self: *WsTestClient, data: []const u8) error{WriteFailed}!void {
        try self.sendFrame(0x2, data);
    }

    /// Reads the next server-to-client WebSocket frame.
    pub fn readFrame(self: *WsTestClient, gpa: Allocator) (Allocator.Error || error{EndOfStream})!WsFrame {
        const fd = self.stream.socket.handle;
        var h2: [2]u8 = undefined;
        if (!protocol.wire.readExactRawFd(fd, &h2)) return error.EndOfStream;
        const opcode: u4 = @truncate(h2[0] & 0x0F);
        const len7: u7 = @truncate(h2[1] & 0x7F);
        const len: usize = switch (len7) {
            126 => blk: {
                var b2: [2]u8 = undefined;
                if (!protocol.wire.readExactRawFd(fd, &b2)) return error.EndOfStream;
                break :blk std.mem.readInt(u16, &b2, .big);
            },
            127 => blk: {
                var b8: [8]u8 = undefined;
                if (!protocol.wire.readExactRawFd(fd, &b8)) return error.EndOfStream;
                break :blk @intCast(std.mem.readInt(u64, &b8, .big));
            },
            else => len7,
        };
        const buf = try gpa.alloc(u8, len);
        errdefer gpa.free(buf);
        if (len > 0 and !protocol.wire.readExactRawFd(fd, buf)) return error.EndOfStream;
        return .{ .opcode = opcode, .payload = buf };
    }
};

/// Loopback mock Neutrino audio server (`/health`, `/v1/audio/*`) for WS tests.
pub const MockNeutrinoAudio = struct {
    io: std.Io,
    srv: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    active_workers: std.atomic.Value(u32) = .init(0),
    mu: std.Io.Mutex = .init,
    eou_calls: usize = 0,
    barge_calls: usize = 0,
    stt_calls: usize = 0,
    stt_text: []const u8 = "Bonjour tau, donne-moi un résumé.",
    barge_probs: []const f32 = &.{ 0.85, 0.10 },
    barge_idx: usize = 0,
    models_cold: bool = true,
    warm_oom: bool = false,
    hold_tts_ms: u64 = 0,
    tts_duration_ms: u64 = 1000,

    /// Binds a loopback listener on an ephemeral port.
    pub fn start(io: std.Io) anyerror!*MockNeutrinoAudio {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const srv = try addr.listen(io, .{ .reuse_address = true });
        const self = try std.testing.allocator.create(MockNeutrinoAudio);
        self.* = .{ .io = io, .srv = srv };
        return self;
    }

    /// Returns the bound ephemeral TCP port.
    pub fn port(self: *const MockNeutrinoAudio) u16 {
        return self.srv.socket.address.getPort();
    }

    /// Runs the blocking accept loop (spawn on a background thread).
    pub fn runLoop(self: *MockNeutrinoAudio) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.srv.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                conn.close(self.io);
                break;
            }
            _ = self.active_workers.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, handleOneWorker, .{ self, conn }) catch {
                _ = self.active_workers.fetchSub(1, .acq_rel);
                self.handleOne(conn);
                continue;
            };
            th.detach();
        }
    }

    fn handleOneWorker(self: *MockNeutrinoAudio, conn: std.Io.net.Stream) void {
        defer _ = self.active_workers.fetchSub(1, .acq_rel);
        self.handleOne(conn);
    }

    /// Signals stop, joins the accept loop, drains worker threads, and frees `self`.
    pub fn stopAndDestroy(self: *MockNeutrinoAudio, th: std.Thread) void {
        self.stop.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", self.port())) |addr| {
            if (addr.connect(self.io, .{ .mode = .stream })) |s| {
                s.close(self.io);
            } else |err| {
                std.log.scoped(.voice).debug("mock audio wakeup connect ignored: {t}", .{err});
            }
        } else |err| {
            std.log.scoped(.voice).debug("mock audio wakeup addr ignored: {t}", .{err});
        }
        th.join();
        var waited: usize = 0;
        while (self.active_workers.load(.acquire) > 0 and waited < 200) : (waited += 1) {
            self.io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        self.srv.deinit(self.io);
        std.testing.allocator.destroy(self);
    }

    fn handleOne(self: *MockNeutrinoAudio, conn: std.Io.net.Stream) void {
        defer conn.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var sr = conn.reader(self.io, &rbuf);
        var req_line_buf: [512]u8 = undefined;
        const req_line = protocol.wire.readLineBuf(&sr.interface, &req_line_buf) catch return;

        var hdr_buf: [512]u8 = undefined;
        var content_len: usize = 0;
        while (true) {
            const h = protocol.wire.readLineBuf(&sr.interface, &hdr_buf) catch return;
            if (h.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(h, "content-length:")) {
                const v = std.mem.trim(u8, h["content-length:".len..], " \t");
                content_len = std.fmt.parseInt(usize, v, 10) catch 0;
            }
        }
        // Drain request body cleanly.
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
            self.mu.lockUncancelable(self.io);
            const cold = self.models_cold;
            self.mu.unlock(self.io);
            const body = if (cold)
                "{\"aux\":{\"stt_vram_mib\":0,\"tts_vram_mib\":0}}"
            else
                "{\"aux\":{\"stt_vram_mib\":300,\"tts_vram_mib\":700}}";
            sendHttpResp(fd, "200 OK", "application/json", body);
        } else if (std.mem.find(u8, req_line, "/v1/audio/warm") != null) {
            self.mu.lockUncancelable(self.io);
            const oom = self.warm_oom;
            self.models_cold = false;
            self.mu.unlock(self.io);
            if (oom) {
                sendHttpResp(fd, "507 Insufficient Storage", "application/json", "{\"error\":\"not enough vram memory\"}");
            } else {
                sendHttpResp(fd, "200 OK", "application/json", "{\"ok\":true}");
            }
        } else if (std.mem.find(u8, req_line, "/v1/audio/speech/stream") != null) {
            // Decline streaming upgrade so chunked `/v1/audio/speech` fallback is exercised deterministically.
            sendHttpResp(fd, "404 Not Found", "application/json", "{\"error\":\"not supported\"}");
        } else if (std.mem.find(u8, req_line, "/v1/audio/transcriptions") != null) {
            self.mu.lockUncancelable(self.io);
            self.stt_calls += 1;
            const txt = self.stt_text;
            self.mu.unlock(self.io);
            var stt_buf: [512]u8 = undefined;
            const body = std.mem.print(
                &stt_buf,
                "{{\"text\":\"{s}\",\"mood\":{{\"label\":\"neutral\",\"coarse\":\"neutral\",\"confidence\":0.9}}}}",
                .{txt},
            ) catch "{\"text\":\"run ls\"}";
            sendHttpResp(fd, "200 OK", "application/json", body);
        } else if (std.mem.find(u8, req_line, "/v1/audio/decide") != null) {
            var body_buf: [128]u8 = undefined;
            self.mu.lockUncancelable(self.io);
            const is_eou = std.mem.find(u8, req_line, "preset=eou") != null;
            var prob: f32 = 0.90;
            if (is_eou) {
                self.eou_calls += 1;
                prob = 0.90;
            } else {
                self.barge_calls += 1;
                prob = if (self.barge_idx < self.barge_probs.len) self.barge_probs[self.barge_idx] else 0.10;
                self.barge_idx += 1;
            }
            self.mu.unlock(self.io);
            const body = std.mem.print(&body_buf, "{{\"probability\":{d:.2},\"elapsed_ms\":4.0}}", .{prob}) catch "{}";
            sendHttpResp(fd, "200 OK", "application/json", body);
        } else if (std.mem.find(u8, req_line, "/v1/audio/speech") != null) {
            self.mu.lockUncancelable(self.io);
            const hold_ms = self.hold_tts_ms;
            const dur_ms = self.tts_duration_ms;
            self.mu.unlock(self.io);
            // Send `dur_ms` of 24 kHz PCM16 audio (`48` bytes/ms) in chunks.
            const total_bytes: usize = @intCast(dur_ms * 48);
            var hbuf: [256]u8 = undefined;
            const hdr = std.mem.print(
                &hbuf,
                "HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{total_bytes},
            ) catch return;
            _ = protocol.wire.writeAllRawFd(fd, hdr);
            var pcm_chunk: [12000]u8 = @splat(0x22);
            var sent: usize = 0;
            var chunk_idx: usize = 0;
            while (sent < total_bytes) : (chunk_idx += 1) {
                const n = @min(pcm_chunk.len, total_bytes - sent);
                if (!protocol.wire.writeAllRawFd(fd, pcm_chunk[0..n])) break;
                sent += n;
                if (hold_ms > 0 and chunk_idx == 1) {
                    var slept: u64 = 0;
                    while (slept < hold_ms and !self.stop.load(.acquire)) : (slept += 20) {
                        self.io.sleep(.fromMilliseconds(20), .awake) catch break;
                    }
                }
            }
        } else {
            sendHttpResp(fd, "200 OK", "application/json", "{\"ok\":true}");
        }
    }
};

fn sendHttpResp(fd: std.posix.fd_t, status: []const u8, ct: []const u8, body: []const u8) void {
    var hbuf: [256]u8 = undefined;
    const hdr = std.mem.print(
        &hbuf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, ct, body.len },
    ) catch return;
    _ = protocol.wire.writeAllRawFd(fd, hdr);
    if (body.len > 0) _ = protocol.wire.writeAllRawFd(fd, body);
}

/// Generates one 20 ms 16 kHz PCM16 frame of synthetic voiced audio.
pub fn makeVoicedBytes() [640]u8 {
    var out: [640]u8 = undefined;
    for (0..320) |i| {
        const s: i16 = if ((i / 16) % 2 == 0) 4000 else -4000;
        std.mem.writeInt(i16, out[i * 2 .. i * 2 + 2][0..2], s, .little);
    }
    return out;
}

/// Generates one 20 ms 16 kHz PCM16 frame of near-silence.
pub fn makeQuietBytes() [640]u8 {
    var out: [640]u8 = undefined;
    for (0..320) |i| {
        std.mem.writeInt(i16, out[i * 2 .. i * 2 + 2][0..2], 20, .little);
    }
    return out;
}

/// Sends a one-shot HTTP/1.1 request to `127.0.0.1:port` and returns the raw response.
pub fn sendHttpSimple(gpa: Allocator, io: std.Io, port: u16, raw_req: []const u8) anyerror![]u8 {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const s = try addr.connect(io, .{ .mode = .stream });
    defer s.close(io);
    if (!protocol.wire.writeAllRawFd(s.socket.handle, raw_req)) return error.WriteFailed;
    var rbuf: [4096]u8 = undefined;
    var sr = s.reader(io, &rbuf);
    return try sr.interface.allocRemaining(gpa, .limited(2 << 20));
}

test "#77: GET /voices, full voice WS turn, backchannel ignored, real cut + heard_bytes, PTT no-EOU, takeover & OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try gpa.print(".zig-cache/tmp/{s}/sessions", .{tmp.sub_path});
    defer gpa.free(sess_dir);

    var mock_audio = try MockNeutrinoAudio.start(io);
    const audio_th = try std.Thread.spawn(.{}, MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);

    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    const long_reply = "Bonjour, voici le résumé détaillé de ton serveur et de ses modules vocaux aujourd'hui.";
    var mock_llm: llm.MockClient = .{
        .replies = &.{
            .{ .content = long_reply },
            .{ .content = long_reply },
            .{ .content = "Parfait en mode push to talk." },
        },
    };

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .llm_override = mock_llm.client(),
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    // 1. Verify GET /voices returns built-in voices with languages.
    const voices_raw = try sendHttpSimple(gpa, io, d_port, "GET /voices HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(voices_raw);
    const voices_body = test_http.bodyOf(voices_raw).?;
    try std.testing.expect(std.mem.find(u8, voices_body, "\"id\":\"amy\"") != null);
    try std.testing.expect(std.mem.find(u8, voices_body, "\"lang\":\"fr\"") != null);
    try std.testing.expect(std.mem.find(u8, voices_body, "\"id\":\"gaspard\"") != null);

    // Create a session for voice + writing tests.
    const create_body = "{\"cwd\":\".\",\"mode\":\"chat\"}";
    const create_req = try gpa.print(
        "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ create_body.len, create_body },
    );
    defer gpa.free(create_req);
    const create_raw = try sendHttpSimple(gpa, io, d_port, create_req);
    defer gpa.free(create_raw);
    const sess_parsed = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(create_raw).?, .{ .ignore_unknown_fields = true });
    defer sess_parsed.deinit();
    const sid = sess_parsed.value.id;

    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    // 2. Connect WS #1, start hands-free conversation -> warming -> ready -> idle.
    var ws1 = try WsTestClient.connect(io, d_port, ws_path);
    defer ws1.close();
    try ws1.sendText("{\"type\":\"start\",\"lang\":\"fr\",\"voice\":\"amy\",\"hands_free\":true,\"approvals\":\"ask\"}");

    var saw_warming = false;
    var saw_ready = false;
    while (!saw_ready) {
        var fr = try ws1.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1) {
            if (std.mem.find(u8, fr.payload, "\"type\":\"warming\"") != null) saw_warming = true;
            if (std.mem.find(u8, fr.payload, "\"type\":\"ready\"") != null) {
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"voice\":\"amy\"") != null);
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"voices\":[") != null);
                saw_ready = true;
            }
        }
    }
    try std.testing.expect(saw_warming);
    // Drain initial idle state frame.
    {
        var fr_idle = try ws1.readFrame(gpa);
        defer fr_idle.deinit(gpa);
        try std.testing.expect(std.mem.find(u8, fr_idle.payload, "\"state\":\"idle\"") != null);
    }

    // 3. Send a recorded sentence (320 ms voiced + 480 ms silence -> EOU commits!).
    const voiced = makeVoicedBytes();
    const quiet = makeQuietBytes();
    for (0..16) |_| try ws1.sendBinary(&voiced);
    for (0..24) |_| try ws1.sendBinary(&quiet);

    var states_seen: std.ArrayList([]u8) = .empty;
    defer {
        for (states_seen.items) |s| gpa.free(s);
        states_seen.deinit(gpa);
    }
    var saw_heard = false;
    var saw_turn_run = false;
    var saw_say = false;
    var pcm_bytes: usize = 0;

    while (true) {
        var fr = try ws1.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x2) {
            pcm_bytes += fr.payload.len;
        } else if (fr.opcode == 0x1) {
            if (std.mem.find(u8, fr.payload, "\"type\":\"heard\"") != null) {
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"final\":true") != null);
                saw_heard = true;
            } else if (std.mem.find(u8, fr.payload, "\"type\":\"turn\"") != null) {
                try std.testing.expect(std.mem.find(u8, fr.payload, "\"run\":\"") != null);
                saw_turn_run = true;
            } else if (std.mem.find(u8, fr.payload, "\"type\":\"say\"") != null) {
                saw_say = true;
            } else if (std.mem.find(u8, fr.payload, "\"type\":\"state\"") != null) {
                try states_seen.append(gpa, try gpa.dupe(u8, fr.payload));
                if (std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
            }
        }
    }
    try std.testing.expect(saw_heard);
    try std.testing.expect(saw_turn_run);
    try std.testing.expect(saw_say);
    try std.testing.expect(pcm_bytes >= 48000);
    // States in order: listening -> transcribing -> thinking -> speaking -> idle
    try std.testing.expectEqual(@as(usize, 5), states_seen.items.len);
    try std.testing.expect(std.mem.find(u8, states_seen.items[0], "\"listening\"") != null);
    try std.testing.expect(std.mem.find(u8, states_seen.items[1], "\"transcribing\"") != null);
    try std.testing.expect(std.mem.find(u8, states_seen.items[2], "\"thinking\"") != null);
    try std.testing.expect(std.mem.find(u8, states_seen.items[3], "\"speaking\"") != null);
    try std.testing.expect(std.mem.find(u8, states_seen.items[4], "\"idle\"") != null);

    // 4. Turn #2 with held TTS: "ok" backchannel does NOT cut, real interruption DOES cut + heard_bytes matches played!
    mock_audio.mu.lockUncancelable(io);
    mock_audio.hold_tts_ms = 1200;
    mock_audio.mu.unlock(io);

    for (0..16) |_| try ws1.sendBinary(&voiced);
    for (0..24) |_| try ws1.sendBinary(&quiet);

    // Wait until we receive the first binary audio frame (so server is `.speaking` and holding TTS).
    while (true) {
        var fr = try ws1.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x2) break;
    }

    // Send "ok" backchannel (300 ms voiced + 240 ms silence) -> mock barge_in returns 0.85 -> NO cut!
    for (0..15) |_| try ws1.sendBinary(&voiced);
    for (0..12) |_| try ws1.sendBinary(&quiet);
    io.sleep(.fromMilliseconds(100), .awake) catch {};
    mock_audio.mu.lockUncancelable(io);
    const bc_calls = mock_audio.barge_calls;
    mock_audio.mu.unlock(io);
    try std.testing.expectEqual(@as(usize, 1), bc_calls);

    // Report played position (250 ms) then send real interruption (360 ms voiced + 240 ms silence -> barge_in 0.10 -> CUT!).
    try ws1.sendText("{\"type\":\"played\",\"ms\":250}");
    for (0..18) |_| try ws1.sendBinary(&voiced);
    for (0..12) |_| try ws1.sendBinary(&quiet);

    var saw_cut = false;
    while (!saw_cut) {
        var fr = try ws1.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"type\":\"cut\"") != null) {
            saw_cut = true;
        }
    }
    try std.testing.expect(saw_cut);
    // Send final post-cut played position (450 ms) and stop listening cleanly.
    try ws1.sendText("{\"type\":\"played\",\"ms\":450}");
    try ws1.sendText("{\"type\":\"stop\"}");
    io.sleep(.fromMilliseconds(80), .awake) catch {};

    // Verify heard_bytes recorded in session store matches partial played position (`0 < hb < full`).
    var lin = try d.engine.store.linearizeHead(sid);
    defer lin.deinit();
    var found_truncated = false;
    for (lin.nodes) |node| {
        if (node.kind == .assistant) {
            if (node.heard_bytes) |hb| {
                if (hb > 0 and hb < long_reply.len) found_truncated = true;
            }
        }
    }
    try std.testing.expect(found_truncated);

    // 5. Connection takeover + PTT-only mode (hands_free: false -> EOU never asked!).
    mock_audio.mu.lockUncancelable(io);
    mock_audio.hold_tts_ms = 0;
    const eou_before_ptt = mock_audio.eou_calls;
    mock_audio.mu.unlock(io);

    var ws2 = try WsTestClient.connect(io, d_port, ws_path);
    defer ws2.close();

    // Old connection ws1 must receive `"code":"replaced"`.
    var saw_replaced = false;
    while (!saw_replaced) {
        var fr = ws1.readFrame(gpa) catch break;
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"code\":\"replaced\"") != null) {
            saw_replaced = true;
        }
    }
    try std.testing.expect(saw_replaced);

    try ws2.sendText("{\"type\":\"start\",\"lang\":\"fr\",\"voice\":\"gaspard\",\"hands_free\":false,\"approvals\":\"ask\"}");
    // Drain ready + idle
    while (true) {
        var fr = try ws2.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
    }

    try ws2.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..15) |_| try ws2.sendBinary(&voiced);
    for (0..30) |_| try ws2.sendBinary(&quiet);
    io.sleep(.fromMilliseconds(80), .awake) catch {};
    try ws2.sendText("{\"type\":\"talk\",\"on\":false}");

    var ptt_pcm: usize = 0;
    while (true) {
        var fr = try ws2.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x2) {
            ptt_pcm += fr.payload.len;
        } else if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) {
            break;
        }
    }
    try std.testing.expect(ptt_pcm > 0);
    mock_audio.mu.lockUncancelable(io);
    const eou_after_ptt = mock_audio.eou_calls;
    mock_audio.mu.unlock(io);
    // With push-to-talk only, EOU was NEVER asked!
    try std.testing.expectEqual(eou_before_ptt, eou_after_ptt);

    // 6. Warming OOM error code check on a third connection.
    mock_audio.mu.lockUncancelable(io);
    mock_audio.models_cold = true;
    mock_audio.warm_oom = true;
    mock_audio.mu.unlock(io);

    var ws3 = try WsTestClient.connect(io, d_port, ws_path);
    defer ws3.close();
    try ws3.sendText("{\"type\":\"start\"}");
    var saw_oom = false;
    while (!saw_oom) {
        var fr = try ws3.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"code\":\"insufficient_memory\"") != null) {
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);

    // 7. Connection drop mid-turn stops speaking while the turn completes as a written turn in the thread.
    var mock_llm_drop: llm.MockClient = .{
        .replies = &.{
            .{ .content = "Réponse écrite persistée après coupure WebSocket.", .delay_ms = 120 },
        },
    };
    d.config.llm_override = mock_llm_drop.client();
    mock_audio.mu.lockUncancelable(io);
    mock_audio.warm_oom = false;
    mock_audio.models_cold = false;
    mock_audio.hold_tts_ms = 500;
    mock_audio.mu.unlock(io);

    var lin_before = try d.engine.store.linearizeHead(sid);
    const count_before = lin_before.nodes.len;
    lin_before.deinit();

    var ws4 = try WsTestClient.connect(io, d_port, ws_path);
    try ws4.sendText("{\"type\":\"start\",\"hands_free\":false}");
    while (true) {
        var fr = try ws4.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
    }
    try ws4.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..15) |_| try ws4.sendBinary(&voiced);
    try ws4.sendText("{\"type\":\"talk\",\"on\":false}");
    // Wait until `turn` starts, then drop the WebSocket abruptly!
    while (true) {
        var fr = try ws4.readFrame(gpa);
        defer fr.deinit(gpa);
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"type\":\"turn\"") != null) break;
    }
    ws4.close();

    // Poll store briefly: the detached turn must finish and persist both user + assistant nodes.
    var persisted = false;
    for (0..40) |_| {
        var lin_after = try d.engine.store.linearizeHead(sid);
        const n = lin_after.nodes.len;
        const has_msg = n >= count_before + 2 and std.mem.find(u8, lin_after.nodes[n - 1].content orelse "", "coupure WebSocket") != null;
        lin_after.deinit();
        if (has_msg) {
            persisted = true;
            break;
        }
        io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
    try std.testing.expect(persisted);
}
