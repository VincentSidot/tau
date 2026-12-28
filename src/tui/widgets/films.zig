//! The short films of tau, made of characters: tau opens, a model comes in, agents leave, a long
//! task ends, tau asks, it broke, a drawing is ready.
//!
//! Each frame depends only on the size, the film and the number of the frame (one is 80 ms).
//! Everything is measured in half rows: `u` runs over the columns, `v` over twice the rows, and
//! both are the same length on the screen.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const graphics = @import("../graphics.zig");

const Allocator = std.mem.Allocator;
const Color = style.Color;

/// What is told.
pub const Name = enum { opening, model, split, done, ask, halt, picture };

/// What a film says about the moment it stands for.
pub const Story = struct {
    /// Name of the model that came in, in capitals.
    model: []const u8 = "MODEL",
    /// Agents that left.
    agents: u16 = 3,
    /// The steps of the turn, with the time of each.
    parts: []const Part = &.{},
    /// The drawing that is ready.
    picture: ?protocol.png.RgbImage = null,
};

/// One step of a turn.
pub const Part = struct { hue: style.Hue, ms: u64 };

const Shot = struct {
    frames: u16,
    /// On the ground of the window, instead of black.
    open: bool = false,
};

fn shotsOf(name: Name) []const Shot {
    return switch (name) {
        .opening => &.{ .{ .frames = 8, .open = true }, .{ .frames = 11 }, .{ .frames = 8 }, .{ .frames = 5 }, .{ .frames = 6 }, .{ .frames = 6 }, .{ .frames = 11 }, .{ .frames = 5, .open = true } },
        .model => &.{ .{ .frames = 20 }, .{ .frames = 4 }, .{ .frames = 8 }, .{ .frames = 4, .open = true } },
        .split => &.{ .{ .frames = 6 }, .{ .frames = 12 }, .{ .frames = 9 }, .{ .frames = 4, .open = true } },
        .done => &.{ .{ .frames = 13 }, .{ .frames = 4 }, .{ .frames = 7 }, .{ .frames = 6, .open = true } },
        .ask => &.{ .{ .frames = 6 }, .{ .frames = 4 }, .{ .frames = 8 }, .{ .frames = 4, .open = true } },
        .halt => &.{ .{ .frames = 5 }, .{ .frames = 10 }, .{ .frames = 6, .open = true } },
        .picture => &.{ .{ .frames = 5 }, .{ .frames = 12 }, .{ .frames = 6, .open = true } },
    };
}

/// Frames of a film.
pub fn length(name: Name) u16 {
    var n: u16 = 0;
    for (shotsOf(name)) |s| n += s.frames;
    return n;
}

/// The picture jumps at this frame: a cut, where the rows tear.
pub fn isCut(name: Name, frame: u16) bool {
    var at: u16 = 0;
    for (shotsOf(name)) |s| {
        if (at == frame) return true;
        at += s.frames;
    }
    return false;
}

const Ink = enum { open, black, white, line, deep, deep_think, deep_agent, think, read, edit, run, agent, ask, write, done, bad };

const Paint = union(enum) { ink: Ink, rgb: Color };

const Cell = struct {
    ch: u21 = ' ',
    fg: Paint = .{ .ink = .white },
    bg: Paint = .{ .ink = .black },

    fn has(self: Cell, bg: Ink) bool {
        return self.bg == .ink and self.bg.ink == bg;
    }
};

/// Largest size drawn: a film is centered in a larger window.
const max_w = 320;
const max_h = 100;

/// Room for the frame and for the last one of the shot before.
pub const Films = struct {
    cells: []Cell = &.{},

    /// Releases the room.
    pub fn deinit(self: *Films, gpa: Allocator) void {
        gpa.free(self.cells);
        self.* = .{};
    }

    /// Draws one frame on the whole of `surf`. With `whole`, the window takes the ground of the film.
    pub fn render(self: *Films, gpa: Allocator, surf: buffer.Surface, theme: style.Theme, name: Name, frame: u16, story: Story, whole: bool) void {
        const w: usize = @min(surf.width(), max_w);
        const h: usize = @min(surf.height(), max_h);
        const size = w * h;
        if (size == 0) return;
        if (self.cells.len < size * 2) {
            const grown = gpa.realloc(self.cells, size * 2) catch return;
            self.cells = grown;
        }
        const shots = shotsOf(name);
        var s: usize = 0;
        var k = @min(frame, length(name) - 1);
        while (k >= shots[s].frames) : (s += 1) k -= shots[s].frames;
        const now = self.cells[0..size];
        draw(now, w, h, name, s, k, story);
        if (k == 0 and s > 0) {
            // A cut tears by rows: some still show the last shot.
            const was = self.cells[size .. size * 2];
            draw(was, w, h, name, s - 1, shots[s - 1].frames - 1, story);
            var y: usize = 0;
            var q: i64 = @as(i64, frame) * 7;
            while (y < h) : (q += 2) {
                const n = 1 + @as(usize, @intFromFloat(hash(q) * @max(1, @as(f32, @floatFromInt(h)) / 6)));
                const end: usize = @min(h, y + n);
                if (hash(q + 1) < 0.38) @memcpy(now[y * w .. end * w], was[y * w .. end * w]);
                y = end;
            }
        }
        const x0 = (surf.width() - w) / 2;
        const y0 = (surf.height() - h) / 2;
        for (now, 0..) |c, i| {
            surf.putChar(@intCast(x0 + i % w), @intCast(y0 + i / w), c.ch, .{ .fg = color(theme, c.fg, false), .bg = color(theme, c.bg, true) });
        }
        if (whole) if (common(now, w, h)) |ink| {
            surf.screen.film_ground = color(theme, .{ .ink = ink }, true).toRgb();
        };
    }
};

/// The ground most of the edge has: the margin around the cells takes it too.
fn common(cells: []const Cell, w: usize, h: usize) ?Ink {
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

fn color(theme: style.Theme, p: Paint, block: bool) Color {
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

fn inkOf(h: style.Hue) Ink {
    return switch (h) {
        inline else => |t| @field(Ink, @tagName(t)),
    };
}

// ---- numbers

fn hash(n: i64) f32 {
    var x: u64 = @bitCast(n);
    x = (x ^ (x >> 30)) *% 0xBF58476D1CE4E5B9 +% 0x9E3779B97F4A7C15;
    x = (x ^ (x >> 27)) *% 0x94D049BB133111EB;
    return @as(f32, @floatFromInt((x ^ (x >> 31)) >> 40)) / (1 << 24);
}

fn clamp(t: f32) f32 {
    return @max(0, @min(1, t));
}

/// Fast, then slow.
fn ease(t: f32) f32 {
    const r = 1 - clamp(t);
    return 1 - r * r * r;
}

fn fl(v: anytype) f32 {
    return @floatFromInt(v);
}

fn int(v: f32) i64 {
    return @intFromFloat(@floor(v));
}

fn hypot(x: f32, y: f32) f32 {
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
const Word = struct {
    signs: [24]?Sign = undefined,
    len: usize,
    total: f32,
    x: f32,
    y: f32,
    bw: f32,
    bh: f32,

    fn init(s: []const u8, x: f32, y: f32, bw: f32, bh: f32) Word {
        var w: Word = .{ .len = @min(s.len, 24), .total = 0, .x = x, .y = y, .bw = bw, .bh = bh };
        for (s[0..w.len], w.signs[0..w.len]) |c, *g| {
            g.* = .of(c);
            w.total += fl(if (g.*) |l| l.w else space_w) + 2;
        }
        w.total -= 2;
        return w;
    }

    fn in(self: *const Word, u: f32, v: f32) bool {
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

const quarters = [16]u21{ ' ', '▘', '▝', '▀', '▖', '▌', '▞', '▛', '▗', '▚', '▐', '▜', '▄', '▙', '▟', '█' };

const Box = struct { x0: i64 = 0, y0: i64 = 0, x1: i64 = max_w, y1: i64 = max_h };

const Kit = struct {
    cells: []Cell,
    w: usize,
    h: usize,
    /// Width and height of the frame in half rows.
    wide: f32,
    tall: f32,
    /// In a band of a few rows.
    small: bool,

    fn at(k: Kit, x: i64, y: i64) ?*Cell {
        if (x < 0 or y < 0 or x >= k.w or y >= k.h) return null;
        return &k.cells[@as(usize, @intCast(y)) * k.w + @as(usize, @intCast(x))];
    }

    fn flood(k: Kit, ink: Ink) void {
        @memset(k.cells, .{ .bg = .{ .ink = ink } });
    }

    fn block(k: Kit, x: i64, y: i64, ink: Ink) void {
        const c = k.at(x, y) orelse return;
        c.* = .{ .bg = .{ .ink = ink } };
    }

    /// Two dots a cell, any two colors: `f.ink(u, v)`.
    fn dots(k: Kit, f: anytype) void {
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
    fn bits(k: Kit, f: anytype, fg: Ink, bg: ?Ink, box: Box) void {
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
    fn fine(k: Kit, f: anytype, fg: Ink, only: ?Ink) void {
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

    fn text(k: Kit, x: i64, y: i64, s: []const u8, fg: Ink, bg: ?Ink) void {
        for (s, 0..) |ch, i| {
            const c = k.at(x + @as(i64, @intCast(i)), y) orelse continue;
            c.ch = ch;
            c.fg = .{ .ink = fg };
            if (bg) |b| c.bg = .{ .ink = b };
        }
    }

    fn mark(k: Kit, x: i64, y: i64, ch: u21, fg: Ink) void {
        const c = k.at(x, y) orelse return;
        c.ch = ch;
        c.fg = .{ .ink = fg };
    }

    fn middle(k: Kit, y: i64, s: []const u8, fg: Ink) void {
        k.text(@divFloor(@as(i64, @intCast(k.w)) - @as(i64, @intCast(s.len)), 2), y, s, fg, null);
    }

    fn label(k: Kit, s: []const u8) void {
        if (k.small or s.len == 0) return;
        k.text(1, 1, " ", .white, .black);
        k.text(2, 1, s, .white, .black);
        k.text(@intCast(2 + s.len), 1, " ", .white, .black);
    }

    fn rule(k: Kit, y: i64) void {
        for (2..@max(2, k.w - 2)) |i| k.mark(@intCast(i), y, '⠤', .line);
    }

    /// Dashes along a row of dots.
    fn thread(k: Kit, y: f32, to: f32) void {
        const Dash = struct {
            y: f32,
            to: f32,

            fn in(s: @This(), u: f32, v: f32) bool {
                return @abs(v - s.y) < 0.3 and u < s.to and @mod(int(u * 2), 3) == 0;
            }
        };
        k.fine(Dash{ .y = y, .to = to }, .line, null);
    }

    fn ball(k: Kit, x: f32, y: f32, r: f32, fg: Ink) void {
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
    fn rings(k: Kit, x: f32, y: f32, lo: f32, hi: f32, phase: f32, every: f32, fg: Ink) void {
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
    fn tear(k: Kit, amount: f32, seed: i64) void {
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
    fn wall(k: Kit, s: []const u8, frame: f32) void {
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
const Mark = struct {
    x: f32,
    y: f32,
    r: f32,
    /// What `in` answers for: the head, or the tau in it.
    want: enum { head, sign },

    fn in(s: Mark, u: f32, v: f32) bool {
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

fn draw(cells: []Cell, w: usize, h: usize, name: Name, shot: usize, frame: u16, story: Story) void {
    const k: Kit = .{ .cells = cells, .w = w, .h = h, .wide = fl(w), .tall = fl(h * 2), .small = h < 14 };
    k.flood(if (shotsOf(name)[shot].open) .open else .black);
    const t = fl(frame);
    switch (name) {
        .opening => opening(k, shot, t),
        .model => model(k, shot, t, story),
        .split => split(k, shot, t, story),
        .done => done(k, shot, t, story),
        .ask => ask(k, shot, t),
        .halt => halt(k, shot, t),
        .picture => picture(k, shot, t, story),
    }
}

fn opening(k: Kit, shot: usize, t: f32) void {
    const w = k.wide;
    const v_ = k.tall;
    const last: i64 = @as(i64, @intCast(k.h)) - 2;
    switch (shot) {
        0 => {
            const x = 2 + (w - 4) * ease((t + 1) / 9) * 0.62;
            k.rule(last);
            for (0..11) |i| k.mark(int(x) - 2 - @as(i64, @intCast(i)), last, if (i < 5) '▄' else '▖', if (i < 5) .think else .deep_think);
            k.ball(x, fl(last) * 2 + 0.5, if (k.small) 1.6 else 2.6, .white);
        },
        1 => {
            const Moons = struct {
                sp: f32,

                fn in(s: @This(), u: f32, v: f32) bool {
                    const x = u - @round(u / s.sp) * s.sp;
                    const y = v - s.sp / 2 - @round((v - s.sp / 2) / s.sp) * s.sp;
                    return hypot(x, y) < s.sp * 0.31 and (x + y < 0.5 or @mod(int(v), 2) == 0);
                }
            };
            k.bits(Moons{ .sp = @max(8, @round(v_ / 5)) }, .read, null, .{});
            const Stream = struct {
                w: f32,
                v: f32,
                t: f32,
                q: f32,

                fn away(s: @This(), u: f32, v: f32) f32 {
                    return @abs(v - s.v / 2 - @sin(u / s.w * 7 + s.t * 0.5) * s.v * 0.12 - (u / s.w - 0.5) * s.v * 0.3);
                }

                fn half(s: @This(), u: f32) f32 {
                    return (1.2 + 1.6 * @abs(@sin(u / s.w * 18.8 - s.t * 1.4))) * s.q;
                }

                fn head(s: @This()) f32 {
                    return s.w * s.t * 0.15;
                }

                fn ink(s: @This(), u: f32, v: f32) ?Ink {
                    if (u > s.head()) return null;
                    const d = s.away(u, v);
                    const inks = [3]Ink{ .edit, .read, .think };
                    if (d < s.half(u)) return inks[@intCast(@mod(int(u / s.w * 6 - s.t * 0.45), 3))];
                    return if (d < s.half(u) + 1.2 * s.q) .black else null;
                }

                fn in(s: @This(), u: f32, v: f32) bool {
                    if (u > s.head()) return false;
                    const d = s.away(u, v);
                    const from = s.half(u) + 1.4 * s.q;
                    const col = int(u * 2);
                    return d > from and d < from + 6 * s.q * hash(col + int(s.t) * 77) and @mod(col, 2) == 0;
                }
            };
            const stream: Stream = .{ .w = w, .v = v_, .t = t, .q = v_ / 24 };
            k.dots(stream);
            k.fine(stream, .white, null);
            k.label("ALMOST NOTHING");
        },
        2 => {
            const x = w * 0.18;
            const y = v_ * 0.78;
            const r = v_ * 0.42 * (1 + t * 0.05);
            k.ball(x, y, r, .ask);
            k.rings(x, y, r + 2, 1e6, t * 1.6, 5, .write);
            const a = -0.95 + t * 0.09;
            const far = r + v_ * 0.42;
            k.ball(x + @cos(a) * far, y + @sin(a) * far, v_ * 0.12 + 1.5, .black);
            k.ball(x + @cos(a) * far, y + @sin(a) * far, v_ * 0.12, .edit);
            k.label("PASSES THROUGH");
        },
        3 => k.wall("WAKE", t),
        4 => {
            const s = @max(0, 2 - t) * 0.05;
            k.bits(&Word.init("WAKE", 2 - w * s, 2 - v_ * s, (w - 4) * (1 + 2 * s), (v_ - 4) * (1 + 2 * s)), .black, .write, .{});
            if (t < 2) k.tear(0.12, int(t) + 5);
        },
        5 => {
            const r = v_ * (0.34 + 0.02 * t);
            const Stripes = struct {
                t: f32,

                fn in(s: @This(), u: f32, v: f32) bool {
                    return @mod(u + v - s.t * 1.5, 9) < 2;
                }
            };
            k.bits(Stripes{ .t = t }, .black, .ask, .{});
            k.ball(w / 2, v_ / 2, r, .black);
            k.bits(Mark{ .x = w / 2, .y = v_ / 2, .r = r, .want = .sign }, .ask, null, .{});
        },
        6 => {
            const r = v_ * 0.3;
            k.bits(Mark{ .x = w / 2, .y = v_ / 2, .r = r, .want = .head }, .white, null, .{});
            k.rings(w / 2, v_ / 2, r + 1.6, r + 2 + t * 5, r + t * 0.8, 4, .think);
            const a = -1.2 + t * 0.5;
            k.ball(w / 2 + @cos(a) * (r + 4), v_ / 2 + @sin(a) * (r + 4), 1.7, .write);
            if (!k.small) k.middle(last - 1, "READY", .write);
        },
        else => {
            const left = 1 - ease((t + 1) / 5);
            const half = int(fl(k.h) / 2 * left + 0.5);
            k.rule(last);
            if (t < 4) {
                var j = @max(0, last - half);
                while (j < last) : (j += 1) for (0..k.w) |i| {
                    k.block(@intCast(i), j, if (@mod(j, 2) == @mod(int(t), 2)) .write else .black);
                };
            }
            k.mark(2, last - 1, 'τ', .white);
            k.mark(int(w / 2 * left + 0.5) + 3, last - @intFromBool(t >= 4), '█', .write);
        },
    }
}

fn model(k: Kit, shot: usize, t: f32, story: Story) void {
    const w = k.wide;
    const v_ = k.tall;
    switch (shot) {
        0 => {
            const part = clamp((t + 1) / 18);
            var buf: [8]u8 = undefined;
            const s = std.mem.print(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(part * 100)))}) catch "";
            const bw = @min(w - 4, v_ * 0.62 * fl(s.len) * 0.62);
            const word: Word = .init(s, (w - bw) / 2, v_ * 0.2, bw, v_ * 0.6);
            const Fill = struct {
                v: f32,
                part: f32,

                fn full(s2: @This(), u: f32, v: f32) bool {
                    const rough: f32 = if (s2.part < 1) (hash(int(u / 2) + 9) - 0.5) * 5 else 0;
                    return v > s2.v * (1 - s2.part) + rough;
                }

                fn ink(s2: @This(), u: f32, v: f32) ?Ink {
                    if (!s2.full(u, v)) return null;
                    return if (hash(int(u / 4) * 7 + int(v / 2) * 131) < 0.035) .deep else .write;
                }

                fn in(s2: @This(), u: f32, v: f32) bool {
                    return !s2.full(u, v) and @mod(int(u), 8) == 0 and @mod(int(v * 2), 3) == 0;
                }
            };
            const fill: Fill = .{ .v = v_, .part = part };
            k.dots(fill);
            k.fine(fill, .deep, null);
            // The figure turns black where the level has passed it.
            for (k.cells, 0..) |*c, i| {
                var m: u4 = 0;
                var up: u8 = 0;
                for (0..4) |d| {
                    const u = fl(i % k.w) + fl(d & 1) * 0.5 + 0.25;
                    const v = fl(i / k.w * 2 + (d >> 1)) + 0.5;
                    if (word.in(u, v)) m |= @as(u4, 1) << @intCast(d);
                    up += @intFromBool(fill.full(u, v));
                }
                if (m == 0) continue;
                const over = up >= 2;
                c.* = .{ .ch = quarters[m], .fg = .{ .ink = if (over) .black else .write }, .bg = .{ .ink = if (over) .write else .black } };
            }
            if (!k.small) k.text(2, 1, "MODEL IN", if (v_ * (1 - part) < 3) .black else .white, null);
        },
        1 => k.wall(story.model, t),
        2 => {
            k.bits(&Word.init(story.model, 3, v_ * 0.1, w - 6, v_ * 0.8), .write, .black, .{});
            if (t < 1) k.tear(0.1, 3);
            if (t > 4) k.tear(0.02 * (t - 4), 40 + int(t));
        },
        else => {
            const y: i64 = @as(i64, @intCast(k.h)) - 2;
            k.rule(y);
            const n: usize = @intFromFloat(@round((w - 4) * (1 - ease((t + 1) / 5))));
            for (0..n) |i| k.mark(@intCast(2 + i), y, '▄', .write);
        },
    }
}

fn split(k: Kit, shot: usize, t: f32, story: Story) void {
    const w = k.wide;
    const v_ = k.tall;
    const y0 = v_ / 2;
    const x0 = w * 0.28;
    const n: usize = std.math.clamp(story.agents, 1, 8);
    switch (shot) {
        0 => {
            const x = x0 * ease((t + 1) / 6);
            k.thread(y0, w);
            const Tail = struct {
                x: f32,
                y: f32,

                fn ink(s: @This(), u: f32, v: f32) ?Ink {
                    if (u >= s.x or u <= s.x - 14 or @abs(v - s.y) >= 1) return null;
                    return if (u > s.x - 6) .agent else .deep_agent;
                }
            };
            k.dots(Tail{ .x = x, .y = y0 });
            k.ball(x, y0, v_ * 0.08 + 1.4 + @as(f32, if (t == 5) 1.5 else 0), .white);
        },
        1 => {
            const go = ease((t + 1) / 11);
            const Lane = struct {
                x0: f32,
                x1: f32,
                y0: f32,
                y1: f32,
                w: f32,

                fn at(s: @This(), u: f32) f32 {
                    const p = clamp((u - s.x0) / (s.w * 0.2));
                    return s.y0 + (s.y1 - s.y0) * p * p * (3 - 2 * p);
                }

                fn in(s: @This(), u: f32, v: f32) bool {
                    return u > s.x0 and u < s.x1 and @abs(v - s.at(u)) < 0.45;
                }
            };
            var lanes: [8]Lane = undefined;
            for (lanes[0..n], 0..) |*l, i| {
                l.* = .{ .x0 = x0, .x1 = x0 + w * 0.62 * go * (0.8 + 0.2 * hash(@intCast(i + 8))), .y0 = y0, .y1 = v_ * ((fl(i) + 0.5) / fl(n)), .w = w };
                k.fine(l.*, if (i % 2 == 1) .agent else .read, null);
            }
            const r = @min(v_ / fl(n) / 2.6, v_ * 0.07 + 1.2);
            for (lanes[0..n], 1..) |l, i| {
                const y = l.at(l.x1);
                k.ball(l.x1, y, r + 1.2, .black);
                k.ball(l.x1, y, r, .agent);
                var buf: [4]u8 = undefined;
                if (t > 4) k.text(int(l.x1 + r + 2.5), int(y / 2), std.mem.print(&buf, "{d:0>2}", .{i}) catch "", .white, null);
            }
            k.ball(x0, y0, v_ * 0.08 + 1.4, .white);
        },
        2 => {
            const Bands = struct {
                word: Word,
                off: [6]f32,
                n: f32,
                v: f32,

                fn in(s: *const @This(), u: f32, v: f32) bool {
                    const b: usize = @intFromFloat(@min(s.n - 1, @floor(v / s.v * s.n)));
                    return s.word.in(u - s.off[b], v);
                }
            };
            var bands: Bands = .{ .word = .init("SPLIT", 3, 2, w - 6, v_ - 4), .off = @splat(0), .n = fl(@min(n + 1, 6)), .v = v_ };
            for (&bands.off, 0..) |*o, i| {
                const away = if (t < 6) 1 - ease((t + 1) / 4) else ease((t - 5) / 4) * 0.5;
                o.* = (if (i % 2 == 1) w else -w) * 0.55 * away * (0.6 + 0.4 * hash(@intCast(i)));
            }
            k.bits(&bands, .black, .agent, .{});
        },
        else => {
            const y: i64 = @as(i64, @intCast(k.h)) - 2;
            k.rule(y);
            for (0..n) |i| k.mark(int(w / fl(n + 1) * fl(i + 1) + 0.5), y, '■', .agent);
            var buf: [8]u8 = undefined;
            k.middle(@intCast(k.h / 2), std.mem.print(&buf, "{d} OUT", .{story.agents}) catch "", .agent);
        },
    }
}

const usual_parts = [_]Part{ .{ .hue = .think, .ms = 4 }, .{ .hue = .read, .ms = 2 }, .{ .hue = .run, .ms = 6 }, .{ .hue = .edit, .ms = 2 }, .{ .hue = .run, .ms = 9 }, .{ .hue = .think, .ms = 3 } };

/// The columns of `room` shared between the steps: which one a column belongs to.
const Columns = struct {
    of: [max_w]u8 = @splat(0),
    parts: []const Part,

    fn init(all: []const Part, room: usize) Columns {
        const from = if (all.len == 0) &usual_parts else all[all.len -| 40..];
        var c: Columns = .{ .parts = from };
        var total: u64 = 0;
        for (from) |p| total += p.ms + 1;
        var sum: u64 = 0;
        var x: usize = 0;
        for (from, 0..) |p, i| {
            sum += p.ms + 1;
            const end = @min(room, @max(x + 1, @as(usize, @intCast(sum * room / total))));
            while (x < end) : (x += 1) c.of[x] = @intCast(i);
        }
        while (x < room) : (x += 1) c.of[x] = @intCast(from.len - 1);
        return c;
    }

    fn ink(c: *const Columns, x: usize) Ink {
        return inkOf(c.parts[c.of[x]].hue);
    }
};

fn done(k: Kit, shot: usize, t: f32, story: Story) void {
    const w = k.wide;
    const v_ = k.tall;
    switch (shot) {
        0 => {
            const Bars = struct {
                cols: Columns,
                t: f32,
                v: f32,

                fn ink(s: *const @This(), u: f32, v: f32) ?Ink {
                    const x: usize = @intFromFloat(u);
                    const i = s.cols.of[x];
                    const late = fl(i) * 4.9 / fl(s.cols.parts.len);
                    const up = ease((s.t - late + 1.5) / 5) * (0.55 + 0.45 * hash(@as(i64, i) * 9 + 4)) * s.v * 1.04;
                    const top = s.v - if (s.t > 9) @max(up, s.v * ease((s.t - 9) / 3)) else up;
                    if (v < top) return null;
                    return if (v < top + 1.01 and s.t < 11) .white else s.cols.ink(x);
                }

                fn in(_: *const @This(), u: f32, v: f32) bool {
                    return @mod(int(v), 6) == 0 and @mod(int(u * 2), 4) == 0;
                }
            };
            const bars: Bars = .{ .cols = .init(story.parts, k.w), .t = t, .v = v_ };
            k.dots(&bars);
            k.fine(&bars, .line, .black);
            if (t <= 8) k.label("ALL OF IT");
        },
        1 => k.wall("DONE", t),
        2 => {
            k.bits(&Word.init("DONE", 3, 2, w - 6, v_ - 4), .black, .write, .{});
            if (t < 1) k.tear(0.14, 9);
        },
        else => {
            const y: i64 = @as(i64, @intCast(k.h)) - 2;
            k.rule(y);
            const cols: Columns = .init(story.parts, k.w -| 4);
            const f = 1 - ease((t + 1) / 5);
            for (0..k.w -| 4) |i| {
                const up = int(fl(k.h -| 3) * f * (0.6 + 0.4 * hash(@as(i64, cols.of[i]) + 2)) + 0.5);
                const x: i64 = @intCast(i + 2);
                var j: i64 = 0;
                while (j < up) : (j += 1) k.block(x, y - 1 - j, cols.ink(i));
                k.mark(x, y, '▄', cols.ink(i));
            }
        },
    }
}

fn ask(k: Kit, shot: usize, t: f32) void {
    const w = k.wide;
    const v_ = k.tall;
    switch (shot) {
        0 => {
            const y = v_ / 2;
            const gate = w * 0.62;
            k.thread(y, w);
            const Gate = struct {
                x: f32,
                y: f32,
                open: f32,

                fn ink(s: @This(), u: f32, v: f32) ?Ink {
                    return if (u > s.x and u < s.x + 5 and @abs(v - s.y) > s.open) .ask else null;
                }
            };
            k.dots(Gate{ .x = gate, .y = y, .open = v_ * 0.5 * (1 - ease((t + 1) / 5)) });
            k.ball(4 + (gate - 9) * ease((t + 1) / 5), y, v_ * 0.08 + 1.4, .white);
        },
        1 => {
            const Teeth = struct {
                v: f32,
                c: f32,

                fn ink(s: @This(), u: f32, v: f32) ?Ink {
                    const a = if (@mod(int(u / 6), 2) == 1) v else s.v - v;
                    return if (a < s.c) .ask else null;
                }
            };
            k.dots(Teeth{ .v = v_, .c = v_ * ease((t + 1) / 4) });
        },
        2 => {
            const flip = t == 1;
            k.bits(&Word.init("ALLOW?", 3, v_ * 0.12, w - 6, v_ * 0.76), if (flip) .ask else .black, if (flip) .black else .ask, .{});
        },
        else => {
            const n: usize = @max(1, @as(usize, @intFromFloat(@round(fl(k.h - 2) * (1 - ease((t + 1) / 4))))));
            for (0..n) |j| for (0..k.w) |i| k.block(@intCast(i), @intCast(@min(k.h - 1, k.h - @min(9, k.h) + j)), .ask);
        },
    }
}

fn halt(k: Kit, shot: usize, t: f32) void {
    const w = k.wide;
    const v_ = k.tall;
    switch (shot) {
        0 => {
            const beat = int(t / 2);
            for (k.cells, 0..) |*c, i| {
                const x: i64 = @intCast(i % k.w);
                const y: i64 = @intCast(i / k.w);
                if (hash(y * 3 + beat * 41) >= 0.3 + fl(beat) * 0.35) continue;
                const v = hash(@divFloor(x, 2) * 13 + y * 71 + beat * 997);
                c.ch = ([5]u21{ ' ', '░', '▒', '▓', '█' })[@intFromFloat(v * 5)];
                c.fg = .{ .ink = if (v > 0.93) .white else .bad };
            }
        },
        1 => {
            const Fault = struct {
                word: Word,
                w: f32,
                v: f32,
                d: f32,
                open: bool,

                fn away(s: *const @This(), u: f32, v: f32) f32 {
                    return v - s.v * 0.5 - (u / s.w - 0.5) * s.v * 0.3;
                }

                fn in(s: *const @This(), u: f32, v: f32) bool {
                    const a = s.away(u, v);
                    return s.word.in(if (a < 0) u + s.d else u - s.d, v);
                }

                fn ink(s: *const @This(), u: f32, v: f32) ?Ink {
                    return if (s.open and @abs(s.away(u, v)) < 1.2) .black else null;
                }
            };
            const steps = [_]f32{ 0, 0, 3, 5, 7, 8, 8, 8, 8, 8 };
            const fault: Fault = .{
                .word = .init("HALT", 3, 2, w - 6, v_ - 4),
                .w = w,
                .v = v_,
                .d = steps[@intFromFloat(@min(t, 9))] * (w / 80) * @as(f32, if (k.small) 0.45 else 1),
                .open = t > 1,
            };
            k.bits(&fault, .black, .bad, .{});
            k.dots(&fault);
            if (t == 0 or t == 2) k.tear(0.1, int(t) + 60);
        },
        else => {
            const x = w / 2;
            const y = v_ / 2;
            const r = v_ * 0.09 + 1.6;
            const g = @min(t, 3) * 0.8 + 0.4;
            k.thread(y, x - r - g - 2);
            const Half = struct {
                x: f32,
                y: f32,
                r: f32,
                right: bool,

                fn in(s: @This(), u: f32, v: f32) bool {
                    return hypot(u - s.x, v - s.y) < s.r and (u > s.x) == s.right;
                }
            };
            k.bits(Half{ .x = x - g, .y = y, .r = r, .right = false }, .white, null, .{});
            k.bits(Half{ .x = x + g, .y = y + @min(t, 3), .r = r, .right = true }, .bad, null, .{});
            if (!k.small) k.middle(@intCast(k.h - 3), "THE STEPS ARE KEPT", .bad);
        },
    }
}

fn picture(k: Kit, shot: usize, t: f32, story: Story) void {
    const w = k.wide;
    const v_ = k.tall;
    if (shot == 0) {
        const Eye = struct {
            x: f32,
            y: f32,
            r: f32,
            open: f32,

            fn in(s: @This(), u: f32, v: f32) bool {
                const x = (u - s.x) / s.r / 1.9;
                const y = (v - s.y) / s.r;
                const lid = @abs(y) - (0.85 - 0.85 * x * x) * s.open;
                if (lid > 0) return lid < 0.05;
                const r = hypot(u - s.x, v - s.y) / s.r;
                if (r > 0.8) return r < 0.86;
                return r > 0.36 and @mod(std.math.atan2(v - s.y, u - s.x) / 6.2832 * 70, 1) < 0.5 - r * 0.2;
            }
        };
        const r = v_ * 0.44;
        k.fine(Eye{ .x = w / 2, .y = v_ / 2, .r = r, .open = clamp((t + 1) / 3) }, .edit, null);
        k.ball(w / 2 + (t - 2) * 1.5, v_ / 2, r * 0.3 * clamp(t / 2), .edit);
        k.label("LOOK CLOSER");
        return;
    }
    const img = story.picture orelse return;
    const grains = [12]usize{ 12, 12, 8, 8, 5, 5, 3, 3, 2, 2, 1, 1 };
    const g = if (shot == 1) grains[@intFromFloat(t)] else 1;
    // The picture covers the whole frame: what is too much is cut on both sides.
    const iw = fl(img.width);
    const ih = fl(img.height);
    const s = @min(iw / w, ih / v_);
    for (k.cells, 0..) |*c, i| {
        const x = i % k.w;
        const y = i / k.w;
        const bx: i64 = @intCast(x / g);
        const by: i64 = @intCast(y / @max(1, g / 2));
        if (shot == 1 and t < 6 and hash(bx * 17 + by * 91) > (t + 2) / 7) {
            c.* = .{ .bg = .{ .ink = if (@mod(bx + by, 2) == 1) .edit else .black } };
            continue;
        }
        if (shot > 1 and t > 3) {
            const n = fl(k.h) * (t - 3) / 3;
            if (if (y % 2 == 1) fl(y) < n else fl(y) > fl(k.h) - n) {
                c.* = .{ .bg = .{ .ink = .open } };
                continue;
            }
        }
        var px: [4][3]u8 = undefined;
        for (&px, 0..) |*p, d| {
            const u = (if (g > 1) fl(x / g * g + g / 2) else fl(x) + fl(d & 1) * 0.5 + 0.25) - w / 2;
            const v = (if (g > 1) fl(y * 2 / g * g + g / 2) else fl(y * 2 + (d >> 1)) + 0.5) - v_ / 2;
            const ix: usize = @intFromFloat(std.math.clamp(iw / 2 + u * s, 0, iw - 1));
            const iy: usize = @intFromFloat(std.math.clamp(ih / 2 + v * s, 0, ih - 1));
            p.* = img.pixels[(iy * img.width + ix) * 3 ..][0..3].*;
        }
        const q = graphics.quarterCell(px);
        c.* = .{ .ch = q.glyph, .fg = .{ .rgb = q.fg }, .bg = .{ .rgb = q.bg } };
        if (q.glyph == ' ') c.fg = c.bg;
    }
}

test "every film plays at every size and gives the window back at its end" {
    const gpa = std.testing.allocator;
    var films: Films = .{};
    defer films.deinit(gpa);
    var pixels: [12 * 3]u8 = @splat(90);
    const story: Story = .{ .model = "LOCAL-8B", .agents = 4, .parts = &.{ .{ .hue = .read, .ms = 1 }, .{ .hue = .run, .ms = 900 } }, .picture = .{ .width = 4, .height = 3, .pixels = &pixels } };
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.ground = .{ 5, 5, 5 };
    for ([_][2]u16{ .{ 80, 24 }, .{ 76, 8 }, .{ 200, 60 }, .{ 24, 6 }, .{ 330, 101 } }) |size| {
        try screen.resize(size[0], size[1]);
        for (std.enums.values(Name)) |name| {
            var drawn = false;
            for (0..length(name)) |i| {
                screen.beginFrame();
                films.render(gpa, screen.surface(), .dark, name, @intCast(i), story, true);
                for (screen.back.items) |c| drawn = drawn or c.glyph != ' ' or c.style.bg.tag != .default;
                if (size[0] == 80) _ = try screen.diffToSlice();
            }
            try std.testing.expect(drawn);
            try std.testing.expect(screen.film_ground == null);
        }
    }
}

test "the rows tear where a film cuts, and the window takes its ground" {
    try std.testing.expectEqual(@as(u16, 60), length(.opening));
    try std.testing.expect(isCut(.opening, 0) and isCut(.opening, 8) and !isCut(.opening, 9));
    const gpa = std.testing.allocator;
    var films: Films = .{};
    defer films.deinit(gpa);
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.ground = .{ 5, 5, 5 };
    try screen.resize(80, 24);
    screen.beginFrame();
    films.render(gpa, screen.surface(), .dark, .opening, 35, .{}, true);
    const out = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, out, "\x1b]11;#c4ff1f\x07") != null);
    screen.beginFrame();
    try std.testing.expect(std.mem.find(u8, try screen.diffToSlice(), "\x1b]11;#050505\x07") != null);
}
