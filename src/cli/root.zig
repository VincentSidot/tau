//! Stateless scriptable CLI client (`tau`) and `tau daemon` command dispatcher.
//! Never auto-starts the daemon: fails fast with a clear message if unreachable.

const std = @import("std");
const protocol = @import("protocol");
const daemon = @import("daemon");

const Allocator = std.mem.Allocator;

/// Parsed CLI subcommand and flags.
pub const Command = union(enum) {
    help,
    version,
    daemon: struct {
        socket: ?[]const u8 = null,
        listen: ?[]const u8 = null,
        neutrino_url: []const u8 = "http://127.0.0.1:8081",
    },
    health: struct {
        socket: ?[]const u8 = null,
        host: ?[]const u8 = null,
        json: bool = false,
    },
    tools: struct {
        socket: ?[]const u8 = null,
        host: ?[]const u8 = null,
        json: bool = false,
    },
};

/// Errors returned while parsing CLI arguments.
pub const ParseError = error{
    UnknownCommand,
    UnknownFlag,
    MissingValue,
};

/// Parses `argv` (excluding `argv[0]`) into a `Command`.
pub fn parseArgs(args: []const []const u8) ParseError!Command {
    if (args.len == 0) return .help;
    const sub = args[0];

    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        return .help;
    }
    if (std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "-V") or std.mem.eql(u8, sub, "version")) {
        return .version;
    }
    if (std.mem.eql(u8, sub, "daemon")) {
        var socket: ?[]const u8 = null;
        var listen: ?[]const u8 = null;
        var neutrino_url: []const u8 = "http://127.0.0.1:8081";
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const flag = args[i];
            if (std.mem.eql(u8, flag, "--socket")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                socket = args[i];
            } else if (std.mem.eql(u8, flag, "--listen")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                listen = args[i];
            } else if (std.mem.eql(u8, flag, "--neutrino")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                neutrino_url = args[i];
            } else if (std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h")) {
                return .help;
            } else {
                return error.UnknownFlag;
            }
        }
        return .{ .daemon = .{ .socket = socket, .listen = listen, .neutrino_url = neutrino_url } };
    }
    if (std.mem.eql(u8, sub, "health") or std.mem.eql(u8, sub, "tools")) {
        var socket: ?[]const u8 = null;
        var host: ?[]const u8 = null;
        var json = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const flag = args[i];
            if (std.mem.eql(u8, flag, "--socket")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                socket = args[i];
            } else if (std.mem.eql(u8, flag, "--host")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                host = args[i];
            } else if (std.mem.eql(u8, flag, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h")) {
                return .help;
            } else {
                return error.UnknownFlag;
            }
        }
        if (std.mem.eql(u8, sub, "health")) {
            return .{ .health = .{ .socket = socket, .host = host, .json = json } };
        }
        return .{ .tools = .{ .socket = socket, .host = host, .json = json } };
    }

    return error.UnknownCommand;
}

/// Runs the CLI command and returns a POSIX exit code (`0` OK, `1` runtime error, `2` usage error).
pub fn run(
    gpa: Allocator,
    io: std.Io,
    args: []const []const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    const cmd = parseArgs(args) catch |err| {
        writeStderr(io, switch (err) {
            error.UnknownCommand => "tau: unknown command (try: tau --help)\n",
            error.UnknownFlag => "tau: unknown flag (try: tau --help)\n",
            error.MissingValue => "tau: missing value for flag\n",
        });
        return 2;
    };

    switch (cmd) {
        .help => {
            writeStdout(io, usage_text);
            return 0;
        },
        .version => {
            var buf: [64]u8 = undefined;
            const line = std.mem.print(&buf, "tau {s}\n", .{protocol.version}) catch "tau\n";
            writeStdout(io, line);
            return 0;
        },
        .daemon => |cfg| return runDaemon(gpa, io, environ_map, cfg.socket, cfg.listen, cfg.neutrino_url),
        .health => |opt| return runGet(gpa, io, environ_map, opt.socket, opt.host, "/health", opt.json),
        .tools => |opt| return runGet(gpa, io, environ_map, opt.socket, opt.host, "/tools", opt.json),
    }
}

fn runDaemon(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    socket_opt: ?[]const u8,
    listen_opt: ?[]const u8,
    neutrino_url: []const u8,
) u8 {
    var owned_sock: ?[]u8 = null;
    defer if (owned_sock) |p| gpa.free(p);

    const endpoint: protocol.Endpoint = if (listen_opt) |raw| blk: {
        const hp = protocol.parseHostPort(raw) catch {
            writeStderr(io, "tau: invalid --listen address (expected host:port)\n");
            return 2;
        };
        break :blk .{ .tcp = hp };
    } else blk: {
        const sock = socket_opt orelse (protocol.defaultSocketPath(gpa, environ_map) catch {
            writeStderr(io, "tau: out of memory\n");
            return 1;
        });
        if (socket_opt == null) owned_sock = @constCast(sock);
        break :blk .{ .unix = sock };
    };

    var d = daemon.Daemon.bind(gpa, io, .{
        .endpoint = endpoint,
        .neutrino_url = neutrino_url,
    }) catch |err| {
        const msg = switch (err) {
            error.AlreadyRunning => "tau: daemon is already running on this socket\n",
            error.SocketPathTooLong => "tau: Unix socket path exceeds 108 bytes\n",
            error.InvalidAddress => "tau: invalid listen IP address\n",
            error.CreateDirFailed => "tau: failed to create socket parent directory\n",
            error.BindFailed => "tau: failed to bind daemon listener\n",
            error.OutOfMemory => "tau: out of memory\n",
        };
        writeStderr(io, msg);
        return 1;
    };
    defer d.deinit();

    var msg_buf: [256]u8 = undefined;
    const banner = switch (endpoint) {
        .unix => |p| std.mem.print(&msg_buf, "tau daemon {s} listening on unix://{s} (neutrino={s})\n", .{
            protocol.version, p, neutrino_url,
        }) catch "tau daemon listening\n",
        .tcp => |hp| std.mem.print(&msg_buf, "tau daemon {s} listening on http://{s}:{d} (neutrino={s})\n", .{
            protocol.version, hp.host, hp.port, neutrino_url,
        }) catch "tau daemon listening\n",
    };
    writeStderr(io, banner);
    d.serveForever();
    return 0;
}

const HttpResponse = struct {
    status: u16,
    body: []u8,
};

const ClientError = error{
    OutOfMemory,
    InvalidAddress,
    SocketPathTooLong,
    DaemonNotRunning,
    IoFailed,
    MalformedResponse,
};

fn httpGet(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, path: []const u8) ClientError!HttpResponse {
    const stream = switch (endpoint) {
        .unix => |p| blk: {
            const ua = std.Io.net.UnixAddress.init(p) catch return error.SocketPathTooLong;
            break :blk ua.connect(io) catch |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => return error.DaemonNotRunning,
                else => return error.IoFailed,
            };
        },
        .tcp => |hp| blk: {
            const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidAddress;
            break :blk addr.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
                error.ConnectionRefused => return error.DaemonNotRunning,
                else => return error.IoFailed,
            };
        },
    };
    defer stream.close(io);

    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var req_buf: [512]u8 = undefined;
    const req_head = std.mem.print(
        &req_buf,
        "GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        .{path},
    ) catch return error.IoFailed;
    sw.interface.writeAll(req_head) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const raw = sr.interface.allocRemaining(gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.MalformedResponse;
    const head = raw[0..sep];
    const line_end = std.mem.find(u8, head, "\r\n") orelse head.len;
    const status_line = head[0..line_end];
    const sp1 = std.mem.findScalar(u8, status_line, ' ') orelse return error.MalformedResponse;
    const rest = status_line[sp1 + 1 ..];
    const sp2 = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
    const status = std.fmt.parseInt(u16, rest[0..sp2], 10) catch return error.MalformedResponse;

    const body_copy = gpa.dupe(u8, raw[sep + 4 ..]) catch return error.OutOfMemory;
    return .{ .status = status, .body = body_copy };
}

fn runGet(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    socket_opt: ?[]const u8,
    host_opt: ?[]const u8,
    path: []const u8,
    as_json: bool,
) u8 {
    var owned_sock: ?[]u8 = null;
    defer if (owned_sock) |p| gpa.free(p);

    const env_host = environ_map.get("TAU_HOST");
    const effective_host = host_opt orelse env_host;

    const endpoint: protocol.Endpoint = if (socket_opt) |s|
        .{ .unix = s }
    else if (effective_host) |raw_h| blk: {
        const hp = protocol.parseHostPort(raw_h) catch {
            writeStderr(io, "tau: invalid --host / TAU_HOST (expected host:port)\n");
            return 2;
        };
        break :blk .{ .tcp = hp };
    } else blk: {
        const sock = protocol.defaultSocketPath(gpa, environ_map) catch {
            writeStderr(io, "tau: out of memory\n");
            return 1;
        };
        owned_sock = sock;
        break :blk .{ .unix = sock };
    };

    const resp = httpGet(gpa, io, endpoint, path) catch |err| {
        const msg = switch (err) {
            error.DaemonNotRunning => "tau: daemon is not running (start with: tau daemon)\n",
            error.SocketPathTooLong => "tau: Unix socket path exceeds 108 bytes\n",
            error.InvalidAddress => "tau: invalid daemon host address\n",
            error.MalformedResponse => "tau: malformed HTTP response from daemon\n",
            error.IoFailed => "tau: communication error with daemon\n",
            error.OutOfMemory => "tau: out of memory\n",
        };
        writeStderr(io, msg);
        return 1;
    };
    defer gpa.free(resp.body);

    if (as_json or resp.status != 200) {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }

    if (std.mem.eql(u8, path, "/health")) {
        const parsed = std.json.parseFromSlice(protocol.HealthResponse, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            writeStdout(io, resp.body);
            writeStdout(io, "\n");
            return 0;
        };
        defer parsed.deinit();
        var buf: [256]u8 = undefined;
        const line = std.mem.print(&buf, "status={s} version={s} sessions={d} tools={d} neutrino={s}\n", .{
            parsed.value.status,
            parsed.value.version,
            parsed.value.sessions,
            parsed.value.tools,
            parsed.value.neutrino_url,
        }) catch "ok\n";
        writeStdout(io, line);
        return 0;
    }

    if (std.mem.eql(u8, path, "/tools")) {
        const parsed = std.json.parseFromSlice(protocol.ToolsResponse, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            writeStdout(io, resp.body);
            writeStdout(io, "\n");
            return 0;
        };
        defer parsed.deinit();
        var line_buf: [256]u8 = undefined;
        for (parsed.value.tools) |t| {
            const line = std.mem.print(&line_buf, "{s}\t[{s}]\t{s}\n", .{
                t.name, t.source, t.description,
            }) catch continue;
            writeStdout(io, line);
        }
        return 0;
    }

    writeStdout(io, resp.body);
    writeStdout(io, "\n");
    return 0;
}

fn writeStdout(io: std.Io, bytes: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

fn writeStderr(io: std.Io, bytes: []const u8) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

const usage_text =
    \\tau - minimal neutrino-first agent harness (single static binary)
    \\
    \\Usage:
    \\  tau daemon [--socket <path> | --listen <host:port>] [--neutrino <url>]
    \\  tau health [--socket <path> | --host <host:port>] [--json]
    \\  tau tools  [--socket <path> | --host <host:port>] [--json]
    \\  tau --version
    \\  tau --help
    \\
;

test "parseArgs parses daemon, health, tools, and errors" {
    const c1 = try parseArgs(&.{ "daemon", "--socket", "/tmp/t.sock", "--neutrino", "http://127.0.0.1:8089" });
    try std.testing.expectEqualStrings("/tmp/t.sock", c1.daemon.socket.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8089", c1.daemon.neutrino_url);

    const c2 = try parseArgs(&.{ "health", "--json", "--host", "127.0.0.1:7420" });
    try std.testing.expect(c2.health.json);
    try std.testing.expectEqualStrings("127.0.0.1:7420", c2.health.host.?);

    const c3 = try parseArgs(&.{"tools"});
    try std.testing.expect(!c3.tools.json);

    try std.testing.expectError(error.UnknownCommand, parseArgs(&.{"bogus"}));
    try std.testing.expectError(error.MissingValue, parseArgs(&.{ "health", "--socket" }));
}
