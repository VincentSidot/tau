//! VS Code-style top-anchored searchable Command Palette popup (`Ctrl+Shift+P`).
//! Zero heap allocations on key handling or rendering: filters static command descriptors
//! live by label, description, or keybind and displays each command's shortcut on the right
//! so users naturally learn `Ctrl+X` chords and global bindings.

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const input = @import("../input.zig");
const unicode = @import("../unicode.zig");

const Surface = buffer.Surface;
const Rect = buffer.Rect;
const Theme = style.Theme;

/// One searchable command entry displayed inside `CommandPalette`.
pub const PaletteItem = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8 = "",
    keybind: []const u8 = "",
};

/// Result returned by `CommandPalette.handleKey`.
pub const Outcome = union(enum) {
    ignored,
    updated,
    dismissed,
    execute: []const u8,
};

/// Top-anchored fuzzy-filterable command palette widget (zero steady-state heap allocations).
pub const CommandPalette = struct {
    open: bool = false,
    items: []const PaletteItem = &.{},
    query_buf: [64]u8 = undefined,
    query_len: usize = 0,
    selected: usize = 0,

    /// Opens the palette over `items` and resets the filter query and selection.
    pub fn openWith(self: *CommandPalette, items: []const PaletteItem) void {
        self.items = items;
        self.query_len = 0;
        self.selected = 0;
        self.open = true;
    }

    /// Closes the palette cleanly.
    pub fn close(self: *CommandPalette) void {
        self.open = false;
        self.query_len = 0;
        self.selected = 0;
    }

    /// Returns the active filter query slice.
    pub fn query(self: *const CommandPalette) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    /// Counts how many items match the current query.
    pub fn matchCount(self: *const CommandPalette) usize {
        var n: usize = 0;
        for (self.items) |it| {
            if (matchesQuery(it, self.query())) n += 1;
        }
        return n;
    }

    /// Returns the `target_idx`-th matching item, or `null`.
    pub fn matchAt(self: *const CommandPalette, target_idx: usize) ?PaletteItem {
        var n: usize = 0;
        for (self.items) |it| {
            if (!matchesQuery(it, self.query())) continue;
            if (n == target_idx) return it;
            n += 1;
        }
        return null;
    }

    /// Handles keyboard navigation, incremental filtering, Enter execution, and Esc dismissal.
    pub fn handleKey(self: *CommandPalette, k: input.KeyEvent) Outcome {
        if (!self.open or k.kind == .release) return .ignored;
        switch (k.code) {
            .escape => {
                self.close();
                return .dismissed;
            },
            .enter => {
                const chosen = self.matchAt(self.selected) orelse {
                    self.close();
                    return .dismissed;
                };
                const id = chosen.id;
                self.close();
                return .{ .execute = id };
            },
            .up => {
                const cnt = self.matchCount();
                if (cnt > 0) {
                    self.selected = if (self.selected == 0) cnt - 1 else self.selected - 1;
                }
                return .updated;
            },
            .down => {
                const cnt = self.matchCount();
                if (cnt > 0) {
                    self.selected = (self.selected + 1) % cnt;
                }
                return .updated;
            },
            .backspace => {
                if (self.query_len > 0) {
                    self.query_len -= 1;
                    self.selected = 0;
                }
                return .updated;
            },
            .char => |cp| {
                if (k.mods.ctrl and (cp == 'c' or cp == 'C')) {
                    self.close();
                    return .dismissed;
                }
                if (k.mods.ctrl or k.mods.alt) return .ignored;
                if (cp < 0x20 or cp > 0x7E) return .ignored;
                if (self.query_len < self.query_buf.len) {
                    self.query_buf[self.query_len] = @intCast(cp);
                    self.query_len += 1;
                    self.selected = 0;
                }
                return .updated;
            },
            else => return .ignored,
        }
    }

    /// Computes a centered top-of-screen popup rectangle inside `full`.
    pub fn computeRect(self: *const CommandPalette, full: Rect) Rect {
        if (full.w < 24 or full.h < 7) return full;
        const max_w: u16 = @min(@as(u16, 76), full.w -| 4);
        const visible_rows: u16 = @intCast(@min(@max(self.matchCount(), 1), 10));
        const h: u16 = @min(visible_rows + 5, full.h -| 2);
        const x: u16 = full.x + (full.w -| max_w) / 2;
        const y: u16 = full.y + @min(@as(u16, 1), full.h -| h);
        return .{ .x = x, .y = y, .w = max_w, .h = h };
    }

    /// Renders the palette popup onto `surf`.
    pub fn render(self: *const CommandPalette, surf: Surface, theme: Theme) void {
        if (!self.open or surf.width() < 16 or surf.height() < 6) return;
        const bg = theme.code_block.bg;
        const base = theme.text.withBg(bg);
        const muted = theme.muted.withBg(bg);
        const border_st = theme.accent.withBg(bg);
        const kb_st = theme.accent_soft.withBg(bg);

        surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() }, ' ', base);
        surf.drawBox(
            .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() },
            .rounded,
            border_st,
            "Command Palette",
            theme.accent.merge(.{ .attrs = .{ .bold = true } }).withBg(bg),
        );

        // Search input row (y = 1).
        const inner_w = surf.width() -| 4;
        _ = surf.putText(2, 1, "> ", theme.accent.withBg(bg));
        if (self.query_len == 0) {
            _ = surf.putText(4, 1, unicode.truncateToWidth("Type a command or keybind…", inner_w -| 2).slice, muted);
        } else {
            const q = unicode.truncateToWidth(self.query(), inner_w -| 3).slice;
            const qw = surf.putText(4, 1, q, base);
            _ = surf.putText(4 + qw, 1, "█", theme.accent.withBg(bg));
        }

        // Separator (y = 2).
        surf.drawHLine(1, 2, surf.width() -| 2, '─', theme.border.withBg(bg));

        // Filtered rows (y = 3 .. height - 2).
        const max_rows: usize = surf.height() -| 5;
        const total = self.matchCount();
        if (total == 0) {
            _ = surf.putText(2, 3, "No matching commands", muted);
        } else {
            const sel = @min(self.selected, total - 1);
            const start_idx: usize = if (sel >= max_rows and max_rows > 0) sel - max_rows + 1 else 0;
            var row: usize = 0;
            while (row < max_rows and start_idx + row < total) : (row += 1) {
                const idx = start_idx + row;
                const item = self.matchAt(idx) orelse break;
                const y: u16 = @intCast(3 + row);
                const is_sel = idx == sel;
                const row_bg = if (is_sel) theme.selection.bg else bg;
                const row_st = if (is_sel) theme.selection else base;
                const desc_st = if (is_sel) theme.selection else muted;
                const key_st = if (is_sel)
                    theme.accent.merge(.{ .attrs = .{ .bold = true } }).withBg(row_bg)
                else
                    kb_st;

                surf.fill(.{ .x = 1, .y = y, .w = surf.width() -| 2, .h = 1 }, ' ', row_st);
                const kb_w: u16 = @intCast(@min(unicode.displayWidth(item.keybind), surf.width() / 2));
                const left_avail: u16 = surf.width() -| (4 + kb_w + (if (kb_w > 0) @as(u16, 2) else 0));

                const lbl_cut = unicode.truncateToWidth(item.label, left_avail).slice;
                const lw = surf.putText(2, y, lbl_cut, if (is_sel) row_st.merge(.{ .attrs = .{ .bold = true } }) else row_st);
                if (item.description.len > 0 and left_avail > lw + 3) {
                    const rem = left_avail -| (lw + 2);
                    const dcut = unicode.truncateToWidth(item.description, rem).slice;
                    _ = surf.putText(2 + lw + 2, y, dcut, desc_st);
                }
                if (kb_w > 0 and surf.width() > kb_w + 2) {
                    const kx = surf.width() -| (kb_w + 2);
                    _ = surf.putText(kx, y, item.keybind, key_st);
                }
            }
        }

        // Footer hint on bottom border.
        const hint = " ↑↓ navigate · Enter run · Esc close ";
        if (surf.width() > hint.len + 2) {
            _ = surf.putText(2, surf.height() - 1, hint, muted);
        }
    }
};

fn matchesQuery(item: PaletteItem, q: []const u8) bool {
    if (q.len == 0) return true;
    return containsIgnoreCase(item.label, q) or
        containsIgnoreCase(item.description, q) or
        containsIgnoreCase(item.keybind, q);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

test "CommandPalette filters by label/keybind, navigates, and executes selected command" {
    const items = [_]PaletteItem{
        .{ .id = "send_now", .label = "Send steer now", .description = "Interrupt turn and send", .keybind = "Ctrl+X s" },
        .{ .id = "promote", .label = "Promote queue to steer", .description = "Move queued msg to steer", .keybind = "Ctrl+X p" },
        .{ .id = "usage", .label = "Session usage & VRAM", .description = "Open telemetry modal", .keybind = "Ctrl+X u" },
    };
    var pal: CommandPalette = .{};
    pal.openWith(&items);
    try std.testing.expectEqual(@as(usize, 3), pal.matchCount());

    // Filter by keybind substring "x p".
    _ = pal.handleKey(.{ .code = .{ .char = 'x' } });
    _ = pal.handleKey(.{ .code = .{ .char = ' ' } });
    _ = pal.handleKey(.{ .code = .{ .char = 'p' } });
    try std.testing.expectEqual(@as(usize, 1), pal.matchCount());

    const out = pal.handleKey(.{ .code = .enter });
    try std.testing.expect(out == .execute);
    try std.testing.expectEqualStrings("promote", out.execute);
    try std.testing.expect(!pal.open);
}
