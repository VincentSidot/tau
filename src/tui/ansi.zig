//! Single source of truth for ANSI styling, box rules, UTF-8-aware word wrapping,
//! VU meters, and inline status badges shared across `tau voice` and `tau chat`.

const std = @import("std");

const Allocator = std.mem.Allocator;

// ---- ANSI style escape constants -------------------------------------------

/// Resets all SGR attributes.
pub const reset = "\x1b[0m";
/// Bold weight.
pub const bold = "\x1b[1m";
/// Dimmed intensity.
pub const dim = "\x1b[2m";
/// Dimmed italic (reasoning trace).
pub const dim_italic = "\x1b[2;3m";
/// Dimmed strikethrough (unheard barge-in tail).
pub const dim_strike = "\x1b[2;9m";
/// Foreground red.
pub const red = "\x1b[31m";
/// Foreground green.
pub const green = "\x1b[32m";
/// Foreground yellow.
pub const yellow = "\x1b[33m";
/// Foreground blue.
pub const blue = "\x1b[34m";
/// Foreground magenta.
pub const magenta = "\x1b[35m";
/// Foreground cyan.
pub const cyan = "\x1b[36m";
/// Bright magenta foreground (vision / image-gen memory segments).
pub const bright_magenta = "\x1b[95m";
/// Bright white foreground (ceiling tick markers).
pub const bright_white = "\x1b[97m";
/// Bold red.
pub const bold_red = "\x1b[1;31m";
/// Bold green.
pub const bold_green = "\x1b[1;32m";
/// Bold yellow.
pub const bold_yellow = "\x1b[1;33m";
/// Bold blue.
pub const bold_blue = "\x1b[1;34m";
/// Bold magenta.
pub const bold_magenta = "\x1b[1;35m";
/// Bold cyan.
pub const bold_cyan = "\x1b[1;36m";
/// Reset + cyan foreground (for box title continuation).
pub const reset_cyan = "\x1b[0;36m";
/// Reset + dim intensity.
pub const reset_dim = "\x1b[0;2m";
/// Clear from cursor to end of line.
pub const clear_eol = "\x1b[K";
/// Move cursor to top-left and reset SGR.
pub const home_reset = "\x1b[H\x1b[0m";

/// Slice span `(start, len)` indexing into a shared contiguous line buffer so
/// wrapped transcript lines incur zero per-line heap allocations.
pub const LineSpan = struct {
    start: u32,
    len: u32,

    /// Resolves this span into a byte slice backed by `buf`.
    pub fn slice(self: LineSpan, buf: []const u8) []const u8 {
        return buf[self.start .. self.start + self.len];
    }
};

/// Estimates visible terminal column width of UTF-8 text (skipping ANSI SGR
/// escape sequences and counting UTF-8 leading bytes).
pub fn visibleWidth(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and s[i] != 'm') : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        if ((s[i] & 0xC0) != 0x80) count += 1;
        i += 1;
    }
    return count;
}

/// Appends `count` UTF-8 box-drawing horizontal rule characters (`─`) to `out`.
pub fn appendRule(gpa: Allocator, out: *std.ArrayList(u8), count: usize) Allocator.Error!void {
    for (0..count) |_| {
        try out.appendSlice(gpa, "─");
    }
}

/// Appends a 16-cell green/yellow/red audio VU meter bar to `out`.
pub fn appendVuBar(gpa: Allocator, out: *std.ArrayList(u8), vu_milli: u32) Allocator.Error!void {
    const width: u32 = 16;
    const filled: u32 = @min(width, (vu_milli * width + 500) / 1000);
    try out.appendSlice(gpa, green);
    for (0..width) |i| {
        if (i == 11) try out.appendSlice(gpa, yellow);
        if (i == 14) try out.appendSlice(gpa, red);
        try out.appendSlice(gpa, if (i < filled) "█" else "░");
    }
    try out.appendSlice(gpa, reset);
}

/// One colored segment inside a stacked memory progress bar.
pub const BarSegment = struct {
    color: []const u8,
    mib: u64,
};

/// Appends a multi-segment color-coded stacked progress bar of `width` visible cells.
/// Any non-zero segment gets at least 1 cell when `width` permits so small live engines
/// (e.g. STT 280 MiB, Jev 250 MiB) visibly appear/disappear as `VramArbiter` moves them.
/// When `ceiling_mib` is within `(0, total_mib)`, draws a vertical ceiling tick `│`.
pub fn appendStackedBar(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    segments: []const BarSegment,
    total_mib: u64,
    ceiling_mib: u64,
    width: usize,
) Allocator.Error!void {
    if (width == 0) return;
    if (total_mib == 0) {
        try out.appendSlice(gpa, dim);
        for (0..width) |_| try out.appendSlice(gpa, "░");
        try out.appendSlice(gpa, reset);
        return;
    }

    var counts: [12]usize = @splat(0);
    const n_seg = @min(segments.len, counts.len);
    var sum_cells: usize = 0;
    var used_mib: u64 = 0;
    for (0..n_seg) |i| {
        const m = segments[i].mib;
        used_mib += m;
        if (m == 0) continue;
        const scaled: usize = @intCast((m * @as(u64, width) + total_mib / 2) / total_mib);
        counts[i] = @max(@as(usize, 1), scaled);
        sum_cells += counts[i];
    }

    // Clamp total filled cells to `width` by trimming the widest segments first.
    while (sum_cells > width) {
        var max_idx: ?usize = null;
        var max_val: usize = 1;
        for (0..n_seg) |i| {
            if (counts[i] > max_val) {
                max_val = counts[i];
                max_idx = i;
            }
        }
        const idx = max_idx orelse blk: {
            // More non-zero segments than cells: drop the last non-zero segment.
            var last: usize = n_seg;
            while (last > 0) {
                last -= 1;
                if (counts[last] > 0) break :blk last;
            }
            break :blk 0;
        };
        counts[idx] -= 1;
        sum_cells -= 1;
    }

    const ceil_col: ?usize = if (ceiling_mib > 0 and ceiling_mib < total_mib)
        @min(width - 1, @as(usize, @intCast((ceiling_mib * @as(u64, width) + total_mib / 2) / total_mib)))
    else
        null;
    const over_ceil = ceiling_mib > 0 and used_mib > ceiling_mib;

    var cur_seg: usize = 0;
    var seg_rem: usize = if (n_seg > 0) counts[0] else 0;
    var last_color: []const u8 = "";

    for (0..width) |col| {
        while (cur_seg < n_seg and seg_rem == 0) {
            cur_seg += 1;
            if (cur_seg < n_seg) seg_rem = counts[cur_seg];
        }
        const in_seg = cur_seg < n_seg;
        const seg_color = if (in_seg) segments[cur_seg].color else dim;
        if (in_seg) seg_rem -= 1;

        if (ceil_col != null and col == ceil_col.?) {
            try out.appendSlice(gpa, if (over_ceil) bold_red else bold ++ bright_white);
            try out.appendSlice(gpa, "│");
            try out.appendSlice(gpa, reset);
            last_color = "";
        } else {
            if (!std.mem.eql(u8, last_color, seg_color)) {
                try out.appendSlice(gpa, reset);
                try out.appendSlice(gpa, seg_color);
                last_color = seg_color;
            }
            try out.appendSlice(gpa, if (in_seg) "█" else "░");
        }
    }
    try out.appendSlice(gpa, reset);
}

/// Appends a single literal line into `(line_buf, spans)` with zero per-line allocations.
pub fn pushSpanLine(
    gpa: Allocator,
    line_buf: *std.ArrayList(u8),
    spans: *std.ArrayList(LineSpan),
    text: []const u8,
) Allocator.Error!void {
    const start: u32 = @intCast(line_buf.items.len);
    try line_buf.appendSlice(gpa, text);
    try spans.append(gpa, .{ .start = start, .len = @intCast(text.len) });
}

/// Wraps `text` by words to at most `max_w` visible columns, prefixing each
/// wrapped line with `indent ++ prefix` and terminating it with `suffix`.
/// Appends all bytes directly into `line_buf` and records each line in `spans`.
pub fn appendWrappedSpans(
    gpa: Allocator,
    line_buf: *std.ArrayList(u8),
    spans: *std.ArrayList(LineSpan),
    text: []const u8,
    max_w: usize,
    indent: []const u8,
    prefix: []const u8,
    suffix: []const u8,
) Allocator.Error!void {
    const width = @max(max_w, 16);
    var para_it = std.mem.splitScalar(u8, text, '\n');
    while (para_it.next()) |para| {
        if (para.len == 0) {
            try pushSpanLine(gpa, line_buf, spans, "");
            continue;
        }
        var line_start: u32 = @intCast(line_buf.items.len);
        try line_buf.appendSlice(gpa, indent);
        try line_buf.appendSlice(gpa, prefix);
        var cur_w: usize = 0;

        var word_it = std.mem.tokenizeScalar(u8, para, ' ');
        while (word_it.next()) |word| {
            const w_len = visibleWidth(word);
            if (cur_w > 0 and cur_w + 1 + w_len > width) {
                try line_buf.appendSlice(gpa, suffix);
                try spans.append(gpa, .{
                    .start = line_start,
                    .len = @intCast(line_buf.items.len - line_start),
                });
                line_start = @intCast(line_buf.items.len);
                try line_buf.appendSlice(gpa, indent);
                try line_buf.appendSlice(gpa, prefix);
                cur_w = 0;
            }
            if (cur_w > 0) {
                try line_buf.append(gpa, ' ');
                cur_w += 1;
            }
            try line_buf.appendSlice(gpa, word);
            cur_w += w_len;
        }
        try line_buf.appendSlice(gpa, suffix);
        try spans.append(gpa, .{
            .start = line_start,
            .len = @intCast(line_buf.items.len - line_start),
        });
    }
}

test "visibleWidth ignores ANSI SGR codes and counts UTF-8 codepoints" {
    try std.testing.expectEqual(@as(usize, 5), visibleWidth(bold_cyan ++ "hello" ++ reset));
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("éàüç"));
}

test "appendWrappedSpans wraps paragraphs into contiguous LineSpans" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var spans: std.ArrayList(LineSpan) = .empty;
    defer spans.deinit(gpa);

    try appendWrappedSpans(gpa, &buf, &spans, "one two three four five six", 16, "  ", yellow, reset);
    try std.testing.expectEqual(@as(usize, 2), spans.items.len);
    try std.testing.expectEqualStrings("  " ++ yellow ++ "one two three" ++ reset, spans.items[0].slice(buf.items));
    try std.testing.expectEqualStrings("  " ++ yellow ++ "four five six" ++ reset, spans.items[1].slice(buf.items));
}

test "appendStackedBar preserves exact visible width, min-1-cell segments, and ceiling tick" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    const segs = [_]BarSegment{
        .{ .color = blue, .mib = 3_200 },
        .{ .color = cyan, .mib = 14_500 },
        .{ .color = magenta, .mib = 2_100 },
        .{ .color = green, .mib = 280 }, // small active STT must still claim >= 1 cell
        .{ .color = yellow, .mib = 708 },
    };
    try appendStackedBar(gpa, &buf, &segs, 24_576, 23_200, 28);
    try std.testing.expectEqual(@as(usize, 28), visibleWidth(buf.items));
    try std.testing.expect(std.mem.find(u8, buf.items, green) != null);
    try std.testing.expect(std.mem.find(u8, buf.items, yellow) != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "│") != null);
}
