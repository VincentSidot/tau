//! Interactive LLM preset picker & hot-swap modal (`/model`, `#27`).
//! Displays Neutrino Unified AI Daemon presets (`loaded` / `loading` / `unloaded`),
//! context length, vision capability, and VRAM footprint, with 1-key load/unload.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const input = @import("../input.zig");
const drawer_mod = @import("drawer.zig");

/// Outcome returned by `ModelModal.handleKey`.
pub const KeyOutcome = union(enum) {
    none,
    consumed,
    load: struct { model: []const u8, force: bool },
    unload: struct { force: bool },
};

/// Stateful interactive model picker modal (`↑/↓`, `Enter` load, `u` unload, `f` force, `Esc` close).
pub const ModelModal = struct {
    open: bool = false,
    loading: bool = false,
    force: bool = false,
    selected: usize = 0,
    models: []const protocol.ModelInfo = &.{},
    active_model: []const u8 = "none",

    /// Opens the modal and selects the currently loaded model (or row 0).
    pub fn show(self: *ModelModal, models: []const protocol.ModelInfo, active_model: []const u8) void {
        self.open = true;
        self.loading = false;
        self.models = models;
        self.active_model = active_model;
        self.selected = 0;
        for (models, 0..) |m, i| {
            if (m.status == .loaded or std.mem.eql(u8, m.id, active_model)) {
                self.selected = i;
                break;
            }
        }
    }

    /// Closes the modal cleanly.
    pub fn close(self: *ModelModal) void {
        self.open = false;
    }

    /// Whole width, up to ten models and a sentence on the chosen one.
    pub fn measure(self: *const ModelModal, avail: layout.SizeLimits) layout.SizeHint {
        const h = @min(avail.max_h, self.drawer().height(10));
        return .{ .min = .{ .w = @min(avail.max_w, 20), .h = @min(avail.max_h, 3) }, .preferred = .{ .w = avail.max_w, .h = h }, .max = .{ .w = avail.max_w, .h = h } };
    }

    /// Handles keyboard input while `self.open` is true.
    pub fn handleKey(self: *ModelModal, k: input.KeyEvent) KeyOutcome {
        if (!self.open) return .none;
        switch (k.code) {
            .escape => {
                self.open = false;
                return .consumed;
            },
            .up => {
                if (self.selected > 0) self.selected -= 1;
                return .consumed;
            },
            .down => {
                if (self.selected + 1 < self.models.len) self.selected += 1;
                return .consumed;
            },
            .enter => {
                if (self.selected < self.models.len) {
                    const id = self.models[self.selected].id;
                    self.open = false;
                    return .{ .load = .{ .model = id, .force = self.force } };
                }
                return .consumed;
            },
            .char => |cp| {
                if (k.mods.ctrl or k.mods.alt) return .consumed;
                switch (cp) {
                    'q', 'Q' => {
                        self.open = false;
                        return .consumed;
                    },
                    'k', 'K' => {
                        if (self.selected > 0) self.selected -= 1;
                        return .consumed;
                    },
                    'j', 'J' => {
                        if (self.selected + 1 < self.models.len) self.selected += 1;
                        return .consumed;
                    },
                    'f', 'F' => {
                        self.force = !self.force;
                        return .consumed;
                    },
                    'u', 'U' => {
                        self.open = false;
                        return .{ .unload = .{ .force = self.force } };
                    },
                    else => return .consumed,
                }
            },
            else => return .consumed,
        }
    }

    /// Draws the models tau can load.
    pub fn render(self: *const ModelModal, surf: buffer.Surface, theme: style.Theme) void {
        self.drawer().render(surf, theme, self);
    }

    /// One row of the list, for `Drawer`.
    pub fn row(self: *const ModelModal, i: usize, buf: *drawer_mod.RowBuf) drawer_mod.Row {
        const m = self.models[i];
        var ctx_b: [16]u8 = undefined;
        const ctx = if (m.max_model_len > 0) protocol.fmt.formatTokensCompact(&ctx_b, m.max_model_len) else "";
        var size_b: [16]u8 = undefined;
        const size = if (m.vram_mib > 0) std.mem.print(&size_b, "{d:.1} GB", .{@as(f64, @floatFromInt(m.vram_mib)) / 1024.0}) catch "" else "";
        return .{
            .name = m.id,
            .detail = m.architecture,
            .right = std.mem.print(buf, "{s:>6}   {s:<4}  {s:>8}", .{ ctx, if (m.vision) "sees" else "", size }) catch "",
            .hue = if (m.status == .unloaded) null else .write,
            .hollow = m.status == .loading,
        };
    }

    fn drawer(self: *const ModelModal) drawer_mod.Drawer {
        const note = if (self.selected < self.models.len) self.models[self.selected].description else "";
        return .{
            .title = "Models",
            .aside = if (self.force) "even if it is busy" else "",
            .note = if (note.len > 0) note else " ",
            .empty = if (self.loading) "Asking the card" else "The card has no model to offer",
            .count = self.models.len,
            .selected = self.selected,
            .squares = true,
            .name_cols = 30,
        };
    }
};
