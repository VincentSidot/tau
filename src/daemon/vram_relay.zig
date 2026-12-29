//! Background SSE subscriber to Neutrino's `GET /v1/vram/events` (`#64`),
//! relaying upstream VRAM state changes to `tau`'s `/events` hub as `vram_changed`.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const notify_mod = @import("notify.zig");

const log = std.log.scoped(.daemon);
const Allocator = std.mem.Allocator;

/// Outcome of one upstream `/v1/vram/events` connection attempt.
pub const AttemptResult = enum {
    /// Stream ended cleanly or after relaying events; reconnect shortly.
    stream_ended,
    /// Upstream returned 404/405/501 (older Neutrino without `/v1/vram/events`); back off longer.
    unsupported,
    /// Connection or I/O error; retry with bounded backoff.
    io_error,
};

/// Single-thread SSE relay owned by `Daemon`. Starts when the daemon begins
/// serving and stops immediately on `stop()` without blocking teardown.
pub const VramRelay = struct {
    gpa: Allocator,
    io: std.Io,
    neutrino_url: []const u8,
    notify: *notify_mod.NotificationManager,
    /// Optional hook fired whenever the upstream `/v1/vram/events` stream drops (Neutrino restart, `#125`).
    on_disconnect_ctx: ?*anyopaque = null,
    onDisconnectFn: ?*const fn (ctx: *anyopaque) void = null,
    stop_flag: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    active_fd: ?std.posix.fd_t = null,
    thread: ?std.Thread = null,

    /// Starts the relay thread once (idempotent).
    pub fn start(self: *VramRelay) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.thread != null or self.stop_flag.load(.acquire)) return;
        self.thread = std.Thread.spawn(.{}, runLoop, .{self}) catch |err| {
            log.debug("vram_relay thread spawn skipped: {t}", .{err});
            return;
        };
    }

    /// Signals stop, shuts down any active socket, wakes backoff wait, and joins the thread.
    pub fn stop(self: *VramRelay) void {
        self.stop_flag.store(true, .release);
        self.mu.lockUncancelable(self.io);
        if (self.active_fd) |fd| shutdownFd(fd);
        const th = self.thread;
        self.thread = null;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        if (th) |t| t.join();
    }

    fn runLoop(self: *VramRelay) void {
        var backoff_ms: u32 = 250;
        while (!self.stop_flag.load(.acquire)) {
            const res = runOnceWithFd(self.gpa, self.io, self.neutrino_url, self.notify, &self.stop_flag, self);
            if (self.stop_flag.load(.acquire)) break;
            if (res == .stream_ended or res == .io_error) {
                if (self.onDisconnectFn) |cb| {
                    if (self.on_disconnect_ctx) |ctx| cb(ctx);
                }
            }
            const wait_ms: u32 = switch (res) {
                .stream_ended => blk: {
                    backoff_ms = 250;
                    break :blk 500;
                },
                .unsupported => 30_000,
                .io_error => blk: {
                    const cur = backoff_ms;
                    backoff_ms = @min(backoff_ms * 2, 5_000);
                    break :blk cur;
                },
            };
            self.waitInterruptible(wait_ms);
        }
    }

    fn waitInterruptible(self: *VramRelay, ms: u32) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.stop_flag.load(.acquire)) return;
        self.cond.waitTimeout(self.io, &self.mu, .{
            .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake },
        }) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
    }

    fn setFd(self: *VramRelay, fd: ?std.posix.fd_t) void {
        self.mu.lockUncancelable(self.io);
        self.active_fd = fd;
        if (fd != null and self.stop_flag.load(.acquire)) shutdownFd(fd.?);
        self.mu.unlock(self.io);
    }
};

/// Connects once to `<base_url>/v1/vram/events`, relaying every non-empty SSE `data:`
/// frame to `notify.emitVramChanged()` until EOF or `stop_flag` trips (`#64`).
pub fn runOnce(
    gpa: Allocator,
    io: std.Io,
    base_url: []const u8,
    notify: *notify_mod.NotificationManager,
    stop_flag: *const std.atomic.Value(bool),
) AttemptResult {
    return runOnceWithFd(gpa, io, base_url, notify, stop_flag, null);
}

fn runOnceWithFd(
    gpa: Allocator,
    io: std.Io,
    base_url: []const u8,
    notify: *notify_mod.NotificationManager,
    stop_flag: *const std.atomic.Value(bool),
    owner: ?*VramRelay,
) AttemptResult {
    const hp = protocol.parseHostPort(base_url) catch return .io_error;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return .io_error;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return .io_error;
    defer {
        if (owner) |o| o.setFd(null);
        stream.close(io);
    }
    if (owner) |o| o.setFd(stream.socket.handle);

    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.print(
        "GET /v1/vram/events HTTP/1.1\r\nHost: {s}:{d}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
        .{ hp.host, hp.port },
    ) catch return .io_error;
    sw.interface.flush() catch return .io_error;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const status_line = protocol.wire.readLineAlloc(gpa, &sr.interface) catch return .io_error;
    defer gpa.free(status_line);
    const status = protocol.wire.parseHttpStatus(status_line) orelse return .io_error;
    if (status == 404 or status == 405 or status == 501) return .unsupported;
    if (status < 200 or status >= 300) return .io_error;

    while (!stop_flag.load(.acquire)) {
        const hline = protocol.wire.readLineAlloc(gpa, &sr.interface) catch return .io_error;
        defer gpa.free(hline);
        if (hline.len == 0) break;
    }

    while (!stop_flag.load(.acquire)) {
        const line = protocol.wire.readLineAlloc(gpa, &sr.interface) catch break;
        defer gpa.free(line);
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0) continue;
        notify.emitVramChanged();
    }
    return .stream_ended;
}

fn shutdownFd(fd: std.posix.fd_t) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.shutdown(fd, std.posix.SHUT.RDWR);
    }
}

test "VramRelay relays upstream /v1/vram/events SSE frames into NotificationManager (#64)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const port = up_srv.socket.address.getPort();

    const MockSrv = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(self: @This()) void {
            const s = self.srv.accept(self.io) catch return;
            defer s.close(self.io);
            var rbuf: [512]u8 = undefined;
            var sr = s.reader(self.io, &rbuf);
            var lbuf: [256]u8 = undefined;
            while (true) {
                const l = protocol.wire.readLineBuf(&sr.interface, &lbuf) catch return;
                if (l.len == 0) break;
            }
            var wbuf: [512]u8 = undefined;
            var sw = s.writer(self.io, &wbuf);
            sw.interface.writeAll(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                    ": ping\n\n" ++
                    "data: {\"used_mib\":12000}\n\n" ++
                    "data: {\"used_mib\":18000}\n\n",
            ) catch return;
            sw.interface.flush() catch return;
        }
    };
    const th = try std.Thread.spawn(.{}, MockSrv.run, .{MockSrv{ .srv = &up_srv, .io = io }});
    var joined = false;
    defer if (!joined) th.join();

    var mgr = notify_mod.NotificationManager.init(gpa, io);
    defer mgr.deinit();
    var stop_flag = std.atomic.Value(bool).init(false);
    const url = try gpa.print("http://127.0.0.1:{d}", .{port});
    defer gpa.free(url);

    const res = runOnce(gpa, io, url, &mgr, &stop_flag);
    th.join();
    joined = true;

    try std.testing.expectEqual(AttemptResult.stream_ended, res);
    var resync = false;
    var last: u64 = 0;
    const frames = try mgr.collectReplay(gpa, 0, false, &resync, &last);
    defer {
        for (frames) |f| gpa.free(f.json);
        gpa.free(frames);
    }
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expect(std.mem.find(u8, frames[0].json, "\"type\":\"vram_changed\"") != null);
    try std.testing.expect(std.mem.find(u8, frames[1].json, "\"type\":\"vram_changed\"") != null);
}
