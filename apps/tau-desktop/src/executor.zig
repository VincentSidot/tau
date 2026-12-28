//! Batched `desktop` tool executor: parses normalized `[0, 1000]` action sequences,
//! runs them through a pluggable `Backend` vtable (live Wayland+Hyprland or
//! deterministic `MockBackend`), enforces kill-switch checks, settle-wait, SIMD
//! frame diffing, 3-turn no-op loop warning, and PNG encoding.

const std = @import("std");
const protocol = @import("protocol");
const image = @import("image.zig");
const wayland = @import("wayland_client.zig");
const hyprland = @import("hyprland.zig");
const killswitch = @import("killswitch.zig");

const log = std.log.scoped(.desktop);
const Allocator = std.mem.Allocator;

/// Maximum actions allowed in one batched `desktop` call (prevents runaway scripts).
pub const max_batch_actions: usize = 16;
/// Maximum `wait_ms` / `settle_ms` accepted per call.
pub const max_wait_ms: u32 = 5_000;
/// Default screenshot width cap (aligned with Qwen4 32x32 visual tokens: 1280x800).
pub const default_max_width: u32 = 1280;

/// Errors returned by a desktop `Backend` implementation.
pub const BackendError = error{
    OutOfMemory,
    NotConnected,
    CaptureFailed,
    InputFailed,
    UnsupportedAction,
};

/// Result returned by executing one `desktop` tool call.
pub const ExecResult = struct {
    output: []u8,
    images: [][]u8,
    exit_code: i32,

    /// Releases owned output string and image data URIs.
    pub fn deinit(self: *ExecResult, gpa: Allocator) void {
        gpa.free(self.output);
        for (self.images) |im| gpa.free(im);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// Pluggable desktop backend interface (implemented by live Wayland+Hyprland and mock tests).
pub const Backend = struct {
    ctx: *anyopaque,
    captureFn: *const fn (ctx: *anyopaque, gpa: Allocator) BackendError!image.RgbFrame,
    moveFn: *const fn (ctx: *anyopaque, nx: u32, ny: u32) BackendError!void,
    buttonFn: *const fn (ctx: *anyopaque, btn: wayland.MouseButton, pressed: bool) BackendError!void,
    scrollFn: *const fn (ctx: *anyopaque, dx: i32, dy: i32) BackendError!void,
    typeTextFn: *const fn (ctx: *anyopaque, text: []const u8) BackendError!void,
    keyComboFn: *const fn (ctx: *anyopaque, combo: []const u8) BackendError!void,
    listWindowsFn: *const fn (ctx: *anyopaque, gpa: Allocator) BackendError![]hyprland.WindowInfo,
    activeWindowFn: *const fn (ctx: *anyopaque, gpa: Allocator) BackendError!?hyprland.WindowInfo,
    focusWindowFn: *const fn (ctx: *anyopaque, matcher: []const u8) BackendError!bool,
    launchAppFn: *const fn (ctx: *anyopaque, cmd: []const u8) BackendError!bool,
    monitorNameFn: *const fn (ctx: *anyopaque) []const u8,
};

/// Stateful desktop executor tracking previous frame for SIMD diffing and no-op detection.
pub const Executor = struct {
    gpa: Allocator,
    io: std.Io,
    mode: protocol.desktop.DesktopMode,
    backend: Backend,
    ks: *killswitch.KillSwitch,
    prev_frame: ?image.RgbFrame = null,
    consecutive_noops: u32 = 0,

    /// Releases cached previous frame memory.
    pub fn deinit(self: *Executor) void {
        if (self.prev_frame) |*pf| {
            pf.deinit(self.gpa);
            self.prev_frame = null;
        }
    }

    /// Executes one JSON `desktop` tool invocation and returns compact JSON output + optional PNG.
    pub fn execute(self: *Executor, args_json: []const u8) Allocator.Error!ExecResult {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const req = parseRequest(a, args_json) catch {
            return makeErrorResult(self.gpa, "invalid desktop tool JSON arguments (expected {\"actions\": [...]})");
        };

        if (req.actions.len == 0) {
            return makeErrorResult(self.gpa, "desktop: actions array must contain at least 1 action");
        }
        if (req.actions.len > max_batch_actions) {
            return makeErrorResult(self.gpa, "desktop: too many actions in one batch (max 16)");
        }

        self.ks.beginBatch();
        defer self.ks.endBatch();

        var executed: usize = 0;
        var aborted = false;
        var mutated = false;
        var want_windows = false;
        var zoom_box: ?[4]u32 = null;
        var last_err: ?[]const u8 = null;

        for (req.actions) |act| {
            if (self.ks.isTripped()) {
                aborted = true;
                break;
            }
            const ok = self.runOneAction(act, &mutated, &want_windows, &zoom_box, &last_err);
            if (!ok) break;
            executed += 1;
        }

        if (self.ks.isTripped()) aborted = true;

        // Short settle wait after mutating actions so animations/focus finish before capture.
        if (mutated and !aborted and req.settle_ms > 0) {
            self.sleepInterruptible(@min(req.settle_ms, max_wait_ms));
            if (self.ks.isTripped()) aborted = true;
        }

        // Capture frame (unless explicitly disabled and no zoom requested).
        const need_frame = req.include_screenshot or zoom_box != null;
        var changed_pct: f32 = 0.0;
        var frame_w: u32 = 0;
        var frame_h: u32 = 0;
        var imgs: [][]u8 = &.{};
        errdefer {
            for (imgs) |im| self.gpa.free(im);
            if (imgs.len > 0) self.gpa.free(imgs);
        }

        if (need_frame and last_err == null) {
            if (self.backend.captureFn(self.backend.ctx, self.gpa)) |raw_frame_val| {
                const raw_frame = raw_frame_val;
                frame_w = raw_frame.width;
                frame_h = raw_frame.height;

                if (self.prev_frame) |*prev| {
                    changed_pct = image.diffPercentSimd(prev.*, raw_frame);
                    prev.deinit(self.gpa);
                } else {
                    changed_pct = 100.0;
                }

                // Produce either zoomed crop or downscaled full frame for the VLM.
                var out_frame = if (zoom_box) |zb|
                    image.cropZoomNormalized(self.gpa, raw_frame, zb[0], zb[1], zb[2], zb[3], 512, req.max_width)
                else
                    image.downscaleRgb(self.gpa, raw_frame, req.max_width);

                // Keep unscaled raw_frame as next reference for accurate diffing.
                self.prev_frame = raw_frame;

                if (out_frame) |*of| {
                    defer of.deinit(self.gpa);
                    if (image.encodePngRgb(self.gpa, of.*)) |png_bytes| {
                        defer self.gpa.free(png_bytes);
                        const uri = try image.encodePngDataUri(self.gpa, png_bytes);
                        errdefer self.gpa.free(uri);
                        const list = try self.gpa.alloc([]u8, 1);
                        list[0] = uri;
                        imgs = list;
                    } else |_| {
                        last_err = "png_encode_failed";
                    }
                } else |_| {
                    last_err = "image_scale_failed";
                }
            } else |err| {
                last_err = @errorName(err);
            }
        }

        if (mutated and !aborted and last_err == null) {
            if (changed_pct < 0.05) {
                self.consecutive_noops += 1;
            } else {
                self.consecutive_noops = 0;
            }
        } else if (!mutated) {
            // Read-only actions (screenshot/zoom/windows) do not increment no-op counter.
        }

        const out_json = try self.formatResponseJson(
            a,
            executed,
            aborted,
            changed_pct,
            frame_w,
            frame_h,
            zoom_box,
            want_windows,
            last_err,
        );
        return .{
            .output = out_json,
            .images = imgs,
            .exit_code = if (aborted) 130 else if (last_err != null) 1 else 0,
        };
    }

    fn runOneAction(
        self: *Executor,
        act: ParsedAction,
        mutated: *bool,
        want_windows: *bool,
        zoom_box: *?[4]u32,
        last_err: *?[]const u8,
    ) bool {
        const b = self.backend;
        if (std.mem.eql(u8, act.type, "screenshot")) {
            return true;
        }
        if (std.mem.eql(u8, act.type, "windows")) {
            want_windows.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "zoom")) {
            zoom_box.* = .{ act.x_min, act.y_min, act.x_max, act.y_max };
            return true;
        }
        if (std.mem.eql(u8, act.type, "wait_ms")) {
            self.sleepInterruptible(@min(act.ms, max_wait_ms));
            return true;
        }
        if (std.mem.eql(u8, act.type, "move")) {
            b.moveFn(b.ctx, act.x, act.y) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "click") or std.mem.eql(u8, act.type, "double_click")) {
            const btn = parseButton(act.button);
            const clicks: usize = if (std.mem.eql(u8, act.type, "double_click")) 2 else 1;
            b.moveFn(b.ctx, act.x, act.y) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            for (0..clicks) |ci| {
                if (self.ks.isTripped()) return true;
                b.buttonFn(b.ctx, btn, true) catch |err| {
                    last_err.* = @errorName(err);
                    return false;
                };
                self.sleepInterruptible(18);
                b.buttonFn(b.ctx, btn, false) catch |err| {
                    last_err.* = @errorName(err);
                    return false;
                };
                if (ci + 1 < clicks) self.sleepInterruptible(50);
            }
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "drag")) {
            const btn = parseButton(act.button);
            b.moveFn(b.ctx, act.x, act.y) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            b.buttonFn(b.ctx, btn, true) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            // Interpolate 6 smooth steps so Wayland clients recognize drag gestures cleanly.
            const steps: usize = 6;
            for (1..steps + 1) |s| {
                if (self.ks.isTripped()) break;
                const ix = lerpU32(act.x, act.to_x, s, steps);
                const iy = lerpU32(act.y, act.to_y, s, steps);
                b.moveFn(b.ctx, ix, iy) catch |err| {
                    last_err.* = @errorName(err);
                    b.buttonFn(b.ctx, btn, false) catch |rel_err| {
                        log.debug("drag release cleanup skipped: {t}", .{rel_err});
                    };
                    return false;
                };
                self.sleepInterruptible(15);
            }
            b.buttonFn(b.ctx, btn, false) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "scroll")) {
            if (act.has_xy) {
                b.moveFn(b.ctx, act.x, act.y) catch |err| {
                    last_err.* = @errorName(err);
                    return false;
                };
            }
            b.scrollFn(b.ctx, act.dx, act.dy) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "type")) {
            b.typeTextFn(b.ctx, act.text) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "key")) {
            b.keyComboFn(b.ctx, act.combo) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "focus_window")) {
            _ = b.focusWindowFn(b.ctx, act.match) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        if (std.mem.eql(u8, act.type, "launch")) {
            _ = b.launchAppFn(b.ctx, act.cmd) catch |err| {
                last_err.* = @errorName(err);
                return false;
            };
            mutated.* = true;
            return true;
        }
        last_err.* = "unknown_action_type";
        return false;
    }

    fn sleepInterruptible(self: *Executor, total_ms: u32) void {
        var rem: u32 = total_ms;
        while (rem > 0 and !self.ks.isTripped()) {
            const slice: u32 = @min(rem, 20);
            self.io.sleep(.fromMilliseconds(slice), .awake) catch break;
            rem -= slice;
        }
    }

    fn formatResponseJson(
        self: *Executor,
        arena: Allocator,
        executed: usize,
        aborted: bool,
        changed_pct: f32,
        frame_w: u32,
        frame_h: u32,
        zoom_box: ?[4]u32,
        want_windows: bool,
        last_err: ?[]const u8,
    ) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);

        const mon = self.backend.monitorNameFn(self.backend.ctx);
        try out.print(
            self.gpa,
            "{{\"ok\":{s},\"mode\":\"{s}\",\"monitor\":",
            .{ if (last_err == null and !aborted) "true" else "false", @tagName(self.mode) },
        );
        try protocol.appendJsonString(self.gpa, &out, mon);
        try out.print(
            self.gpa,
            ",\"width\":{d},\"height\":{d},\"actions_executed\":{d},\"changed_pct\":{d:.2},\"consecutive_noops\":{d},\"aborted\":{s}",
            .{ frame_w, frame_h, executed, changed_pct, self.consecutive_noops, if (aborted) "true" else "false" },
        );
        if (zoom_box) |zb| {
            try out.print(self.gpa, ",\"zoom_bbox\":[{d},{d},{d},{d}]", .{ zb[0], zb[1], zb[2], zb[3] });
        }
        if (self.consecutive_noops >= 3) {
            try out.appendSlice(self.gpa, ",\"loop_warning\":\"3+ consecutive actions caused <0.05% screen change; inspect state, use zoom/focus_window/bash, or stop\"");
        }
        if (last_err) |e| {
            try out.appendSlice(self.gpa, ",\"error\":");
            try protocol.appendJsonString(self.gpa, &out, e);
        }

        // Attach active window summary (best-effort).
        if (self.backend.activeWindowFn(self.backend.ctx, arena) catch null) |aw| {
            try out.appendSlice(self.gpa, ",\"active_window\":{\"class\":");
            try protocol.appendJsonString(self.gpa, &out, aw.class);
            try out.appendSlice(self.gpa, ",\"title\":");
            try protocol.appendJsonString(self.gpa, &out, aw.title);
            try out.print(self.gpa, ",\"workspace\":{d}}}", .{aw.workspace_id});
        }

        if (want_windows) {
            if (self.backend.listWindowsFn(self.backend.ctx, arena) catch null) |wins| {
                try out.appendSlice(self.gpa, ",\"windows\":[");
                for (wins, 0..) |w, i| {
                    if (i > 0) try out.append(self.gpa, ',');
                    try out.appendSlice(self.gpa, "{\"address\":");
                    try protocol.appendJsonString(self.gpa, &out, w.address);
                    try out.appendSlice(self.gpa, ",\"class\":");
                    try protocol.appendJsonString(self.gpa, &out, w.class);
                    try out.appendSlice(self.gpa, ",\"title\":");
                    try protocol.appendJsonString(self.gpa, &out, w.title);
                    try out.print(self.gpa, ",\"workspace\":{d}}}", .{w.workspace_id});
                }
                try out.append(self.gpa, ']');
            }
        }

        try out.append(self.gpa, '}');
        return out.toOwnedSlice(self.gpa);
    }
};

const ParsedAction = struct {
    type: []const u8,
    x: u32 = 500,
    y: u32 = 500,
    has_xy: bool = false,
    to_x: u32 = 500,
    to_y: u32 = 500,
    x_min: u32 = 0,
    y_min: u32 = 0,
    x_max: u32 = 1000,
    y_max: u32 = 1000,
    dx: i32 = 0,
    dy: i32 = 0,
    ms: u32 = 200,
    button: []const u8 = "left",
    text: []const u8 = "",
    combo: []const u8 = "",
    match: []const u8 = "",
    cmd: []const u8 = "",
};

const ParsedRequest = struct {
    actions: []ParsedAction,
    settle_ms: u32 = 200,
    include_screenshot: bool = true,
    max_width: u32 = default_max_width,
};

fn parseRequest(a: Allocator, raw: []const u8) error{ InvalidJson, OutOfMemory }!ParsedRequest {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    if (parsed.value != .object) return error.InvalidJson;
    const obj = parsed.value.object;

    var settle_ms: u32 = 200;
    if (obj.get("settle_ms")) |v| if (v == .integer and v.integer >= 0) {
        settle_ms = @intCast(@min(v.integer, max_wait_ms));
    };
    var include_ss = true;
    if (obj.get("include_screenshot")) |v| if (v == .bool) {
        include_ss = v.bool;
    };
    var max_w: u32 = default_max_width;
    if (obj.get("max_width")) |v| if (v == .integer and v.integer >= 128) {
        max_w = @intCast(@min(v.integer, 3840));
    };

    const acts_val = obj.get("actions") orelse return error.InvalidJson;
    if (acts_val != .array) return error.InvalidJson;

    const list = try a.alloc(ParsedAction, acts_val.array.items.len);
    for (acts_val.array.items, 0..) |item, i| {
        if (item != .object) return error.InvalidJson;
        const ao = item.object;
        const tv = ao.get("type") orelse return error.InvalidJson;
        if (tv != .string) return error.InvalidJson;

        var act: ParsedAction = .{ .type = tv.string };
        if (readNormCoord(ao, "x")) |v| {
            act.x = v;
            act.has_xy = true;
        }
        if (readNormCoord(ao, "y")) |v| {
            act.y = v;
            act.has_xy = true;
        }
        if (readNormCoord(ao, "to_x")) |v| act.to_x = v;
        if (readNormCoord(ao, "to_y")) |v| act.to_y = v;
        if (readNormCoord(ao, "x_min")) |v| act.x_min = v;
        if (readNormCoord(ao, "y_min")) |v| act.y_min = v;
        if (readNormCoord(ao, "x_max")) |v| act.x_max = v;
        if (readNormCoord(ao, "y_max")) |v| act.y_max = v;
        if (ao.get("bbox")) |bv| if (bv == .array and bv.array.items.len == 4) {
            act.x_min = clampNormVal(bv.array.items[0]);
            act.y_min = clampNormVal(bv.array.items[1]);
            act.x_max = clampNormVal(bv.array.items[2]);
            act.y_max = clampNormVal(bv.array.items[3]);
        };
        if (ao.get("dx")) |v| if (v == .integer) {
            act.dx = @intCast(std.math.clamp(v.integer, -50, 50));
        };
        if (ao.get("dy")) |v| if (v == .integer) {
            act.dy = @intCast(std.math.clamp(v.integer, -50, 50));
        };
        if (ao.get("ms")) |v| if (v == .integer and v.integer >= 0) {
            act.ms = @intCast(@min(v.integer, max_wait_ms));
        };
        if (ao.get("button")) |v| if (v == .string) {
            act.button = v.string;
        };
        if (ao.get("text")) |v| if (v == .string) {
            act.text = v.string;
        };
        if (ao.get("combo")) |v| if (v == .string) {
            act.combo = v.string;
        };
        if (ao.get("key")) |v| if (v == .string and act.combo.len == 0) {
            act.combo = v.string;
        };
        if (ao.get("match")) |v| if (v == .string) {
            act.match = v.string;
        };
        if (ao.get("cmd")) |v| if (v == .string) {
            act.cmd = v.string;
        };
        list[i] = act;
    }

    return .{
        .actions = list,
        .settle_ms = settle_ms,
        .include_screenshot = include_ss,
        .max_width = max_w,
    };
}

fn readNormCoord(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return clampNormVal(v);
}

fn clampNormVal(v: std.json.Value) u32 {
    return switch (v) {
        .integer => |iv| @intCast(std.math.clamp(iv, 0, 1000)),
        .float => |fv| @intFromFloat(@max(0.0, @min(1000.0, @round(fv)))),
        else => 0,
    };
}

fn parseButton(name: []const u8) wayland.MouseButton {
    if (std.ascii.eqlIgnoreCase(name, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(name, "middle")) return .middle;
    return .left;
}

fn lerpU32(a: u32, b: u32, step: usize, total: usize) u32 {
    const fa: f64 = @floatFromInt(a);
    const fb: f64 = @floatFromInt(b);
    const t: f64 = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(total));
    return @intFromFloat(@round(fa + (fb - fa) * t));
}

fn makeErrorResult(gpa: Allocator, msg: []const u8) Allocator.Error!ExecResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"ok\":false,\"error\":");
    try protocol.appendJsonString(gpa, &out, msg);
    try out.append(gpa, '}');
    return .{
        .output = try out.toOwnedSlice(gpa),
        .images = &.{},
        .exit_code = 1,
    };
}

// ---- Deterministic unit tests with MockBackend ------------------------------

const MockState = struct {
    moves: u32 = 0,
    clicks: u32 = 0,
    typed_len: usize = 0,
    keys: u32 = 0,
    fill_byte: u8 = 40,
    change_on_click: bool = false,

    fn backend(self: *MockState) Backend {
        return .{
            .ctx = self,
            .captureFn = capture,
            .moveFn = move,
            .buttonFn = button,
            .scrollFn = scroll,
            .typeTextFn = typeText,
            .keyComboFn = keyCombo,
            .listWindowsFn = listWindows,
            .activeWindowFn = activeWindow,
            .focusWindowFn = focusWindow,
            .launchAppFn = launchApp,
            .monitorNameFn = monitorName,
        };
    }

    fn capture(raw: *anyopaque, gpa: Allocator) BackendError!image.RgbFrame {
        const self: *MockState = @ptrCast(@alignCast(raw));
        const pix = try gpa.alloc(u8, 16 * 10 * 3);
        @memset(pix, self.fill_byte);
        return .{ .width = 16, .height = 10, .pixels = pix };
    }
    fn move(raw: *anyopaque, _: u32, _: u32) BackendError!void {
        const self: *MockState = @ptrCast(@alignCast(raw));
        self.moves += 1;
    }
    fn button(raw: *anyopaque, _: wayland.MouseButton, pressed: bool) BackendError!void {
        const self: *MockState = @ptrCast(@alignCast(raw));
        if (pressed) {
            self.clicks += 1;
            if (self.change_on_click) self.fill_byte +%= 60;
        }
    }
    fn scroll(_: *anyopaque, _: i32, _: i32) BackendError!void {
        // Intentional mock no-op.
    }
    fn typeText(raw: *anyopaque, text: []const u8) BackendError!void {
        const self: *MockState = @ptrCast(@alignCast(raw));
        self.typed_len += text.len;
    }
    fn keyCombo(raw: *anyopaque, _: []const u8) BackendError!void {
        const self: *MockState = @ptrCast(@alignCast(raw));
        self.keys += 1;
    }
    fn listWindows(_: *anyopaque, gpa: Allocator) BackendError![]hyprland.WindowInfo {
        const w = try gpa.alloc(hyprland.WindowInfo, 1);
        w[0] = .{
            .address = try gpa.dupe(u8, "0x1"),
            .class = try gpa.dupe(u8, "firefox"),
            .title = try gpa.dupe(u8, "Tau"),
            .workspace_id = 1,
        };
        return w;
    }
    fn activeWindow(_: *anyopaque, gpa: Allocator) BackendError!?hyprland.WindowInfo {
        return .{
            .address = try gpa.dupe(u8, "0x1"),
            .class = try gpa.dupe(u8, "firefox"),
            .title = try gpa.dupe(u8, "Tau"),
            .workspace_id = 1,
        };
    }
    fn focusWindow(_: *anyopaque, _: []const u8) BackendError!bool {
        return true;
    }
    fn launchApp(_: *anyopaque, _: []const u8) BackendError!bool {
        return true;
    }
    fn monitorName(_: *anyopaque) []const u8 {
        return "MOCK-1";
    }
};

test "Executor runs batched click+type+key, returns PNG, and warns after 3 no-ops" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var mock: MockState = .{};
    var ks: killswitch.KillSwitch = .{};
    var exec: Executor = .{
        .gpa = gpa,
        .io = io,
        .mode = .live,
        .backend = mock.backend(),
        .ks = &ks,
    };
    defer exec.deinit();

    // First screenshot establishes baseline frame.
    var r0 = try exec.execute("{\"actions\":[{\"type\":\"screenshot\"}],\"settle_ms\":0}");
    defer r0.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r0.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r0.images.len);
    try std.testing.expect(std.mem.startsWith(u8, r0.images[0], "data:image/png;base64,"));

    // 3 identical mutating batches without visual change trigger loop_warning.
    for (0..3) |i| {
        var r = try exec.execute(
            "{\"actions\":[{\"type\":\"click\",\"x\":500,\"y\":500},{\"type\":\"type\",\"text\":\"hi\"},{\"type\":\"key\",\"combo\":\"Return\"}],\"settle_ms\":0}",
        );
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        if (i == 2) {
            try std.testing.expect(std.mem.find(u8, r.output, "loop_warning") != null);
        }
    }
    try std.testing.expectEqual(@as(u32, 3), mock.clicks);
    try std.testing.expectEqual(@as(usize, 6), mock.typed_len);
    try std.testing.expectEqual(@as(u32, 3), mock.keys);

    // Visual change resets consecutive_noops.
    mock.change_on_click = true;
    var r4 = try exec.execute("{\"actions\":[{\"type\":\"click\",\"x\":100,\"y\":100}],\"settle_ms\":0}");
    defer r4.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), exec.consecutive_noops);
    try std.testing.expect(std.mem.find(u8, r4.output, "loop_warning") == null);
}
