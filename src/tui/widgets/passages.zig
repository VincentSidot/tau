//! Which parts of a text were dictated. A word of them that is changed by hand becomes typed: who
//! changed it has read it.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Bytes of a text; the end is not part of it.
pub const Passage = struct {
    start: usize,
    end: usize,
};

/// Passages in order, apart from each other. The text itself is kept by who writes it, and changed
/// before this is told.
pub const Passages = struct {
    list: std.ArrayList(Passage) = .empty,

    /// Releases them.
    pub fn deinit(self: *Passages, gpa: Allocator) void {
        self.list.deinit(gpa);
    }

    /// Everything was typed.
    pub fn clear(self: *Passages) void {
        self.list.clearRetainingCapacity();
    }

    /// Takes over those of another text.
    pub fn set(self: *Passages, gpa: Allocator, others: []const Passage) Allocator.Error!void {
        self.clear();
        try self.list.appendSlice(gpa, others);
    }

    /// Whether the byte `at` was dictated.
    pub fn has(self: *const Passages, at: usize) bool {
        for (self.list.items) |p| if (at >= p.start and at < p.end) return true;
        return false;
    }

    /// `n` bytes came at `at`; they are typed until `add` says otherwise.
    pub fn grow(self: *Passages, gpa: Allocator, at: usize, n: usize) Allocator.Error!void {
        var i: usize = 0;
        while (i < self.list.items.len) : (i += 1) {
            const p = &self.list.items[i];
            if (p.end <= at) continue;
            if (p.start < at) {
                const rest: Passage = .{ .start = at + n, .end = p.end + n };
                p.end = at;
                i += 1;
                try self.list.insert(gpa, i, rest);
                continue;
            }
            p.start += n;
            p.end += n;
        }
    }

    /// The bytes from `start` to `end` are gone.
    pub fn cut(self: *Passages, start: usize, end: usize) void {
        for (self.list.items) |*p| {
            p.start = moved(p.start, start, end);
            p.end = moved(p.end, start, end);
        }
        self.join();
    }

    fn moved(at: usize, start: usize, end: usize) usize {
        return if (at >= end) at - (end - start) else @min(at, start);
    }

    /// The bytes from `start` to `end` were dictated.
    pub fn add(self: *Passages, gpa: Allocator, start: usize, end: usize) Allocator.Error!void {
        if (start >= end) return;
        var i: usize = 0;
        while (i < self.list.items.len and self.list.items[i].start < start) i += 1;
        try self.list.insert(gpa, i, .{ .start = start, .end = end });
        self.join();
    }

    /// The bytes from `start` to `end` are typed.
    fn take(self: *Passages, gpa: Allocator, start: usize, end: usize) Allocator.Error!void {
        var i: usize = 0;
        while (i < self.list.items.len) : (i += 1) {
            const p = &self.list.items[i];
            if (p.end <= start or p.start >= end) continue;
            const was = p.*;
            p.end = @max(was.start, start);
            if (was.end <= end) {
                if (p.end == p.start) p.* = .{ .start = was.end, .end = was.end };
                continue;
            }
            if (p.end == p.start) {
                p.* = .{ .start = end, .end = was.end };
                continue;
            }
            i += 1;
            try self.list.insert(gpa, i, .{ .start = end, .end = was.end });
        }
        self.join();
    }

    /// Those that touch are one, and an empty one is none.
    fn join(self: *Passages) void {
        var n: usize = 0;
        for (self.list.items) |p| {
            if (p.start >= p.end) continue;
            if (n > 0 and self.list.items[n - 1].end >= p.start) {
                self.list.items[n - 1].end = @max(self.list.items[n - 1].end, p.end);
                continue;
            }
            self.list.items[n] = p;
            n += 1;
        }
        self.list.shrinkRetainingCapacity(n);
    }

    /// What is between `from` and `to` was typed into `text`: so is the word it landed in.
    pub fn typed(self: *Passages, gpa: Allocator, text: []const u8, from: usize, to: usize) Allocator.Error!void {
        if (from == to) return;
        try self.grow(gpa, from, to - from);
        const split = from > 0 and isWordByte(text[from - 1]) and to < text.len and isWordByte(text[to]);
        const left = split or isWordByte(text[from]);
        const right = split or isWordByte(text[to - 1]);
        try self.take(gpa, if (left) wordStart(text, from) else from, if (right) wordEnd(text, to) else to);
    }

    /// `gone` was taken out of `text` at `at`: what is left of its words is typed.
    pub fn erased(self: *Passages, gpa: Allocator, text: []const u8, at: usize, first: u8, last: u8, len: usize) Allocator.Error!void {
        self.cut(at, at + len);
        const before = at > 0 and isWordByte(text[at - 1]);
        const after = at < text.len and isWordByte(text[at]);
        const left = before and (after or isWordByte(first));
        const right = after and (before or isWordByte(last));
        try self.take(gpa, if (left) wordStart(text, at) else at, if (right) wordEnd(text, at) else at);
    }

    /// Keeps only what is in the `len` bytes from `from` on, counted from there.
    pub fn window(self: *Passages, from: usize, len: usize) void {
        for (self.list.items) |*p| {
            p.start = @min(p.start -| from, len);
            p.end = @min(p.end -| from, len);
        }
        self.join();
    }
};

/// Part of a word: letters, figures and all that is not ASCII.
pub fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

fn wordStart(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and isWordByte(text[i - 1])) i -= 1;
    return i;
}

fn wordEnd(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and isWordByte(text[i])) i += 1;
    return i;
}

test "passages follow the text and only lose the words that are touched" {
    const gpa = std.testing.allocator;
    var p: Passages = .{};
    defer p.deinit(gpa);
    // "open the big file": all of it dictated.
    try p.add(gpa, 0, 17);
    // "open the bigx file"
    try p.typed(gpa, "open the bigx file", 12, 13);
    try std.testing.expectEqualSlices(Passage, &.{ .{ .start = 0, .end = 9 }, .{ .start = 13, .end = 18 } }, p.list.items);
    // A comma after a word does not check the word.
    try p.typed(gpa, "open, the bigx file", 4, 5);
    try std.testing.expectEqualSlices(Passage, &.{ .{ .start = 0, .end = 4 }, .{ .start = 5, .end = 10 }, .{ .start = 14, .end = 19 } }, p.list.items);
    // The word goes whole: its neighbors were not touched.
    try p.erased(gpa, "open,  bigx file", 6, 't', 'e', 3);
    try std.testing.expectEqualSlices(Passage, &.{ .{ .start = 0, .end = 4 }, .{ .start = 5, .end = 7 }, .{ .start = 11, .end = 16 } }, p.list.items);
    // Its last letter alone: the rest of it was read.
    try p.erased(gpa, "open,  bigx fil", 15, 'e', 'e', 1);
    try std.testing.expectEqualSlices(Passage, &.{ .{ .start = 0, .end = 4 }, .{ .start = 5, .end = 7 }, .{ .start = 11, .end = 12 } }, p.list.items);
    p.window(2, 4);
    try std.testing.expectEqualSlices(Passage, &.{ .{ .start = 0, .end = 2 }, .{ .start = 3, .end = 4 } }, p.list.items);
}

test "a word cut in two and two words made one are typed" {
    const gpa = std.testing.allocator;
    var p: Passages = .{};
    defer p.deinit(gpa);
    try p.add(gpa, 0, 8);
    try p.typed(gpa, "one tw oh", 6, 7);
    try std.testing.expectEqualSlices(Passage, &.{.{ .start = 0, .end = 4 }}, p.list.items);
    p.clear();
    try p.add(gpa, 0, 7);
    try p.erased(gpa, "onetwo", 3, ' ', ' ', 1);
    try std.testing.expectEqual(0, p.list.items.len);
}
