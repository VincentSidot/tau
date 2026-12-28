//! Fuzzy-filterable `SelectList` popup/palette widget used for `/slash` command
//! autocomplete, `@file` pickers, branch switchers, and command palettes.

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const drawer_mod = @import("drawer.zig");

const Allocator = std.mem.Allocator;

/// One selectable entry in a `SelectList`.
pub const Item = struct {
    label: []const u8,
    detail: []const u8 = "",
    tag: u32 = 0,
};

/// Fuzzy-filterable selection list with content-driven `measure()`.
pub const SelectList = struct {
    items: []const Item = &.{},
    filtered: std.ArrayList(u32) = .empty,
    scores: std.ArrayList(u32) = .empty,
    selected_idx: usize = 0,
    title: []const u8 = "",
    /// Said beside the title.
    aside: []const u8 = "",
    max_visible: u16 = 8,

    /// Releases retained filter index buffers.
    pub fn deinit(self: *SelectList, gpa: Allocator) void {
        self.filtered.deinit(gpa);
        self.scores.deinit(gpa);
    }

    /// Recomputes filtered item indices matching `query` (case-insensitive fuzzy
    /// subsequence scoring) with zero steady-state allocations after warmup.
    pub fn setFilter(self: *SelectList, gpa: Allocator, items: []const Item, query: []const u8) Allocator.Error!void {
        self.items = items;
        self.filtered.clearRetainingCapacity();
        self.scores.clearRetainingCapacity();

        for (items, 0..) |it, idx| {
            if (fuzzyScore(it.label, query)) |sc| {
                try self.filtered.append(gpa, @intCast(idx));
                try self.scores.append(gpa, sc);
            }
        }

        // Insertion sort descending by score (N is small: slash commands / palette items).
        const n = self.filtered.items.len;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const key_id = self.filtered.items[i];
            const key_sc = self.scores.items[i];
            var j = i;
            while (j > 0 and self.scores.items[j - 1] < key_sc) : (j -= 1) {
                self.filtered.items[j] = self.filtered.items[j - 1];
                self.scores.items[j] = self.scores.items[j - 1];
            }
            self.filtered.items[j] = key_id;
            self.scores.items[j] = key_sc;
        }

        if (self.filtered.items.len == 0) {
            self.selected_idx = 0;
        } else if (self.selected_idx >= self.filtered.items.len) {
            self.selected_idx = self.filtered.items.len - 1;
        }
    }

    /// Moves selection up with wrap-around.
    pub fn moveUp(self: *SelectList) void {
        if (self.filtered.items.len == 0) return;
        self.selected_idx = if (self.selected_idx == 0)
            self.filtered.items.len - 1
        else
            self.selected_idx - 1;
    }

    /// Moves selection down with wrap-around.
    pub fn moveDown(self: *SelectList) void {
        if (self.filtered.items.len == 0) return;
        self.selected_idx = (self.selected_idx + 1) % self.filtered.items.len;
    }

    /// Returns the currently highlighted `Item`, or `null` if no matches.
    pub fn selected(self: *const SelectList) ?Item {
        if (self.selected_idx >= self.filtered.items.len) return null;
        return self.items[self.filtered.items[self.selected_idx]];
    }

    /// Returns the number of matching items.
    pub fn matchCount(self: *const SelectList) usize {
        return self.filtered.items.len;
    }

    /// Whole width, as many rows as there are matches up to `max_visible`.
    pub fn measure(self: *const SelectList, avail: layout.SizeLimits) layout.SizeHint {
        if (self.filtered.items.len == 0) return .{};
        const h = @min(avail.max_h, self.drawer().height(self.max_visible));
        return .{
            .min = .{ .w = @min(avail.max_w, 20), .h = @min(avail.max_h, 2) },
            .preferred = .{ .w = avail.max_w, .h = h },
            .max = .{ .w = avail.max_w, .h = h },
            .priority = 160,
            .collapsible = true,
        };
    }

    /// Renders the filtered selection list onto `surf`.
    pub fn render(self: *const SelectList, surf: buffer.Surface, theme: style.Theme) void {
        if (self.filtered.items.len == 0) return;
        self.drawer().render(surf, theme, self);
    }

    /// One row of the list, for `Drawer`.
    pub fn row(self: *const SelectList, i: usize, _: *drawer_mod.RowBuf) drawer_mod.Row {
        const it = self.items[self.filtered.items[i]];
        return .{ .name = it.label, .detail = it.detail };
    }

    fn drawer(self: *const SelectList) drawer_mod.Drawer {
        return .{ .title = self.title, .aside = self.aside, .count = self.filtered.items.len, .selected = self.selected_idx, .name_cols = 14 };
    }
};

/// Case-insensitive subsequence fuzzy scorer (higher score = tighter match).
pub fn fuzzyScore(haystack: []const u8, needle: []const u8) ?u32 {
    if (needle.len == 0) return 1;
    var score: u32 = 1;
    var hi: usize = 0;
    var streak: u32 = 0;
    for (needle, 0..) |nc, ni| {
        const nl = std.ascii.toLower(nc);
        var found = false;
        while (hi < haystack.len) : (hi += 1) {
            if (std.ascii.toLower(haystack[hi]) == nl) {
                score += 10 + streak * 5;
                if (hi == ni) score += 25; // exact prefix bonus
                if (hi == 0 or haystack[hi - 1] == '/' or haystack[hi - 1] == '_' or haystack[hi - 1] == '-') {
                    score += 15; // word boundary bonus
                }
                streak += 1;
                hi += 1;
                found = true;
                break;
            }
            streak = 0;
        }
        if (!found) return null;
    }
    return score;
}

// ---- Unit tests ------------------------------------------------------------

test "SelectList fuzzy-ranks prefix matches above subsequence matches" {
    const gpa = std.testing.allocator;
    const cmds = [_]Item{
        .{ .label = "/branches", .detail = "list DAG branches" },
        .{ .label = "/branch", .detail = "switch branch" },
        .{ .label = "/help", .detail = "show commands" },
    };
    var sel: SelectList = .{};
    defer sel.deinit(gpa);

    try sel.setFilter(gpa, &cmds, "/br");
    try std.testing.expectEqual(@as(usize, 2), sel.matchCount());
    try std.testing.expectEqualStrings("/branches", sel.selected().?.label);
    sel.moveDown();
    try std.testing.expectEqualStrings("/branch", sel.selected().?.label);
}
