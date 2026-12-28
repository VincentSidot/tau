//! Searchable list of every command (`Ctrl+P`), drawn in the drawer.
//! Zero heap allocations on key handling or rendering: filters static command descriptors
//! live by label, description, or keybind and displays each command's shortcut on the right
//! so users naturally learn `Ctrl+X` chords and global bindings.

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const input = @import("../input.zig");
const layout = @import("../layout.zig");
const drawer_mod = @import("drawer.zig");

const Surface = buffer.Surface;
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

/// Fuzzy-filterable command palette widget (zero steady-state heap allocations).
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

    /// Whole width, up to ten commands.
    pub fn measure(self: *const CommandPalette, avail: layout.SizeLimits) layout.SizeHint {
        const h = @min(avail.max_h, self.drawer().height(10));
        return .{ .min = .{ .w = @min(avail.max_w, 20), .h = @min(avail.max_h, 3) }, .preferred = .{ .w = avail.max_w, .h = h }, .max = .{ .w = avail.max_w, .h = h } };
    }

    /// Draws the commands that match; what is typed shows on the line where one writes.
    pub fn render(self: *const CommandPalette, surf: Surface, theme: Theme) void {
        if (self.open) self.drawer().render(surf, theme, self);
    }

    /// One row of the list, for `Drawer`.
    pub fn row(self: *const CommandPalette, i: usize, _: *drawer_mod.RowBuf) drawer_mod.Row {
        const it = self.matchAt(i) orelse return .{ .name = "" };
        return .{ .name = it.label, .detail = it.description, .right = it.keybind };
    }

    fn drawer(self: *const CommandPalette) drawer_mod.Drawer {
        return .{ .title = "Everything", .empty = "No command has this name", .count = self.matchCount(), .selected = self.selected, .name_cols = 30 };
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
