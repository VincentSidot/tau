//! Reusable chrome & live telemetry widgets: `StatusBar`, adaptive multi-segment
//! `StackedBar` (VRAM/RAM with ceiling tick), `VuMeter`, and `Spinner`.

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");

/// Single-line responsive status bar with left, center, and right-aligned text.
pub const StatusBar = struct {
    left: []const u8 = "",
    center: []const u8 = "",
    right: []const u8 = "",
    bar_style: ?style.Style = null,

    /// 1-row collapsible status bar (collapses gracefully on ultra-short terminals).
    pub fn measure(self: *const StatusBar, avail: layout.SizeLimits) layout.SizeHint {
        _ = self;
        return .{
            .min = .{ .w = @min(avail.max_w, 10), .h = 1 },
            .preferred = .{ .w = avail.max_w, .h = 1 },
            .max = .{ .w = avail.max_w, .h = 1 },
            .priority = 30,
            .collapsible = true,
        };
    }

    /// Renders left, center (when room permits), and right segments onto row 0.
    pub fn render(self: *const StatusBar, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() == 0 or surf.height() == 0) return;
        const st = self.bar_style orelse theme.status_bar;
        surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = 1 }, ' ', st);

        const right_w: u16 = @intCast(@min(unicode.displayWidth(self.right), surf.width()));
        const show_right = self.right.len > 0 and surf.width() >= right_w + 10;
        const right_x: u16 = if (show_right) surf.width() - right_w - 1 else surf.width();
        const left_surf = if (show_right and right_x > 2)
            surf.sub(.{ .x = 0, .y = 0, .w = right_x - 1, .h = 1 })
        else
            surf;
        const left_end = left_surf.putText(1, 0, self.left, st) + 1;

        if (show_right) {
            _ = surf.putText(right_x, 0, self.right, st);
        }

        if (self.center.len > 0) {
            const cw: u16 = @intCast(@min(unicode.displayWidth(self.center), surf.width()));
            const cx: u16 = (surf.width() -| cw) / 2;
            if (cx > left_end + 1 and cx + cw + 1 < right_x) {
                _ = surf.putText(cx, 0, self.center, st);
            }
        }
    }
};

/// One colored memory/metric segment inside a `StackedBar`.
pub const Segment = struct {
    color: style.Color,
    value: u64,
};

/// Multi-segment color-coded stacked progress bar with min-1-cell guarantee for
/// active small segments and an optional vertical ceiling tick (`│`).
pub const StackedBar = struct {
    label: []const u8 = "",
    segments: []const Segment = &.{},
    total: u64 = 0,
    ceiling: u64 = 0,
    suffix: []const u8 = "",

    /// Single-row collapsible bar widget.
    pub fn measure(self: *const StackedBar, avail: layout.SizeLimits) layout.SizeHint {
        _ = self;
        return .{
            .min = .{ .w = @min(avail.max_w, 20), .h = 1 },
            .preferred = .{ .w = avail.max_w, .h = 1 },
            .max = .{ .w = avail.max_w, .h = 1 },
            .priority = 70,
            .collapsible = true,
        };
    }

    /// Renders `label [████░░░░│░░] suffix` cleanly within `surf.width()` with zero allocs.
    pub fn render(self: *const StackedBar, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() == 0 or surf.height() == 0) return;

        var x: u16 = 0;
        if (self.label.len > 0) {
            x += surf.putText(x, 0, self.label, theme.muted);
            x += surf.putText(x, 0, " ", theme.muted);
        }
        const suffix_w: u16 = if (self.suffix.len > 0)
            @as(u16, @intCast(@min(unicode.displayWidth(self.suffix) + 1, surf.width())))
        else
            0;

        const bar_w: u16 = surf.width() -| x -| suffix_w;
        if (bar_w >= 4) {
            renderBarCells(surf, x, 0, bar_w, self.segments, self.total, self.ceiling, theme);
            x += bar_w;
        }
        if (self.suffix.len > 0 and x + 1 < surf.width()) {
            x += surf.putText(x, 0, " ", theme.muted);
            _ = surf.putText(x, 0, self.suffix, theme.muted);
        }
    }
};

fn renderBarCells(
    surf: buffer.Surface,
    x0: u16,
    y: u16,
    width: u16,
    segments: []const Segment,
    total: u64,
    ceiling: u64,
    theme: style.Theme,
) void {
    if (total == 0) {
        var i: u16 = 0;
        while (i < width) : (i += 1) surf.putChar(x0 + i, y, '░', theme.muted);
        return;
    }

    var counts: [12]u16 = @splat(0);
    const n_seg = @min(segments.len, counts.len);
    var sum_cells: u16 = 0;
    var used: u64 = 0;

    for (0..n_seg) |i| {
        const v = segments[i].value;
        used += v;
        if (v == 0) continue;
        const scaled: u16 = @intCast(@min(@as(u64, width), (v * @as(u64, width) + total / 2) / total));
        counts[i] = @max(@as(u16, 1), scaled);
        sum_cells +|= counts[i];
    }

    while (sum_cells > width) {
        var max_idx: ?usize = null;
        var max_val: u16 = 1;
        for (0..n_seg) |i| {
            if (counts[i] > max_val) {
                max_val = counts[i];
                max_idx = i;
            }
        }
        const idx = max_idx orelse blk: {
            var last: usize = n_seg;
            while (last > 0) {
                last -= 1;
                if (counts[last] > 0) break :blk last;
            }
            break :blk 0;
        };
        if (counts[idx] == 0) break;
        counts[idx] -= 1;
        sum_cells -= 1;
    }

    const ceil_col: ?u16 = if (ceiling > 0 and ceiling < total)
        @min(width - 1, @as(u16, @intCast((ceiling * @as(u64, width) + total / 2) / total)))
    else
        null;
    const over_ceil = ceiling > 0 and used > ceiling;

    var cur_seg: usize = 0;
    var seg_rem: u16 = if (n_seg > 0) counts[0] else 0;
    var col: u16 = 0;
    while (col < width) : (col += 1) {
        while (cur_seg < n_seg and seg_rem == 0) {
            cur_seg += 1;
            if (cur_seg < n_seg) seg_rem = counts[cur_seg];
        }
        const in_seg = cur_seg < n_seg;
        if (in_seg) seg_rem -= 1;

        if (ceil_col != null and col == ceil_col.?) {
            surf.putChar(
                x0 + col,
                y,
                '│',
                if (over_ceil) theme.err else .{ .fg = .bright_white, .attrs = .{ .bold = true } },
            );
        } else if (in_seg) {
            surf.putChar(x0 + col, y, '█', .{ .fg = segments[cur_seg].color });
        } else {
            surf.putChar(x0 + col, y, '░', theme.muted);
        }
    }
}

/// 16-cell green/yellow/red audio VU meter bar (zero heap allocations).
pub const VuMeter = struct {
    /// Normalized audio level in `[0..1000]`.
    level_milli: u32 = 0,
    width: u16 = 16,

    /// Fixed-width 1-row VU meter hint.
    pub fn measure(self: *const VuMeter, avail: layout.SizeLimits) layout.SizeHint {
        const w = @min(avail.max_w, self.width);
        return .{
            .min = .{ .w = @min(w, 8), .h = 1 },
            .preferred = .{ .w = w, .h = 1 },
            .max = .{ .w = self.width, .h = 1 },
            .priority = 90,
            .collapsible = true,
        };
    }

    /// Renders the green/yellow/red VU bar directly onto `surf`.
    pub fn render(self: *const VuMeter, surf: buffer.Surface, theme: style.Theme) void {
        _ = theme;
        const w = @min(surf.width(), self.width);
        if (w == 0 or surf.height() == 0) return;
        const filled: u16 = @intCast(@min(@as(u32, w), (self.level_milli * @as(u32, w) + 500) / 1000));
        const warn_at: u16 = (w * 11) / 16;
        const peak_at: u16 = (w * 14) / 16;

        var i: u16 = 0;
        while (i < w) : (i += 1) {
            const color: style.Color = if (i >= peak_at)
                .red
            else if (i >= warn_at)
                .yellow
            else
                .green;
            surf.putChar(i, 0, if (i < filled) '█' else '░', .{ .fg = color });
        }
    }
};

/// Braille activity spinner tracking its animation tick.
pub const Spinner = struct {
    tick: u64 = 0,

    const frames = [_]u21{ '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' };

    /// Advances the spinner by one frame.
    pub fn advance(self: *Spinner) void {
        self.tick +%= 1;
    }

    /// Returns the Unicode braille frame codepoint for `self.tick`.
    pub fn glyph(self: Spinner) u21 {
        return frame(self.tick);
    }

    /// Returns the Unicode braille frame codepoint for `tick`.
    pub fn frame(tick: u64) u21 {
        return frames[tick % frames.len];
    }
};

// ---- Unit tests ------------------------------------------------------------

test "StackedBar, VuMeter, and StatusBar render cleanly with zero allocations" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(50, 3);

    const segs = [_]Segment{
        .{ .color = .blue, .value = 3_200 },
        .{ .color = .cyan, .value = 14_500 },
        .{ .color = .green, .value = 280 },
    };
    const bar: StackedBar = .{
        .label = "VRAM",
        .segments = &segs,
        .total = 24_576,
        .ceiling = 23_200,
        .suffix = "18/24G",
    };
    const vu: VuMeter = .{ .level_milli = 750 };
    const status: StatusBar = .{ .left = "tau chat", .center = "main", .right = "120 tok/s" };

    screen.beginFrame();
    bar.render(screen.surface().sub(.{ .x = 0, .y = 0, .w = 50, .h = 1 }), style.Theme.dark);
    vu.render(screen.surface().sub(.{ .x = 0, .y = 1, .w = 16, .h = 1 }), style.Theme.dark);
    status.render(screen.surface().sub(.{ .x = 0, .y = 2, .w = 50, .h = 1 }), style.Theme.dark);
    _ = try screen.diffToSlice();

    const r0 = try screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(r0);
    try std.testing.expect(std.mem.find(u8, r0, "VRAM") != null);
    try std.testing.expect(std.mem.find(u8, r0, "│") != null);

    const r2 = try screen.frontRowTextAlloc(gpa, 2);
    defer gpa.free(r2);
    try std.testing.expect(std.mem.find(u8, r2, "tau chat") != null);
    try std.testing.expect(std.mem.find(u8, r2, "120 tok/s") != null);
}
