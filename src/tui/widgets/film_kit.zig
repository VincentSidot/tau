//! What the films of tau are drawn with: large signs, dots, balls, rings, tears, and the mark.

const std = @import("std");
const style = @import("../style.zig");

const Color = style.Color;

/// The colors of the films, by what they say.
pub const Ink = enum { open, black, white, line, deep, deep_think, deep_agent, think, read, edit, run, agent, ask, write, done, bad };

const Paint = union(enum) { ink: Ink, rgb: Color };

/// One cell of a frame.
pub const Cell = struct {
    ch: u21 = ' ',
    fg: Paint = .{ .ink = .white },
    bg: Paint = .{ .ink = .black },

    /// Whether its ground is this ink.
    pub fn has(self: Cell, bg: Ink) bool {
        return self.bg == .ink and self.bg.ink == bg;
    }
};

/// Largest size drawn: a film is centered in a larger window.
pub const max_w = 320;
/// Largest height drawn.
pub const max_h = 100;

/// The ground most of the edge has: the margin around the cells takes it too.
pub fn common(cells: []const Cell, w: usize, h: usize) ?Ink {
    var n: std.enums.EnumArray(Ink, usize) = .initFill(0);
    var all: usize = 0;
    for (cells, 0..) |c, i| {
        const x = i % w;
        const y = i / w;
        if (x != 0 and y != 0 and x != w - 1 and y != h - 1) continue;
        all += 1;
        if (c.bg == .ink) n.getPtr(c.bg.ink).* += 1;
    }
    var it = n.iterator();
    while (it.next()) |e| if (e.value.* * 2 > all) return if (e.key == .open) null else e.key;
    return null;
}

/// The color of a paint on this theme.
pub fn color(theme: style.Theme, p: Paint, block: bool) Color {
    const ink = switch (p) {
        .rgb => |c| return c,
        .ink => |i| i,
    };
    return switch (ink) {
        .open => .default,
        .black => Color.hex(0x050505),
        .white => if (block) Color.hex(0xF5F5F2) else theme.text.fg,
        .line => theme.border.fg,
        .deep => Color.hex(0x1F16FF),
        .deep_think => Color.hex(0x2A14D6),
        .deep_agent => Color.hex(0x005A49),
        inline else => |t| theme.hue(@field(style.Hue, @tagName(t))).bg,
    };
}

/// The ink of a kind of step.
pub fn inkOf(h: style.Hue) Ink {
    return switch (h) {
        inline else => |t| @field(Ink, @tagName(t)),
    };
}

// ---- numbers

/// A number from 0 to 1, always the same for the same `n`.
pub fn hash(n: i64) f32 {
    var x: u64 = @bitCast(n);
    x = (x ^ (x >> 30)) *% 0xBF58476D1CE4E5B9 +% 0x9E3779B97F4A7C15;
    x = (x ^ (x >> 27)) *% 0x94D049BB133111EB;
    return @as(f32, @floatFromInt((x ^ (x >> 31)) >> 40)) / (1 << 24);
}

/// Keeps `t` between 0 and 1.
pub fn clamp(t: f32) f32 {
    return @max(0, @min(1, t));
}

/// Fast, then slow.
pub fn ease(t: f32) f32 {
    const r = 1 - clamp(t);
    return 1 - r * r * r;
}

/// Any number as a float.
pub fn fl(v: anytype) f32 {
    return @floatFromInt(v);
}

/// The whole part.
pub fn int(v: f32) i64 {
    return @intFromFloat(@floor(v));
}

/// Length of a line.
pub fn hypot(x: f32, y: f32) f32 {
    return @sqrt(x * x + y * y);
}

// ---- the alphabet

/// 41 heavy signs, 26 rows high: one byte of width, then the rows, a bit a dot.
const alphabet = @embedFile("../assets/loud.bin");
const signs = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ?!.-%";
const sign_rows = 26;
const space_w = 8;

const Sign = struct {
    w: usize,
    at: usize,

    fn of(c: u8) ?Sign {
        const want = std.mem.findScalar(u8, signs, std.ascii.toUpper(c)) orelse return null;
        var at: usize = 0;
        for (0..want) |_| at += 1 + sign_rows * ((@as(usize, alphabet[at]) + 7) / 8);
        return .{ .w = alphabet[at], .at = at + 1 };
    }

    fn dot(self: Sign, x: usize, y: usize) bool {
        const byte = alphabet[self.at + y * ((self.w + 7) / 8) + x / 8];
        return byte & (@as(u8, 128) >> @intCast(x % 8)) != 0;
    }
};

/// A word stretched into a box.
pub const Word = struct {
    signs: [24]?Sign = undefined,
    len: usize,
    total: f32,
    x: f32,
    y: f32,
    bw: f32,
    bh: f32,

    /// Fits `s` in a box.
    pub fn init(s: []const u8, x: f32, y: f32, bw: f32, bh: f32) Word {
        var w: Word = .{ .len = @min(s.len, 24), .total = 0, .x = x, .y = y, .bw = bw, .bh = bh };
        for (s[0..w.len], w.signs[0..w.len]) |c, *g| {
            g.* = .of(c);
            w.total += fl(if (g.*) |l| l.w else space_w) + 2;
        }
        w.total -= 2;
        return w;
    }

    /// Whether a point is inside.
    pub fn in(self: *const Word, u: f32, v: f32) bool {
        var gx = (u - self.x) / self.bw * self.total;
        const gy = (v - self.y) / self.bh * sign_rows;
        if (gx < 0 or gx >= self.total or gy < 0 or gy >= sign_rows) return false;
        for (self.signs[0..self.len]) |g| {
            const n = fl(if (g) |l| l.w else space_w);
            if (gx < n) return if (g) |l| l.dot(@intFromFloat(gx), @intFromFloat(gy)) else false;
            if (gx < n + 2) return false;
            gx -= n + 2;
        }
        return false;
    }
};

// ---- the hand that draws

/// The blocks of a cell cut in four: bit 0 top left, 1 top right, 2 bottom left, 3 bottom right.
pub const quarters = [16]u21{ ' ', '▘', '▝', '▀', '▖', '▌', '▞', '▛', '▗', '▚', '▐', '▜', '▄', '▙', '▟', '█' };

const Box = struct { x0: i64 = 0, y0: i64 = 0, x1: i64 = max_w, y1: i64 = max_h };

/// Draws on the cells of one frame.
pub const Kit = struct {
    cells: []Cell,
    w: usize,
    h: usize,
    /// Width and height of the frame in half rows.
    wide: f32,
    tall: f32,
    /// In a band of a few rows.
    small: bool,

    /// The cell there, if there is one.
    pub fn at(k: Kit, x: i64, y: i64) ?*Cell {
        if (x < 0 or y < 0 or x >= k.w or y >= k.h) return null;
        return &k.cells[@as(usize, @intCast(y)) * k.w + @as(usize, @intCast(x))];
    }

    /// One ink everywhere.
    pub fn flood(k: Kit, ink: Ink) void {
        @memset(k.cells, .{ .bg = .{ .ink = ink } });
    }

    /// One full cell.
    pub fn block(k: Kit, x: i64, y: i64, ink: Ink) void {
        const c = k.at(x, y) orelse return;
        c.* = .{ .bg = .{ .ink = ink } };
    }

    /// Two dots a cell, any two colors: `f.ink(u, v)`.
    pub fn dots(k: Kit, f: anytype) void {
        for (k.cells, 0..) |*c, i| {
            const u = fl(i % k.w) + 0.5;
            const v = fl(i / k.w * 2);
            const t: ?Ink = f.ink(u, v + 0.5);
            const b: ?Ink = f.ink(u, v + 1.5);
            if (t == null and b == null) continue;
            if (t != null and t == b) {
                c.* = .{ .bg = .{ .ink = t.? } };
            } else if (t) |top| {
                c.ch = '▀';
                c.fg = .{ .ink = top };
                if (b) |low| c.bg = .{ .ink = low };
            } else {
                c.ch = '▄';
                c.fg = .{ .ink = b.? };
            }
        }
    }

    /// Four dots a cell, one ink on one ground: `f.in(u, v)`.
    pub fn bits(k: Kit, f: anytype, fg: Ink, bg: ?Ink, box: Box) void {
        const x1: usize = @intCast(std.math.clamp(box.x1, 0, @as(i64, @intCast(k.w))));
        const y1: usize = @intCast(std.math.clamp(box.y1, 0, @as(i64, @intCast(k.h))));
        const x0: usize = @min(x1, @as(usize, @intCast(@max(0, box.x0))));
        const y0: usize = @min(y1, @as(usize, @intCast(@max(0, box.y0))));
        for (y0..y1) |j| for (x0..x1) |i| {
            var m: u4 = 0;
            for (0..4) |d| {
                if (f.in(fl(i) + fl(d & 1) * 0.5 + 0.25, fl(j * 2 + (d >> 1)) + 0.5)) m |= @as(u4, 1) << @intCast(d);
            }
            if (m == 0 and bg == null) continue;
            const c = &k.cells[j * k.w + i];
            if (m == 15) {
                c.* = .{ .bg = .{ .ink = fg } };
                continue;
            }
            if (bg) |g| c.bg = .{ .ink = g };
            c.ch = quarters[m];
            c.fg = .{ .ink = fg };
        };
    }

    /// Eight dots a cell, for thin lines: only where nothing is drawn yet.
    pub fn fine(k: Kit, f: anytype, fg: Ink, only: ?Ink) void {
        const bit = [4][2]u21{ .{ 1, 8 }, .{ 2, 16 }, .{ 4, 32 }, .{ 64, 128 } };
        for (k.cells, 0..) |*c, i| {
            if (c.ch != ' ') continue;
            if (only) |o| if (!c.has(o)) continue;
            var m: u21 = 0;
            for (bit, 0..) |row, r| for (row, 0..) |b, n| {
                if (f.in(fl(i % k.w) + fl(n) * 0.5 + 0.25, fl(i / k.w * 2) + fl(r) * 0.5 + 0.25)) m |= b;
            };
            if (m == 0) continue;
            c.ch = 0x2800 + m;
            c.fg = .{ .ink = fg };
        }
    }

    /// Plain words.
    pub fn text(k: Kit, x: i64, y: i64, s: []const u8, fg: Ink, bg: ?Ink) void {
        for (s, 0..) |ch, i| {
            const c = k.at(x + @as(i64, @intCast(i)), y) orelse continue;
            c.ch = ch;
            c.fg = .{ .ink = fg };
            if (bg) |b| c.bg = .{ .ink = b };
        }
    }

    /// One sign.
    pub fn mark(k: Kit, x: i64, y: i64, ch: u21, fg: Ink) void {
        const c = k.at(x, y) orelse return;
        c.ch = ch;
        c.fg = .{ .ink = fg };
    }

    /// Words in the middle of a row.
    pub fn middle(k: Kit, y: i64, s: []const u8, fg: Ink) void {
        k.text(@divFloor(@as(i64, @intCast(k.w)) - @as(i64, @intCast(s.len)), 2), y, s, fg, null);
    }

    /// The small words at the top left.
    pub fn label(k: Kit, s: []const u8) void {
        if (k.small or s.len == 0) return;
        k.text(1, 1, " ", .white, .black);
        k.text(2, 1, s, .white, .black);
        k.text(@intCast(2 + s.len), 1, " ", .white, .black);
    }

    /// The dotted line.
    pub fn rule(k: Kit, y: i64) void {
        for (2..@max(2, k.w - 2)) |i| k.mark(@intCast(i), y, '⠤', .line);
    }

    /// Dashes along a row of dots.
    pub fn thread(k: Kit, y: f32, to: f32) void {
        const Dash = struct {
            y: f32,
            to: f32,

            fn in(s: @This(), u: f32, v: f32) bool {
                return @abs(v - s.y) < 0.3 and u < s.to and @mod(int(u * 2), 3) == 0;
            }
        };
        k.fine(Dash{ .y = y, .to = to }, .line, null);
    }

    /// A full disc.
    pub fn ball(k: Kit, x: f32, y: f32, r: f32, fg: Ink) void {
        const Disc = struct {
            x: f32,
            y: f32,
            r: f32,

            fn in(s: @This(), u: f32, v: f32) bool {
                return hypot(u - s.x, v - s.y) < s.r;
            }
        };
        k.bits(Disc{ .x = x, .y = y, .r = r }, fg, null, .{ .x0 = int(x - r - 1), .y0 = int((y - r) / 2) - 1, .x1 = int(x + r + 2), .y1 = int((y + r) / 2) + 2 });
    }

    /// Rings that leave a point, from `lo` to `hi`.
    pub fn rings(k: Kit, x: f32, y: f32, lo: f32, hi: f32, phase: f32, every: f32, fg: Ink) void {
        const Ring = struct {
            x: f32,
            y: f32,
            lo: f32,
            hi: f32,
            phase: f32,
            every: f32,

            fn in(s: @This(), u: f32, v: f32) bool {
                const r = hypot(u - s.x, v - s.y);
                return r > s.lo and r < s.hi and @mod(r - s.phase, s.every) < 0.62;
            }
        };
        k.fine(Ring{ .x = x, .y = y, .lo = lo, .hi = hi, .phase = phase, .every = every }, fg, null);
    }

    /// Rows slide sideways, in bands.
    pub fn tear(k: Kit, amount: f32, seed: i64) void {
        var row: [max_w]Cell = undefined;
        var y: usize = 0;
        var q = seed * 31;
        while (y < k.h) : (q += 3) {
            const end = @min(k.h, y + 1 + @as(usize, @intFromFloat(hash(q) * @max(1, fl(k.h) / 9))));
            const d = int((hash(q + 1) - 0.5) * 2 * amount * k.wide + 0.5);
            if (hash(q + 2) < 0.6 and d != 0) for (y..end) |j| {
                const line = k.cells[j * k.w ..][0..k.w];
                @memcpy(row[0..k.w], line);
                for (line, 0..) |*c, i| c.* = row[@intCast(@mod(@as(i64, @intCast(i)) - d, @as(i64, @intCast(k.w))))];
            };
            y = end;
        }
    }

    /// Rows of one word in plain letters, every second row the other way. The middle one is lit.
    pub fn wall(k: Kit, s: []const u8, frame: f32) void {
        const n: i64 = @intCast(s.len + 2);
        for (0..k.h) |j| {
            const hot = j == k.h / 2;
            const d = (if (j % 2 == 1) int(frame * 2) else -int(frame * 2)) + @as(i64, @intCast(j * 3));
            for (0..k.w) |i| {
                const p: usize = @intCast(@mod(@as(i64, @intCast(i)) + d, n));
                k.cells[j * k.w + i] = .{ .ch = if (p < s.len) s[p] else ' ', .fg = .{ .ink = if (hot) .write else .black }, .bg = .{ .ink = if (hot) .deep else .write } };
            }
        }
    }
};

/// The mark: a round head cut by the tau, in units of its radius.
pub const Mark = struct {
    x: f32,
    y: f32,
    r: f32,
    /// What `in` answers for: the head, or the tau in it.
    want: enum { head, sign },

    /// Whether a point is inside.
    pub fn in(s: Mark, u: f32, v: f32) bool {
        const x = (u - s.x) / s.r;
        const y = (v - s.y) / s.r;
        if (hypot(x, y) > 1) return false;
        const bar = y > -0.48 and y < -0.24 and x > -1 and x < 0.62;
        const a = hypot(x - 0.36, y - 0.02);
        const stem = x < 0.36 and a > 0.32 and a < 0.6 and y > -0.3;
        const slope = (x - 0.36) * -0.45;
        const foot = x >= 0.36 and y > 0.34 + slope and y < 0.62 + slope and x < 0.84;
        return (bar or stem or foot) == (s.want == .sign);
    }
};
