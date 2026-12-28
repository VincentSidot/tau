//! Live Wayland + Hyprland implementation of `executor.Backend` for `tau-desktop`.
//! Automatically tracks the active Hyprland monitor on every capture/input call.

const std = @import("std");
const image = @import("image.zig");
const wire = @import("wayland_wire.zig");
const wayland = @import("wayland_client.zig");
const hyprland = @import("hyprland.zig");
const executor = @import("executor.zig");

const log = std.log.scoped(.desktop);
const Allocator = std.mem.Allocator;

/// Live Wayland + Hyprland desktop backend owned by `tau-desktop`.
pub const LiveBackend = struct {
    gpa: Allocator,
    io: std.Io,
    wl_socket_path: []u8,
    hypr_socket_path: ?[]u8,
    wl: ?wayland.WaylandClient = null,
    active_monitor_buf: [64]u8 = @splat(0),
    active_monitor_len: u8 = 0,
    last_width: i32 = 0,
    last_height: i32 = 0,

    /// Initializes the live backend and attempts immediate Wayland connection.
    /// Does not fail if Wayland is temporarily unavailable; reconnects lazily.
    pub fn init(
        gpa: Allocator,
        io: std.Io,
        environ_map: *const std.process.Environ.Map,
    ) Allocator.Error!LiveBackend {
        const xdg = environ_map.get("XDG_RUNTIME_DIR");
        const wd = environ_map.get("WAYLAND_DISPLAY");
        const his = environ_map.get("HYPRLAND_INSTANCE_SIGNATURE");

        const wl_path = try wire.resolveWaylandSocketPath(gpa, xdg, wd);
        errdefer gpa.free(wl_path);
        const hypr_path = try hyprland.resolveSocketPath(gpa, xdg, his);
        errdefer if (hypr_path) |hp| gpa.free(hp);

        var self: LiveBackend = .{
            .gpa = gpa,
            .io = io,
            .wl_socket_path = wl_path,
            .hypr_socket_path = hypr_path,
        };
        self.tryConnect();
        return self;
    }

    /// Releases Wayland socket and resolved paths.
    pub fn deinit(self: *LiveBackend) void {
        if (self.wl) |*w| {
            w.deinit();
            self.wl = null;
        }
        self.gpa.free(self.wl_socket_path);
        if (self.hypr_socket_path) |hp| self.gpa.free(hp);
    }

    /// Returns the `executor.Backend` vtable pointing to this `LiveBackend`.
    pub fn backend(self: *LiveBackend) executor.Backend {
        return .{
            .ctx = self,
            .captureFn = captureImpl,
            .moveFn = moveImpl,
            .buttonFn = buttonImpl,
            .scrollFn = scrollImpl,
            .typeTextFn = typeTextImpl,
            .keyComboFn = keyComboImpl,
            .listWindowsFn = listWindowsImpl,
            .activeWindowFn = activeWindowImpl,
            .focusWindowFn = focusWindowImpl,
            .launchAppFn = launchAppImpl,
            .monitorNameFn = monitorNameImpl,
        };
    }

    /// Returns `true` when the Wayland compositor connection is live.
    pub fn isWaylandConnected(self: *const LiveBackend) bool {
        return self.wl != null;
    }

    /// Returns `true` when Hyprland IPC is reachable.
    pub fn isHyprlandReachable(self: *const LiveBackend) bool {
        const hp = self.hypr_socket_path orelse return false;
        var ws = hyprland.getActiveWorkspace(self.gpa, self.io, hp) catch return false;
        ws.deinit(self.gpa);
        return true;
    }

    /// Refreshes active monitor name & output dimensions from Hyprland + Wayland.
    pub fn refreshMonitor(self: *LiveBackend) void {
        if (self.hypr_socket_path) |hp| {
            if (hyprland.getActiveWorkspace(self.gpa, self.io, hp)) |ws_val| {
                var ws = ws_val;
                defer ws.deinit(self.gpa);
                if (ws.monitor.len > 0) self.setMonitorName(ws.monitor);
            } else |err| {
                log.debug("hyprland activeworkspace refresh skipped: {t}", .{err});
            }
        }
        if (self.wl) |*w| {
            const pref: ?[]const u8 = if (self.active_monitor_len > 0) self.monitorSlice() else null;
            if (w.selectOutput(pref)) |out| {
                if (self.active_monitor_len == 0 and out.nameSlice().len > 0) {
                    self.setMonitorName(out.nameSlice());
                }
                self.last_width = if (out.width > 0) out.width else out.logical_width;
                self.last_height = if (out.height > 0) out.height else out.logical_height;
            }
        }
    }

    /// Returns the currently selected monitor name slice.
    pub fn monitorSlice(self: *const LiveBackend) []const u8 {
        return self.active_monitor_buf[0..self.active_monitor_len];
    }

    fn setMonitorName(self: *LiveBackend, name: []const u8) void {
        const n = @min(name.len, self.active_monitor_buf.len);
        @memcpy(self.active_monitor_buf[0..n], name[0..n]);
        self.active_monitor_len = @intCast(n);
    }

    fn tryConnect(self: *LiveBackend) void {
        if (self.wl != null) return;
        self.wl = wayland.WaylandClient.connect(self.gpa, self.wl_socket_path) catch |err| {
            log.debug("wayland connect({s}) deferred: {t}", .{ self.wl_socket_path, err });
            return;
        };
        self.refreshMonitor();
    }

    fn ensureConnected(self: *LiveBackend) executor.BackendError!*wayland.WaylandClient {
        self.tryConnect();
        if (self.wl) |*w| return w;
        return error.NotConnected;
    }

    fn resetOnWireErr(self: *LiveBackend, err: wayland.WaylandError) void {
        switch (err) {
            error.Closed, error.SendFailed, error.RecvFailed, error.ConnectFailed => {
                if (self.wl) |*w| {
                    w.deinit();
                    self.wl = null;
                }
            },
            else => {},
        }
    }

    fn captureImpl(raw: *anyopaque, gpa: Allocator) executor.BackendError!image.RgbFrame {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        self.refreshMonitor();
        const wl = try self.ensureConnected();
        const pref: ?[]const u8 = if (self.active_monitor_len > 0) self.monitorSlice() else null;
        var frame = wl.captureOutput(pref) catch |err| {
            self.resetOnWireErr(err);
            return if (err == error.OutOfMemory) error.OutOfMemory else error.CaptureFailed;
        };
        self.last_width = @intCast(frame.width);
        self.last_height = @intCast(frame.height);
        if (gpa.ptr != self.gpa.ptr) {
            defer frame.deinit(self.gpa);
            return .{
                .width = frame.width,
                .height = frame.height,
                .pixels = try gpa.dupe(u8, frame.pixels),
            };
        }
        return frame;
    }

    fn moveImpl(raw: *anyopaque, nx: u32, ny: u32) executor.BackendError!void {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        self.refreshMonitor();
        const wl = try self.ensureConnected();
        const pref: ?[]const u8 = if (self.active_monitor_len > 0) self.monitorSlice() else null;
        wl.pointerMoveNormalized(pref, nx, ny) catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
        wl.flushSync() catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
    }

    fn buttonImpl(raw: *anyopaque, btn: wayland.MouseButton, pressed: bool) executor.BackendError!void {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const wl = try self.ensureConnected();
        const pref: ?[]const u8 = if (self.active_monitor_len > 0) self.monitorSlice() else null;
        wl.pointerButton(pref, btn, pressed) catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
        wl.flushSync() catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
    }

    fn scrollImpl(raw: *anyopaque, dx: i32, dy: i32) executor.BackendError!void {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const wl = try self.ensureConnected();
        const pref: ?[]const u8 = if (self.active_monitor_len > 0) self.monitorSlice() else null;
        wl.pointerScroll(pref, dx, dy) catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
        wl.flushSync() catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
    }

    fn typeTextImpl(raw: *anyopaque, text: []const u8) executor.BackendError!void {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const wl = try self.ensureConnected();
        wl.typeText(text) catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
    }

    fn keyComboImpl(raw: *anyopaque, combo: []const u8) executor.BackendError!void {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const wl = try self.ensureConnected();
        wl.sendKeyCombo(combo) catch |err| {
            self.resetOnWireErr(err);
            return error.InputFailed;
        };
    }

    fn listWindowsImpl(raw: *anyopaque, gpa: Allocator) executor.BackendError![]hyprland.WindowInfo {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const hp = self.hypr_socket_path orelse return gpa.alloc(hyprland.WindowInfo, 0);
        return hyprland.listWindows(gpa, self.io, hp) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnsupportedAction,
        };
    }

    fn activeWindowImpl(raw: *anyopaque, gpa: Allocator) executor.BackendError!?hyprland.WindowInfo {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const hp = self.hypr_socket_path orelse return null;
        return hyprland.getActiveWindow(gpa, self.io, hp) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    fn focusWindowImpl(raw: *anyopaque, matcher: []const u8) executor.BackendError!bool {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const hp = self.hypr_socket_path orelse return error.UnsupportedAction;
        return hyprland.focusWindow(self.gpa, self.io, hp, matcher) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputFailed,
        };
    }

    fn launchAppImpl(raw: *anyopaque, cmd: []const u8) executor.BackendError!bool {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        const hp = self.hypr_socket_path orelse return error.UnsupportedAction;
        return hyprland.launchApp(self.gpa, self.io, hp, cmd) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputFailed,
        };
    }

    fn monitorNameImpl(raw: *anyopaque) []const u8 {
        const self: *LiveBackend = @ptrCast(@alignCast(raw));
        return self.monitorSlice();
    }
};
