//! Pure-Zig Wayland client for screen capture (`ext-image-copy-capture-v1` with
//! `zwlr-screencopy-v1` fallback), virtual pointer (`zwlr-virtual-pointer-v1`),
//! and virtual keyboard (`zwp-virtual-keyboard-v1`). Zero C dependencies.

const std = @import("std");
const wire = @import("wayland_wire.zig");
const image = @import("image.zig");
const keymap = @import("keymap.zig");

const log = std.log.scoped(.desktop);
const Allocator = std.mem.Allocator;

/// Mouse button codes matching Linux `linux/input-event-codes.h`.
pub const MouseButton = enum(u32) {
    left = 0x110,
    right = 0x111,
    middle = 0x112,
};

/// Errors returned by the pure-Zig Wayland desktop driver.
pub const WaylandError = wire.WireError || image.ImageError || error{
    MissingProtocol,
    NoOutputFound,
    CaptureFailed,
    InputFailed,
};

/// Discovered Wayland output metadata (monitor name + physical/logical geometry).
pub const OutputInfo = struct {
    global_name: u32,
    wl_output_id: u32,
    xdg_output_id: u32 = 0,
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    logical_width: i32 = 0,
    logical_height: i32 = 0,
    scale: i32 = 1,

    /// Returns the Wayland output name slice (e.g. `"DP-1"`, `"HEADLESS-1"`).
    pub fn nameSlice(self: *const OutputInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Copies `s` into the inline fixed name buffer.
    pub fn setName(self: *OutputInfo, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = @intCast(n);
    }
};

/// Summary of Wayland protocols detected on the connected compositor.
pub const ProtocolCaps = struct {
    has_shm: bool = false,
    has_seat: bool = false,
    has_ext_capture: bool = false,
    has_wlr_screencopy: bool = false,
    has_virtual_pointer: bool = false,
    has_virtual_keyboard: bool = false,
    output_count: usize = 0,
};

/// Persistent pure-Zig Wayland client owning one compositor connection and
/// reusable virtual pointer/keyboard objects.
pub const WaylandClient = struct {
    gpa: Allocator,
    sock: wire.WireSocket,
    next_id: u32 = 2,

    registry_id: u32 = 0,
    shm_id: u32 = 0,
    seat_id: u32 = 0,
    xdg_output_mgr_id: u32 = 0,
    ext_source_mgr_id: u32 = 0,
    ext_capture_mgr_id: u32 = 0,
    wlr_screencopy_mgr_id: u32 = 0,
    wlr_screencopy_ver: u32 = 0,
    vptr_mgr_id: u32 = 0,
    vptr_mgr_ver: u32 = 0,
    vkbd_mgr_id: u32 = 0,

    vptr_id: u32 = 0,
    vptr_output_id: u32 = 0,
    vkbd_id: u32 = 0,
    keymap_loaded: bool = false,
    dynamic_cp_loaded: ?u21 = null,
    monotonic_ms: u32 = 1000,

    outputs: std.ArrayList(OutputInfo) = .empty,

    /// Connects to the Wayland compositor at `socket_path` and discovers globals.
    pub fn connect(gpa: Allocator, socket_path: []const u8) WaylandError!WaylandClient {
        var sock = try wire.WireSocket.connect(socket_path);
        errdefer sock.deinit(gpa);

        var self: WaylandClient = .{
            .gpa = gpa,
            .sock = sock,
        };
        errdefer self.outputs.deinit(gpa);

        self.registry_id = self.allocId();
        var reg = wire.MsgBuilder.init(1, 1); // wl_display.get_registry
        reg.putU32(self.registry_id);
        try self.sock.send(reg.finish(), null);

        try self.roundtrip();

        // Bind xdg_output for each wl_output so we also know logical geometry & names.
        if (self.xdg_output_mgr_id != 0 and self.outputs.items.len > 0) {
            for (self.outputs.items) |*out| {
                out.xdg_output_id = self.allocId();
                var req = wire.MsgBuilder.init(self.xdg_output_mgr_id, 1); // get_xdg_output
                req.putU32(out.xdg_output_id);
                req.putU32(out.wl_output_id);
                try self.sock.send(req.finish(), null);
            }
            try self.roundtrip();
        }
        return self;
    }

    /// Closes the Wayland connection and releases output metadata.
    pub fn deinit(self: *WaylandClient) void {
        self.outputs.deinit(self.gpa);
        self.sock.deinit(self.gpa);
    }

    /// Reports which capture and virtual-input protocols are available.
    pub fn capabilities(self: *const WaylandClient) ProtocolCaps {
        return .{
            .has_shm = self.shm_id != 0,
            .has_seat = self.seat_id != 0,
            .has_ext_capture = self.ext_capture_mgr_id != 0 and self.ext_source_mgr_id != 0,
            .has_wlr_screencopy = self.wlr_screencopy_mgr_id != 0,
            .has_virtual_pointer = self.vptr_mgr_id != 0,
            .has_virtual_keyboard = self.vkbd_mgr_id != 0,
            .output_count = self.outputs.items.len,
        };
    }

    /// Selects the output matching `preferred_name` (or the first output if null/unmatched).
    pub fn selectOutput(self: *const WaylandClient, preferred_name: ?[]const u8) ?OutputInfo {
        if (self.outputs.items.len == 0) return null;
        if (preferred_name) |pref| {
            for (self.outputs.items) |o| {
                if (std.mem.eql(u8, o.nameSlice(), pref)) return o;
            }
        }
        return self.outputs.items[0];
    }

    /// Captures the target output (with cursor overlaid) into an owned `RgbFrame`.
    /// Prefers `ext-image-copy-capture-v1`, falling back to `zwlr-screencopy-v1`.
    pub fn captureOutput(self: *WaylandClient, preferred_monitor: ?[]const u8) WaylandError!image.RgbFrame {
        if (self.shm_id == 0) return error.MissingProtocol;
        const out = self.selectOutput(preferred_monitor) orelse return error.NoOutputFound;

        if (self.ext_capture_mgr_id != 0 and self.ext_source_mgr_id != 0) {
            if (self.captureExtCopy(out.wl_output_id)) |frame| {
                return frame;
            } else |err| {
                log.debug("ext-image-copy-capture failed ({t}), trying zwlr-screencopy", .{err});
                if (self.wlr_screencopy_mgr_id == 0) return err;
            }
        }
        if (self.wlr_screencopy_mgr_id != 0) {
            return self.captureWlrScreencopy(out.wl_output_id);
        }
        return error.MissingProtocol;
    }

    /// Moves the virtual pointer to normalized `[0, 1000]` coordinates on `preferred_monitor`.
    pub fn pointerMoveNormalized(self: *WaylandClient, preferred_monitor: ?[]const u8, nx: u32, ny: u32) WaylandError!void {
        const out = self.selectOutput(preferred_monitor) orelse return error.NoOutputFound;
        try self.ensureVirtualPointer(out.wl_output_id);
        const cx = @min(nx, 1000);
        const cy = @min(ny, 1000);
        var m = wire.MsgBuilder.init(self.vptr_id, 1); // motion_absolute
        m.putU32(self.nextTimeMs());
        m.putU32(cx);
        m.putU32(cy);
        m.putU32(1000);
        m.putU32(1000);
        try self.sock.send(m.finish(), null);
        try self.pointerFrame();
    }

    /// Presses (`pressed = true`) or releases (`pressed = false`) a mouse button.
    pub fn pointerButton(self: *WaylandClient, preferred_monitor: ?[]const u8, btn: MouseButton, pressed: bool) WaylandError!void {
        const out = self.selectOutput(preferred_monitor) orelse return error.NoOutputFound;
        try self.ensureVirtualPointer(out.wl_output_id);
        var m = wire.MsgBuilder.init(self.vptr_id, 2); // button
        m.putU32(self.nextTimeMs());
        m.putU32(@backingInt(btn));
        m.putU32(if (pressed) 1 else 0);
        try self.sock.send(m.finish(), null);
        try self.pointerFrame();
    }

    /// Sends a virtual pointer scroll step (`dx` horizontal, `dy` vertical, in wheel clicks).
    pub fn pointerScroll(self: *WaylandClient, preferred_monitor: ?[]const u8, dx: i32, dy: i32) WaylandError!void {
        const out = self.selectOutput(preferred_monitor) orelse return error.NoOutputFound;
        try self.ensureVirtualPointer(out.wl_output_id);
        if (dy != 0) {
            var a = wire.MsgBuilder.init(self.vptr_id, 7); // axis_discrete
            a.putU32(self.nextTimeMs());
            a.putU32(0); // vertical
            a.putFixed(@as(f64, @floatFromInt(dy)) * 15.0);
            a.putI32(dy);
            try self.sock.send(a.finish(), null);
        }
        if (dx != 0) {
            var a = wire.MsgBuilder.init(self.vptr_id, 7); // axis_discrete
            a.putU32(self.nextTimeMs());
            a.putU32(1); // horizontal
            a.putFixed(@as(f64, @floatFromInt(dx)) * 15.0);
            a.putI32(dx);
            try self.sock.send(a.finish(), null);
        }
        try self.pointerFrame();
    }

    /// Types arbitrary UTF-8 text (including French accents & symbols) via virtual keyboard.
    pub fn typeText(self: *WaylandClient, text: []const u8) WaylandError!void {
        try self.ensureVirtualKeyboard(null);
        const view = std.unicode.Utf8View.init(text) catch return error.InputFailed;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (keymap.lookupCodepoint(cp)) |ks| {
                try self.sendKeyStroke(ks);
            } else {
                // Reload keymap with this rare codepoint bound to dynamic slot.
                try self.loadKeymap(cp);
                try self.sendKeyStroke(.{
                    .evdev_code = keymap.dynamic_unicode_evdev_code,
                    .mods = 0,
                });
            }
        }
        try self.roundtrip();
    }

    /// Sends one named key or modifier combination (e.g. `"Ctrl+c"`, `"Return"`, `"Super+1"`).
    pub fn sendKeyCombo(self: *WaylandClient, combo: []const u8) WaylandError!void {
        const ks = keymap.parseKeyCombo(combo) orelse return error.InputFailed;
        try self.ensureVirtualKeyboard(null);
        try self.sendKeyStroke(ks);
        try self.roundtrip();
    }

    /// Flushes pending Wayland requests with a `wl_display.sync` roundtrip.
    pub fn flushSync(self: *WaylandClient) WaylandError!void {
        try self.roundtrip();
    }

    // ---- Capture backends ---------------------------------------------------

    fn captureExtCopy(self: *WaylandClient, wl_output_id: u32) WaylandError!image.RgbFrame {
        const src_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(self.ext_source_mgr_id, 0); // create_source
            m.putU32(src_id);
            m.putU32(wl_output_id);
            try self.sock.send(m.finish(), null);
        }
        defer self.sendDestroy(src_id, 0);

        const sess_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(self.ext_capture_mgr_id, 0); // create_session
            m.putU32(sess_id);
            m.putU32(src_id);
            m.putU32(1); // option bit 0 = paint_cursors
            try self.sock.send(m.finish(), null);
        }
        defer self.sendDestroy(sess_id, 1);

        var width: u32 = 0;
        var height: u32 = 0;
        var chosen_fmt: ?u32 = null;
        var sess_done = false;

        while (!sess_done) {
            const msg = try self.sock.recvMsg(self.gpa, 3000);
            if (msg.object_id == sess_id) {
                var r: wire.PayloadReader = .{ .data = msg.payload };
                switch (msg.opcode) {
                    0 => { // buffer_size
                        width = r.readU32() orelse 0;
                        height = r.readU32() orelse 0;
                    },
                    1 => { // shm_format
                        const fmt = r.readU32() orelse continue;
                        if (isSupportedShmFormat(fmt)) {
                            if (chosen_fmt == null or fmt == 0 or fmt == 1) chosen_fmt = fmt;
                        }
                    },
                    4 => sess_done = true, // done
                    5 => return error.CaptureFailed, // stopped
                    else => {},
                }
            } else {
                try self.handleGlobalEvent(msg);
            }
        }

        const fmt = chosen_fmt orelse return error.UnsupportedFormat;
        if (width == 0 or height == 0) return error.CaptureFailed;
        const stride = width * 4;
        const buf_size = @as(usize, stride) * @as(usize, height);

        var shm = try wire.ShmBuf.create("tau-extcap", buf_size);
        defer shm.deinit();

        const pool_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(self.shm_id, 0); // create_pool
            m.putU32(pool_id);
            m.putI32(@intCast(buf_size));
            try self.sock.send(m.finish(), shm.fd);
        }
        defer self.sendDestroy(pool_id, 1);

        const wl_buf_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(pool_id, 0); // create_buffer
            m.putU32(wl_buf_id);
            m.putI32(0);
            m.putI32(@intCast(width));
            m.putI32(@intCast(height));
            m.putI32(@intCast(stride));
            m.putU32(fmt);
            try self.sock.send(m.finish(), null);
        }
        defer self.sendDestroy(wl_buf_id, 0);

        const frame_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(sess_id, 0); // create_frame
            m.putU32(frame_id);
            try self.sock.send(m.finish(), null);
        }
        defer self.sendDestroy(frame_id, 0);

        {
            var attach = wire.MsgBuilder.init(frame_id, 1); // attach_buffer
            attach.putU32(wl_buf_id);
            try self.sock.send(attach.finish(), null);

            var dmg = wire.MsgBuilder.init(frame_id, 2); // damage_buffer
            dmg.putI32(0);
            dmg.putI32(0);
            dmg.putI32(@intCast(width));
            dmg.putI32(@intCast(height));
            try self.sock.send(dmg.finish(), null);

            var cap = wire.MsgBuilder.init(frame_id, 3); // capture
            try self.sock.send(cap.finish(), null);
        }

        while (true) {
            const msg = try self.sock.recvMsg(self.gpa, 4000);
            if (msg.object_id == frame_id) {
                switch (msg.opcode) {
                    3 => break, // ready
                    4 => return error.CaptureFailed, // failed
                    else => {},
                }
            } else {
                try self.handleGlobalEvent(msg);
            }
        }

        return image.shmToRgb(self.gpa, shm.bytes, width, height, stride, fmt, false);
    }

    fn captureWlrScreencopy(self: *WaylandClient, wl_output_id: u32) WaylandError!image.RgbFrame {
        const frame_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(self.wlr_screencopy_mgr_id, 0); // capture_output
            m.putU32(frame_id);
            m.putI32(1); // overlay_cursor = 1
            m.putU32(wl_output_id);
            try self.sock.send(m.finish(), null);
        }
        defer self.sendDestroy(frame_id, 1);

        var width: u32 = 0;
        var height: u32 = 0;
        var stride: u32 = 0;
        var chosen_fmt: ?u32 = null;
        var have_buffer = false;

        // Wait for buffer_done (v3) or first usable buffer event.
        while (true) {
            const msg = try self.sock.recvMsg(self.gpa, 3000);
            if (msg.object_id == frame_id) {
                var r: wire.PayloadReader = .{ .data = msg.payload };
                switch (msg.opcode) {
                    0 => { // buffer(format, width, height, stride)
                        const fmt = r.readU32() orelse continue;
                        const w = r.readU32() orelse continue;
                        const h = r.readU32() orelse continue;
                        const st = r.readU32() orelse continue;
                        if (isSupportedShmFormat(fmt) and !have_buffer) {
                            chosen_fmt = fmt;
                            width = w;
                            height = h;
                            stride = st;
                            have_buffer = true;
                            if (self.wlr_screencopy_ver < 3) break;
                        }
                    },
                    6 => break, // buffer_done
                    3 => return error.CaptureFailed, // failed
                    else => {},
                }
            } else {
                try self.handleGlobalEvent(msg);
            }
        }

        const fmt = chosen_fmt orelse return error.UnsupportedFormat;
        if (width == 0 or height == 0 or stride < width * 4) return error.CaptureFailed;
        const buf_size = @as(usize, stride) * @as(usize, height);

        var shm = try wire.ShmBuf.create("tau-scrcpy", buf_size);
        defer shm.deinit();

        const pool_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(self.shm_id, 0); // create_pool
            m.putU32(pool_id);
            m.putI32(@intCast(buf_size));
            try self.sock.send(m.finish(), shm.fd);
        }
        defer self.sendDestroy(pool_id, 1);

        const wl_buf_id = self.allocId();
        {
            var m = wire.MsgBuilder.init(pool_id, 0); // create_buffer
            m.putU32(wl_buf_id);
            m.putI32(0);
            m.putI32(@intCast(width));
            m.putI32(@intCast(height));
            m.putI32(@intCast(stride));
            m.putU32(fmt);
            try self.sock.send(m.finish(), null);
        }
        defer self.sendDestroy(wl_buf_id, 0);

        {
            var m = wire.MsgBuilder.init(frame_id, 0); // copy
            m.putU32(wl_buf_id);
            try self.sock.send(m.finish(), null);
        }

        var y_invert = false;
        while (true) {
            const msg = try self.sock.recvMsg(self.gpa, 4000);
            if (msg.object_id == frame_id) {
                var r: wire.PayloadReader = .{ .data = msg.payload };
                switch (msg.opcode) {
                    1 => { // flags
                        const fl = r.readU32() orelse 0;
                        y_invert = (fl & 1) != 0;
                    },
                    2 => break, // ready
                    3 => return error.CaptureFailed, // failed
                    else => {},
                }
            } else {
                try self.handleGlobalEvent(msg);
            }
        }

        return image.shmToRgb(self.gpa, shm.bytes, width, height, stride, fmt, y_invert);
    }

    // ---- Virtual input helpers ----------------------------------------------

    fn ensureVirtualPointer(self: *WaylandClient, wl_output_id: u32) WaylandError!void {
        if (self.vptr_mgr_id == 0) return error.MissingProtocol;
        if (self.vptr_id != 0 and self.vptr_output_id == wl_output_id) return;
        if (self.vptr_id != 0) {
            self.sendDestroy(self.vptr_id, 8);
            self.vptr_id = 0;
        }
        self.vptr_id = self.allocId();
        self.vptr_output_id = wl_output_id;
        if (self.vptr_mgr_ver >= 2) {
            var m = wire.MsgBuilder.init(self.vptr_mgr_id, 2); // create_virtual_pointer_with_output
            m.putU32(self.seat_id);
            m.putU32(wl_output_id);
            m.putU32(self.vptr_id);
            try self.sock.send(m.finish(), null);
        } else {
            var m = wire.MsgBuilder.init(self.vptr_mgr_id, 0); // create_virtual_pointer
            m.putU32(self.seat_id);
            m.putU32(self.vptr_id);
            try self.sock.send(m.finish(), null);
        }
    }

    fn pointerFrame(self: *WaylandClient) WaylandError!void {
        var f = wire.MsgBuilder.init(self.vptr_id, 4); // frame
        try self.sock.send(f.finish(), null);
    }

    fn ensureVirtualKeyboard(self: *WaylandClient, extra_cp: ?u21) WaylandError!void {
        if (self.vkbd_mgr_id == 0 or self.seat_id == 0) return error.MissingProtocol;
        if (self.vkbd_id == 0) {
            self.vkbd_id = self.allocId();
            var m = wire.MsgBuilder.init(self.vkbd_mgr_id, 0); // create_virtual_keyboard
            m.putU32(self.seat_id);
            m.putU32(self.vkbd_id);
            try self.sock.send(m.finish(), null);
            self.keymap_loaded = false;
        }
        if (!self.keymap_loaded or (extra_cp != null and self.dynamic_cp_loaded != extra_cp)) {
            try self.loadKeymap(extra_cp);
        }
    }

    fn loadKeymap(self: *WaylandClient, extra_cp: ?u21) WaylandError!void {
        const km_bytes = try keymap.buildXkbKeymap(self.gpa, extra_cp);
        defer self.gpa.free(km_bytes);

        var shm = try wire.ShmBuf.create("tau-xkb", km_bytes.len);
        defer shm.deinit();
        @memcpy(shm.bytes, km_bytes);

        var m = wire.MsgBuilder.init(self.vkbd_id, 0); // keymap(format=1, fd, size)
        m.putU32(1); // WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1
        m.putU32(@intCast(km_bytes.len));
        try self.sock.send(m.finish(), shm.fd);
        self.keymap_loaded = true;
        self.dynamic_cp_loaded = extra_cp;
    }

    fn sendKeyStroke(self: *WaylandClient, ks: keymap.KeyStroke) WaylandError!void {
        if (ks.mods != 0) {
            var mods_on = wire.MsgBuilder.init(self.vkbd_id, 2); // modifiers
            mods_on.putU32(ks.mods);
            mods_on.putU32(0);
            mods_on.putU32(0);
            mods_on.putU32(0);
            try self.sock.send(mods_on.finish(), null);
        }

        var press = wire.MsgBuilder.init(self.vkbd_id, 1); // key pressed
        press.putU32(self.nextTimeMs());
        press.putU32(ks.evdev_code);
        press.putU32(1);
        try self.sock.send(press.finish(), null);

        var rel = wire.MsgBuilder.init(self.vkbd_id, 1); // key released
        rel.putU32(self.nextTimeMs());
        rel.putU32(ks.evdev_code);
        rel.putU32(0);
        try self.sock.send(rel.finish(), null);

        if (ks.mods != 0) {
            var mods_off = wire.MsgBuilder.init(self.vkbd_id, 2); // clear modifiers
            mods_off.putU32(0);
            mods_off.putU32(0);
            mods_off.putU32(0);
            mods_off.putU32(0);
            try self.sock.send(mods_off.finish(), null);
        }
    }

    // ---- Registry & roundtrip -----------------------------------------------

    fn roundtrip(self: *WaylandClient) WaylandError!void {
        const cb_id = self.allocId();
        var sync = wire.MsgBuilder.init(1, 0); // wl_display.sync
        sync.putU32(cb_id);
        try self.sock.send(sync.finish(), null);

        while (true) {
            const msg = try self.sock.recvMsg(self.gpa, 3000);
            if (msg.object_id == cb_id and msg.opcode == 0) return; // wl_callback.done
            try self.handleGlobalEvent(msg);
        }
    }

    fn handleGlobalEvent(self: *WaylandClient, msg: wire.WireMsg) WaylandError!void {
        if (msg.object_id == 1 and msg.opcode == 0) {
            // wl_display.error(object_id, code, message)
            var r: wire.PayloadReader = .{ .data = msg.payload };
            const oid = r.readU32() orelse 0;
            const code = r.readU32() orelse 0;
            const text = r.readString() orelse "";
            log.warn("wayland display error obj={d} code={d}: {s}", .{ oid, code, text });
            return;
        }
        if (msg.object_id == self.registry_id and msg.opcode == 0) {
            var r: wire.PayloadReader = .{ .data = msg.payload };
            const name = r.readU32() orelse return;
            const iface = r.readString() orelse return;
            const ver = r.readU32() orelse return;
            try self.bindIfRelevant(name, iface, ver);
            return;
        }
        // Check wl_output & zxdg_output_v1 events.
        for (self.outputs.items) |*out| {
            if (msg.object_id == out.wl_output_id) {
                var r: wire.PayloadReader = .{ .data = msg.payload };
                switch (msg.opcode) {
                    0 => { // geometry(x, y, ...)
                        out.x = r.readI32() orelse out.x;
                        out.y = r.readI32() orelse out.y;
                    },
                    1 => { // mode(flags, width, height, refresh)
                        const flags = r.readU32() orelse 0;
                        const w = r.readI32() orelse 0;
                        const h = r.readI32() orelse 0;
                        if ((flags & 1) != 0) { // WL_OUTPUT_MODE_CURRENT
                            out.width = w;
                            out.height = h;
                        }
                    },
                    3 => { // scale
                        out.scale = r.readI32() orelse out.scale;
                    },
                    4 => { // name (wl_output v4)
                        if (r.readString()) |nm| out.setName(nm);
                    },
                    else => {},
                }
                return;
            }
            if (out.xdg_output_id != 0 and msg.object_id == out.xdg_output_id) {
                var r: wire.PayloadReader = .{ .data = msg.payload };
                switch (msg.opcode) {
                    0 => { // logical_position
                        out.x = r.readI32() orelse out.x;
                        out.y = r.readI32() orelse out.y;
                    },
                    1 => { // logical_size
                        out.logical_width = r.readI32() orelse out.logical_width;
                        out.logical_height = r.readI32() orelse out.logical_height;
                    },
                    3 => { // name
                        if (r.readString()) |nm| out.setName(nm);
                    },
                    else => {},
                }
                return;
            }
        }
    }

    fn bindIfRelevant(self: *WaylandClient, name: u32, iface: []const u8, ver: u32) WaylandError!void {
        if (std.mem.eql(u8, iface, "wl_shm") and self.shm_id == 0) {
            self.shm_id = try self.bindGlobal(name, iface, @min(ver, 1));
        } else if (std.mem.eql(u8, iface, "wl_seat") and self.seat_id == 0) {
            self.seat_id = try self.bindGlobal(name, iface, @min(ver, 7));
        } else if (std.mem.eql(u8, iface, "wl_output")) {
            const oid = try self.bindGlobal(name, iface, @min(ver, 4));
            try self.outputs.append(self.gpa, .{ .global_name = name, .wl_output_id = oid });
        } else if (std.mem.eql(u8, iface, "zxdg_output_manager_v1") and self.xdg_output_mgr_id == 0) {
            self.xdg_output_mgr_id = try self.bindGlobal(name, iface, @min(ver, 3));
        } else if (std.mem.eql(u8, iface, "ext_output_image_capture_source_manager_v1") and self.ext_source_mgr_id == 0) {
            self.ext_source_mgr_id = try self.bindGlobal(name, iface, 1);
        } else if (std.mem.eql(u8, iface, "ext_image_copy_capture_manager_v1") and self.ext_capture_mgr_id == 0) {
            self.ext_capture_mgr_id = try self.bindGlobal(name, iface, 1);
        } else if (std.mem.eql(u8, iface, "zwlr_screencopy_manager_v1") and self.wlr_screencopy_mgr_id == 0) {
            self.wlr_screencopy_ver = @min(ver, 3);
            self.wlr_screencopy_mgr_id = try self.bindGlobal(name, iface, self.wlr_screencopy_ver);
        } else if (std.mem.eql(u8, iface, "zwlr_virtual_pointer_manager_v1") and self.vptr_mgr_id == 0) {
            self.vptr_mgr_ver = @min(ver, 2);
            self.vptr_mgr_id = try self.bindGlobal(name, iface, self.vptr_mgr_ver);
        } else if (std.mem.eql(u8, iface, "zwp_virtual_keyboard_manager_v1") and self.vkbd_mgr_id == 0) {
            self.vkbd_mgr_id = try self.bindGlobal(name, iface, 1);
        }
    }

    fn bindGlobal(self: *WaylandClient, name: u32, iface: []const u8, ver: u32) WaylandError!u32 {
        const new_id = self.allocId();
        var m = wire.MsgBuilder.init(self.registry_id, 0); // wl_registry.bind
        m.putU32(name);
        m.putString(iface);
        m.putU32(ver);
        m.putU32(new_id);
        try self.sock.send(m.finish(), null);
        return new_id;
    }

    fn sendDestroy(self: *WaylandClient, obj_id: u32, opcode: u16) void {
        var m = wire.MsgBuilder.init(obj_id, opcode);
        self.sock.send(m.finish(), null) catch |err| {
            log.debug("wayland destroy({d}) skipped: {t}", .{ obj_id, err });
        };
    }

    fn allocId(self: *WaylandClient) u32 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn nextTimeMs(self: *WaylandClient) u32 {
        self.monotonic_ms +%= 5;
        return self.monotonic_ms;
    }
};

fn isSupportedShmFormat(fmt: u32) bool {
    return switch (@as(image.ShmFormat, @fromBackingInt(@intCast(fmt)))) {
        .argb8888, .xrgb8888, .abgr8888, .xbgr8888 => true,
        _ => false,
    };
}

test "OutputInfo name buffer stores and slices monitor names safely" {
    var o: OutputInfo = .{ .global_name = 1, .wl_output_id = 10, .width = 2560, .height = 1440 };
    o.setName("DP-1");
    try std.testing.expectEqualStrings("DP-1", o.nameSlice());
}
