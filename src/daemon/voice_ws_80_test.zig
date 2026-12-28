//! End-to-end WebSocket integration tests for `#80`:
//! `GET /sessions/:id/voice` stays in `speaking` while the client plays buffered
//! audio, handles backchannel & interruption (with exact `heard_bytes`) AFTER all
//! audio bytes have already been sent, and returns to `idle` on its own if the
//! client never sends `played`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const WsRecorder = struct {
    gpa: Allocator,
    io: std.Io,
    ws: *ws_test.WsTestClient,
    pcm_bytes: std.atomic.Value(usize) = .init(0),
    saw_ready: std.atomic.Value(bool) = .init(false),
    saw_speaking: std.atomic.Value(bool) = .init(false),
    saw_idle_after_speaking: std.atomic.Value(bool) = .init(false),
    saw_cut: std.atomic.Value(bool) = .init(false),
    idle_count: std.atomic.Value(usize) = .init(0),
    idle_after_speaking_ms: std.atomic.Value(u64) = .init(0),
    t0_ns: i96 = 0,

    fn run(self: *WsRecorder) void {
        while (true) {
            var fr = self.ws.readFrame(self.gpa) catch break;
            defer fr.deinit(self.gpa);
            if (fr.opcode == 0x2) {
                _ = self.pcm_bytes.fetchAdd(fr.payload.len, .acq_rel);
            } else if (fr.opcode == 0x1) {
                if (std.mem.find(u8, fr.payload, "\"type\":\"ready\"") != null) {
                    self.saw_ready.store(true, .release);
                } else if (std.mem.find(u8, fr.payload, "\"type\":\"cut\"") != null) {
                    self.saw_cut.store(true, .release);
                } else if (std.mem.find(u8, fr.payload, "\"state\":\"speaking\"") != null) {
                    self.saw_speaking.store(true, .release);
                } else if (std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) {
                    _ = self.idle_count.fetchAdd(1, .acq_rel);
                    if (self.saw_speaking.load(.acquire)) {
                        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
                        const elapsed_ms: u64 = if (now > self.t0_ns)
                            @intCast(@divTrunc(now - self.t0_ns, std.time.ns_per_ms))
                        else
                            0;
                        self.idle_after_speaking_ms.store(elapsed_ms, .release);
                        self.saw_idle_after_speaking.store(true, .release);
                    }
                }
            }
        }
    }
};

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

fn waitBool(io: std.Io, flag: *const std.atomic.Value(bool), max_ms: u64) bool {
    var waited: u64 = 0;
    while (!flag.load(.acquire) and waited < max_ms) : (waited += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    return flag.load(.acquire);
}

fn waitAtLeast(io: std.Io, counter: *const std.atomic.Value(usize), target: usize, max_ms: u64) bool {
    var waited: u64 = 0;
    while (counter.load(.acquire) < target and waited < max_ms) : (waited += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    return counter.load(.acquire) >= target;
}

const ScenarioResult = struct {
    err: ?anyerror = null,
};

/// Single-clause 3-word reply (46 bytes) so `WordFeeder` emits exactly 1 TTS chunk = exact `tts_duration_ms`.
const single_chunk_reply = "alpha0123456789 beta0123456789 gamma0123456789";

fn runScenario10sPlayback(io: std.Io, gpa: Allocator, d_port: u16, sid: []const u8, out: *ScenarioResult) void {
    scenario10sPlaybackImpl(io, gpa, d_port, sid) catch |err| {
        out.err = err;
    };
}

fn stopRecorder(ws: *ws_test.WsTestClient, rth: std.Thread) void {
    _ = std.posix.system.shutdown(ws.stream.socket.handle, std.posix.SHUT.RDWR);
    rth.join();
    ws.close();
}

fn scenario10sPlaybackImpl(io: std.Io, gpa: Allocator, d_port: u16, sid: []const u8) !void {
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    var rec: WsRecorder = .{ .gpa = gpa, .io = io, .ws = &ws };
    const rth = try std.Thread.spawn(.{}, WsRecorder.run, .{&rec});
    defer stopRecorder(&ws, rth);

    try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false}");
    try std.testing.expect(waitAtLeast(io, &rec.idle_count, 1, 2000));

    const voiced = ws_test.makeVoicedBytes();
    rec.t0_ns = std.Io.Clock.awake.now(io).nanoseconds;
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..15) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");

    // All 10 s (480,000 bytes) of audio arrive at once.
    try std.testing.expect(waitAtLeast(io, &rec.pcm_bytes, 480_000, 3000));
    try std.testing.expect(rec.saw_speaking.load(.acquire));
    try std.testing.expect(!rec.saw_idle_after_speaking.load(.acquire));

    // Report `played` in real time every 500 ms up to 9,500 ms: MUST stay `speaking`!
    var ms: u64 = 500;
    while (ms <= 9_500) : (ms += 500) {
        io.sleep(.fromMilliseconds(500), .awake) catch break;
        var pbuf: [64]u8 = undefined;
        const msg = try std.mem.print(&pbuf, "{{\"type\":\"played\",\"ms\":{d}}}", .{ms});
        try ws.sendText(msg);
        try std.testing.expect(!rec.saw_idle_after_speaking.load(.acquire));
    }

    // Final 450 ms -> reach 9,950 ms (within 80 ms of 10,000 ms) -> `idle` immediately!
    try io.sleep(.fromMilliseconds(450), .awake);
    try ws.sendText("{\"type\":\"played\",\"ms\":9950}");
    try std.testing.expect(waitBool(io, &rec.saw_idle_after_speaking, 1000));
    try std.testing.expect(rec.idle_after_speaking_ms.load(.acquire) >= 9_500);
}

fn runScenario6sInterrupt(
    io: std.Io,
    gpa: Allocator,
    d: *daemon_mod.Daemon,
    d_port: u16,
    sid: []const u8,
    mock_audio: *ws_test.MockNeutrinoAudio,
    out: *ScenarioResult,
) void {
    scenario6sInterruptImpl(io, gpa, d, d_port, sid, mock_audio) catch |err| {
        out.err = err;
    };
}

fn scenario6sInterruptImpl(
    io: std.Io,
    gpa: Allocator,
    d: *daemon_mod.Daemon,
    d_port: u16,
    sid: []const u8,
    mock_audio: *ws_test.MockNeutrinoAudio,
) !void {
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    var rec: WsRecorder = .{ .gpa = gpa, .io = io, .ws = &ws };
    const rth = try std.Thread.spawn(.{}, WsRecorder.run, .{&rec});
    defer stopRecorder(&ws, rth);

    try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":true}");
    try std.testing.expect(waitAtLeast(io, &rec.idle_count, 1, 2000));

    const voiced = ws_test.makeVoicedBytes();
    const quiet = ws_test.makeQuietBytes();
    rec.t0_ns = std.Io.Clock.awake.now(io).nanoseconds;
    for (0..16) |_| try ws.sendBinary(&voiced);
    for (0..24) |_| try ws.sendBinary(&quiet);

    // Wait until ALL 10 s (480,000 bytes) of audio have ALREADY been sent.
    try std.testing.expect(waitAtLeast(io, &rec.pcm_bytes, 480_000, 3000));
    try std.testing.expect(rec.saw_speaking.load(.acquire));
    try std.testing.expect(!rec.saw_idle_after_speaking.load(.acquire));

    // Advance playback to 3,000 ms, then say "ok" backchannel (barge_in = 0.85 -> MUST NOT cut!).
    var ms: u64 = 500;
    while (ms <= 3_000) : (ms += 500) {
        io.sleep(.fromMilliseconds(500), .awake) catch break;
        var pbuf: [64]u8 = undefined;
        const msg = try std.mem.print(&pbuf, "{{\"type\":\"played\",\"ms\":{d}}}", .{ms});
        try ws.sendText(msg);
    }
    for (0..15) |_| try ws.sendBinary(&voiced);
    for (0..12) |_| try ws.sendBinary(&quiet);
    try io.sleep(.fromMilliseconds(200), .awake);
    mock_audio.mu.lockUncancelable(io);
    const bc_calls = mock_audio.barge_calls;
    mock_audio.mu.unlock(io);
    try std.testing.expectEqual(@as(usize, 1), bc_calls);
    try std.testing.expect(!rec.saw_cut.load(.acquire));
    try std.testing.expect(!rec.saw_idle_after_speaking.load(.acquire));

    // Advance playback to 6,000 ms, then interrupt for real (barge_in = 0.10 -> CUT at 6 s!).
    ms = 3_500;
    while (ms <= 6_000) : (ms += 500) {
        io.sleep(.fromMilliseconds(500), .awake) catch break;
        var pbuf: [64]u8 = undefined;
        const msg = try std.mem.print(&pbuf, "{{\"type\":\"played\",\"ms\":{d}}}", .{ms});
        try ws.sendText(msg);
    }
    try std.testing.expect(!rec.saw_idle_after_speaking.load(.acquire));

    for (0..18) |_| try ws.sendBinary(&voiced);
    for (0..12) |_| try ws.sendBinary(&quiet);
    try std.testing.expect(waitBool(io, &rec.saw_cut, 1500));

    // Stop cleanly and verify `heard_bytes` in the session store matches 6 s (~60% of `single_chunk_reply`).
    try ws.sendText("{\"type\":\"stop\"}");
    try io.sleep(.fromMilliseconds(80), .awake);

    var lin = try d.engine.store.linearizeHead(sid);
    defer lin.deinit();
    var found_hb: ?usize = null;
    for (lin.nodes) |node| {
        if (node.kind == .assistant) {
            if (node.heard_bytes) |hb| found_hb = hb;
        }
    }
    try std.testing.expect(found_hb != null);
    const expected_6s = (single_chunk_reply.len * 6) / 10;
    const hb = found_hb.?;
    try std.testing.expect(hb + 2 >= expected_6s and hb <= expected_6s + 2);
}

fn runScenarioNoPlayedTimeout(io: std.Io, gpa: Allocator, d_port: u16, sid: []const u8, out: *ScenarioResult) void {
    scenarioNoPlayedTimeoutImpl(io, gpa, d_port, sid) catch |err| {
        out.err = err;
    };
}

fn scenarioNoPlayedTimeoutImpl(io: std.Io, gpa: Allocator, d_port: u16, sid: []const u8) !void {
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);

    var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    var rec: WsRecorder = .{ .gpa = gpa, .io = io, .ws = &ws };
    const rth = try std.Thread.spawn(.{}, WsRecorder.run, .{&rec});
    defer stopRecorder(&ws, rth);

    try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false}");
    try std.testing.expect(waitAtLeast(io, &rec.idle_count, 1, 2000));

    const voiced = ws_test.makeVoicedBytes();
    rec.t0_ns = std.Io.Clock.awake.now(io).nanoseconds;
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..15) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");

    // 500 ms audio arrives at once; client NEVER sends `played` -> waits ~500 + 1500 = 2000 ms, then `idle`.
    try std.testing.expect(waitAtLeast(io, &rec.pcm_bytes, 24_000, 3000));
    try io.sleep(.fromMilliseconds(1000), .awake);
    try std.testing.expect(!rec.saw_idle_after_speaking.load(.acquire));

    try std.testing.expect(waitBool(io, &rec.saw_idle_after_speaking, 2500));
    try std.testing.expect(rec.idle_after_speaking_ms.load(.acquire) >= 1_700);
}

test "#80: voice WS stays speaking for 10s real-time playback, supports 6s post-send interrupt + heard_bytes, and auto-idles without played" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir_10s = try gpa.print(".zig-cache/tmp/{s}/sessions10s", .{tmp.sub_path});
    defer gpa.free(sess_dir_10s);
    const sess_dir_500ms = try gpa.print(".zig-cache/tmp/{s}/sessions500ms", .{tmp.sub_path});
    defer gpa.free(sess_dir_500ms);

    // Daemon A: 10 s TTS bursts (hosts Scenario 1 = 10s playback & Scenario 2 = 6s interrupt concurrently).
    var mock_10s = try ws_test.MockNeutrinoAudio.start(io);
    mock_10s.models_cold = false;
    mock_10s.tts_duration_ms = 10_000;
    const audio_10s_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_10s});
    defer mock_10s.stopAndDestroy(audio_10s_th);
    const url_10s = try gpa.print("http://127.0.0.1:{d}", .{mock_10s.port()});
    defer gpa.free(url_10s);

    var llm_10s: llm.MockClient = .{
        .replies = &.{
            .{ .content = single_chunk_reply },
            .{ .content = single_chunk_reply },
        },
    };
    var d10 = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir_10s,
        .neutrino_url = url_10s,
        .llm_override = llm_10s.client(),
        .auto_title = false,
    });
    const d10_port = d10.server.socket.address.getPort();
    const d10_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d10});
    defer {
        d10.requestStop();
        d10_th.join();
        d10.deinit();
    }

    // Daemon B: 500 ms TTS bursts (hosts Scenario 3 = client never sends `played`).
    var mock_500 = try ws_test.MockNeutrinoAudio.start(io);
    mock_500.models_cold = false;
    mock_500.tts_duration_ms = 500;
    const audio_500_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_500});
    defer mock_500.stopAndDestroy(audio_500_th);
    const url_500 = try gpa.print("http://127.0.0.1:{d}", .{mock_500.port()});
    defer gpa.free(url_500);

    var llm_500: llm.MockClient = .{
        .replies = &.{.{ .content = single_chunk_reply }},
    };
    var d500 = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir_500ms,
        .neutrino_url = url_500,
        .llm_override = llm_500.client(),
        .auto_title = false,
    });
    const d500_port = d500.server.socket.address.getPort();
    const d500_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d500});
    defer {
        d500.requestStop();
        d500_th.join();
        d500.deinit();
    }

    const sid1 = try createSession(gpa, io, d10_port);
    defer gpa.free(sid1);
    const sid2 = try createSession(gpa, io, d10_port);
    defer gpa.free(sid2);
    const sid3 = try createSession(gpa, io, d500_port);
    defer gpa.free(sid3);

    var res1: ScenarioResult = .{};
    var res2: ScenarioResult = .{};
    var res3: ScenarioResult = .{};

    // Run all 3 wall-clock scenarios concurrently (~10.5 s total instead of ~19 s).
    const th1 = try std.Thread.spawn(.{}, runScenario10sPlayback, .{ io, gpa, d10_port, sid1, &res1 });
    const th2 = try std.Thread.spawn(.{}, runScenario6sInterrupt, .{ io, gpa, &d10, d10_port, sid2, mock_10s, &res2 });
    const th3 = try std.Thread.spawn(.{}, runScenarioNoPlayedTimeout, .{ io, gpa, d500_port, sid3, &res3 });
    th1.join();
    th2.join();
    th3.join();

    if (res1.err) |e| return e;
    if (res2.err) |e| return e;
    if (res3.err) |e| return e;
}
