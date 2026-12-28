//! Minimal HTTP/1.1 JSON local IPC server over `$XDG_RUNTIME_DIR/tau-desktop.sock`
//! (`GET /health`, `POST /exec`, `POST /abort`). Serializes desktop execution via
//! mutex while allowing instant lock-free `/abort` kill-switch trips.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
const executor = @import("executor.zig");
const killswitch = @import("killswitch.zig");

const log = std.log.scoped(.desktop);
const Allocator = std.mem.Allocator;

/// Maximum incoming IPC HTTP request body (1 MiB).
const max_req_bytes: usize = 1 << 20;

/// Status callback provided by the server owner for `GET /health`.
pub const HealthProvider = struct {
    ctx: *anyopaque,
    fillFn: *const fn (ctx: *anyopaque, out: *protocol.desktop.HealthResponse) void,
};

/// Errors returned while starting or running the local IPC server.
pub const ServerError = error{
    SocketPathTooLong,
    ListenFailed,
    OutOfMemory,
};

/// Local Unix-socket IPC server exposing `tau-desktop` to `tau chat` and `tau-assistant`.
pub const IpcServer = struct {
    gpa: Allocator,
    io: std.Io,
    socket_path: []const u8,
    exec: *executor.Executor,
    ks: *killswitch.KillSwitch,
    health: HealthProvider,
    exec_mu: std.Io.Mutex = .init,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Binds `socket_path` (`0600` owner-only permissions) and serves requests until `stop()`.
    pub fn serve(self: *IpcServer) ServerError!void {
        // Remove stale socket file if present.
        std.Io.Dir.deleteFileAbsolute(self.io, self.socket_path) catch |err| {
            log.debug("stale socket cleanup skipped: {t}", .{err});
        };

        const ua = std.Io.net.UnixAddress.init(self.socket_path) catch return error.SocketPathTooLong;
        var server = ua.listen(self.io, .{}) catch return error.ListenFailed;
        defer {
            server.deinit(self.io);
            std.Io.Dir.deleteFileAbsolute(self.io, self.socket_path) catch |err| {
                log.debug("socket unlink on exit skipped: {t}", .{err});
            };
        }

        // Tighten socket permissions to 0600 (user-only).
        if (comptime builtin.os.tag == .linux) {
            if (self.socket_path.len < 255) {
                var zbuf: [256]u8 = undefined;
                @memcpy(zbuf[0..self.socket_path.len], self.socket_path);
                zbuf[self.socket_path.len] = 0;
                const zptr: [*:0]const u8 = @ptrCast(zbuf[0..self.socket_path.len]);
                _ = std.os.linux.chmod(zptr, 0o600);
            }
        }

        log.info("tau-desktop IPC listening on unix://{s}", .{self.socket_path});
        self.acceptLoop(&server);
    }

    /// Signals the accept loop to terminate cleanly.
    pub fn stop(self: *IpcServer) void {
        self.stop_flag.store(true, .release);
        self.ks.trip();
        // Wake blocked accept() by connecting once.
        if (std.Io.net.UnixAddress.init(self.socket_path)) |ua| {
            if (ua.connect(self.io)) |s| s.close(self.io) else |err| {
                log.debug("ipc stop wake connect skipped: {t}", .{err});
            }
        } else |err| {
            log.debug("ipc stop wake addr skipped: {t}", .{err});
        }
    }

    fn acceptLoop(self: *IpcServer, server: *std.Io.net.Server) void {
        while (!self.stop_flag.load(.acquire)) {
            const stream = server.accept(self.io) catch |err| {
                if (self.stop_flag.load(.acquire)) break;
                log.warn("ipc accept error: {t}", .{err});
                continue;
            };
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            // Spawn a short-lived detached worker per connection so `/abort` never waits behind `/exec`.
            const th = std.Thread.spawn(.{}, handleConnThread, .{ self, stream }) catch {
                // Fallback inline if thread spawn fails.
                self.handleConnection(stream);
                continue;
            };
            th.detach();
        }
    }

    fn handleConnThread(self: *IpcServer, stream: std.Io.net.Stream) void {
        self.handleConnection(stream);
    }

    fn handleConnection(self: *IpcServer, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var rbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);

        // Read HTTP headers + body based on Content-Length.
        var req_buf: std.ArrayList(u8) = .empty;
        var sep_opt: ?usize = null;
        var content_len: usize = 0;

        while (req_buf.items.len < max_req_bytes) {
            var tmp: [4096]u8 = undefined;
            var bufs = [_][]u8{&tmp};
            const n = sr.interface.readVec(&bufs) catch break;
            if (n == 0) break;
            req_buf.appendSlice(a, tmp[0..n]) catch return;
            if (sep_opt == null) {
                if (std.mem.find(u8, req_buf.items, "\r\n\r\n")) |sep| {
                    sep_opt = sep;
                    content_len = parseContentLength(req_buf.items[0..sep]);
                }
            }
            if (sep_opt) |sep| {
                if (req_buf.items.len >= sep + 4 + content_len) break;
            }
        }

        const sep = sep_opt orelse return;
        const head = req_buf.items[0..sep];
        const body_start = sep + 4;
        const body_end = @min(req_buf.items.len, body_start + content_len);
        const body = req_buf.items[body_start..body_end];

        const first_line_end = std.mem.find(u8, head, "\r\n") orelse head.len;
        const req_line = head[0..first_line_end];
        var parts = std.mem.splitScalar(u8, req_line, ' ');
        const method = parts.next() orelse return;
        const path = parts.next() orelse return;

        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/health")) {
            var hr: protocol.desktop.HealthResponse = .{};
            self.health.fillFn(self.health.ctx, &hr);
            const json = std.json.Stringify.valueAlloc(a, hr, .{}) catch return;
            writeHttpResponse(self.io, stream, 200, "OK", json);
            return;
        }

        if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/abort")) {
            self.ks.trip();
            writeHttpResponse(self.io, stream, 200, "OK", "{\"ok\":true,\"aborted\":true}");
            return;
        }

        if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/exec")) {
            self.exec_mu.lockUncancelable(self.io);
            var res = self.exec.execute(body) catch {
                self.exec_mu.unlock(self.io);
                writeHttpResponse(self.io, stream, 500, "Internal Server Error", "{\"output\":\"oom\",\"images\":[],\"exit_code\":1}");
                return;
            };
            self.exec_mu.unlock(self.io);
            defer res.deinit(self.gpa);

            const imgs_const = a.alloc([]const u8, res.images.len) catch return;
            for (res.images, 0..) |im, i| imgs_const[i] = im;
            const payload = std.json.Stringify.valueAlloc(a, protocol.desktop.ExecResponse{
                .output = res.output,
                .images = imgs_const,
                .exit_code = res.exit_code,
            }, .{}) catch return;
            writeHttpResponse(self.io, stream, 200, "OK", payload);
            return;
        }

        writeHttpResponse(self.io, stream, 404, "Not Found", "{\"error\":\"not_found\"}");
    }
};

fn parseContentLength(head: []const u8) usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(k, "Content-Length")) {
            const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
            return std.fmt.parseInt(usize, v, 10) catch 0;
        }
    }
    return 0;
}

fn writeHttpResponse(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, body: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [256]u8 = undefined;
    const hdr = std.mem.print(
        &hbuf,
        "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, reason, body.len },
    ) catch return;
    sw.interface.writeAll(hdr) catch return;
    sw.interface.writeAll(body) catch return;
    sw.interface.flush() catch return;
}

test "IpcServer handles /health, /exec, and /abort over a real Unix socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const dummy_backend = struct {
        fn capture(_: *anyopaque, a: Allocator) executor.BackendError!@import("image.zig").RgbFrame {
            const p = try a.alloc(u8, 8 * 8 * 3);
            @memset(p, 128);
            return .{ .width = 8, .height = 8, .pixels = p };
        }
        fn noopMove(_: *anyopaque, _: u32, _: u32) executor.BackendError!void {
            // Mock no-op.
        }
        fn noopBtn(_: *anyopaque, _: @import("wayland_client.zig").MouseButton, _: bool) executor.BackendError!void {
            // Mock no-op.
        }
        fn noopScroll(_: *anyopaque, _: i32, _: i32) executor.BackendError!void {
            // Mock no-op.
        }
        fn noopStr(_: *anyopaque, _: []const u8) executor.BackendError!void {
            // Mock no-op.
        }
        fn noopWins(_: *anyopaque, a: Allocator) executor.BackendError![]@import("hyprland.zig").WindowInfo {
            return a.alloc(@import("hyprland.zig").WindowInfo, 0);
        }
        fn noopActive(_: *anyopaque, _: Allocator) executor.BackendError!?@import("hyprland.zig").WindowInfo {
            return null;
        }
        fn noopBool(_: *anyopaque, _: []const u8) executor.BackendError!bool {
            return true;
        }
        fn mon(_: *anyopaque) []const u8 {
            return "TEST-1";
        }
        fn fillHealth(_: *anyopaque, out: *protocol.desktop.HealthResponse) void {
            out.* = .{ .ok = true, .mode = "live", .wayland_ok = true, .monitor = "TEST-1", .width = 8, .height = 8 };
        }
    };

    var dummy_ctx: u8 = 0;
    var ks: killswitch.KillSwitch = .{};
    var exec: executor.Executor = .{
        .gpa = gpa,
        .io = io,
        .mode = .live,
        .ks = &ks,
        .backend = .{
            .ctx = &dummy_ctx,
            .captureFn = dummy_backend.capture,
            .moveFn = dummy_backend.noopMove,
            .buttonFn = dummy_backend.noopBtn,
            .scrollFn = dummy_backend.noopScroll,
            .typeTextFn = dummy_backend.noopStr,
            .keyComboFn = dummy_backend.noopStr,
            .listWindowsFn = dummy_backend.noopWins,
            .activeWindowFn = dummy_backend.noopActive,
            .focusWindowFn = dummy_backend.noopBool,
            .launchAppFn = dummy_backend.noopBool,
            .monitorNameFn = dummy_backend.mon,
        },
    };
    defer exec.deinit();

    var sock_buf: [96]u8 = undefined;
    const ts = std.Io.Clock.awake.now(io).nanoseconds;
    const sock_path = try std.mem.print(&sock_buf, "/tmp/tau-desktop-test-{d}.sock", .{ts});

    var srv: IpcServer = .{
        .gpa = gpa,
        .io = io,
        .socket_path = sock_path,
        .exec = &exec,
        .ks = &ks,
        .health = .{ .ctx = &dummy_ctx, .fillFn = dummy_backend.fillHealth },
    };

    const th = try std.Thread.spawn(.{}, struct {
        fn run(s: *IpcServer) void {
            s.serve() catch {};
        }
    }.run, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    // Wait briefly for socket to be bound.
    const ep: protocol.Endpoint = .{ .unix = sock_path };
    var health_ok = false;
    for (0..30) |_| {
        if (http.requestJson(gpa, io, ep, "GET", "/health", null)) |*r_val| {
            var r = r_val.*;
            defer r.deinit(gpa);
            if (r.status == 200 and std.mem.find(u8, r.body, "TEST-1") != null) {
                health_ok = true;
                break;
            }
        } else |_| {
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
    try std.testing.expect(health_ok);

    var er = try http.requestJsonLimited(
        gpa,
        io,
        ep,
        "POST",
        "/exec",
        "{\"actions\":[{\"type\":\"screenshot\"}],\"settle_ms\":0}",
        16 << 20,
    );
    defer er.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), er.status);
    try std.testing.expect(std.mem.find(u8, er.body, "data:image/png;base64,") != null);

    var ar = try http.requestJson(gpa, io, ep, "POST", "/abort", "{}");
    defer ar.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), ar.status);
    try std.testing.expect(ks.isTripped());
}
