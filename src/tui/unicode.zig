//! Zero-dependency Unicode display width and grapheme cluster iterator backed
//! by `comptime`-verified sorted range tables (no libc `wcwidth`).

const std = @import("std");

/// Inclusive Unicode codepoint range.
pub const Range = struct {
    lo: u21,
    hi: u21,
};

/// One visual grapheme cluster sliced from a UTF-8 buffer.
pub const Cluster = struct {
    /// Original UTF-8 byte slice belonging to this cluster.
    bytes: []const u8,
    /// Leading Unicode scalar value (`U+FFFD` on invalid UTF-8 byte).
    first_cp: u21,
    /// Terminal cell width (`0`, `1`, or `2`).
    width: u2,
    /// `true` when this cluster spans more than one Unicode codepoint (combining/ZWJ/flag).
    is_multi: bool,
};

/// Zero-width combining marks, format characters, and variation selectors.
const zero_width_ranges = validateSortedRanges(&.{
    .{ .lo = 0x0000, .hi = 0x001F }, // C0 control
    .{ .lo = 0x007F, .hi = 0x009F }, // DEL + C1 control
    .{ .lo = 0x00AD, .hi = 0x00AD }, // Soft hyphen
    .{ .lo = 0x0300, .hi = 0x036F }, // Combining Diacritical Marks
    .{ .lo = 0x0483, .hi = 0x0489 }, // Cyrillic combining
    .{ .lo = 0x0591, .hi = 0x05BD }, // Hebrew combining
    .{ .lo = 0x05BF, .hi = 0x05BF },
    .{ .lo = 0x05C1, .hi = 0x05C2 },
    .{ .lo = 0x05C4, .hi = 0x05C5 },
    .{ .lo = 0x05C7, .hi = 0x05C7 },
    .{ .lo = 0x0610, .hi = 0x061A }, // Arabic combining
    .{ .lo = 0x061C, .hi = 0x061C },
    .{ .lo = 0x064B, .hi = 0x065F },
    .{ .lo = 0x0670, .hi = 0x0670 },
    .{ .lo = 0x06D6, .hi = 0x06DD },
    .{ .lo = 0x06DF, .hi = 0x06E4 },
    .{ .lo = 0x06E7, .hi = 0x06E8 },
    .{ .lo = 0x06EA, .hi = 0x06ED },
    .{ .lo = 0x0711, .hi = 0x0711 },
    .{ .lo = 0x0730, .hi = 0x074A },
    .{ .lo = 0x0900, .hi = 0x0902 }, // Devanagari combining
    .{ .lo = 0x093A, .hi = 0x093A },
    .{ .lo = 0x093C, .hi = 0x093C },
    .{ .lo = 0x0941, .hi = 0x0948 },
    .{ .lo = 0x094D, .hi = 0x094D },
    .{ .lo = 0x0951, .hi = 0x0957 },
    .{ .lo = 0x1160, .hi = 0x11FF }, // Hangul Jamo medial/final
    .{ .lo = 0x1AB0, .hi = 0x1AFF }, // Combining Diacritical Marks Extended
    .{ .lo = 0x1DC0, .hi = 0x1DFF }, // Combining Diacritical Marks Supplement
    .{ .lo = 0x200B, .hi = 0x200F }, // ZWSP, ZWNJ, ZWJ, LRM, RLM
    .{ .lo = 0x2028, .hi = 0x202E }, // Line/Para sep, Bidi controls
    .{ .lo = 0x2060, .hi = 0x206F }, // Word Joiner & invisible operators
    .{ .lo = 0x20D0, .hi = 0x20FF }, // Combining Diacritical Marks for Symbols
    .{ .lo = 0xFE00, .hi = 0xFE0F }, // Variation Selectors
    .{ .lo = 0xFE20, .hi = 0xFE2F }, // Combining Half Marks
    .{ .lo = 0xFEFF, .hi = 0xFEFF }, // BOM / ZWNBSP
    .{ .lo = 0xE0100, .hi = 0xE01EF }, // Variation Selectors Supplement
});

/// East Asian Wide (`W`), Fullwidth (`F`), and standard wide emoji blocks.
const wide_ranges = validateSortedRanges(&.{
    .{ .lo = 0x1100, .hi = 0x115F }, // Hangul Jamo init. consonants
    .{ .lo = 0x231A, .hi = 0x231B }, // Watch, Hourglass
    .{ .lo = 0x2329, .hi = 0x232A }, // Angle brackets
    .{ .lo = 0x23E9, .hi = 0x23EC }, // Media fast arrows
    .{ .lo = 0x23F0, .hi = 0x23F0 }, // Alarm clock
    .{ .lo = 0x23F3, .hi = 0x23F3 }, // Hourglass flowing
    .{ .lo = 0x25FD, .hi = 0x25FE }, // Medium squares
    .{ .lo = 0x2614, .hi = 0x2615 }, // Umbrella, Hot beverage
    .{ .lo = 0x2648, .hi = 0x2653 }, // Zodiac
    .{ .lo = 0x267F, .hi = 0x267F }, // Wheelchair
    .{ .lo = 0x2693, .hi = 0x2693 }, // Anchor
    .{ .lo = 0x26A1, .hi = 0x26A1 }, // High voltage ⚡
    .{ .lo = 0x26AA, .hi = 0x26AB }, // Circles
    .{ .lo = 0x26BD, .hi = 0x26BE }, // Soccer/Baseball
    .{ .lo = 0x26C4, .hi = 0x26C5 }, // Snowman/Sun
    .{ .lo = 0x26CE, .hi = 0x26CE }, // Ophiuchus
    .{ .lo = 0x26D4, .hi = 0x26D4 }, // No entry
    .{ .lo = 0x26EA, .hi = 0x26EA }, // Church
    .{ .lo = 0x26F2, .hi = 0x26F3 }, // Fountain/Golf
    .{ .lo = 0x26F5, .hi = 0x26F5 }, // Sailboat
    .{ .lo = 0x26FA, .hi = 0x26FA }, // Tent
    .{ .lo = 0x26FD, .hi = 0x26FD }, // Fuel pump
    .{ .lo = 0x2705, .hi = 0x2705 }, // Check mark
    .{ .lo = 0x270A, .hi = 0x270B }, // Fist/Hand
    .{ .lo = 0x2728, .hi = 0x2728 }, // Sparkles
    .{ .lo = 0x274C, .hi = 0x274C }, // Cross mark
    .{ .lo = 0x274E, .hi = 0x274E }, // Cross square
    .{ .lo = 0x2753, .hi = 0x2755 }, // Question/Exclamation
    .{ .lo = 0x2757, .hi = 0x2757 }, // Exclamation
    .{ .lo = 0x2795, .hi = 0x2797 }, // Math signs
    .{ .lo = 0x27B0, .hi = 0x27B0 }, // Curly loop
    .{ .lo = 0x27BF, .hi = 0x27BF }, // Double curly loop
    .{ .lo = 0x2B1B, .hi = 0x2B1C }, // Large squares
    .{ .lo = 0x2B50, .hi = 0x2B50 }, // Star
    .{ .lo = 0x2B55, .hi = 0x2B55 }, // Circle
    .{ .lo = 0x2E80, .hi = 0x2EFF }, // CJK Radicals Supplement
    .{ .lo = 0x2F00, .hi = 0x2FDF }, // Kangxi Radicals
    .{ .lo = 0x2FF0, .hi = 0x2FFF }, // Ideographic Description
    .{ .lo = 0x3000, .hi = 0x303E }, // CJK Symbols & Punctuation
    .{ .lo = 0x3040, .hi = 0x309F }, // Hiragana
    .{ .lo = 0x30A0, .hi = 0x30FF }, // Katakana
    .{ .lo = 0x3100, .hi = 0x312F }, // Bopomofo
    .{ .lo = 0x3130, .hi = 0x318F }, // Hangul Compat Jamo
    .{ .lo = 0x3190, .hi = 0x3247 }, // Kanbun / Enclosed CJK
    .{ .lo = 0x3250, .hi = 0x4DBF }, // CJK Extension A
    .{ .lo = 0x4E00, .hi = 0xA4CF }, // CJK Unified Ideographs + Yi
    .{ .lo = 0xA960, .hi = 0xA97F }, // Hangul Jamo Extended-A
    .{ .lo = 0xAC00, .hi = 0xD7A3 }, // Hangul Syllables
    .{ .lo = 0xF900, .hi = 0xFAFF }, // CJK Compatibility Ideographs
    .{ .lo = 0xFE10, .hi = 0xFE19 }, // Vertical forms
    .{ .lo = 0xFE30, .hi = 0xFE6F }, // CJK Compatibility Forms
    .{ .lo = 0xFF01, .hi = 0xFF60 }, // Fullwidth ASCII variants
    .{ .lo = 0xFFE0, .hi = 0xFFE6 }, // Fullwidth symbols
    .{ .lo = 0x1F004, .hi = 0x1F004 }, // Mahjong
    .{ .lo = 0x1F0CF, .hi = 0x1F0CF }, // Joker
    .{ .lo = 0x1F18E, .hi = 0x1F18E }, // AB
    .{ .lo = 0x1F191, .hi = 0x1F19A }, // Squared symbols
    .{ .lo = 0x1F1E6, .hi = 0x1F1FF }, // Regional Indicator Symbols
    .{ .lo = 0x1F200, .hi = 0x1F2FF }, // Enclosed Ideographic Supplement
    .{ .lo = 0x1F300, .hi = 0x1F64F }, // Misc Symbols, Pictographs, Emoticons
    .{ .lo = 0x1F680, .hi = 0x1F6FF }, // Transport & Map Symbols
    .{ .lo = 0x1F7E0, .hi = 0x1F7EB }, // Geometric Shapes Extended
    .{ .lo = 0x1F900, .hi = 0x1FAFF }, // Supplemental Symbols & Extended-A
    .{ .lo = 0x20000, .hi = 0x2FFFD }, // SIP CJK Ideographs
    .{ .lo = 0x30000, .hi = 0x3FFFD }, // TIP CJK Ideographs
});

fn validateSortedRanges(comptime ranges: []const Range) []const Range {
    for (ranges, 0..) |r, i| {
        if (r.lo > r.hi) @compileError("tui.unicode: inverted range lo > hi");
        if (i > 0 and ranges[i - 1].hi >= r.lo) {
            @compileError("tui.unicode: unsorted or overlapping Unicode range table");
        }
    }
    return ranges;
}

fn inRanges(ranges: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Returns `true` if `cp` is a zero-width combining/control/variation codepoint.
pub fn isZeroWidth(cp: u21) bool {
    if (cp >= 0x20 and cp < 0x7F) return false;
    return inRanges(zero_width_ranges, cp);
}

/// Returns `true` if `cp` is an Emoji Fitzpatrick skin-tone modifier (`U+1F3FB..U+1F3FF`).
pub fn isEmojiModifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

/// Returns `true` if `cp` is a Regional Indicator Symbol (`U+1F1E6..U+1F1FF`).
pub fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// Returns the display column width (`0`, `1`, or `2`) of a single Unicode codepoint.
pub fn codepointWidth(cp: u21) u2 {
    // Hot ASCII printable fast path.
    if (cp >= 0x20 and cp < 0x7F) return 1;
    if (inRanges(zero_width_ranges, cp)) return 0;
    if (inRanges(wide_ranges, cp)) return 2;
    return 1;
}

/// Decodes one UTF-8 codepoint starting at `bytes[0]`, returning `(cp, byte_len)`.
/// Invalid byte sequences yield `(U+FFFD, 1)` without panicking.
pub fn decodeUtf8Next(bytes: []const u8) struct { cp: u21, len: usize } {
    if (bytes.len == 0) return .{ .cp = 0xFFFD, .len = 0 };
    const b0 = bytes[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (seq_len > bytes.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = switch (seq_len) {
        1 => b0,
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch return .{ .cp = 0xFFFD, .len = 1 },
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch return .{ .cp = 0xFFFD, .len = 1 },
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch return .{ .cp = 0xFFFD, .len = 1 },
        else => return .{ .cp = 0xFFFD, .len = 1 },
    };
    return .{ .cp = cp, .len = seq_len };
}

/// Zero-allocation grapheme cluster iterator over a UTF-8 byte slice.
pub const GraphemeIterator = struct {
    bytes: []const u8,
    pos: usize = 0,

    /// Initializes an iterator over `text`.
    pub fn init(text: []const u8) GraphemeIterator {
        return .{ .bytes = text };
    }

    /// Returns the next visual grapheme cluster, or `null` at end of input.
    pub fn next(self: *GraphemeIterator) ?Cluster {
        if (self.pos >= self.bytes.len) return null;
        const start = self.pos;

        // Ultra-fast ASCII path (only check for following combining mark if next byte >= 0x80).
        if (self.bytes[start] < 0x80) {
            const cp: u21 = self.bytes[start];
            self.pos += 1;
            if (self.pos >= self.bytes.len or self.bytes[self.pos] < 0x80) {
                return .{
                    .bytes = self.bytes[start..self.pos],
                    .first_cp = cp,
                    .width = if (cp >= 0x20 and cp < 0x7F) 1 else 0,
                    .is_multi = false,
                };
            }
            return self.finishCluster(start, cp, if (cp >= 0x20 and cp < 0x7F) 1 else 0);
        }

        const first = decodeUtf8Next(self.bytes[start..]);
        self.pos += first.len;
        var w = codepointWidth(first.cp);

        // Regional indicator pair (country flag = 2 codepoints, width 2).
        if (isRegionalIndicator(first.cp) and self.pos < self.bytes.len) {
            const nxt = decodeUtf8Next(self.bytes[self.pos..]);
            if (isRegionalIndicator(nxt.cp)) {
                self.pos += nxt.len;
                return .{
                    .bytes = self.bytes[start..self.pos],
                    .first_cp = first.cp,
                    .width = 2,
                    .is_multi = true,
                };
            }
        }

        if (self.pos >= self.bytes.len or self.bytes[self.pos] < 0x80) {
            return .{
                .bytes = self.bytes[start..self.pos],
                .first_cp = first.cp,
                .width = w,
                .is_multi = false,
            };
        }

        // Handle VS15/VS16, skin-tone modifiers, combining marks, and ZWJ sequences.
        const c = self.finishCluster(start, first.cp, w);
        w = c.width;
        return c;
    }

    fn finishCluster(self: *GraphemeIterator, start: usize, first_cp: u21, base_width: u2) Cluster {
        var width: u2 = base_width;
        var multi = false;
        while (self.pos < self.bytes.len) {
            if (self.bytes[self.pos] < 0x80) break;
            const nxt = decodeUtf8Next(self.bytes[self.pos..]);
            if (nxt.cp == 0xFE0F) {
                // Emoji presentation selector widens base symbol to 2 cells.
                self.pos += nxt.len;
                if (width == 1) width = 2;
                multi = true;
            } else if (nxt.cp == 0xFE0E) {
                // Text presentation selector narrows to 1 cell.
                self.pos += nxt.len;
                if (width == 2) width = 1;
                multi = true;
            } else if (nxt.cp == 0x200D) {
                // ZWJ joins following emoji scalar into the same visual cluster.
                self.pos += nxt.len;
                multi = true;
                if (self.pos < self.bytes.len) {
                    const joined = decodeUtf8Next(self.bytes[self.pos..]);
                    self.pos += joined.len;
                    if (width < 2) width = 2;
                }
            } else if (isEmojiModifier(nxt.cp)) {
                self.pos += nxt.len;
                if (width < 2) width = 2;
                multi = true;
            } else if (isZeroWidth(nxt.cp)) {
                self.pos += nxt.len;
                multi = true;
            } else {
                break;
            }
        }
        return .{
            .bytes = self.bytes[start..self.pos],
            .first_cp = first_cp,
            .width = width,
            .is_multi = multi,
        };
    }
};

/// Computes the exact terminal cell width of UTF-8 `text` (no ANSI stripping).
pub fn displayWidth(text: []const u8) usize {
    var total: usize = 0;
    var it = GraphemeIterator.init(text);
    while (it.next()) |c| total += c.width;
    return total;
}

/// Result of truncating UTF-8 text to a maximum terminal column width.
pub const TruncateResult = struct {
    slice: []const u8,
    cols: usize,
    truncated: bool,
};

/// Truncates `text` strictly on grapheme boundaries so its width is `<= max_cols`.
pub fn truncateToWidth(text: []const u8, max_cols: usize) TruncateResult {
    var cols: usize = 0;
    var end_byte: usize = 0;
    var it = GraphemeIterator.init(text);
    while (it.next()) |c| {
        if (cols + c.width > max_cols) {
            return .{ .slice = text[0..end_byte], .cols = cols, .truncated = true };
        }
        cols += c.width;
        end_byte = it.pos;
    }
    return .{ .slice = text[0..end_byte], .cols = cols, .truncated = false };
}

/// `text` in at most `max_cols` columns, with a sign where it was cut.
pub fn shorten(buf: []u8, text: []const u8, max_cols: usize) []const u8 {
    const sign = "…";
    if (!truncateToWidth(text, max_cols).truncated) return text;
    var cut = truncateToWidth(text, max_cols -| 1).slice;
    while (cut.len + sign.len > buf.len) cut = truncateToWidth(cut, displayWidth(cut) -| 1).slice;
    cut = std.mem.trimEnd(u8, cut, " ,.:;");
    if (max_cols == 0) return "";
    return std.mem.print(buf, "{s}" ++ sign, .{cut}) catch cut;
}

// ---- Unit tests ------------------------------------------------------------

test "codepointWidth classifies ASCII, French accents, CJK, combining marks, and emoji" {
    try std.testing.expectEqual(@as(u2, 1), codepointWidth('A'));
    try std.testing.expectEqual(@as(u2, 1), codepointWidth(0x00E9)); // é
    try std.testing.expectEqual(@as(u2, 0), codepointWidth(0x0301)); // combining acute
    try std.testing.expectEqual(@as(u2, 0), codepointWidth(0x200D)); // ZWJ
    try std.testing.expectEqual(@as(u2, 2), codepointWidth(0x4E2D)); // 中
    try std.testing.expectEqual(@as(u2, 2), codepointWidth(0x26A1)); // ⚡
    try std.testing.expectEqual(@as(u2, 2), codepointWidth(0x1F680)); // 🚀
}

test "GraphemeIterator handles combining marks, variation selectors, ZWJ, and flags" {
    // e + combining acute -> 1 cluster, width 1
    try std.testing.expectEqual(@as(usize, 1), displayWidth("e\u{0301}"));
    // CJK + ASCII
    try std.testing.expectEqual(@as(usize, 6), displayWidth("hi中文"));
    // Emoji + ZWJ + Emoji -> single cluster of width 2
    const zwj = "\u{1F469}\u{200D}\u{1F4BB}";
    var it = GraphemeIterator.init(zwj);
    const first = it.next().?;
    try std.testing.expect(first.is_multi);
    try std.testing.expectEqual(@as(u2, 2), first.width);
    try std.testing.expect(it.next() == null);

    // Regional indicator flag 🇫🇷 -> width 2
    try std.testing.expectEqual(@as(usize, 2), displayWidth("\u{1F1EB}\u{1F1F7}"));
}

test "truncateToWidth never splits wide glyphs or invalid UTF-8" {
    const t = truncateToWidth("a中b", 2);
    try std.testing.expectEqualStrings("a", t.slice);
    try std.testing.expectEqual(@as(usize, 1), t.cols);
    try std.testing.expect(t.truncated);

    const t2 = truncateToWidth("a中b", 3);
    try std.testing.expectEqualStrings("a中", t2.slice);
    try std.testing.expectEqual(@as(usize, 3), t2.cols);
    try std.testing.expect(t2.truncated);

    // Malformed UTF-8 must never panic.
    const bad = truncateToWidth("\xff\xfehello", 4);
    try std.testing.expectEqual(@as(usize, 4), bad.cols);
}
