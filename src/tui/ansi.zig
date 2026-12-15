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
