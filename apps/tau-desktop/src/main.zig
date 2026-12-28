//! Standalone `tau-desktop` client-side Computer Use service & CLI (`#41`).
//! Runs on the user's Linux Wayland/Hyprland PC and serves `tau chat` and
//! `tau-assistant` over `$XDG_RUNTIME_DIR/tau-desktop.sock` while keeping
//! `tau daemon` 100% headless and remote-ready.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");

const log = std.log.scoped(.desktop);

/// Pure-Zig Wayland binary wire framing & `memfd_create`/`SCM_RIGHTS` transport.
pub const wayland_wire = @import("wayland_wire.zig");
/// Image conversion, SIMD RGBA diff, zoom crop, and zlib PNG encoding.
pub const image = @import("image.zig");
/// Self-contained XKB keymap & UTF-8 / shortcut combo resolver.
pub const keymap = @import("keymap.zig");
/// Pure-Zig Wayland capture & virtual input client.
pub const wayland_client = @import("wayland_client.zig");
/// Direct Hyprland Unix-socket IPC client.
pub const hyprland = @import("hyprland.zig");
/// Hardware `evdev` + software instant kill-switch.
pub const killswitch = @import("killswitch.zig");
/// Batched `desktop` tool executor (`[0, 1000]` coords, settle, SIMD diff, loop guard).
pub const executor = @import("executor.zig");
/// Live Wayland + Hyprland `executor.Backend` implementation.
pub const live_backend = @import("live_backend.zig");
/// Local Unix-socket HTTP/1.1 IPC server (`GET /health`, `POST /exec`, `POST /abort`).
pub const ipc_server = @import("ipc_server.zig");

const Allocator = std.mem.Allocator;

/// Logging options scoped for `tau-desktop`.
pub const std_options: std.Options = .{
    .log_level = .info,
};

const SubCommand = enum {
    help,
    serve,
    status,
    exec,
    abort,
    probe,
};

const ParsedArgs = struct {
    cmd: SubCommand = .serve,
    socket: ?[]const u8 = null,
    mode: protocol.desktop.DesktopMode = .live,
    exec_json: ?[]const u8 = null,
    oneshot: bool = false,
};

/// Entry point for the standalone `tau-desktop` binary.
pub fn main(init: std.process.Init) u8 {
    const gpa = init.gpa;
    const io = init.io;

    const raw_args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    const opts = parseArgs(raw_args[1..]) catch {
        printHelp(io);
        return 2;
    };
    if (opts.cmd == .help) {
        printHelp(io);
        return 0;
    }

    const sock_owned = if (opts.socket) |s|
        gpa.dupe(u8, s) catch return 1
    else
        protocol.desktop.defaultSocketPathAlloc(gpa, init.environ_map) catch return 1;
    defer gpa.free(sock_owned);

    return switch (opts.cmd) {
        .help => 0,
        .probe => runProbe(gpa, io, init.environ_map),
        .status => runStatus(gpa, io, sock_owned),
        .abort => runAbort(gpa, io, sock_owned),
        .exec => runExec(gpa, io, init.environ_map, sock_owned, opts.exec_json orelse "{\"actions\":[{\"type\":\"screenshot\"}]}", opts.oneshot),
        .serve => runServe(gpa, io, init.environ_map, sock_owned, opts.mode),
    };
}

fn parseArgs(args: []const []const u8) error{InvalidArgs}!ParsedArgs {
    var out: ParsedArgs = .{};
    if (args.len == 0) return out;

    var i: usize = 0;
    const first = args[0];
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "help")) {
        out.cmd = .help;
        return out;
    } else if (std.mem.eql(u8, first, "serve")) {
        out.cmd = .serve;
        i = 1;
    } else if (std.mem.eql(u8, first, "status")) {
        out.cmd = .status;
        i = 1;
    } else if (std.mem.eql(u8, first, "exec")) {
        out.cmd = .exec;
        i = 1;
    } else if (std.mem.eql(u8, first, "abort")) {
        out.cmd = .abort;
        i = 1;
    } else if (std.mem.eql(u8, first, "probe")) {
        out.cmd = .probe;
        i = 1;
    }

    while (i < args.len) : (i += 1) {
        const f = args[i];
        if (std.mem.eql(u8, f, "--socket") or std.mem.eql(u8, f, "-s")) {
            i += 1;
            if (i >= args.len) return error.InvalidArgs;
            out.socket = args[i];
        } else if (std.mem.eql(u8, f, "--mode") or std.mem.eql(u8, f, "-m")) {
            i += 1;
            if (i >= args.len) return error.InvalidArgs;
            out.mode = protocol.desktop.DesktopMode.parse(args[i]) orelse return error.InvalidArgs;
        } else if (std.mem.eql(u8, f, "--oneshot")) {
            out.oneshot = true;
        } else if (std.mem.eql(u8, f, "-h") or std.mem.eql(u8, f, "--help")) {
            out.cmd = .help;
            return out;
        } else if (out.cmd == .exec and out.exec_json == null and f.len > 0 and f[0] != '-') {
            out.exec_json = f;
        } else {
            return error.InvalidArgs;
        }
    }
    return out;
}

fn runServe(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sock_path: []const u8,
    mode: protocol.desktop.DesktopMode,
) u8 {
    var live = live_backend.LiveBackend.init(gpa, io, environ_map) catch return 1;
    defer live.deinit();

    var ks: killswitch.KillSwitch = .{};
    ks.start();
    defer ks.deinit();

    var exec: executor.Executor = .{
        .gpa = gpa,
        .io = io,
        .mode = mode,
        .backend = live.backend(),
        .ks = &ks,
    };
    defer exec.deinit();

    const HealthCtx = struct {
        live: *live_backend.LiveBackend,
        ks: *const killswitch.KillSwitch,
        mode: protocol.desktop.DesktopMode,

        fn fill(raw: *anyopaque, out: *protocol.desktop.HealthResponse) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.live.refreshMonitor();
            const wl_ok = self.live.isWaylandConnected();
            out.* = .{
                .ok = wl_ok,
                .mode = @tagName(self.mode),
                .wayland_ok = wl_ok,
                .hyprland_ok = self.live.isHyprlandReachable(),
                .killswitch = @tagName(self.ks.mode),
                .monitor = self.live.monitorSlice(),
                .width = self.live.last_width,
                .height = self.live.last_height,
            };
        }
    };
    var hctx: HealthCtx = .{ .live = &live, .ks = &ks, .mode = mode };

    var srv: ipc_server.IpcServer = .{
        .gpa = gpa,
        .io = io,
        .socket_path = sock_path,
        .exec = &exec,
        .ks = &ks,
        .health = .{ .ctx = &hctx, .fillFn = HealthCtx.fill },
    };

    srv.serve() catch {
        writeStderr(io, "tau-desktop: failed to listen on IPC socket\n");
        return 1;
    };
    return 0;
}

fn runStatus(gpa: Allocator, io: std.Io, sock_path: []const u8) u8 {
    var resp = http.requestJson(gpa, io, .{ .unix = sock_path }, "GET", "/health", null) catch {
        writeStderr(io, "tau-desktop: not running on ");
        writeStderr(io, sock_path);
        writeStderr(io, "\n");
        return 1;
    };
    defer resp.deinit(gpa);
    writeStdout(io, resp.body);
    writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runAbort(gpa: Allocator, io: std.Io, sock_path: []const u8) u8 {
    var resp = http.requestJson(gpa, io, .{ .unix = sock_path }, "POST", "/abort", "{}") catch {
        writeStderr(io, "tau-desktop: abort failed (daemon not running)\n");
        return 1;
    };
    defer resp.deinit(gpa);
    writeStdout(io, resp.body);
    writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runExec(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sock_path: []const u8,
    args_json: []const u8,
    oneshot: bool,
) u8 {
    if (!oneshot) {
        if (http.requestJsonLimited(gpa, io, .{ .unix = sock_path }, "POST", "/exec", args_json, 32 << 20)) |*r_val| {
            var r = r_val.*;
            defer r.deinit(gpa);
            writeStdout(io, r.body);
            writeStdout(io, "\n");
            return if (r.status == 200) 0 else 1;
        } else |err| {
            log.debug("tau-desktop IPC not reachable ({t}); running one-shot", .{err});
        }
    }

    // Direct one-shot execution without background IPC daemon.
    var live = live_backend.LiveBackend.init(gpa, io, environ_map) catch return 1;
    defer live.deinit();
    var ks: killswitch.KillSwitch = .{};
    var exec: executor.Executor = .{
        .gpa = gpa,
        .io = io,
        .mode = .live,
        .backend = live.backend(),
        .ks = &ks,
    };
    defer exec.deinit();
    var res = exec.execute(args_json) catch return 1;
    defer res.deinit(gpa);
    writeStdout(io, res.output);
    writeStdout(io, "\n");
    if (res.images.len > 0) {
        var buf: [96]u8 = undefined;
        const note = std.mem.print(&buf, "(captured {d} PNG data URI, {d} bytes)\n", .{ res.images.len, res.images[0].len }) catch "";
        writeStderr(io, note);
    }
    return if (res.exit_code == 0) 0 else 1;
}

fn runProbe(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map) u8 {
    var live = live_backend.LiveBackend.init(gpa, io, environ_map) catch return 1;
    defer live.deinit();

    var ks: killswitch.KillSwitch = .{};
    ks.start();
    defer ks.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    out.print(gpa, "wayland_socket: {s}\nwayland_connected: {}\n", .{
        live.wl_socket_path,
        live.isWaylandConnected(),
    }) catch return 1;
    if (live.wl) |*w| {
        const c = w.capabilities();
        out.print(
            gpa,
            "protocols: shm={} seat={} ext_capture={} wlr_screencopy={} virtual_pointer={} virtual_keyboard={} outputs={d}\n",
            .{ c.has_shm, c.has_seat, c.has_ext_capture, c.has_wlr_screencopy, c.has_virtual_pointer, c.has_virtual_keyboard, c.output_count },
        ) catch return 1;
        for (w.outputs.items) |o| {
            out.print(gpa, "  output: name={s} phys={d}x{d} logical={d}x{d} scale={d}\n", .{
                o.nameSlice(), o.width, o.height, o.logical_width, o.logical_height, o.scale,
            }) catch return 1;
        }
    }
    out.print(gpa, "hyprland_ok: {}\nactive_monitor: {s}\nkillswitch: {s}\n", .{
        live.isHyprlandReachable(),
        live.monitorSlice(),
        @tagName(ks.mode),
    }) catch return 1;
    writeStdout(io, out.items);
    return if (live.isWaylandConnected()) 0 else 1;
}

fn printHelp(io: std.Io) void {
    writeStdout(io,
        \\tau-desktop — Client-side pure-Zig Wayland/Hyprland Computer Use service
        \\
        \\Usage:
        \\  tau-desktop [serve] [--socket <path>] [--mode live|pip]
        \\  tau-desktop status  [--socket <path>]
        \\  tau-desktop exec    '<json>' [--socket <path>] [--oneshot]
        \\  tau-desktop abort   [--socket <path>]
        \\  tau-desktop probe
        \\
    );
}

fn writeStdout(io: std.Io, s: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(s) catch return;
    w.interface.flush() catch return;
}

fn writeStderr(io: std.Io, s: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(s) catch return;
    w.interface.flush() catch return;
}

test "tau-desktop pulls in all submodule tests and parses CLI arguments" {
    _ = wayland_wire;
    _ = image;
    _ = keymap;
    _ = wayland_client;
    _ = hyprland;
    _ = killswitch;
    _ = executor;
    _ = live_backend;
    _ = ipc_server;

    const a1 = try parseArgs(&.{ "serve", "--mode", "pip", "--socket", "/tmp/d.sock" });
    try std.testing.expectEqual(SubCommand.serve, a1.cmd);
    try std.testing.expectEqual(protocol.desktop.DesktopMode.pip, a1.mode);
    try std.testing.expectEqualStrings("/tmp/d.sock", a1.socket.?);

    const a2 = try parseArgs(&.{ "exec", "--oneshot", "{\"actions\":[]}" });
    try std.testing.expectEqual(SubCommand.exec, a2.cmd);
    try std.testing.expect(a2.oneshot);
    try std.testing.expectEqualStrings("{\"actions\":[]}", a2.exec_json.?);

    const a3 = try parseArgs(&.{"probe"});
    try std.testing.expectEqual(SubCommand.probe, a3.cmd);
}
