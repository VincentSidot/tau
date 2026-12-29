//! UTF-8 byte-offset spans marking which passages of a user message came from
//! speech recognition (`#85`). Pure, zero-I/O validation and trim-shifting helpers
//! shared by `protocol`, `daemon`, `core`, `llm`, and `voidfs`.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Half-open UTF-8 byte range `[start, end)` inside a user message's `content`
/// indicating text produced by speech recognition (`#85`).
pub const DictatedSpan = struct {
    start: usize,
    end: usize,
};

/// Returns `true` iff `idx` is a valid UTF-8 codepoint boundary in `s` (`0 <= idx <= s.len`).
pub fn isUtf8Boundary(s: []const u8, idx: usize) bool {
    if (idx > s.len) return false;
    if (idx == 0 or idx == s.len) return true;
    return (s[idx] & 0xC0) != 0x80;
}

/// Validates that `spans` are in-range, strictly ordered, non-overlapping, non-empty,
/// and aligned to UTF-8 codepoint boundaries inside `content`.
/// Returns `null` when valid, or a clear human-readable error message (`#85`).
pub fn validateSpans(content: []const u8, spans: []const DictatedSpan) ?[]const u8 {
    var prev_end: usize = 0;
    for (spans, 0..) |sp, i| {
        if (sp.start >= sp.end) return "dictated span must have start < end";
        if (sp.end > content.len) return "dictated span end exceeds content byte length";
        if (i > 0 and sp.start < prev_end) return "dictated spans must be ordered and non-overlapping";
        if (!isUtf8Boundary(content, sp.start) or !isUtf8Boundary(content, sp.end)) {
            return "dictated span cuts inside a UTF-8 character";
        }
        prev_end = sp.end;
    }
    return null;
}

/// Shifts validated `spans` when `trimmed` is a subslice of `raw` (after leading/trailing
/// whitespace trimming), dropping any spans that became empty after clipping (`#85`).
pub fn shiftSpansForTrim(
    gpa: Allocator,
    raw: []const u8,
    trimmed: []const u8,
    spans: []const DictatedSpan,
) Allocator.Error![]DictatedSpan {
    if (spans.len == 0 or trimmed.len == 0) return try gpa.alloc(DictatedSpan, 0);
    const raw_addr = @intFromPtr(raw.ptr);
    const trim_addr = @intFromPtr(trimmed.ptr);
    const lead: usize = if (trim_addr >= raw_addr and trim_addr <= raw_addr + raw.len)
        trim_addr - raw_addr
    else
        0;
    const lim: usize = lead + trimmed.len;

    var out: std.ArrayList(DictatedSpan) = .empty;
    errdefer out.deinit(gpa);
    for (spans) |sp| {
        const s = @max(sp.start, lead);
        const e = @min(sp.end, lim);
        if (s < e) {
            try out.append(gpa, .{ .start = s - lead, .end = e - lead });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Returns `true` iff every non-whitespace byte of `content` falls inside `spans`
/// (i.e., the entire user message was dictated rather than mixed with typed words).
pub fn isAllDictated(content: []const u8, spans: []const DictatedSpan) bool {
    if (spans.len == 0) return false;
    var pos: usize = 0;
    for (spans) |sp| {
        if (sp.start > content.len or sp.end > content.len or sp.start >= sp.end) return false;
        while (pos < sp.start) : (pos += 1) {
            const c = content[pos];
            if (c != ' ' and c != '\t' and c != '\r' and c != '\n') return false;
        }
        if (sp.end > pos) pos = sp.end;
    }
    while (pos < content.len) : (pos += 1) {
        const c = content[pos];
        if (c != ' ' and c != '\t' and c != '\r' and c != '\n') return false;
    }
    return true;
}

test "#85: validateSpans and shiftSpansForTrim handle UTF-8 accents/emoji and reject bad offsets" {
    const gpa = std.testing.allocator;
    const msg = "  Ouvre café 🚀 maintenant  ";
    const cafe_start = std.mem.find(u8, msg, "café").?;
    const cafe_end = cafe_start + "café".len;
    const rocket_start = std.mem.find(u8, msg, "🚀").?;
    const rocket_end = rocket_start + "🚀".len;

    // Valid spans covering accented word and 4-byte emoji.
    const valid = [_]DictatedSpan{
        .{ .start = cafe_start, .end = cafe_end },
        .{ .start = rocket_start, .end = rocket_end },
    };
    try std.testing.expect(validateSpans(msg, &valid) == null);
    try std.testing.expect(!isAllDictated(msg, &valid));

    // Full message dictated (ignoring leading/trailing spaces).
    const trimmed = std.mem.trim(u8, msg, " \t\r\n");
    const full_span = [_]DictatedSpan{.{ .start = 2, .end = 2 + trimmed.len }};
    try std.testing.expect(isAllDictated(msg, &full_span));

    // Trim shifting aligns slices exactly to trimmed content.
    const shifted = try shiftSpansForTrim(gpa, msg, trimmed, &valid);
    defer gpa.free(shifted);
    try std.testing.expectEqual(@as(usize, 2), shifted.len);
    try std.testing.expectEqualStrings("café", trimmed[shifted[0].start..shifted[0].end]);
    try std.testing.expectEqualStrings("🚀", trimmed[shifted[1].start..shifted[1].end]);

    // Invalid: cuts inside UTF-8 multibyte character (`é` or `🚀`).
    try std.testing.expect(validateSpans(msg, &.{.{ .start = cafe_start, .end = cafe_end - 1 }}) != null);
    try std.testing.expect(validateSpans(msg, &.{.{ .start = rocket_start + 1, .end = rocket_end }}) != null);
    // Invalid: overlapping / out-of-order / empty / out-of-range.
    try std.testing.expect(validateSpans(msg, &.{.{ .start = 5, .end = 5 }}) != null);
    try std.testing.expect(validateSpans(msg, &.{.{ .start = 0, .end = msg.len + 1 }}) != null);
    try std.testing.expect(validateSpans(msg, &.{
        .{ .start = rocket_start, .end = rocket_end },
        .{ .start = cafe_start, .end = cafe_end },
    }) != null);
    try std.testing.expect(validateSpans(msg, &.{
        .{ .start = 0, .end = 6 },
        .{ .start = 5, .end = 8 },
    }) != null);
}
