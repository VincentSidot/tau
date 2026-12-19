//! Centered interactive LLM preset picker & hot-swap modal (`/model`, `#27`).
//! Displays Neutrino Unified AI Daemon presets (`loaded` / `loading` / `unloaded`),
//! context length, vision capability, and VRAM footprint, with 1-key load/unload.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const input = @import("../input.zig");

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

    /// Computes desired centered modal size within `avail`.
    pub fn measure(self: *const ModelModal, avail: layout.SizeLimits) layout.SizeHint {
        const rows: u16 = @intCast(@min(@max(self.models.len, 1), 10));
        const h: u16 = @min(avail.max_h, rows + 7);
        const w: u16 = @min(avail.max_w, 76);
        return .{
            .min = .{ .w = @min(avail.max_w, 40), .h = @min(avail.max_h, 7) },
            .preferred = .{ .w = w, .h = h },
            .max = .{ .w = w, .h = h },
        };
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

    /// Renders the centered model picker modal into `surf`.
    pub fn render(self: *const ModelModal, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 20 or surf.height() < 6) return;
        const bg = theme.text.withBg(theme.code_block.bg);
        surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() }, ' ', bg);
        const title_st = theme.accent.merge(.{ .attrs = .{ .bold = true } }).withBg(bg.bg);
        surf.drawBox(
            .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() },
            .rounded,
            theme.accent.withBg(bg.bg),
            "Models · Neutrino Unified Daemon",
            title_st,
        );

        const inner_w = surf.width() -| 4;
        var y: u16 = 2;
        if (self.loading) {
            _ = surf.putText(2, y, "Loading presets from daemon…", theme.muted.withBg(bg.bg));
        } else if (self.models.len == 0) {
            _ = surf.putText(2, y, "No model presets reported by GET /models.", theme.muted.withBg(bg.bg));
        } else {
            const max_rows: usize = @intCast(surf.height() -| 6);
            const count = @min(self.models.len, max_rows);
            for (self.models[0..count], 0..) |m, idx| {
                const is_sel = idx == self.selected;
                const row_st = if (is_sel) theme.selection else bg;
                if (is_sel) {
                    surf.fill(.{ .x = 1, .y = y, .w = surf.width() -| 2, .h = 1 }, ' ', row_st);
                }
                const dot: []const u8 = switch (m.status) {
                    .loaded => "●",
                    .loading => "◐",
                    .unloaded => "○",
                };
                const dot_st = switch (m.status) {
                    .loaded => theme.success.withBg(row_st.bg),
                    .loading => theme.warning.withBg(row_st.bg),
                    .unloaded => theme.muted.withBg(row_st.bg),
                };
                var x: u16 = 2;
                x += surf.putText(x, y, if (is_sel) "▸ " else "  ", row_st);
                x += surf.putText(x, y, dot, dot_st);
                x += surf.putText(x, y, " ", row_st);

                var ctx_b: [16]u8 = undefined;
                const ctx_s = if (m.max_model_len > 0) protocol.fmt.formatTokensCompact(&ctx_b, m.max_model_len) else "?";
                var line_buf: [192]u8 = undefined;
                var vb: [24]u8 = undefined;
                const vram_s: []const u8 = if (m.vram_mib > 0)
                    (std.mem.print(&vb, " · {d}MiB", .{m.vram_mib}) catch "")
                else
                    "";
                const vis_s: []const u8 = if (m.vision) " · vis" else "";
                const arch_s: []const u8 = if (m.architecture.len > 0) m.architecture else "llm";
                const row_txt = std.mem.print(&line_buf, "{s}  [{s}]  {s} · ctx {s}{s}{s}", .{
                    m.id, m.status.label(), arch_s, ctx_s, vis_s, vram_s,
                }) catch m.id;
                const clip = unicode.truncateToWidth(row_txt, inner_w -| 4).slice;
                _ = surf.putText(x, y, clip, row_st);
                y += 1;
            }
            if (self.selected < self.models.len and self.models[self.selected].description.len > 0 and surf.height() >= 7) {
                const desc_y = surf.height() -| 3;
                const dclip = unicode.truncateToWidth(self.models[self.selected].description, inner_w).slice;
                _ = surf.putText(2, desc_y, dclip, theme.muted.withBg(bg.bg));
            }
        }

        const foot_y = surf.height() -| 2;
        var fbuf: [96]u8 = undefined;
        const foot = std.mem.print(&fbuf, "[↑↓] Select  [Enter] Load  [u] Unload  [f] Force:{s}  [Esc] Close", .{
            if (self.force) "ON" else "OFF",
        }) catch "[Enter] Load [u] Unload [Esc] Close";
        _ = surf.putText(2, foot_y, unicode.truncateToWidth(foot, inner_w).slice, theme.muted.withBg(bg.bg));
    }
};
