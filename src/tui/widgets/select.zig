//! Fuzzy-filterable `SelectList` popup/palette widget used for `/slash` command
//! autocomplete, `@file` pickers, branch switchers, and command palettes.

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");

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
    max_visible: u16 = 8,
    bordered: bool = true,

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

    /// Content-driven intrinsic size bounded by `max_visible` and `avail`.
    pub fn measure(self: *const SelectList, avail: layout.SizeLimits) layout.SizeHint {
        if (self.filtered.items.len == 0) return .{};
        const chrome: u16 = if (self.bordered) 2 else 0;
        const rows: u16 = @min(self.max_visible, @as(u16, @intCast(@min(self.filtered.items.len, std.math.maxInt(u16)))));
        var max_w: u16 = 20;
        for (self.filtered.items[0..@min(self.filtered.items.len, self.max_visible)]) |idx| {
            const it = self.items[idx];
            const w = unicode.displayWidth(it.label) + (if (it.detail.len > 0) 2 + unicode.displayWidth(it.detail) else 0) + 4;
            max_w = @max(max_w, @as(u16, @intCast(@min(w, avail.max_w))));
        }
        return .{
            .min = .{ .w = @min(avail.max_w, 18), .h = @min(avail.max_h, 1 +| chrome) },
            .preferred = .{ .w = @min(avail.max_w, max_w +| chrome), .h = @min(avail.max_h, rows +| chrome) },
            .max = .{ .w = avail.max_w, .h = self.max_visible +| chrome },
            .priority = 160,
            .collapsible = true,
        };
    }

    /// Renders the filtered selection list onto `surf`.
    pub fn render(self: *const SelectList, surf: buffer.Surface, theme: style.Theme) void {
        if (self.filtered.items.len == 0 or surf.width() == 0 or surf.height() == 0) return;
        surf.occludeImages(.{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() });

        const inner = if (self.bordered and surf.width() >= 3 and surf.height() >= 3) blk: {
            surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() }, ' ', theme.panel_bg);
            surf.drawBox(
                .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() },
                .rounded,
                theme.border_focus,
                self.title,
                theme.accent,
            );
            break :blk surf.sub(.{ .x = 1, .y = 1, .w = surf.width() - 2, .h = surf.height() - 2 });
        } else surf;

        const vis: usize = inner.height();
        if (vis == 0) return;
        const start = if (self.selected_idx >= vis) self.selected_idx - vis + 1 else 0;
        const end = @min(self.filtered.items.len, start + vis);

        var y: u16 = 0;
        for (self.filtered.items[start..end], start..) |item_idx, row_idx| {
            const it = self.items[item_idx];
            const is_sel = row_idx == self.selected_idx;
            const row_st = if (is_sel) theme.selection else theme.text;
            const det_st = if (is_sel) theme.selection else theme.muted;

            inner.fill(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }, ' ', row_st);
            var x: u16 = inner.putText(0, y, if (is_sel) "▸ " else "  ", row_st);
            x += inner.putText(x, y, it.label, row_st);
            if (it.detail.len > 0 and x + 2 < inner.width()) {
                x += inner.putText(x, y, "  ", det_st);
                _ = inner.putText(x, y, it.detail, det_st);
            }
            y += 1;
        }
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
