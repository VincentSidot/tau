//! A memory as small squares, colored by who uses it, and the same over the last minute. Without
//! colors each one is a letter. Nothing is allocated.

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");

const Color = style.Color;
const Style = style.Style;
const Theme = style.Theme;
const Surface = buffer.Surface;

/// Most users of one memory.
pub const max_parts = 24;

/// Who uses a part. Without a `seat` it is nobody in particular.
pub const Owner = struct {
    seat: ?style.Seat = null,
    /// Stands for the color when there is none.
    letter: u8 = '#',

    /// The words, or the squares, of this one.
    pub fn ink(self: Owner, theme: Theme) Style {
        const s = self.seat orelse return theme.muted;
        const st = theme.seat(s);
        return .{ .fg = st.bg, .attrs = st.attrs };
    }

    /// Where it is, in one cell: full on the card, hollow in the memory, a point on the disk. `on`:
    /// over the bar of a chosen row.
    pub fn mark(self: Owner, surf: Surface, x: u16, y: u16, theme: Theme, where: Where, on: bool) void {
        const glyph: u21 = switch (where) {
            .card => if (isMono(theme)) self.letter else '▇',
            .memory => if (isMono(theme)) std.ascii.toLower(self.letter) else '▫',
            .disk => '·',
        };
        var st = self.ink(theme);
        if (on) {
            st = theme.selection;
            if (self.seat) |s| if (mix(theme.seat(s).bg, st.fg, 154)) |c| {
                st.fg = c;
            };
        }
        surf.putChar(x, y, glyph, st);
    }
};

/// Where someone can be.
pub const Where = enum { card, memory, disk };

/// What one user takes.
pub const Part = struct {
    of: Owner = .{},
    amount: u64,
    /// It works now: its squares blink softly.
    busy: bool = false,
    /// It is about to go: its squares are lighter.
    leaving: bool = false,
    /// It has a square, however little it takes.
    seen: bool = false,
};

/// The squares, filled one after the other.
pub const Squares = struct {
    parts: []const Part = &.{},
    total: u64 = 0,
    cols: u16 = 24,
    rows: u16 = 4,
    /// Cells from one square to the next, the space between them included.
    step: u16 = 3,
    /// Filled row by row, not column by column.
    by_row: bool = false,
    /// The only part that keeps its light. Past the last one, none does.
    lit: ?usize = null,
    /// The moment of what blinks; `null`: nothing moves.
    frame: ?u32 = null,

    /// It takes its own size or nothing.
    pub fn measure(self: *const Squares, avail: layout.SizeLimits) layout.SizeHint {
        const size: layout.Size = .{ .w = @min(avail.max_w, self.width()), .h = @min(avail.max_h, self.rows) };
        return .{ .min = size, .preferred = size, .max = size, .priority = 80, .collapsible = true };
    }

    /// Columns it takes.
    pub fn width(self: *const Squares) u16 {
        return self.cols * self.step - @intFromBool(self.step > 1);
    }

    /// The square after the last one of each part.
    fn ends(self: *const Squares, buf: *[max_parts]u16) []const u16 {
        const all: u64 = @as(u64, self.cols) * self.rows;
        const n = @min(self.parts.len, max_parts);
        var sum: u64 = 0;
        var last: u64 = 0;
        for (self.parts[0..n], buf[0..n]) |p, *end| {
            sum +|= p.amount;
            const to = if (self.total == 0) 0 else (sum *| all +| self.total / 2) / self.total;
            last = @min(all, @max(to, last + @intFromBool(p.seen and p.amount > 0)));
            end.* = @intCast(last);
        }
        return buf[0..n];
    }

    /// Squares of the part `i`.
    pub fn count(self: *const Squares, i: usize) u16 {
        var buf: [max_parts]u16 = undefined;
        const all = self.ends(&buf);
        return if (i >= all.len) 0 else all[i] - if (i == 0) 0 else all[i - 1];
    }

    /// The part whose square is at (`x`, `y`), if there is one.
    pub fn at(self: *const Squares, x: u16, y: u16) ?usize {
        if (y >= self.rows or x >= self.width()) return null;
        const col = x / self.step;
        var buf: [max_parts]u16 = undefined;
        return partOf(self.ends(&buf), if (self.by_row) y * self.cols + col else col * self.rows + y);
    }

    fn partOf(all: []const u16, square: u16) ?usize {
        for (all, 0..) |end, i| if (square < end) return i;
        return null;
    }

    /// Column of a limit of `amount`.
    pub fn columnOf(self: *const Squares, amount: u64) u16 {
        const w: u64 = self.cols * self.step;
        if (self.total == 0) return 0;
        return @intCast(@min(self.width() - 1, (amount *| w +| self.total / 2) / self.total));
    }

    /// Draws them from the corner of `surf`.
    pub fn render(self: *const Squares, surf: Surface, theme: Theme) void {
        var buf: [max_parts]u16 = undefined;
        const all = self.ends(&buf);
        const mono = isMono(theme);
        for (0..self.cols * self.rows) |n| {
            const k: u16 = @intCast(n);
            const col, const row = if (self.by_row) .{ k % self.cols, k / self.cols } else .{ k / self.rows, k % self.rows };
            var glyph: u21 = '▇';
            const st = if (partOf(all, k)) |i| blk: {
                const p = self.parts[i];
                if (mono) glyph = if (p.leaving) std.ascii.toLower(p.of.letter) else p.of.letter else if (p.leaving) glyph = '▒';
                if (self.lit) |only| if (only != i) break :blk faint(theme, p.of);
                const beat = if (self.frame) |f| p.busy and (@as(u64, k) * 5 + f) % 7 < 2 else false;
                break :blk if (beat) resting(theme, p.of) else p.of.ink(theme);
            } else free(theme, &glyph);
            for (0..@max(1, self.step - 1)) |i| surf.putChar(col * self.step + @as(u16, @intCast(i)), row, glyph, st);
        }
    }
};

/// A square of someone else than the one that is looked at.
fn faint(theme: Theme, of: Owner) Style {
    const st = of.ink(theme);
    if (mix(st.fg, theme.ground.fg, 64)) |c| return .{ .fg = c };
    return if (isMono(theme)) .{ .attrs = .{ .dim = true } } else theme.border;
}

/// A square between two beats.
fn resting(theme: Theme, of: Owner) Style {
    var st = of.ink(theme);
    if (mix(st.fg, theme.ground.fg, 140)) |c| st.fg = c else st.attrs = .{ .dim = true };
    return st;
}

/// A square nobody uses.
fn free(theme: Theme, glyph: *u21) Style {
    if (mix(theme.border.fg, theme.ground.fg, 84)) |c| return .{ .fg = c };
    glyph.* = '·';
    return theme.border;
}

/// There is no color to tell one from the other.
fn isMono(theme: Theme) bool {
    return theme.write.bg.tag == .default;
}

/// `part` of 256 of the color `a`, the rest of `b`. The sixteen colors of a terminal do not mix.
fn mix(a: Color, b: Color, part: u32) ?Color {
    for ([_]Color{ a, b }) |c| if (c.tag != .rgb and c.tag != .indexed256) return null;
    const x = a.toRgb().?;
    const y = b.toRgb().?;
    var out: [3]u8 = undefined;
    for (&out, x, y) |*o, i, j| o.* = @intCast((@as(u32, i) * part + @as(u32, j) * (256 - part)) / 256);
    const c = Color.rgb(out[0], out[1], out[2]);
    return if (a.tag == .indexed256) c.degrade(.ansi256) else c;
}

/// What one user had at some moment.
pub const Share = struct { of: Owner = .{}, amount: u32 = 0 };

/// Who had what, once a second, over a minute.
pub const History = struct {
    moments: [cols]Moment = undefined,
    len: usize = 0,
    /// Where the next one goes.
    next: usize = 0,

    /// Moments that are kept.
    pub const cols = 60;
    const Moment = struct { shares: [max_parts]Share, len: usize };

    /// Adds the moment that just was; the oldest one leaves.
    pub fn push(self: *History, parts: []const Part) void {
        const m = &self.moments[self.next];
        m.len = @min(parts.len, max_parts);
        for (parts[0..m.len], m.shares[0..m.len]) |p, *s| s.* = .{ .of = p.of, .amount = std.math.lossyCast(u32, p.amount) };
        self.next = (self.next + 1) % cols;
        self.len = @min(self.len + 1, cols);
    }

    /// Who had it `ago` moments before the last one, `level` levels of `levels` from the bottom.
    fn at(self: *const History, ago: usize, level: usize, levels: usize, total: u64) ?Owner {
        if (ago >= self.len or total == 0) return null;
        const m = &self.moments[(self.next + cols - 1 - ago) % cols];
        var sum: u64 = 0;
        for (m.shares[0..m.len]) |s| {
            sum += s.amount;
            if (level < (sum * levels + total / 2) / total) return s.of;
        }
        return null;
    }
};

/// The last minute: one column a moment, two levels a row, the present on the right.
pub const Film = struct {
    history: *const History,
    total: u64,

    /// As wide as a minute; a narrow place shows the end of it.
    pub fn measure(_: *const Film, avail: layout.SizeLimits) layout.SizeHint {
        const size: layout.Size = .{ .w = @min(avail.max_w, History.cols), .h = @min(avail.max_h, 4) };
        return .{ .min = size, .preferred = size, .max = size, .priority = 60, .collapsible = true };
    }

    /// Fills the height of `surf`.
    pub fn render(self: *const Film, surf: Surface, theme: Theme) void {
        const w = @min(surf.width(), History.cols);
        const h = surf.height();
        const mono = isMono(theme);
        const empty = theme.code_block.bg;
        for (0..w) |x| for (0..h) |y| {
            const ago = w - 1 - x;
            const up = (h - 1 - y) * if (mono) @as(usize, 1) else 2;
            const col: u16, const row: u16 = .{ @intCast(x), @intCast(y) };
            const low = self.history.at(ago, up, if (mono) h else h * 2, self.total);
            if (mono) {
                surf.putChar(col, row, if (low) |o| o.letter else ' ', .{});
                continue;
            }
            const high = self.history.at(ago, up + 1, h * 2, self.total);
            const under = if (low) |o| o.ink(theme) else Style{ .fg = empty };
            if (high) |o| {
                const st = o.ink(theme);
                if (st.eql(under)) surf.putChar(col, row, '█', st) else surf.putChar(col, row, '▀', .{ .fg = st.fg, .bg = under.fg });
            } else if (low != null) surf.putChar(col, row, '▄', .{ .fg = under.fg, .bg = empty }) else surf.putChar(col, row, ' ', .{ .bg = empty });
        };
    }
};

// ---- Unit tests ------------------------------------------------------------

const some = [_]Part{
    .{ .amount = 1945 },
    .{ .of = .{ .seat = .knows, .letter = 'K' }, .amount = 13_100, .busy = true },
    .{ .of = .{ .seat = .voice, .letter = 'V' }, .amount = 20, .leaving = true },
    .{ .of = .{ .seat = .painter, .letter = 'P' }, .amount = 3_000 },
};

test "squares add up to what is used, and a small part is left out or seen as asked" {
    const card: Squares = .{ .parts = &some, .total = 24_122 };
    // 18065 of 24122 are 71.9 squares of 96: the sum is rounded, not each part.
    var sum: u16 = 0;
    for (0..some.len) |i| sum += card.count(i);
    try std.testing.expectEqual(72, sum);
    try std.testing.expectEqual(8, card.count(0));
    try std.testing.expectEqual(0, card.count(2));
    try std.testing.expectEqual(0, card.count(9));
    // More than all there is fills it, and no more.
    const full: Squares = .{ .parts = &some, .total = 10_000 };
    try std.testing.expectEqual(96, full.count(0) + full.count(1) + full.count(2) + full.count(3));
    try std.testing.expectEqual(0, (Squares{ .parts = &some }).count(1));

    const tiny = [_]Part{ .{ .amount = 1, .seen = true }, .{ .amount = 0, .seen = true }, .{ .amount = 1, .seen = true } };
    const shelf: Squares = .{ .parts = &tiny, .total = 64_000, .cols = 36, .rows = 2, .step = 2, .by_row = true };
    try std.testing.expectEqual(1, shelf.count(0));
    try std.testing.expectEqual(0, shelf.count(1));
    try std.testing.expectEqual(1, shelf.count(2));

    // Column by column, and the spaces belong to the square on their left.
    try std.testing.expectEqual(0, card.at(5, 3).?);
    try std.testing.expectEqual(1, card.at(6, 0).?);
    try std.testing.expectEqual(null, card.at(70, 0));
    try std.testing.expectEqual(null, card.at(0, 4));
    try std.testing.expectEqual(2, shelf.at(2, 0).?);

    // The limit is where its share of the columns ends, and never out of the squares.
    try std.testing.expectEqual(67, card.columnOf(22_528));
    try std.testing.expectEqual(70, card.columnOf(24_122));
    try std.testing.expectEqual(70, card.columnOf(99_999));
}

test "squares stay readable with every number of colors, and only the chosen one is lit" {
    const gpa = std.testing.allocator;
    var screen: buffer.Screen = .init(gpa);
    defer screen.deinit();
    try screen.resize(72, 4);
    for ([_]style.ColorDepth{ .truecolor, .ansi256, .ansi16, .none }) |depth| for ([_]Theme{ .dark, .light }) |base| {
        const theme = base.adapt(depth);
        for ([_]?usize{ null, 3, some.len }) |lit| {
            screen.beginFrame();
            const sq: Squares = .{ .parts = &some, .total = 24_122, .lit = lit, .frame = 1 };
            sq.render(screen.surface(), theme);
            _ = try screen.diffToSlice();
            const desk = screen.frontCellAt(0, 0);
            const knows = screen.frontCellAt(9, 0);
            const painter = screen.frontCellAt(51, 0);
            const nobody = screen.frontCellAt(69, 0);
            const cells = [_]buffer.Cell{ desk, knows, painter, nobody };
            if (lit == null) for (cells, 0..) |a, i| for (cells[i + 1 ..]) |b| {
                try std.testing.expect(!a.style.eql(b.style) or a.glyph != b.glyph);
            };
            const own = some[3].of.ink(theme);
            try std.testing.expectEqual(lit == null or lit == 3, painter.style.eql(own));
            if (lit != null) try std.testing.expect(!knows.style.eql(some[1].of.ink(theme)));
            if (depth == .none) try std.testing.expectEqual('P', painter.glyph);
            if (depth == .ansi16) try std.testing.expect(painter.style.fg.tag != .rgb);
        }
    };
}

test "the last minute has the present on the right and forgets the oldest moment" {
    const gpa = std.testing.allocator;
    var history: History = .{};
    for (0..70) |i| history.push(if (i < 69) some[0..2] else some[0..4]);
    try std.testing.expectEqual(History.cols, history.len);
    var screen: buffer.Screen = .init(gpa);
    defer screen.deinit();
    try screen.resize(60, 4);
    for ([_]Theme{ .dark, .mono }) |theme| {
        screen.beginFrame();
        (Film{ .history = &history, .total = 24_122 }).render(screen.surface(), theme);
        _ = try screen.diffToSlice();
        const mono = theme.write.bg.tag == .default;
        try std.testing.expect(screen.frontCellAt(30, 2).glyph == @as(u21, if (mono) 'K' else '█'));
        // 8 levels: one of other apps, four of the model, then the painter in the last column alone.
        if (!mono) {
            try std.testing.expect(screen.frontCellAt(59, 1).style.bg.eql(theme.seat(.painter).bg) or screen.frontCellAt(59, 1).style.fg.eql(theme.seat(.painter).bg));
            try std.testing.expect(!screen.frontCellAt(58, 1).style.fg.eql(theme.seat(.painter).bg));
        }
    }
    // Nothing yet: an empty place, and no division by zero.
    screen.beginFrame();
    (Film{ .history = &.{}, .total = 0 }).render(screen.surface(), .dark);
}
