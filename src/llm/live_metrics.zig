//! Best-effort `POST /v1/cancel` client, socket timeouts, and lightweight
//! per-request cancel watchdog for `neutrino-serve` (`#100`).
//!
//! Global `/v1/metrics` polling (`PrefillPoller`) was removed in `#100` in favor
//! of per-request progress streamed directly inside `/v1/chat/completions` SSE
//! (`"stream_options": {"include_progress": true}`, `neutrino#188`).

const std = @import("std");
const protocol = @import("protocol");

const log = std.log.scoped(.llm);

/// Default short HTTP timeout (`<= 500 ms`) for best-effort cancel requests.
pub const default_timeout_ms: u32 = 450;

/// Sleep granularity while watching `cancel_flag` so cancel wakes in `<= 50 ms`.
const wake_slice_ms: u32 = 50;

/// Converts a clamped millisecond timeout (`50..5000 ms`) into a POSIX `timeval`
/// using explicit `u64` arithmetic so Zig's `@min` comptime narrowing cannot overflow.
pub fn timevalFromMs(timeout_ms: u32) std.posix.timeval {
    const clamped: u64 = @max(@as(u32, 50), @min(timeout_ms, @as(u32, 5000)));
    return .{
        .sec = @intCast(clamped / 1000),
        .usec = @intCast((clamped % 1000) * 1000),
    };
}

/// Applies `SO_RCVTIMEO` and `SO_SNDTIMEO` (in ms) to a TCP socket so control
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

/// Lightweight per-request cancel watchdog that interrupts an in-flight upstream
/// HTTP stream immediately when `cancel_flag` turns true (zero `/v1/metrics` polling, `#100`).
/// Lives on the caller's stack inside `HttpClient.completeStream` and is ALWAYS
/// joined via `stopAndJoin()` before returning.
pub const CancelWatchdog = struct {
    io: std.Io,
    base_url: []const u8,
    stream_fd: std.posix.fd_t,
    request_id: ?[]const u8 = null,
    cancel_flag: *const std.atomic.Value(bool),
    stop_flag: std.atomic.Value(bool) = .init(false),
    cancel_sent: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Starts the background cancel watchdog thread (best-effort; no-op if spawn fails).
    pub fn start(self: *CancelWatchdog) void {
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    /// Stops and joins the watchdog thread cleanly (never leaks a thread).
    pub fn stopAndJoin(self: *CancelWatchdog) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn run(self: *CancelWatchdog) void {
        while (!self.stop_flag.load(.acquire)) {
            if (self.cancel_flag.load(.acquire)) {
                if (!self.cancel_sent.swap(true, .acq_rel)) {
                    _ = postCancelRequestBestEffort(self.io, self.base_url, self.request_id, 500);
                    _ = std.posix.system.shutdown(self.stream_fd, std.posix.SHUT.RDWR);
                }
                return;
            }
            self.io.sleep(.fromMilliseconds(wake_slice_ms), .awake) catch return;
        }
    }
};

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
