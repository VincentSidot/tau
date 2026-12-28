//! The words of an answer while they are said: cut into the lines one reads, and where the voice
//! is in them. Places are bytes of the text tau wrote.

const std = @import("std");
const talk = @import("talk.zig");

/// A line longer than this is cut.
const long = 84;

/// The line under way, and the word that is said now.
pub const Sung = struct {
    from: usize,
    to: usize,
    /// First byte of the word; `null` when the voice did not begin.
    word: ?usize,
};

/// How far the voice is in the text, `ms` into the answer. `end`: the sound received so far.
pub fn reached(says: []const talk.Say, ms: u64, end: u64) ?usize {
    var i = says.len;
    while (i > 0 and says[i - 1].at_ms > ms) i -= 1;
    if (i == 0) return null;
    const s = says[i - 1];
    const stop = if (i < says.len) says[i].at_ms else @max(end, s.at_ms + 1);
    const all = @max(1, stop -| s.at_ms);
    return s.from + (s.to -| s.from) * @min(all, ms - s.at_ms) / all;
}

/// Gives way to blanks, in place, of what is written to be laid out and is not said: the places
/// stay true.
pub fn bare(text: []u8) void {
    var i: usize = 0;
    var starts = true;
    while (i < text.len) {
        const rest = text[i..];
        const n = blanks(rest, starts);
        if (n > 0) {
            @memset(rest[0..n], ' ');
            i += n;
            continue;
        }
        if (rest[0] == '[') if (linked(rest)) |link| {
            rest[0] = ' ';
            @memset(rest[link[0]..link[1]], ' ');
        };
        switch (rest[0]) {
            '*', '_', '`', '~', '|' => rest[0] = ' ',
            else => {},
        }
        if (rest[0] == '\n') starts = true else if (rest[0] != ' ') starts = false;
        i += 1;
    }
}

/// Bytes at the beginning of `rest` that nobody says.
fn blanks(rest: []const u8, starts: bool) usize {
    if (std.mem.startsWith(u8, rest, "```")) {
        const close = std.mem.findPos(u8, rest, 3, "```") orelse return rest.len;
        return close + 3;
    }
    if (std.mem.startsWith(u8, rest, "http://") or std.mem.startsWith(u8, rest, "https://")) {
        return std.mem.findAny(u8, rest, " \t\r\n") orelse rest.len;
    }
    if (rest[0] == '!' and rest.len > 1 and rest[1] == '[') return 1;
    if (!starts) return 0;
    var n: usize = 0;
    while (n < rest.len and n < 6 and rest[n] == '#') n += 1;
    if (n == 0) {
        while (n < rest.len and n < 4 and std.ascii.isDigit(rest[n])) n += 1;
        if (n > 0) {
            if (n == rest.len or rest[n] != '.') return 0;
            n += 1;
        } else if (std.mem.findScalar(u8, "-*+>", rest[0]) != null) n = 1;
    }
    return if (n > 0 and n < rest.len and rest[n] == ' ') n else 0;
}

/// Where the address of a link is, after its name.
fn linked(rest: []const u8) ?[2]usize {
    const line = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
    const name = std.mem.findScalar(u8, line, ']') orelse return null;
    if (name + 1 >= line.len or line[name + 1] != '(') return null;
    const close = std.mem.findScalarPos(u8, line, name, ')') orelse return null;
    return .{ name, close + 1 };
}

/// The line that is said when the voice is at `at`; the first one before it began, `null` when
/// there is no word at all. `text` went through `bare`.
pub fn sung(text: []const u8, at: ?usize) ?Sung {
    var it: Lines = .{ .text = text };
    var line = it.next() orelse return null;
    const byte = at orelse return .{ .from = line[0], .to = line[1], .word = null };
    while (it.next()) |l| {
        if (l[0] > byte) break;
        line = l;
    }
    var out: Sung = .{ .from = line[0], .to = line[1], .word = null };
    var words: Words = .{ .text = text[0..line[1]], .i = line[0] };
    while (words.next()) |w| if (w.said and w.from <= byte) {
        out.word = w.from;
    };
    return out;
}

/// One run of signs without a space. `said`: it has a letter or a digit.
pub const Word = struct { from: usize, to: usize, said: bool };

/// The words of a text, one after the other.
pub const Words = struct {
    text: []const u8,
    i: usize = 0,

    /// The next one.
    pub fn next(self: *Words) ?Word {
        const from = std.mem.findNonePos(u8, self.text, self.i, " \t\r\n") orelse return null;
        const to = std.mem.findAnyPos(u8, self.text, from, " \t\r\n") orelse self.text.len;
        self.i = to;
        return .{ .from = from, .to = to, .said = isSaid(self.text[from..to]) };
    }

    fn isSaid(word: []const u8) bool {
        var it: std.unicode.Utf8Iterator = .{ .bytes = word, .i = 0 };
        while (it.i < word.len) {
            // Half a letter: the rest of it is on its way.
            const cut = std.unicode.utf8ByteSequenceLength(word[it.i]) catch return true;
            if (it.i + cut > word.len or !std.unicode.utf8ValidateSlice(word[it.i..][0..cut])) return true;
            const cp = it.nextCodepoint() orelse return true;
            if (cp < 0x80) {
                if (std.ascii.isAlphanumeric(@intCast(cp))) return true;
            } else if ((cp >= 0xC0 and cp < 0x2000) or cp >= 0x2E80) return true;
        }
        return false;
    }
};

/// Sentences, or parts of the long ones.
const Lines = struct {
    text: []const u8,
    i: usize = 0,

    fn next(self: *Lines) ?[2]usize {
        var words: Words = .{ .text = self.text, .i = self.i };
        var from: ?usize = null;
        var to: usize = 0;
        while (words.next()) |w| {
            const first = from orelse {
                self.i = w.to;
                if (!w.said) continue;
                from = w.from;
                to = w.to;
                if (ends(self.text[w.from..w.to], 0)) break;
                continue;
            };
            if (std.mem.findScalar(u8, self.text[to..w.from], '\n') != null and w.said) break;
            to = w.to;
            self.i = w.to;
            if (ends(self.text[w.from..w.to], to - first)) break;
        }
        return if (from) |f| .{ f, to } else null;
    }

    fn ends(word: []const u8, size: usize) bool {
        const plain = std.mem.trimEnd(u8, word, "\"”»)*");
        if (plain.len == 0) return size > long;
        if (std.mem.endsWith(u8, plain, "…")) return true;
        return switch (plain[plain.len - 1]) {
            '.', '!', '?' => true,
            ',', ';', ':' => size > long * 55 / 100,
            else => size > long,
        };
    }
};

fn expectSung(text: []const u8, at: ?usize, line: []const u8, word: ?[]const u8) !void {
    const gpa = std.testing.allocator;
    const copy = try gpa.dupe(u8, text);
    defer gpa.free(copy);
    bare(copy);
    try std.testing.expectEqual(text.len, copy.len);
    const s = sung(copy, at).?;
    try std.testing.expectEqualStrings(line, copy[s.from..s.to]);
    const w = word orelse return std.testing.expectEqual(null, s.word);
    try std.testing.expect(std.mem.startsWith(u8, copy[s.word.?..], w));
}

test "the line and the word follow the voice" {
    const text = "Yes. It resets at each restart. I can keep it.";
    try expectSung(text, null, "Yes.", null);
    try expectSung(text, 0, "Yes.", "Yes");
    try expectSung(text, 9, "It resets at each restart.", "resets");
    try expectSung(text, 400, "I can keep it.", "it.");
}

test "what is not said is not a line, and the places stay true" {
    try expectSung("## Done\n```zig\nfn x() void {}\n```\nIt **holds**, see [the test](https://a.b/c).", 45, "It   holds  , see  the test                .", "holds");
    try expectSung("- one\n- two", 0, "one", null);
    try expectSung("- one\n- two", 8, "two", "two");
    try expectSung("Voilà « l'été » …", 7, "Voilà « l'été » …", "Voilà");
    var none = "```\ncode".*;
    bare(&none);
    try std.testing.expectEqual(null, sung(&none, 3));
}

test "the voice is between two places by its time" {
    const says = [_]talk.Say{ .{ .from = 0, .to = 10, .at_ms = 100 }, .{ .from = 10, .to = 30, .at_ms = 300 } };
    try std.testing.expectEqual(null, reached(&says, 50, 900));
    try std.testing.expectEqual(5, reached(&says, 200, 900).?);
    try std.testing.expectEqual(20, reached(&says, 600, 900).?);
    try std.testing.expectEqual(30, reached(&says, 2000, 900).?);
}
