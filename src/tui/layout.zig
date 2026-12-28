//! Zero-allocation 2-pass widget-driven intrinsic layout engine with `comptime`
//! named-slot struct synthesis, priority shrinkage/collapse, and responsive
//! breakpoints for `src/tui/`.

const std = @import("std");
const buffer = @import("buffer.zig");

const Rect = buffer.Rect;

/// Column of the colored squares, of the strips and of the line: the margin.
pub const margin_x: u16 = 2;
/// Column where words start.
pub const text_x: u16 = 6;

/// Column where words end in a window of `w` columns: a line of text stays readable.
pub fn readingEdge(w: u16) u16 {
    return @min(w -| 2, 118);
}

/// Window from which a second panel stands on the right of the page.
pub const side_from: u16 = 150;

/// Columns of the page in a window of `w` columns: all of them, or what the panel leaves.
pub fn pageCols(w: u16) u16 {
    if (w < side_from) return w;
    return @intCast(std.math.clamp(@as(u32, w) * 58 / 100, 98, 122));
}

/// 2D cell size `(w, h)`.
pub const Size = struct {
    w: u16 = 0,
    h: u16 = 0,

    /// Zero size (`0x0`).
    pub const zero: Size = .{};
    /// Unbounded maximum size (`65535x65535`).
    pub const unbounded: Size = .{ .w = std.math.maxInt(u16), .h = std.math.maxInt(u16) };
};

/// Responsive breakpoint tier derived from available viewport dimensions.
pub const SizeClass = enum {
    /// Narrow or short terminal (`max_w < 64` or `max_h < 16`).
    compact,
    /// Standard terminal (`64 <= max_w < 110`).
    medium,
    /// Wide terminal (`max_w >= 110` and `max_h >= 20`).
    wide,
};

/// Top-down available space bounds passed to each widget's `measure(avail)` method.
pub const SizeLimits = struct {
    min_w: u16 = 0,
    max_w: u16,
    min_h: u16 = 0,
    max_h: u16,

    /// Builds tight/loose limits from an allocated `Rect`.
    pub fn fromRect(r: Rect) SizeLimits {
        return .{ .max_w = r.w, .max_h = r.h };
    }

    /// Returns the responsive `SizeClass` for these viewport bounds.
    pub fn class(self: SizeLimits) SizeClass {
        if (self.max_w < 64 or self.max_h < 16) return .compact;
        if (self.max_w >= 110 and self.max_h >= 20) return .wide;
        return .medium;
    }

    /// Clamps `sz` to stay within `[min..max]`.
    pub fn clamp(self: SizeLimits, sz: Size) Size {
        return .{
            .w = std.math.clamp(sz.w, self.min_w, @max(self.min_w, self.max_w)),
            .h = std.math.clamp(sz.h, self.min_h, @max(self.min_h, self.max_h)),
        };
    }
};

/// Bottom-up intrinsic size contract returned by a widget's `measure(avail)` method.
pub const SizeHint = struct {
    /// Minimum viable size before collapsing or clamping.
    min: Size = .zero,
    /// Content-driven ideal size for the given `SizeLimits`.
    preferred: Size = .zero,
    /// Upper bound when receiving surplus flex space.
    max: Size = .unbounded,
    /// Flex grow weight (`0` = content-sized, `> 0` = absorbs leftover space proportionally).
    flex: u16 = 0,
    /// Survival priority under deficit (higher survives longer; lower shrinks/collapses first).
    priority: u8 = 128,
    /// When `true`, the parent may collapse this child to `0x0` when space drops below `min`.
    collapsible: bool = false,

    /// Convenience constructor for a fixed-height row widget spanning full width.
    pub fn fixedHeight(h: u16) SizeHint {
        return .{
            .min = .{ .w = 0, .h = h },
            .preferred = .{ .w = 0, .h = h },
            .max = .{ .w = std.math.maxInt(u16), .h = h },
        };
    }

    /// Convenience constructor for a fixed-width column widget spanning full height.
    pub fn fixedWidth(w: u16) SizeHint {
        return .{
            .min = .{ .w = w, .h = 0 },
            .preferred = .{ .w = w, .h = 0 },
            .max = .{ .w = w, .h = std.math.maxInt(u16) },
        };
    }

    /// Convenience constructor for a flexible container that absorbs leftover space.
    pub fn expand(flex_weight: u16, min_w: u16, min_h: u16) SizeHint {
        return .{
            .min = .{ .w = min_w, .h = min_h },
            .preferred = .{ .w = min_w, .h = min_h },
            .max = .unbounded,
            .flex = flex_weight,
            .priority = 200,
        };
    }
};

/// Layout axis for stack solvers.
pub const Axis = enum {
    vertical,
    horizontal,
};

/// Options controlling spacing between solved children.
pub const SplitOptions = struct {
    gap: u16 = 0,
};

/// Generates a struct type at `comptime` whose field names match `Spec` and whose
/// field types are all `Rect`. Zero heap allocation, 100% type-safe slot access.
pub fn NamedRects(Spec: type) type {
    const info = @typeInfo(Spec).@"struct";
    return @Struct(.auto, null, info.field_names, &@splat(Rect), &@splat(.{}));
}

/// Solves a vertical stack of named `SizeHint`s inside `area`, returning a
/// `comptime`-generated struct with one `Rect` field per slot name.
pub fn solveVertical(area: Rect, hints_spec: anytype) NamedRects(@TypeOf(hints_spec)) {
    return solveNamed(.vertical, area, hints_spec, .{});
}

/// Solves a horizontal stack of named `SizeHint`s inside `area`, returning a
/// `comptime`-generated struct with one `Rect` field per slot name.
pub fn solveHorizontal(area: Rect, hints_spec: anytype) NamedRects(@TypeOf(hints_spec)) {
    return solveNamed(.horizontal, area, hints_spec, .{});
}

/// Solves a named `SizeHint` struct along `axis` with optional `SplitOptions`.
pub fn solveNamed(
    comptime axis: Axis,
    area: Rect,
    hints_spec: anytype,
    opts: SplitOptions,
) NamedRects(@TypeOf(hints_spec)) {
    const Spec = @TypeOf(hints_spec);
    const info = @typeInfo(Spec).@"struct";
    const slot_count = info.field_names.len;

    var hints: [slot_count]SizeHint = undefined;
    inline for (info.field_names, 0..) |name, i| {
        hints[i] = @field(hints_spec, name);
    }

    const rects = solveArray(axis, area, slot_count, hints, opts);
    var result: NamedRects(Spec) = undefined;
    inline for (info.field_names, 0..) |name, i| {
        @field(result, name) = rects[i];
    }
    return result;
}

/// Solves a fixed-length `[N]SizeHint` array along `axis` into `[N]Rect` with zero
/// heap allocations, priority-based shrinkage/collapse on deficit, and proportional
/// flex distribution on surplus.
pub fn solveArray(
    axis: Axis,
    area: Rect,
    comptime count: usize,
    hints: [count]SizeHint,
    opts: SplitOptions,
) [count]Rect {
    var out: [count]Rect = @splat(Rect.empty);
    if (count == 0 or area.isEmpty()) return out;

    const total_avail: u16 = switch (axis) {
        .vertical => area.h,
        .horizontal => area.w,
    };

    var mins: [count]u16 = undefined;
    var prefs: [count]u16 = undefined;
    var maxs: [count]u16 = undefined;
    var sizes: [count]u16 = undefined;
    var active: [count]bool = @splat(true);

    for (0..count) |i| {
        const mn = axisVal(axis, hints[i].min);
        const mx = @max(mn, axisVal(axis, hints[i].max));
        const pr = std.math.clamp(axisVal(axis, hints[i].preferred), mn, mx);
        mins[i] = mn;
        maxs[i] = mx;
        prefs[i] = pr;
        // Start flex items from `min`, content-sized items from `preferred`.
        sizes[i] = if (hints[i].flex > 0) mn else pr;
    }

    // Account for gaps between active items.
    const helper = struct {
        fn countActive(flags: [count]bool) usize {
            var c: usize = 0;
            for (flags) |f| {
                if (f) c += 1;
            }
            return c;
        }

        fn totalNeeded(sz: [count]u16, flags: [count]bool, gap: u16) u32 {
            var sum: u32 = 0;
            var cnt: u32 = 0;
            for (0..count) |i| {
                if (flags[i]) {
                    sum += sz[i];
                    cnt += 1;
                }
            }
            if (cnt > 1) sum += (cnt - 1) * @as(u32, gap);
            return sum;
        }
    };

    // 1. Deficit resolution: shrink preferred->min, then collapse collapsible items
    //    in ascending priority order, then clamp remaining items proportionally.
    while (helper.totalNeeded(sizes, active, opts.gap) > total_avail) {
        const deficit = helper.totalNeeded(sizes, active, opts.gap) - total_avail;

        // 1a. Shrink lowest-priority item that is currently above its `min`.
        var shrink_idx: ?usize = null;
        var shrink_prio: u8 = std.math.maxInt(u8);
        for (0..count) |i| {
            if (active[i] and sizes[i] > mins[i] and hints[i].priority <= shrink_prio) {
                shrink_prio = hints[i].priority;
                shrink_idx = i;
            }
        }
        if (shrink_idx) |idx| {
            const room = sizes[idx] - mins[idx];
            const take: u16 = @intCast(@min(@as(u32, room), deficit));
            sizes[idx] -= take;
            continue;
        }

        // 1b. Collapse lowest-priority collapsible active item.
        var col_idx: ?usize = null;
        var col_prio: u8 = std.math.maxInt(u8);
        for (0..count) |i| {
            if (active[i] and hints[i].collapsible and hints[i].priority <= col_prio) {
                col_prio = hints[i].priority;
                col_idx = i;
            }
        }
        if (col_idx) |idx| {
            active[idx] = false;
            sizes[idx] = 0;
            continue;
        }

        // 1c. Still in deficit (very tiny terminal): shrink lowest-priority non-zero item below min.
        var force_idx: ?usize = null;
        var force_prio: u8 = std.math.maxInt(u8);
        for (0..count) |i| {
            if (active[i] and sizes[i] > 0 and hints[i].priority <= force_prio) {
                force_prio = hints[i].priority;
                force_idx = i;
            }
        }
        if (force_idx) |idx| {
            const take: u16 = @intCast(@min(@as(u32, sizes[idx]), deficit));
            sizes[idx] -= take;
            if (sizes[idx] == 0 and helper.countActive(active) > 1) active[idx] = false;
            continue;
        }
        break;
    }

    // 2. Surplus distribution: allocate leftover space proportionally to `flex > 0` items.
    while (helper.totalNeeded(sizes, active, opts.gap) < total_avail) {
        const surplus = total_avail - helper.totalNeeded(sizes, active, opts.gap);
        var weight_sum: u32 = 0;
        for (0..count) |i| {
            if (active[i] and hints[i].flex > 0 and sizes[i] < maxs[i]) {
                weight_sum += hints[i].flex;
            }
        }
        if (weight_sum == 0) break;

        var distributed: u32 = 0;
        for (0..count) |i| {
            if (!active[i] or hints[i].flex == 0 or sizes[i] >= maxs[i]) continue;
            const share = (surplus * @as(u32, hints[i].flex)) / weight_sum;
            const room = maxs[i] - sizes[i];
            const add: u16 = @intCast(@min(@as(u32, room), share));
            sizes[i] += add;
            distributed += add;
        }
        // Distribute integer-division remainder 1 cell at a time to highest-priority flex items.
        if (distributed == 0) {
            var rem = surplus;
            for (0..count) |i| {
                if (rem == 0) break;
                if (active[i] and hints[i].flex > 0 and sizes[i] < maxs[i]) {
                    sizes[i] += 1;
                    rem -= 1;
                    distributed += 1;
                }
            }
            if (distributed == 0) break;
        }
    }

    // 3. Emit exact positioned `Rect`s clipped strictly inside `area`.
    var cursor: u16 = switch (axis) {
        .vertical => area.y,
        .horizontal => area.x,
    };
    const limit_end: u16 = switch (axis) {
        .vertical => area.bottom(),
        .horizontal => area.right(),
    };
    var placed_any = false;
    for (0..count) |i| {
        if (!active[i] or sizes[i] == 0) {
            out[i] = .empty;
            continue;
        }
        if (placed_any and opts.gap > 0) {
            cursor = @min(limit_end, cursor +| opts.gap);
        }
        const avail_here = limit_end -| cursor;
        const len = @min(sizes[i], avail_here);
        out[i] = switch (axis) {
            .vertical => .{ .x = area.x, .y = cursor, .w = area.w, .h = len },
            .horizontal => .{ .x = cursor, .y = area.y, .w = len, .h = area.h },
        };
        cursor +|= len;
        placed_any = true;
    }

    return out;
}

/// Result of `adaptiveSplit` when choosing between side-by-side and stacked/collapsed layouts.
pub const AdaptiveResult = struct {
    primary: Rect,
    secondary: Rect,
    mode: Mode,

    /// Layout arrangement chosen for the available viewport.
    pub const Mode = enum {
        side_by_side,
        stacked,
        collapsed,
    };
};

/// Responsive split container: lays out `(primary, secondary)` side-by-side when
/// `area.w >= side_by_side_min_w`, stacks vertically when `allow_stack` and height
/// permits, or collapses `secondary` when the terminal is too small.
pub fn adaptiveSplit(
    area: Rect,
    primary_hint: SizeHint,
    secondary_hint: SizeHint,
    side_by_side_min_w: u16,
    allow_stack: bool,
    gap: u16,
) AdaptiveResult {
    if (area.w >= side_by_side_min_w) {
        const r = solveNamed(.horizontal, area, .{
            .primary = primary_hint,
            .secondary = secondary_hint,
        }, .{ .gap = gap });
        return .{
            .primary = r.primary,
            .secondary = r.secondary,
            .mode = if (r.secondary.isEmpty()) .collapsed else .side_by_side,
        };
    }
    if (allow_stack and area.h >= primary_hint.min.h +| secondary_hint.min.h +| gap) {
        const r = solveNamed(.vertical, area, .{
            .primary = primary_hint,
            .secondary = secondary_hint,
        }, .{ .gap = gap });
        return .{
            .primary = r.primary,
            .secondary = r.secondary,
            .mode = if (r.secondary.isEmpty()) .collapsed else .stacked,
        };
    }
    return .{
        .primary = area,
        .secondary = .empty,
        .mode = .collapsed,
    };
}

/// Computes a centered floating modal rectangle inside `area`, clamped to `area`.
pub fn centeredModal(area: Rect, desired_w: u16, desired_h: u16) Rect {
    if (area.isEmpty()) return .empty;
    const w = @min(area.w, desired_w);
    const h = @min(area.h, desired_h);
    return .{
        .x = area.x + (area.w - w) / 2,
        .y = area.y + (area.h - h) / 2,
        .w = w,
        .h = h,
    };
}

/// Computes an anchored floating popup rectangle directly above `anchor` (e.g. for
/// `/slash` or `@file` autocomplete above a bottom composer), falling back below
/// if there is more space underneath.
pub fn popupAbove(bounds: Rect, anchor: Rect, desired_w: u16, desired_h: u16) Rect {
    if (bounds.isEmpty() or desired_w == 0 or desired_h == 0) return .empty;
    const w = @min(bounds.w, desired_w);
    const x = @min(anchor.x, bounds.right() -| w);
    const above_space = anchor.y -| bounds.y;
    const below_space = bounds.bottom() -| anchor.bottom();
    if (above_space >= desired_h or above_space >= below_space) {
        const h = @min(above_space, desired_h);
        if (h == 0) return .empty;
        return .{ .x = x, .y = anchor.y - h, .w = w, .h = h };
    }
    const h = @min(below_space, desired_h);
    if (h == 0) return .empty;
    return .{ .x = x, .y = anchor.bottom(), .w = w, .h = h };
}

fn axisVal(axis: Axis, sz: Size) u16 {
    return switch (axis) {
        .vertical => sz.h,
        .horizontal => sz.w,
    };
}

// ---- Unit tests ------------------------------------------------------------

test "solveVertical produces comptime named slots and adapts to auto-growing composer" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 30 };
    const r = solveVertical(area, .{
        .header = SizeHint.fixedHeight(3),
        .body = SizeHint.expand(1, 10, 4),
        .input = SizeHint{ .min = .{ .h = 3 }, .preferred = .{ .h = 6 }, .max = .{ .h = 10 } },
        .status = SizeHint{ .min = .{ .h = 1 }, .preferred = .{ .h = 1 }, .max = .{ .h = 1 }, .priority = 20, .collapsible = true },
    });

    try std.testing.expectEqual(@as(u16, 3), r.header.h);
    try std.testing.expectEqual(@as(u16, 20), r.body.h);
    try std.testing.expectEqual(@as(u16, 6), r.input.h);
    try std.testing.expectEqual(@as(u16, 1), r.status.h);
    try std.testing.expectEqual(@as(u16, 30), r.status.bottom());
}

test "solveVertical degrades gracefully on tiny terminals by priority and collapse" {
    const tiny: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 8 };
    const r = solveVertical(tiny, .{
        .header = SizeHint{ .min = .{ .h = 1 }, .preferred = .{ .h = 3 }, .max = .{ .h = 3 }, .priority = 80 },
        .body = SizeHint.expand(1, 4, 4),
        .input = SizeHint{ .min = .{ .h = 3 }, .preferred = .{ .h = 6 }, .max = .{ .h = 10 }, .priority = 150 },
        .status = SizeHint{ .min = .{ .h = 1 }, .preferred = .{ .h = 1 }, .max = .{ .h = 1 }, .priority = 10, .collapsible = true },
    });

    // Status collapses first (priority 10), header shrinks to min=1, input shrinks to min=3, body keeps min=4 -> 1+4+3=8!
    try std.testing.expect(r.status.isEmpty());
    try std.testing.expectEqual(@as(u16, 1), r.header.h);
    try std.testing.expectEqual(@as(u16, 4), r.body.h);
    try std.testing.expectEqual(@as(u16, 3), r.input.h);
}

test "adaptiveSplit switches cleanly between side-by-side, stacked, and collapsed" {
    const main_h = SizeHint.expand(2, 40, 8);
    const side_h: SizeHint = .{ .min = .{ .w = 28, .h = 6 }, .preferred = .{ .w = 34, .h = 8 }, .max = .{ .w = 42, .h = 12 }, .collapsible = true, .priority = 40 };

    const wide = adaptiveSplit(.{ .w = 120, .h = 30 }, main_h, side_h, 100, true, 1);
    try std.testing.expectEqual(AdaptiveResult.Mode.side_by_side, wide.mode);
    try std.testing.expectEqual(@as(u16, 34), wide.secondary.w);

    const med = adaptiveSplit(.{ .w = 80, .h = 24 }, main_h, side_h, 100, true, 1);
    try std.testing.expectEqual(AdaptiveResult.Mode.stacked, med.mode);
    try std.testing.expectEqual(@as(u16, 8), med.secondary.h);

    const small = adaptiveSplit(.{ .w = 50, .h = 12 }, main_h, side_h, 100, true, 1);
    try std.testing.expectEqual(AdaptiveResult.Mode.collapsed, small.mode);
    try std.testing.expect(small.secondary.isEmpty());
}
