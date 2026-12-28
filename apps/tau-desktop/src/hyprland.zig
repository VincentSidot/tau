//! Direct Hyprland Unix-socket IPC (`$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock`)
//! for sub-2 ms workspace/monitor queries, window enumeration, focus switching, and launching.
//! Zero subprocess spawns and zero C dependencies.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// Maximum response payload read from Hyprland IPC (1 MiB).
const max_ipc_bytes: usize = 1 << 20;

/// Errors returned while talking to Hyprland IPC.
pub const HyprError = error{
    UnsupportedPlatform,
    OutOfMemory,
    NotRunning,
    SocketPathTooLong,
    IoFailed,
    MalformedResponse,
};

/// Active Hyprland monitor & workspace summary.
pub const ActiveWorkspace = struct {
    id: i32 = 0,
    monitor: []u8,

    /// Releases owned monitor name.
    pub fn deinit(self: *ActiveWorkspace, gpa: Allocator) void {
        gpa.free(self.monitor);
    }
};

/// Concise summary of one Hyprland client window.
pub const WindowInfo = struct {
    address: []u8,
    class: []u8,
    title: []u8,
    workspace_id: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    mapped: bool = true,

    /// Releases owned strings.
    pub fn deinit(self: *WindowInfo, gpa: Allocator) void {
        gpa.free(self.address);
        gpa.free(self.class);
        gpa.free(self.title);
    }
};

/// Resolves Hyprland's command socket path from environment variables.
/// Returns `null` when `HYPRLAND_INSTANCE_SIGNATURE` is unset or empty.
pub fn resolveSocketPath(
    gpa: Allocator,
    xdg_runtime_dir: ?[]const u8,
    his: ?[]const u8,
) Allocator.Error!?[]u8 {
    const sig = his orelse return null;
    if (sig.len == 0) return null;
    if (xdg_runtime_dir) |rt| {
        if (rt.len > 0) {
            const trimmed = std.mem.trimEnd(u8, rt, "/");
            return try gpa.print("{s}/hypr/{s}/.socket.sock", .{ trimmed, sig });
        }
    }
    if (comptime builtin.os.tag == .linux) {
        const uid = std.os.linux.getuid();
        return try gpa.print("/run/user/{d}/hypr/{s}/.socket.sock", .{ uid, sig });
    }
    return try gpa.print("/tmp/hypr/{s}/.socket.sock", .{sig});
}

/// Sends one raw command string (e.g. `"j/activeworkspace"`, `"dispatch exec firefox"`)
/// to Hyprland's `.socket.sock` and returns the full response bytes.
pub fn queryRaw(gpa: Allocator, io: std.Io, socket_path: []const u8, cmd: []const u8) HyprError![]u8 {
    if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const ua = std.Io.net.UnixAddress.init(socket_path) catch return error.SocketPathTooLong;
    const stream = ua.connect(io) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return error.NotRunning,
        else => return error.IoFailed,
    };
    defer stream.close(io);

    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.writeAll(cmd) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    return sr.interface.allocRemaining(gpa, .limited(max_ipc_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
}

/// Queries the active Hyprland workspace & monitor name.
pub fn getActiveWorkspace(gpa: Allocator, io: std.Io, socket_path: []const u8) HyprError!ActiveWorkspace {
    const raw = try queryRaw(gpa, io, socket_path, "j/activeworkspace");
    defer gpa.free(raw);
    return parseActiveWorkspace(gpa, raw);
}

/// Parses `j/activeworkspace` JSON.
pub fn parseActiveWorkspace(gpa: Allocator, raw: []const u8) HyprError!ActiveWorkspace {
    const Wire = struct {
        id: i32 = 0,
        monitor: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Wire, gpa, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedResponse,
    };
    defer parsed.deinit();
    const mon = std.mem.trim(u8, parsed.value.monitor orelse "", " \t\r\n");
    return .{
        .id = parsed.value.id,
        .monitor = try gpa.dupe(u8, mon),
    };
}

/// Queries the currently focused Hyprland window (returns `null` if desktop is empty).
pub fn getActiveWindow(gpa: Allocator, io: std.Io, socket_path: []const u8) HyprError!?WindowInfo {
    const raw = try queryRaw(gpa, io, socket_path, "j/activewindow");
    defer gpa.free(raw);
    return parseWindowSingle(gpa, raw);
}

/// Queries all mapped Hyprland client windows.
pub fn listWindows(gpa: Allocator, io: std.Io, socket_path: []const u8) HyprError![]WindowInfo {
    const raw = try queryRaw(gpa, io, socket_path, "j/clients");
    defer gpa.free(raw);
    return parseClientsList(gpa, raw);
}

/// Focuses a Hyprland window by matcher (`address:0x...`, `class:...`, `title:...`, or plain substring).
pub fn focusWindow(gpa: Allocator, io: std.Io, socket_path: []const u8, matcher: []const u8) HyprError!bool {
    const trimmed = std.mem.trim(u8, matcher, " \t\r\n");
    if (trimmed.len == 0) return false;
    const has_prefix = std.mem.startsWith(u8, trimmed, "address:") or
        std.mem.startsWith(u8, trimmed, "class:") or
        std.mem.startsWith(u8, trimmed, "title:") or
        std.mem.startsWith(u8, trimmed, "pid:");
    const cmd = if (has_prefix)
        try gpa.print("dispatch focuswindow {s}", .{trimmed})
    else
        try gpa.print("dispatch focuswindow title:{s}", .{trimmed});
    defer gpa.free(cmd);

    const resp = try queryRaw(gpa, io, socket_path, cmd);
    defer gpa.free(resp);
    return std.mem.startsWith(u8, std.mem.trim(u8, resp, " \t\r\n"), "ok");
}

/// Launches an application via Hyprland's `dispatch exec`.
pub fn launchApp(gpa: Allocator, io: std.Io, socket_path: []const u8, app_cmd: []const u8) HyprError!bool {
    const trimmed = std.mem.trim(u8, app_cmd, " \t\r\n");
    if (trimmed.len == 0) return false;
    const cmd = try gpa.print("dispatch exec {s}", .{trimmed});
    defer gpa.free(cmd);
    const resp = try queryRaw(gpa, io, socket_path, cmd);
    defer gpa.free(resp);
    return std.mem.startsWith(u8, std.mem.trim(u8, resp, " \t\r\n"), "ok");
}

const WireWindow = struct {
    address: ?[]const u8 = null,
    class: ?[]const u8 = null,
    title: ?[]const u8 = null,
    mapped: bool = true,
    at: ?[2]i32 = null,
    size: ?[2]i32 = null,
    workspace: ?struct { id: i32 = 0 } = null,
};

/// Parses a single `j/activewindow` JSON object.
pub fn parseWindowSingle(gpa: Allocator, raw: []const u8) HyprError!?WindowInfo {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len <= 2) return null;
    const parsed = std.json.parseFromSlice(WireWindow, gpa, trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedResponse,
    };
    defer parsed.deinit();
    const addr = parsed.value.address orelse return null;
    if (addr.len == 0) return null;
    return try wireToWindow(gpa, parsed.value);
}

/// Parses a `j/clients` JSON array into owned `WindowInfo` entries.
pub fn parseClientsList(gpa: Allocator, raw: []const u8) HyprError![]WindowInfo {
    const parsed = std.json.parseFromSlice([]const WireWindow, gpa, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedResponse,
    };
    defer parsed.deinit();

    var out: std.ArrayList(WindowInfo) = .empty;
    errdefer {
        for (out.items) |*w| w.deinit(gpa);
        out.deinit(gpa);
    }
    for (parsed.value) |item| {
        if (!item.mapped) continue;
        try out.append(gpa, try wireToWindow(gpa, item));
    }
    return out.toOwnedSlice(gpa);
}

fn wireToWindow(gpa: Allocator, w: WireWindow) Allocator.Error!WindowInfo {
    const addr = try gpa.dupe(u8, w.address orelse "");
    errdefer gpa.free(addr);
    const cls = try gpa.dupe(u8, w.class orelse "");
    errdefer gpa.free(cls);
    const ttl = try gpa.dupe(u8, w.title orelse "");
    return .{
        .address = addr,
        .class = cls,
        .title = ttl,
        .workspace_id = if (w.workspace) |ws| ws.id else 0,
        .x = if (w.at) |a| a[0] else 0,
        .y = if (w.at) |a| a[1] else 0,
        .w = if (w.size) |s| s[0] else 0,
        .h = if (w.size) |s| s[1] else 0,
        .mapped = w.mapped,
    };
}

test "Hyprland socket resolution and JSON parsers handle activeworkspace and clients" {
    const gpa = std.testing.allocator;
    const p = (try resolveSocketPath(gpa, "/run/user/1000/", "sig123")).?;
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/run/user/1000/hypr/sig123/.socket.sock", p);
    try std.testing.expect((try resolveSocketPath(gpa, "/run/user/1000", null)) == null);

    var ws = try parseActiveWorkspace(gpa, "{\"id\":2,\"name\":\"2\",\"monitor\":\"DP-1\"}");
    defer ws.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), ws.id);
    try std.testing.expectEqualStrings("DP-1", ws.monitor);

    const clients = try parseClientsList(
        gpa,
        "[{\"address\":\"0xabc\",\"class\":\"firefox\",\"title\":\"Docs\",\"mapped\":true,\"at\":[0,0],\"size\":[1280,800],\"workspace\":{\"id\":1}},{\"address\":\"0xdef\",\"mapped\":false}]",
    );
    defer {
        for (clients) |*c| c.deinit(gpa);
        gpa.free(clients);
    }
    try std.testing.expectEqual(@as(usize, 1), clients.len);
    try std.testing.expectEqualStrings("firefox", clients[0].class);
    try std.testing.expectEqual(@as(i32, 1280), clients[0].w);
}
