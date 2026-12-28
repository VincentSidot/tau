//! The matter tau is made of while one talks with it: points on rings around a body whose outline
//! is the sound itself. A low note gives a few wide petals, a high one many fine points. Your
//! voice moves it at once, the one of tau makes it breathe. From `web/lib/face/cloud.ts` of tau studio.

const std = @import("std");
const ear = @import("ear.zig");
const film_kit = @import("film_kit.zig");

const clamp = film_kit.clamp;
const fl = film_kit.fl;

/// What tau does, as far as a voice goes.
pub const Mood = enum { wait, hear, think, speak, mute };

/// Most points there are.
pub const most = 1500;
/// Moments of loudness that are kept, 60 a second.
pub const past_len = 110;

const lobes = [_]f32{ 1, 1, 2, 2, 3, 3, 4, 5 };
const folds = [_]f32{ 5, 4, 6 };
const ring = 128;
const holds = 64;
const rings = 26;

fn soft(v: f32) f32 {
    const x = clamp(v);
    return x * x * (3 - 2 * x);
}

fn near(a: f32, b: f32, up: f32, down: f32) f32 {
    return a + (b - a) * if (b > a) up else down;
}

/// One point where it is seen, around the middle of the body, in units (the whole is about 120 wide).
pub const Point = struct {
    x: f32,
    y: f32,
    z: f32,
    /// How much of the loudest is in it.
    hot: f32,
    /// Always the same for a point: 0 to 1.
    seed: f32,
    grain: f32,
};

/// All that is remembered of the voice, and the points.
pub const Cloud = struct {
    t: f32 = 0,
    turn: f32 = 0,
    mix: [5]f32 = .{ 1, 0, 0, 0, 0 },
    /// 0: the points lie on the line. 1: they are the cloud.
    form: f32 = 0,
    level: f32 = 0,
    notes: [ear.bands]f32 = @splat(0),
    /// The outline of the last second, one row every sixtieth.
    story: [holds][ring]f32 = @splat(@splat(0)),
    row: usize = 0,
    fold: f32 = 5,
    was: f32 = 5,
    turned: f32 = 1,
    since: f32 = -9,
    lobe: [lobes.len]f32 = @splat(0),
    pace: [lobes.len]f32 = @splat(0),
    swing: [lobes.len]f32 = @splat(0),
    phase: [lobes.len]f32 = blk: {
        var p: [lobes.len]f32 = undefined;
        for (&p, 0..) |*v, i| v.* = @as(comptime_float, @floatFromInt(i)) * 1.9;
        break :blk p;
    },
    pull: [2]f32 = @splat(1),
    pull_to: [2]f32 = @splat(1),
    pull_v: [2]f32 = @splat(0),
    twist: f32 = 0,
    kick: f32 = 0,
    slow: f32 = 0,
    past: [past_len]f32 = @splat(0),

    fn of(c: *const Cloud, mood: Mood) f32 {
        return c.mix[@backingInt(mood)];
    }

    /// One sixtieth of a second.
    pub fn step(c: *Cloud, mood: Mood, heard: *const ear.Heard) void {
        const dt: f32 = 1.0 / 60.0;
        c.t += dt;
        for (&c.mix, 0..) |*m, i| m.* += (@as(f32, if (i == @backingInt(mood)) 1 else 0) - m.*) * (1 - @exp(-dt * 4.2));
        c.form += (1 - c.form) * (1 - @exp(-dt * 2.4));
        // Your voice lets go in a tenth of a second. The one of tau is the same moments, rounded.
        const calm = c.of(.speak);
        const up = 1 - @exp(-dt * (400 - 372 * calm));
        const down = 1 - @exp(-dt * (10 - 4.5 * calm));
        const v = heard.level;
        c.level = near(c.level, v, up, down);
        for (&c.notes, heard.notes) |*n, h| n.* = near(n.*, h, up, down);
        // A syllable that starts stretches the body along another axis and turns the lobes.
        if (v > c.slow * 1.45 + 0.06 and c.kick < 0.4) {
            c.kick = 1;
            if (c.t - c.since > 0.15 + 3.2 * calm) {
                c.since = c.t;
                c.was = c.fold;
                c.fold = folds[@as(usize, @intFromFloat(c.t * 13)) % 3];
                c.turned = 0;
            }
            const q = c.t * 7.3;
            const far = 0.17 - 0.1 * calm;
            c.pull_to = .{ 1 + far * @sin(q), 1 - far * @sin(q) };
            for (&c.swing, 0..) |*s, j| s.* += (5 - 3.6 * calm) * @sin(q * fl(j + 2));
        }
        c.kick *= @exp(-dt * 7);
        c.slow += (v - c.slow) * (1 - @exp(-dt * 6));
        const sings = c.of(.hear) + c.of(.speak);
        const thinks = c.of(.think);
        const rest = 1 - soft(c.level * 4);
        var peak: f32 = 0.12;
        for (0..lobes.len) |j| peak = @max(peak, c.part(j));
        for (0..lobes.len) |j| {
            // What stands out from the rest of the voice draws the outline; when nobody speaks it
            // kneads itself, slowly.
            const n = fl(j);
            const own = std.math.pow(f32, c.part(j) / peak, 3) * soft(c.level * 2.4) * sings;
            const idle: f32 = if (j < 3) (0.5 + 0.5 * @sin(c.t * (0.5 + n * 0.23) + n * 2)) * (0.16 + 0.42 * thinks) * (1 - 0.7 * sings) else 0;
            const goal = own * (1.15 - n * 0.075) * (1 - 0.42 * calm) + idle;
            const w = if (goal > c.lobe[j]) 120 - 94 * calm else 34 - 20 * calm;
            const h = dt / 4;
            for (0..4) |_| {
                c.pace[j] += ((goal - c.lobe[j]) * w * w - c.pace[j] * 1.7 * w) * h;
                c.lobe[j] += c.pace[j] * h;
            }
            c.swing[j] *= @exp(-dt * 9);
            c.phase[j] += dt * (c.swing[j] + (if (j % 2 == 1) @as(f32, -1) else 1) * (0.25 + (0.9 - 0.6 * calm) * c.level + 0.35 * thinks));
        }
        for (0..2) |j| {
            const goal = 1 + (c.pull_to[j] - 1) * soft(c.level * 3) * sings + 0.08 * (0.4 + thinks) * rest * @sin(c.t * 0.7 + fl(j) * std.math.pi);
            c.pull_v[j] += ((goal - c.pull[j]) * (420 - 340 * calm) - c.pull_v[j] * (24 - 7 * calm)) * dt;
            c.pull[j] += c.pull_v[j] * dt;
        }
        const mid = (c.notes[9] + c.notes[10] + c.notes[11] + c.notes[12]) / 4;
        c.twist += ((mid - 0.35) * (2.2 - 1.4 * calm) * sings * soft(c.level * 3) + 0.9 * thinks * @sin(c.t * 0.6) - c.twist) * (1 - @exp(-dt * (12 - 8 * calm)));
        c.turn += dt * (0.16 + 0.12 * thinks + (1.5 - 1.15 * calm) * c.level);
        std.mem.copyBackwards(f32, c.past[1..], c.past[0 .. past_len - 1]);
        c.past[0] = if (c.level < 0.004) 0 else c.level;
        c.row = (c.row + 1) % holds;
        c.turned = @min(1, c.turned + 1 / (9 + 45 * calm));
        for (&c.story[c.row], 0..) |*s, i| {
            const a = fl(i) / ring * std.math.tau;
            s.* = c.side(a, c.fold);
            if (c.turned < 1) s.* = s.* * c.turned + c.side(a, c.was) * (1 - c.turned);
        }
    }

    fn part(c: *const Cloud, j: usize) f32 {
        return (c.notes[j * 3] + c.notes[j * 3 + 1] + c.notes[j * 3 + 2]) / 3;
    }

    /// How far the outline stands out at the angle `a`.
    fn side(c: *const Cloud, a: f32, fold: f32) f32 {
        var v: f32 = 0;
        for (lobes, c.lobe, c.phase, 0..) |l, high, phase, j| {
            if (@abs(high) < 0.002) continue;
            const x = @cos(a * l * fold + phase);
            v += high * (if (j < 2) x else std.math.pow(f32, @max(0, x), 1 + fl(j) * 0.3) * 1.5 - 0.35);
        }
        return v;
    }

    /// The loudness `moments` sixtieths ago.
    pub fn ago(c: *const Cloud, moments: f32) f32 {
        const i = std.math.clamp(moments, 0, past_len - 2);
        const j: usize = @intFromFloat(i);
        return c.past[j] + (c.past[j + 1] - c.past[j]) * (i - fl(j));
    }

    /// How large the body is.
    pub fn size(c: *const Cloud) f32 {
        return 0.94 * c.of(.wait) + (0.76 + 0.3 * c.level) * c.of(.hear) + 0.8 * c.of(.think) + (0.8 + 0.26 * c.level) * c.of(.speak) + 0.72 * c.of(.mute);
    }

    /// Places `out.len` points. Those that are not in the cloud yet lie on the line, `line` units
    /// under its middle and `half` wide on each side.
    pub fn points(c: *const Cloud, out: []Point, line: f32, half: f32) void {
        const speaking = c.of(.speak);
        const hearing = c.of(.hear);
        const force = speaking + 0.85 * (1 - speaking);
        const voice = soft(c.level * 3.2) * (speaking + hearing);
        const haze = 1 - 0.8 * voice - 0.25 * c.of(.think) - 0.35 * (1 - voice) * (speaking + hearing);
        const body = c.size();
        const t = c.t;
        const lean = 1.2 + 0.16 * @sin(t * 0.37);
        const ct = @cos(lean);
        const st = @sin(lean);
        const cs = @cos(c.turn);
        const sn = @sin(c.turn);
        var per: usize = 0;
        var at: usize = 0;
        var j: usize = 0;
        const all = comptime blk: {
            var sum: f32 = 0;
            for (0..rings) |r| sum += @sin((@as(comptime_float, @floatFromInt(r)) + 0.5) / @as(comptime_float, rings) * std.math.pi);
            break :blk sum;
        };
        for (out, 0..) |*o, i| {
            while (at == per) : (j += 1) {
                at = 0;
                const p = (fl(j) + 0.5) / rings * std.math.pi;
                per = if (j >= rings - 1) out.len else @intFromFloat(@round(fl(out.len) * @sin(p) / all));
            }
            const p = (fl(@min(j, rings) - 1) + 0.5) / rings * std.math.pi;
            const round = (fl(at) + if (j % 2 == 0) @as(f32, 0.5) else 0) / fl(per) * std.math.tau;
            at += 1;
            const dx = @cos(round) * @sin(p);
            const dy = @cos(p);
            const dz = @sin(round) * @sin(p);
            const n: i64 = @intCast(i * 4);
            const a = film_kit.hash(n);
            const b = film_kit.hash(n + 1);
            const e = film_kit.hash(n + 2);
            const free = a < 0.14;
            const heart = a > 0.93;
            // The outline is the sound of now; the rings inside it hold the instants before.
            const late = @abs(p / std.math.pi * 2 - 1) * 30;
            const l0: usize = @intFromFloat(late);
            const angle = @as(usize, @intFromFloat(round / std.math.tau * ring)) % ring;
            const v = std.math.lerp(c.story[(c.row + holds - l0) % holds][angle], c.story[(c.row + holds - l0 - 1) % holds][angle], late - fl(l0));
            const x0 = v * @sqrt(@max(0, 1 - dy * dy)) * 1.15 * force;
            const outline = if (x0 > 0) 1 + 0.5 * x0 / (1 + 0.62 * x0) else 1 / (1 - 0.75 * x0);
            const swell = c.ago(late);
            // When nobody speaks the rings come undone into strands.
            const g = haze * @as(f32, if (free) 1.5 else 1);
            const bx = dx + g * (0.5 * @sin(dy * 4.2 + t * 0.55) + 0.2 * @sin(dz * 9 - t * 0.8));
            const by = dy + g * (0.5 * @sin(dz * 4.4 - t * 0.5) + 0.2 * @sin(dx * 9 + t * 0.7));
            const bz = dz + g * 0.5 * @sin(dx * 4.6 + t * 0.45);
            const l = 1 / @sqrt(bx * bx + by * by + bz * bz + 1e-6);
            const strand = @sin(dx * 5 + dy * 3 + t * 0.5) * @cos(dz * 5 - t * 0.4);
            const far = if (heart)
                (6 + 9 * c.level) * std.math.cbrt(b)
            else
                34 * body * (1 + 0.24 * strand * haze + (b - 0.5) * 0.5 * haze * haze) * outline * (if (free) 0.75 + 0.6 * e else 1) + swell * (speaking * 4 + hearing * 2);
            const y0 = by * l * far;
            const tw = c.twist * dy;
            const x1 = l * far * (bx * @cos(tw) + bz * @sin(tw));
            const z1 = l * far * (bz * @cos(tw) - bx * @sin(tw));
            const x = (x1 * cs + z1 * sn) * c.pull[0];
            const z2 = z1 * cs - x1 * sn;
            const y = (y0 * ct - z2 * st) * c.pull[1];
            const z = y0 * st + z2 * ct;
            const f = 0.9 / (1 - @min(58, z) / 130);
            const u = soft(c.form * 1.7 - e * 0.7);
            const go = @sin(u * std.math.pi) * 12;
            o.* = .{
                .x = (a * 2 - 1) * half * (1 - u) + x * f * u + go * @sin(a * std.math.tau + u * 3),
                .y = line * (1 - u) + y * f * u + go * @cos(a * std.math.tau + u * 3),
                .z = if (u < 0.5) 9 else z,
                .hot = if (u < 0.6) 0 else if (heart) 0.3 + c.level * 1.4 else (outline - 1.08) * 2.2 * voice,
                .seed = film_kit.hash(n + 3),
                .grain = e,
            };
        }
    }
};

test "a voice makes the body stand out, and tau's own voice moves it less" {
    const wide = struct {
        /// Largest change of the outline in half a second of syllables.
        fn of(mood: Mood) f32 {
            var c: Cloud = .{};
            var heard: ear.Heard = .{};
            for (0..90) |_| c.step(mood, &heard);
            var last: f32 = 0;
            var jump: f32 = 0;
            var pts: [200]Point = undefined;
            for (0..30) |i| {
                heard.level = if (i / 6 % 2 == 0) 0.8 else 0.05;
                for (&heard.notes, 0..) |*n, b| n.* = if (b > 6 and b < 11) heard.level else 0.1;
                c.step(mood, &heard);
                c.points(&pts, 40, 60);
                var reach: f32 = 0;
                for (pts) |p| reach = @max(reach, film_kit.hypot(p.x, p.y));
                if (i > 0) jump = @max(jump, @abs(reach - last));
                last = reach;
            }
            return jump;
        }
    }.of;
    const mine = wide(.hear);
    const its = wide(.speak);
    try std.testing.expect(mine > 1.5 * its);
    try std.testing.expect(its > 0.05);
}
