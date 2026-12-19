//! Lock-free `GET /v1/metrics` live prefill poller and best-effort `POST /v1/cancel`
//! client for `neutrino-serve`.
//!
//! Zero overhead on the hot path: `PrefillPoller` is only spawned while an active
//! `POST /v1/chat/completions` call is awaiting its first SSE token, and stops
//! immediately as soon as the first delta arrives or the call finishes/cancels.

const std = @import("std");
const protocol = @import("protocol");
const sse = @import("sse.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.llm);

/// Default short HTTP timeout (`<= 500 ms`) for live metrics polls and best-effort cancel.
pub const default_timeout_ms: u32 = 450;

/// Interval between live prefill polls (`400–500 ms`).
pub const poll_interval_ms: u32 = 450;

/// Initial grace window before the first `/v1/metrics` poll so sub-200 ms KV-hit
/// turns incur zero extra HTTP requests.
pub const initial_grace_ms: u32 = 200;

/// Sleep granularity while waiting between polls so `stopAndJoin()` and cancel
/// wake up in `<= 50 ms`.
const wake_slice_ms: u32 = 50;

const LiveFieldJson = struct {
    phase: []const u8 = "idle",
    prefill_done: u64 = 0,
    prefill_total: u64 = 0,
    cached_tokens: u64 = 0,
    decode_tokens: u64 = 0,
    elapsed_ms: u64 = 0,
    live_tps: f64 = 0.0,
};

const MetricsEnvelopeJson = struct {
    live: ?LiveFieldJson = null,
};

/// Parses the optional `"live"` object from a `GET /v1/metrics` JSON body.
/// Returns `null` when `"live"` is absent or JSON is malformed (full backward
/// compatibility with OpenAI servers and older `neutrino-serve` versions).
pub fn parseLiveMetrics(gpa: Allocator, json_body: []const u8) ?protocol.LiveProgress {
    const trimmed = std.mem.trim(u8, json_body, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return null;

    var stack_buf: [2048]u8 = undefined;
    var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, gpa);
    const a = bfa.allocator();

    const parsed = std.json.parseFromSlice(MetricsEnvelopeJson, a, trimmed, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();

    const lv = parsed.value.live orelse return null;
    return .{
        .phase = protocol.LivePhase.parse(lv.phase),
        .prefill_done = lv.prefill_done,
        .prefill_total = lv.prefill_total,
        .cached_tokens = lv.cached_tokens,
        .decode_tokens = lv.decode_tokens,
        .elapsed_ms = lv.elapsed_ms,
        .live_tps = if (std.math.isFinite(lv.live_tps) and lv.live_tps >= 0.0) lv.live_tps else 0.0,
    };
}

/// Converts a clamped millisecond timeout (`50..5000 ms`) into a POSIX `timeval`
/// using explicit `u64` arithmetic so Zig's `@min` comptime narrowing cannot overflow.
pub fn timevalFromMs(timeout_ms: u32) std.posix.timeval {
    const clamped: u64 = @max(@as(u32, 50), @min(timeout_ms, @as(u32, 5000)));
    return .{
        .sec = @intCast(clamped / 1000),
        .usec = @intCast((clamped % 1000) * 1000),
    };
}

/// Applies `SO_RCVTIMEO` and `SO_SNDTIMEO` (in ms) to a TCP socket so control/poll
/// requests can never block longer than `timeout_ms`.
pub fn setSocketTimeout(fd: std.posix.fd_t, timeout_ms: u32) void {
    const tv = timevalFromMs(timeout_ms);
    const bytes = std.mem.asBytes(&tv);
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes) catch |err| {
        log.debug("setsockopt SO_RCVTIMEO skipped: {t}", .{err});
    };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes) catch |err| {
        log.debug("setsockopt SO_SNDTIMEO skipped: {t}", .{err});
    };
}

/// Performs a single bounded (`<= 500 ms`) `GET /v1/metrics` probe against `base_url`
/// and extracts the `"live"` progress object, returning `null` on any error or absence.
pub fn fetchLiveMetrics(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    timeout_ms: u32,
) ?protocol.LiveProgress {
    const hp = protocol.parseHostPort(base_url) catch return null;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return null;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return null;
    defer stream.close(io);
    setSocketTimeout(stream.socket.handle, timeout_ms);

    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [256]u8 = undefined;
    const hdr = std.mem.print(
        &hbuf,
        "GET /v1/metrics HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
        .{ hp.host, hp.port },
    ) catch return null;
    sw.interface.writeAll(hdr) catch return null;
    sw.interface.flush() catch return null;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const body = protocol.wire.readHttpBodyAlloc(gpa, &sr.interface, 64 * 1024) catch return null;
    defer gpa.free(body);
    return parseLiveMetrics(gpa, body);
}

/// Sends a best-effort `POST <base_url>/v1/cancel` (timeout `<= 500 ms`) to interrupt
/// an in-flight prefill or decode on `neutrino-serve`. Returns `true` on HTTP 2xx.
pub fn postCancelBestEffort(io: std.Io, base_url: []const u8, timeout_ms: u32) bool {
    return postCancelRequestBestEffort(io, base_url, null, timeout_ms);
}

/// Sends a best-effort `POST <base_url>/v1/cancel` targeting `request_id` when provided
/// (`{"request_id":"..."}`, `neutrino#141`), or `{}` for global cancel fallback.
pub fn postCancelRequestBestEffort(
    io: std.Io,
    base_url: []const u8,
    request_id: ?[]const u8,
    timeout_ms: u32,
) bool {
    const hp = protocol.parseHostPort(base_url) catch return false;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    setSocketTimeout(stream.socket.handle, timeout_ms);

    var body_buf: [256]u8 = undefined;
    const body: []const u8 = if (request_id) |rid| blk: {
        if (rid.len == 0 or rid.len > 160) break :blk "{}";
        break :blk std.mem.print(&body_buf, "{{\"request_id\":\"{s}\"}}", .{rid}) catch "{}";
    } else "{}";

    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [384]u8 = undefined;
    const hdr = std.mem.print(
        &hbuf,
        "POST /v1/cancel HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ hp.host, hp.port, body.len },
    ) catch return false;
    sw.interface.writeAll(hdr) catch return false;
    sw.interface.writeAll(body) catch return false;
    sw.interface.flush() catch return false;

    var rbuf: [512]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var line_buf: [128]u8 = undefined;
    const status_line = protocol.wire.readLineBuf(&sr.interface, &line_buf) catch return false;
    const st = protocol.wire.parseHttpStatus(status_line) orelse return false;
    return st >= 200 and st < 300;
}

/// Lightweight per-request prefill progress poller and cancel watchdog.
/// Lives on the caller's stack inside `HttpClient.completeStream` and is ALWAYS
/// joined via `stopAndJoin()` before returning.
pub const PrefillPoller = struct {
    io: std.Io,
    gpa: Allocator,
    base_url: []const u8,
    stream_fd: std.posix.fd_t,
    request_id: ?[]const u8 = null,
    sink: ?sse.DeltaSink,
    cancel_flag: *const std.atomic.Value(bool),
    stop_flag: std.atomic.Value(bool) = .init(false),
    cancel_sent: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Starts the background poller thread (best-effort; no-op if thread spawn fails).
    pub fn start(self: *PrefillPoller) void {
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    /// Signals the poller to stop as soon as the first SSE delta arrives (non-blocking).
    pub fn markFirstToken(self: *PrefillPoller) void {
        self.stop_flag.store(true, .release);
    }

    /// Stops and joins the background poller thread cleanly (never leaks a thread).
    pub fn stopAndJoin(self: *PrefillPoller) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn run(self: *PrefillPoller) void {
        const want_progress = if (self.sink) |s| s.onProgressFn != null else false;
        var waited_ms: u32 = 0;
        var next_poll_ms: u32 = initial_grace_ms;

        while (!self.stop_flag.load(.acquire)) {
            if (self.cancel_flag.load(.acquire)) {
                if (!self.cancel_sent.swap(true, .acq_rel)) {
                    _ = postCancelRequestBestEffort(self.io, self.base_url, self.request_id, 500);
                    _ = std.posix.system.shutdown(self.stream_fd, std.posix.SHUT.RDWR);
                }
                return;
            }
            if (want_progress and waited_ms >= next_poll_ms) {
                next_poll_ms = waited_ms +| poll_interval_ms;
                if (fetchLiveMetrics(self.io, self.base_url, self.gpa, default_timeout_ms)) |live| {
                    if (self.stop_flag.load(.acquire) or self.cancel_flag.load(.acquire)) continue;
                    if (self.sink) |s| s.onProgress(live);
                    if (live.phase == .decoding) return;
                }
            }
            self.io.sleep(.fromMilliseconds(wake_slice_ms), .awake) catch return;
            waited_ms +|= wake_slice_ms;
        }
    }
};

test "parseLiveMetrics decodes full neutrino /v1/metrics live payload" {
    const gpa = std.testing.allocator;
    const body =
        \\{
        \\  "model": "nemochonk-nano-95b-a7b",
        \\  "vram_used_mib": 21711,
        \\  "live": {
        \\    "phase": "prefilling",
        \\    "prefill_done": 12288,
        \\    "prefill_total": 40419,
        \\    "cached_tokens": 938,
        \\    "decode_tokens": 0,
        \\    "elapsed_ms": 11200,
        \\    "live_tps": 1097.14
        \\  }
        \\}
    ;
    const lv = parseLiveMetrics(gpa, body).?;
    try std.testing.expectEqual(protocol.LivePhase.prefilling, lv.phase);
    try std.testing.expectEqual(@as(u64, 12288), lv.prefill_done);
    try std.testing.expectEqual(@as(u64, 40419), lv.prefill_total);
    try std.testing.expectEqual(@as(u64, 938), lv.cached_tokens);
    try std.testing.expectEqual(@as(u64, 0), lv.decode_tokens);
    try std.testing.expectEqual(@as(u64, 11200), lv.elapsed_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 1097.14), lv.live_tps, 0.01);
}

test "parseLiveMetrics tolerates absent live field, unknown phases, and non-neutrino JSON" {
    const gpa = std.testing.allocator;
    // Older neutrino / generic OpenAI metrics without "live".
    try std.testing.expect(parseLiveMetrics(gpa, "{\"model\":\"qwen\",\"active_slots\":1}") == null);
    // Explicit null live field.
    try std.testing.expect(parseLiveMetrics(gpa, "{\"live\":null}") == null);
    // Malformed / non-JSON response.
    try std.testing.expect(parseLiveMetrics(gpa, "not json at all") == null);
    try std.testing.expect(parseLiveMetrics(gpa, "") == null);

    // Indeterminate prefill (prefill_total == 0) + decoding + idle phases.
    const indet = parseLiveMetrics(gpa, "{\"live\":{\"phase\":\"prefilling\",\"prefill_total\":0,\"elapsed_ms\":400}}").?;
    try std.testing.expectEqual(protocol.LivePhase.prefilling, indet.phase);
    try std.testing.expectEqual(@as(u64, 0), indet.prefill_total);
    try std.testing.expectEqual(@as(u64, 400), indet.elapsed_ms);

    const dec = parseLiveMetrics(gpa, "{\"live\":{\"phase\":\"decoding\",\"decode_tokens\":42,\"live_tps\":58.5}}").?;
    try std.testing.expectEqual(protocol.LivePhase.decoding, dec.phase);
    try std.testing.expectEqual(@as(u64, 42), dec.decode_tokens);

    const unk = parseLiveMetrics(gpa, "{\"live\":{\"phase\":\"warming_up\"}}").?;
    try std.testing.expectEqual(protocol.LivePhase.idle, unk.phase);
}

test "timevalFromMs computes exact sec and usec without u13 overflow" {
    const t450 = timevalFromMs(450);
    try std.testing.expectEqual(@as(@TypeOf(t450.sec), 0), t450.sec);
    try std.testing.expectEqual(@as(@TypeOf(t450.usec), 450_000), t450.usec);

    const t1250 = timevalFromMs(1250);
    try std.testing.expectEqual(@as(@TypeOf(t1250.sec), 1), t1250.sec);
    try std.testing.expectEqual(@as(@TypeOf(t1250.usec), 250_000), t1250.usec);

    const tclamp = timevalFromMs(99_999);
    try std.testing.expectEqual(@as(@TypeOf(tclamp.sec), 5), tclamp.sec);
    try std.testing.expectEqual(@as(@TypeOf(tclamp.usec), 0), tclamp.usec);
}
