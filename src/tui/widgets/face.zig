//! The face of tau while one talks with it: the cloud that both voices shape, in front of huge
//! words that the sound bends and that the cloud eats. Eight dots a cell for the points, four
//! blocks for the words: it is the same in every terminal.

const std = @import("std");
const buffer = @import("../buffer.zig");
const style = @import("../style.zig");
const cloud_mod = @import("cloud.zig");
const ear = @import("ear.zig");
const film_kit = @import("film_kit.zig");

const Allocator = std.mem.Allocator;
const Cloud = cloud_mod.Cloud;
const clamp = film_kit.clamp;
const fl = film_kit.fl;
const max_w = film_kit.max_w;
const max_h = film_kit.max_h;

/// What tau does, as far as a voice goes.
pub const Mood = cloud_mod.Mood;
/// Samples that are listened to together.
pub const window = ear.window;

const rows_n = 7;
const middle = rows_n / 2;
/// The rows one reads best change first.
const order = [rows_n]usize{ 2, 4, 3, 1, 5, 0, 6 };
const letters_h = 26;

/// A word as dots, long enough to be laid side by side.
const Tile = struct {
    w: u16 = 0,
    rows: [letters_h]std.bit_set.Static(tile_w) = @splat(.empty),

    const tile_w = 320;

    fn of(word: []const u8) Tile {
        var plain: [14]u8 = undefined;
        var n: usize = 0;
        var it = std.unicode.Utf8Iterator{ .bytes = word, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            if (n == plain.len) break;
            plain[n] = letter(cp) orelse continue;
            n += 1;
        }
        var t: Tile = .{};
        if (n == 0) return t;
        var w: film_kit.Word = .init(plain[0..n], 0, 0, 1, letters_h);
        w.bw = w.total;
        t.w = @intFromFloat(@min(w.total + 12, tile_w));
        for (&t.rows, 0..) |*r, y| for (0..t.w) |x| r.setValue(x, w.in(fl(x) + 0.5, fl(y) + 0.5));
        return t;
    }

    /// The heavy sign for a letter; those with an accent take the plain one.
    fn letter(cp: u21) ?u8 {
        return switch (cp) {
            ' ' => ' ',
            '0'...'9', 'A'...'Z' => @intCast(cp),
            'a'...'z' => @intCast(cp - 32),
            0xC0...0xC5, 0xE0...0xE5 => 'A',
            0xC7, 0xE7 => 'C',
            0xC8...0xCB, 0xE8...0xEB => 'E',
            0xCC...0xCF, 0xEC...0xEF => 'I',
            0xD1, 0xF1 => 'N',
            0xD2...0xD6, 0xF2...0xF6 => 'O',
            0xD9...0xDC, 0xF9...0xFC => 'U',
            else => null,
        };
    }
};

const Row = struct {
    tile: Tile = .{},
    old: Tile = .{},
    since: f32 = 9,
    off: f32 = 0,
    tall: f32 = 1,

    fn put(r: *Row, tile: Tile) void {
        r.old = r.tile;
        r.tile = tile;
        r.since = 0;
        r.off = @mod(r.off, fl(@max(1, tile.w)));
    }
};

/// A slice of the words that jumps aside for a moment.
const Cut = struct { at: f32, high: f32, dx: f32, inside_out: bool, left: f32 };

/// The picture, and what it remembers. It is only there during a conversation.
pub const Face = struct {
    cloud: Cloud = .{},
    heard: ear.Heard = .{},
    mood: Mood = .wait,
    rows: [rows_n]Row = blk: {
        var r: [rows_n]Row = @splat(.{});
        for (&r, 0..) |*v, i| v.off = i * 37;
        break :blk r;
    },
    list: [4]Tile = @splat(.{}),
    list_len: usize = 0,
    next: usize = 0,
    turn: usize = 0,
    since: f32 = 0,
    kick: f32 = 0,
    cuts: [6]Cut = undefined,
    cuts_len: usize = 0,
    dice: i64 = 1,
    /// Time that is not drawn yet, shorter than a step.
    rest: f32 = 0,
    points: [cloud_mod.most]cloud_mod.Point = undefined,
    dots: [max_w * max_h]u8 = undefined,
    warm: [max_w * max_h]i8 = undefined,

    /// A new one, at rest.
    pub fn create(gpa: Allocator) Allocator.Error!*Face {
        const self = try gpa.create(Face);
        self.* = .{};
        return self;
    }

    /// What it does now, and the words that go with it.
    pub fn be(self: *Face, mood: Mood, words: []const []const u8) void {
        self.mood = mood;
        self.list_len = 0;
        for (words) |w| {
            if (self.list_len == self.list.len) break;
            self.list[self.list_len] = .of(w);
            if (self.list[self.list_len].w > 0) self.list_len += 1;
        }
        if (self.list_len == 0) return;
        for (order, 0..) |r, i| self.rows[r].put(self.list[i % self.list_len]);
        self.next = 1;
        self.since = 0;
    }

    /// A word that is being said takes a row. Short ones do not.
    pub fn say(self: *Face, word: []const u8) void {
        const n = std.unicode.utf8CountCodepoints(word) catch return;
        if (n < 4 or n > 14) return;
        const t: Tile = .of(word);
        if (t.w == 0) return;
        self.put(t);
        self.since = -1.5;
    }

    fn put(self: *Face, t: Tile) void {
        self.rows[order[self.turn % 5]].put(t);
        self.turn += 1;
    }

    fn roll(self: *Face) f32 {
        self.dice += 1;
        return film_kit.hash(self.dice);
    }

    /// Goes on by `dt` seconds with the newest samples, or in silence.
    pub fn step(self: *Face, dt: f32, sound: ?*const [window]f32, rate: f32) void {
        if (sound) |s| self.heard.listen(s, rate) else self.heard.hush();
        self.rest = @min(0.25, self.rest + dt);
        while (self.rest >= 1.0 / 60.0) : (self.rest -= 1.0 / 60.0) {
            self.cloud.step(self.mood, &self.heard);
            self.stir();
        }
    }

    fn stir(self: *Face) void {
        const c = &self.cloud;
        const dt: f32 = 1.0 / 60.0;
        const hit = c.kick > self.kick + 0.3;
        self.kick = c.kick;
        const calm = c.mix[@backingInt(Mood.speak)];
        const sings = c.mix[@backingInt(Mood.hear)] * 0.7 + calm;
        const slow = 1 - c.mix[@backingInt(Mood.mute)] * 0.8;
        for (&self.rows, 0..) |*r, i| {
            // The low notes are in the middle, the high ones at the edges.
            const far = @max(i, middle) - @min(i, middle);
            const b = 1 + far * 6;
            const v = (c.notes[b] + c.notes[b + 1] + c.notes[b + 2]) / 3;
            const goal = 1 + sings * @min(1, c.level * 2.6) * (v * 1.25 - 0.45) * (1 - 0.5 * calm);
            r.tall += (goal - r.tall) * (1 - @exp(-dt * if (goal > r.tall) 38 - 29 * calm else 13 - 8 * calm));
            r.since += dt;
            r.off += dt * (if (i % 2 == 1) @as(f32, 1) else -1) * slow * (13 + (75 - 58 * calm) * c.level * sings);
        }
        if (hit and sings > 0.2 and self.roll() > 0.72 * calm) {
            const n: usize = if (calm > 0.5) 1 else 1 + @as(usize, @intFromFloat(self.roll() * 3));
            for (0..n) |_| {
                if (self.cuts_len == self.cuts.len) break;
                self.cuts[self.cuts_len] = .{ .at = self.roll(), .high = 0.02 + self.roll() * 0.07, .dx = (self.roll() - 0.5) * (45 - 25 * calm), .inside_out = self.roll() > 0.8, .left = 0.05 + self.roll() * 0.12 };
                self.cuts_len += 1;
            }
        }
        var k: usize = 0;
        for (self.cuts[0..self.cuts_len]) |q| if (q.left > dt) {
            self.cuts[k] = q;
            self.cuts[k].left -= dt;
            k += 1;
        };
        self.cuts_len = k;
        // The words that suit the moment come on a syllable, or by themselves in a silence.
        self.since += dt;
        if (self.list_len > 0 and ((hit and self.since > 0.8) or self.since > 2.4)) {
            self.put(self.list[self.next % self.list_len]);
            self.next += 1;
            self.since = 0;
        }
    }

    /// Draws it in the whole of `surf`; its points rise from the line under it.
    pub fn render(self: *Face, surf: buffer.Surface, theme: style.Theme) void {
        const w: usize = @min(surf.width(), max_w);
        const h: usize = @min(surf.height(), max_h);
        if (w < 8 or h < 4) return;
        const c = &self.cloud;
        const wide = fl(w * 2);
        const tall = fl(h * 4);
        const k = @min(0.74 * wide, tall) / 104;
        const ox = wide / 2;
        const oy = tall / 2;

        const n: usize = @intFromFloat(std.math.clamp(620 * k + 420 * k * k, 300, cloud_mod.most));
        const pts = self.points[0..n];
        c.points(pts, (tall - oy) / k, ox / k);
        @memset(self.dots[0 .. w * h], 0);
        @memset(self.warm[0 .. w * h], 0);
        const muted = c.mix[@backingInt(Mood.mute)] > 0.5;
        const size: usize = if (k > 1.5) 2 else 1;
        for (pts) |p| {
            if (muted and p.grain < 0.4) continue;
            const x = p.x * k + ox;
            const y = p.y * k + oy;
            if (x < 0 or y < 0 or x >= wide or y >= tall) continue;
            const big = if (p.z > 10) size else 1;
            const warmth: i8 = if (p.hot > 0.2 + p.seed * 0.45) 3 else if (p.z < -9) -1 else 1;
            for (0..big) |j| for (0..big) |i| {
                const px = @as(usize, @intFromFloat(x)) + i;
                const py = @as(usize, @intFromFloat(y)) + j;
                if (px >= w * 2 or py >= h * 4) continue;
                const at = py / 4 * w + px / 2;
                self.dots[at] |= braille[py % 4][px % 2];
                self.warm[at] +|= warmth;
            };
        }

        const ground: Ground = .of(self, k, wide, tall);
        const deep = film_kit.color(theme, .{ .ink = if (self.mood == .think) .deep_think else .deep }, true);
        const hot = if (self.mood == .speak) theme.ink(.write).fg else theme.text.fg;
        for (0..h) |y| {
            var x: usize = 0;
            const bands = [2]?Ground.Band{ ground.band(fl(y * 4) + 1), ground.band(fl(y * 4) + 3) };
            while (x < w) : (x += 1) {
                var mask: u4 = 0;
                for (bands, 0..) |band, j| if (band) |b| for (0..2) |i| {
                    if (ground.in(b, fl(x * 2 + i) + 0.5)) mask |= @as(u4, 1) << @intCast(j * 2 + i);
                };
                const dots = self.dots[y * w + x];
                if (dots != 0) {
                    const warm = self.warm[y * w + x];
                    const fg = if (warm >= 3) hot else if (warm > 0) theme.text.fg else theme.soft.fg;
                    surf.putChar(@intCast(x), @intCast(y), 0x2800 + @as(u21, dots), .{ .fg = fg, .bg = if (@popCount(mask) > 2) deep else .default });
                } else if (mask == 15) {
                    surf.putChar(@intCast(x), @intCast(y), ' ', .{ .bg = deep });
                } else if (mask != 0) {
                    surf.putChar(@intCast(x), @intCast(y), film_kit.quarters[mask], .{ .fg = deep });
                }
            }
        }
    }
};

const braille = [4][2]u8{ .{ 1, 8 }, .{ 2, 16 }, .{ 4, 32 }, .{ 64, 128 } };

/// The words of one frame.
const Ground = struct {
    face: *const Face,
    k: f32,
    ox: f32,
    oy: f32,
    /// Top of each row, and of what would follow the last one.
    tops: [rows_n + 1]f32,
    /// How much is eaten by the distance from the middle, in thirds of a unit.
    eaten: [256]f32,
    high: f32,
    per: f32,

    /// One line of dots through the words.
    const Band = struct { y: f32, row: *const std.bit_set.Static(Tile.tile_w), tile_w: f32, dx: f32, inside_out: bool };

    fn of(face: *const Face, k: f32, wide: f32, tall: f32) Ground {
        const c = &face.cloud;
        const base = std.math.clamp(@min(tall / 3, wide / 5), 16, 40);
        var g: Ground = .{ .face = face, .k = k, .ox = wide / 2, .oy = tall / 2, .tops = undefined, .eaten = undefined, .high = tall, .per = letters_h / (base * 0.86) };
        var y = g.oy - face.rows[middle].tall * base / 2;
        for (0..middle) |i| y -= face.rows[i].tall * base;
        for (face.rows, 0..) |r, i| {
            g.tops[i] = y;
            y += r.tall * base;
        }
        g.tops[rows_n] = y;
        const speaking = c.mix[@backingInt(Mood.speak)];
        const hole = (36 + 10 * c.size() + 6 * c.level) * c.form * c.form;
        for (&g.eaten, 0..) |*e, i| {
            const r = fl(i) / 3;
            const wave = if (r > 30) c.ago((r - 30) * 1.5) * speaking * clamp((86 - r) / 24) * (0.45 + 0.55 * @sin(r * 0.62 - c.t * 15)) else 0;
            e.* = @max(clamp((hole + 12 - r) / 24), wave * 1.5 * c.form);
        }
        g.eaten[255] = 0;
        return g;
    }

    fn band(g: *const Ground, y: f32) ?Band {
        const c = &g.face.cloud;
        const i = for (0..rows_n) |i| {
            if (y >= g.tops[i] and y < g.tops[i + 1]) break i;
        } else return null;
        const r = &g.face.rows[i];
        // A little air between the rows.
        const into = (y - g.tops[i]) / (g.tops[i + 1] - g.tops[i]) / 0.86 - 0.08;
        if (into < 0 or into >= 1) return null;
        // A new word comes in by slices.
        const t = if (r.since < 0.3 and r.old.w > 0 and film_kit.hash(@intFromFloat(y / 4)) > r.since / 0.3) &r.old else &r.tile;
        if (t.w == 0) return null;
        // The voice runs through the letters: away from the middle when tau speaks, towards it when you do.
        const speaking = c.mix[@backingInt(Mood.speak)];
        const hearing = c.mix[@backingInt(Mood.hear)];
        const thinking = c.mix[@backingInt(Mood.think)];
        const far = @abs(y - g.oy) / g.k;
        const out = c.ago(far * 1.1) * speaking + c.ago((60 - far) * 1.1) * hearing;
        const wave = out * @sqrt(out) * (1.15 - 0.55 * speaking) * @sin(far * 0.16 - c.t * (13 - 7 * speaking) * (speaking - hearing));
        var b: Band = .{
            .y = y,
            .row = &t.rows[@intFromFloat(into * letters_h)],
            .tile_w = fl(t.w),
            .dx = r.off + 7.5 * g.k * (wave + 0.5 * thinking * @sin(far * 0.09 + c.t * 1.7)),
            .inside_out = false,
        };
        for (g.face.cuts[0..g.face.cuts_len]) |q| if (y >= q.at * g.high and y < (q.at + q.high) * g.high) {
            b.dx += q.dx * g.k;
            b.inside_out = q.inside_out;
        };
        return b;
    }

    fn in(g: *const Ground, b: Band, x: f32) bool {
        const on = b.row.isSet(@intFromFloat(@mod((x + b.dx) * g.per, b.tile_w)));
        if (on == b.inside_out) return false;
        const dx = (x - g.ox) / g.k;
        const dy = (b.y - g.oy) / g.k;
        const e = g.eaten[@intFromFloat(@min(255, film_kit.hypot(dx, dy) * 3))];
        if (e < 0.02) return true;
        const t = g.face.cloud.t;
        const a = std.math.atan2(dy, dx);
        const rag = if (e < 0.98) 0.16 * @sin(a * 3 + t * 0.4) + 0.11 * @sin(a * 7 - t * 0.7) + 0.05 * @sin(a * 17 + t) else 0;
        return e + rag <= film_kit.hash(@as(i64, @intFromFloat(x)) * 8191 + @as(i64, @intFromFloat(b.y)));
    }
};

test "the face is the cloud and the words, and a word with accents has its letters" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 20);
    const face = try Face.create(gpa);
    defer gpa.destroy(face);
    face.be(.hear, &.{ "listen", "go on" });
    face.say("élève");
    try std.testing.expectEqual(Tile.of("ELEVE").w, face.rows[order[0]].tile.w);
    face.say("no");
    try std.testing.expectEqual(1, face.turn);
    for (0..30) |_| face.step(0.04, null, 0);
    face.render(screen.surface(), .dark);
    var dots: usize = 0;
    var blocks: usize = 0;
    for (0..20) |y| for (0..80) |x| {
        const c = screen.surface().getCell(@intCast(x), @intCast(y));
        if (c.glyph > 0x2800 and c.glyph <= 0x28FF) dots += 1 else if (c.style.bg.tag != .default or c.glyph != ' ') blocks += 1;
    };
    try std.testing.expect(dots > 60 and dots < 900);
    try std.testing.expect(blocks > 100);
}
