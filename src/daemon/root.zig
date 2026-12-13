//! Headless `tau daemon` HTTP/1.1 + SSE server over Unix domain socket or TCP.

const std = @import("std");
const protocol = @import("protocol");
const tools = @import("tools");
const core = @import("core");

const Allocator = std.mem.Allocator;

/// Configuration for running `tau daemon`.
pub const Config = struct {
    endpoint: protocol.Endpoint,
    neutrino_url: []const u8 = "http://127.0.0.1:8081",
};

/// Errors returned while starting or serving the daemon listener.
pub const Error = error{
    OutOfMemory,
    InvalidAddress,
    SocketPathTooLong,
    AlreadyRunning,
    BindFailed,
    CreateDirFailed,
};

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

/// Bound daemon listener, separated from `serveLoop` so tests can drive single
/// connections deterministically without blocking forever.
pub const Daemon = struct {
    gpa: Allocator,
    io: std.Io,
    config: Config,
    server: std.Io.net.Server,
    unix_path: ?[]u8 = null,
    engine: core.Engine = .{},

    /// Binds the configured Unix socket or TCP address and prepares the daemon.
    pub fn bind(gpa: Allocator, io: std.Io, config: Config) Error!Daemon {
        switch (config.endpoint) {
            .unix => |path| {
                const owned_path = gpa.dupe(u8, path) catch return error.OutOfMemory;
                errdefer gpa.free(owned_path);

                // Ensure parent directory exists for `$XDG_RUNTIME_DIR/tau/taud.sock`.
                if (std.Io.Dir.path.dirname(path)) |parent| {
                    if (parent.len > 0) {
                        std.Io.Dir.cwd().createDirPath(io, parent) catch return error.CreateDirFailed;
                    }
                }

                const ua = std.Io.net.UnixAddress.init(path) catch return error.SocketPathTooLong;

                // Refuse to clobber an actively listening daemon; remove stale socket file otherwise.
                if (ua.connect(io)) |probe| {
                    probe.close(io);
                    return error.AlreadyRunning;
                } else |_| {
                    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return error.BindFailed,
                    };
                }

                const srv = ua.listen(io, .{}) catch return error.BindFailed;
                return .{
                    .gpa = gpa,
                    .io = io,
                    .config = config,
                    .server = srv,
                    .unix_path = owned_path,
                };
            },
            .tcp => |hp| {
                const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidAddress;
                const srv = addr.listen(io, .{ .reuse_address = true }) catch return error.BindFailed;
                return .{
                    .gpa = gpa,
                    .io = io,
                    .config = config,
                    .server = srv,
                };
            },
        }
    }

    /// Closes the listener socket and removes the Unix socket file if owned.
    pub fn deinit(self: *Daemon) void {
        self.server.deinit(self.io);
        if (self.unix_path) |p| {
            std.Io.Dir.cwd().deleteFile(self.io, p) catch |err| {
                std.log.warn("failed to remove socket {s}: {t}", .{ p, err });
            };
            self.gpa.free(p);
            self.unix_path = null;
        }
    }

    /// Accepts and handles one client connection. Returns `false` if accept failed.
    pub fn serveOne(self: *Daemon) bool {
        const stream = self.server.accept(self.io) catch |err| {
            std.log.warn("accept error: {t}", .{err});
            return false;
        };
        defer stream.close(self.io);
        self.handleConnection(stream);
        return true;
    }

    /// Runs the blocking accept loop until interrupted.
    pub fn serveForever(self: *Daemon) void {
        while (self.serveOne()) {}
    }

    fn handleConnection(self: *Daemon, stream: std.Io.net.Stream) void {
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);

        var req = http_server.receiveHead() catch |err| {
            switch (err) {
                error.HttpConnectionClosing => {},
                else => std.log.warn("invalid HTTP head: {t}", .{err}),
            }
            return;
        };
        self.dispatch(&req) catch |err| {
            std.log.warn("request dispatch failed: {t}", .{err});
        };
    }

    fn dispatch(
        self: *Daemon,
        req: *std.http.Server.Request,
    ) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
        const raw_target = req.head.target;
        const path = if (std.mem.findScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;

        if (req.head.method == .GET and std.mem.eql(u8, path, "/health")) {
            const payload: protocol.HealthResponse = .{
                .status = "ok",
                .version = protocol.version,
                .neutrino_url = self.config.neutrino_url,
                .sessions = self.engine.sessionCount(),
                .tools = self.engine.toolCount(),
            };
            const body = try std.json.Stringify.valueAlloc(self.gpa, payload, .{});
            defer self.gpa.free(body);
            try req.respond(body, .{ .status = .ok, .extra_headers = &json_headers });
            return;
        }

        if (req.head.method == .GET and std.mem.eql(u8, path, "/tools")) {
            const payload: protocol.ToolsResponse = .{ .tools = &tools.core_tools };
            const body = try std.json.Stringify.valueAlloc(self.gpa, payload, .{});
            defer self.gpa.free(body);
            try req.respond(body, .{ .status = .ok, .extra_headers = &json_headers });
            return;
        }

        const err_payload: protocol.ErrorResponse = .{ .@"error" = "not found" };
        const body = try std.json.Stringify.valueAlloc(self.gpa, err_payload, .{});
        defer self.gpa.free(body);
        try req.respond(body, .{ .status = .not_found, .extra_headers = &json_headers });
    }
};

test "daemon serves GET /health over Unix domain socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sock_path = "/tmp/tau-m0-unit-test.sock";

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .neutrino_url = "http://127.0.0.1:8081",
    });
    defer d.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne();
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const stream = try ua.connect(io);
    defer stream.close(io);

    var wbuf: [512]u8 = undefined;
    var rbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    try sw.interface.flush();

    var sr = stream.reader(io, &rbuf);
    const raw = try sr.interface.allocRemaining(gpa, .limited(64 * 1024));
    defer gpa.free(raw);

    srv_thread.join();

    const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
    const body = raw[sep + 4 ..];
    const parsed = try std.json.parseFromSlice(protocol.HealthResponse, gpa, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ok", parsed.value.status);
    try std.testing.expectEqualStrings(protocol.version, parsed.value.version);
    try std.testing.expectEqual(@as(u32, 4), parsed.value.tools);
}
