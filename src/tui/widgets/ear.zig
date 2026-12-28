//! What a moment of sound is made of: how loud it is, and how much of each note. The one of tau
//! studio (`web/lib/face/ear.ts`).

const std = @import("std");

const clamp = @import("film_kit.zig").clamp;

/// Samples looked at together.
pub const window = 1024;
/// Notes told apart, from 90 Hz to 7 kHz.
pub const bands = 24;

/// A moment of sound.
pub const Heard = struct {
    level: f32 = 0,
    /// The loudest of late: a quiet microphone counts as much as a loud one.
    top: f32 = 0.12,
    notes: [bands]f32 = @splat(0),

    /// Nothing is heard now.
    pub fn hush(self: *Heard) void {
        self.level = 0;
        self.notes = @splat(0);
    }

    /// Listens to `x`, the newest sample last.
    pub fn listen(self: *Heard, x: *const [window]f32, rate: f32) void {
        var re: [window]f32 = undefined;
        var im: [window]f32 = @splat(0);
        var sum: f32 = 0;
        for (&re, x, 0..) |*r, v, i| {
            sum += v * v;
            r.* = v * (0.5 - 0.5 * @cos(std.math.tau * @as(f32, @floatFromInt(i)) / (window - 1)));
        }
        const fresh: usize = @intFromFloat(rate * 0.012);
        var near: f32 = 0;
        for (x[window - fresh ..]) |v| near += v * v;
        const loud = @max(@sqrt(near / @as(f32, @floatFromInt(fresh))), @sqrt(sum / window) * 0.8);
        self.top = @max(0.03, loud, self.top * 0.9985);
        self.level = if (loud < 0.0025) 0 else clamp(loud / self.top * 0.85);
        transform(&re, &im);
        for (&self.notes, 0..) |*n, b| {
            const lo = edge(b) * window / rate;
            const hi = edge(b + 1) * window / rate;
            const from: usize = @intFromFloat(@max(1, @floor(lo)));
            const to: usize = @intFromFloat(@min(window / 2.0 - 1, @max(@floor(lo), @ceil(hi) - 1)));
            var most: f32 = 0;
            for (from..to + 1) |i| most = @max(most, re[i] * re[i] + im[i] * im[i]);
            // The high notes are weaker in a voice: they are lifted.
            n.* = clamp((10 * @log10(most / (window * window * 0.0625) + 1e-9) + 58 + @as(f32, @floatFromInt(b)) * 0.75) / 46);
        }
    }
};

fn edge(b: usize) f32 {
    return 90 * std.math.pow(f32, 78, @as(f32, @floatFromInt(b)) / bands);
}

fn transform(re: *[window]f32, im: *[window]f32) void {
    var j: usize = 0;
    for (1..window) |i| {
        var bit: usize = window / 2;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std.mem.swap(f32, &re[i], &re[j]);
    }
    var n: usize = 2;
    while (n <= window) : (n *= 2) {
        const a = -std.math.tau / @as(f32, @floatFromInt(n));
        const cr = @cos(a);
        const ci = @sin(a);
        var i: usize = 0;
        while (i < window) : (i += n) {
            var wr: f32 = 1;
            var wi: f32 = 0;
            for (i..i + n / 2) |p| {
                const q = p + n / 2;
                const tr = re[q] * wr - im[q] * wi;
                const ti = re[q] * wi + im[q] * wr;
                re[q] = re[p] - tr;
                im[q] = im[p] - ti;
                re[p] += tr;
                im[p] += ti;
                const w = wr * cr - wi * ci;
                wi = wr * ci + wi * cr;
                wr = w;
            }
        }
    }
}

test "a note is found where it is, and silence is silence" {
    var x: [window]f32 = @splat(0);
    var h: Heard = .{};
    h.listen(&x, 16_000);
    try std.testing.expectEqual(0, h.level);
    for (&x, 0..) |*v, i| v.* = 0.3 * @sin(std.math.tau * 1000 * @as(f32, @floatFromInt(i)) / 16_000);
    h.listen(&x, 16_000);
    try std.testing.expect(h.level > 0.7);
    var best: usize = 0;
    for (h.notes, 0..) |n, i| if (n > h.notes[best]) {
        best = i;
    };
    try std.testing.expect(edge(best) <= 1100 and edge(best + 1) >= 900);
    h.hush();
    try std.testing.expectEqual(0, h.level);
}
