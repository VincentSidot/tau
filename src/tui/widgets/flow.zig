//! Where each sign of a text falls in a box: lines break between words, and only a word longer
//! than the box is cut. Spaces at the end of a line stay there.

const std = @import("std");
const unicode = @import("../unicode.zig");

/// Walks a text and gives the place of each sign.
pub const Flow = struct {
    text: []const u8,
    max_w: u16,
    it: unicode.GraphemeIterator,
    row: u16 = 0,
    col: u16 = 0,
    in_word: bool = false,

    /// One sign that is shown, or not when `w` is 0.
    pub const Sign = struct { bytes: []const u8, at: usize, row: u16, col: u16, w: u16 };

    /// Begins at the top left of a box `max_w` columns wide.
    pub fn init(text: []const u8, max_w: u16) Flow {
        return .{ .text = text, .max_w = max_w, .it = .init(text) };
    }

    /// The next sign, or null at the end; `row` and `col` are then where the next one would go.
    pub fn next(self: *Flow) ?Sign {
        const at = self.it.pos;
        const c = self.it.next() orelse return null;
        if (c.first_cp == '\n') {
            defer {
                self.row +|= 1;
                self.col = 0;
                self.in_word = false;
            }
            return .{ .bytes = c.bytes, .at = at, .row = self.row, .col = self.col, .w = 0 };
        }
        const w: u16 = c.width;
        const space = c.first_cp == ' ' or c.first_cp == '\t';
        const starts = !space and !self.in_word;
        if (w > 0) self.in_word = !space;
        if (space and self.col +| w > self.max_w) return .{ .bytes = c.bytes, .at = at, .row = self.row, .col = self.col, .w = 0 };
        if (self.col > 0 and w > 0 and (self.col +| w > self.max_w or (starts and !self.fits(at)))) {
            self.row +|= 1;
            self.col = 0;
        }
        defer self.col +|= w;
        return .{ .bytes = c.bytes, .at = at, .row = self.row, .col = self.col, .w = w };
    }

    /// Whether the word at `at` ends before the edge. A word that no line can hold begins where it is.
    fn fits(self: *const Flow, at: usize) bool {
        var it: unicode.GraphemeIterator = .init(self.text[at..]);
        var n: u16 = 0;
        while (it.next()) |c| {
            if (c.first_cp == ' ' or c.first_cp == '\t' or c.first_cp == '\n') break;
            n +|= c.width;
            if (n > self.max_w) return true;
        }
        return self.col +| n <= self.max_w;
    }
};

test "words stay whole, long ones are cut, spaces never begin a line" {
    const Case = struct { text: []const u8, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "one two three", .rows = &.{ "one two ", "three" } },
        .{ .text = "12345678 9", .rows = &.{ "12345678", "9" } },
        .{ .text = "ab 123456789012", .rows = &.{ "ab 12345", "6789012" } },
        .{ .text = "a\n\nb", .rows = &.{ "a", "", "b" } },
    };
    for (cases) |c| {
        var flow: Flow = .init(c.text, 8);
        var got: [4][16]u8 = undefined;
        var len: [4]usize = @splat(0);
        while (flow.next()) |s| if (s.w > 0) {
            got[s.row][len[s.row]] = s.bytes[0];
            len[s.row] += 1;
        };
        try std.testing.expectEqual(c.rows.len - 1, flow.row);
        for (c.rows, 0..) |r, i| try std.testing.expectEqualStrings(r, got[i][0..len[i]]);
    }
}
