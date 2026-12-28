//! The sounds of `tau chat`: which ones there are, and what plays them.
//!
//! They are baked files (see `tools/bake_sounds.mjs`), mixed here and written to a small program of
//! the system, which is started for a sound and gone a moment after the last one. Nothing runs at
//! rest, nothing waits for it, and a machine that cannot play is only silent.

const std = @import("std");
const builtin = @import("builtin");
const codec = @import("sound_codec.zig");

const Io = std.Io;

/// Every sound: the films first, then the small ones. One file each, in `sounds/`.
pub const Sound = enum {
    opening,
    model,
    split,
    done,
    picture,
    ask,
    halt,
    send,
    space,
    land,
    refuse,
    press,
    tick,

    /// Its file.
    pub fn bytes(self: Sound) []const u8 {
        return switch (self) {
            inline else => |s| @embedFile("sounds/" ++ @tagName(s) ++ ".snd"),
        };
    }

    fn isFilm(self: Sound) bool {
        return @backingInt(self) <= @backingInt(Sound.halt);
    }
};

/// How loud everything is, from 0 to 1: a small dose.
const dose = 0.45;
/// Samples (pairs) written at once: 20 ms.
const block = codec.rate / 50;
const block_ms = 20;
/// What is written ahead of what is heard, so that a late moment is no hole.
const ahead_ms = 80;
/// How long the program stays after the last sound, for the next one to start at once.
const linger_blocks = 1500 / block_ms;
/// Samples over which a sound that is cut dies: no click.
const fade = codec.rate / 60;

const rate_text = std.fmt.comptimePrint("{d}", .{codec.rate});
/// What can play, the first one that is there.
const players: []const []const []const u8 = if (builtin.os.tag == .macos)
    &.{&.{ "play", "-q", "-t", "raw", "-r", rate_text, "-c", "2", "-b", "16", "-e", "signed-integer", "-L", "-" }}
else
    &.{
        &.{ "pw-cat", "--playback", "--raw", "--rate", rate_text, "--channels", "2", "--format", "s16", "--latency", "40ms", "-" },
        &.{ "pacat", "--playback", "--raw", "--rate=" ++ rate_text, "--channels=2", "--format=s16le", "--latency-msec=40" },
    };

const Voice = struct {
    sound: Sound,
    reader: codec.Reader,
    gain: f32,
    /// Samples left before it is gone, once it was cut.
    dying: ?u32 = null,
};

/// Mixes the sounds and has them played. The methods are for the thread of the interface; only
/// `work` runs elsewhere.
pub const Speaker = struct {
    /// Set by `open`. Without it nothing is ever played, which is how the tests run.
    io: ?Io = null,
    mutex: Io.Mutex = .init,
    voices: [6]?Voice = @splat(null),
    working: bool = false,
    /// Nothing here can play: it is not tried again.
    broken: bool = false,
    worker: ?Io.Future(void) = null,

    /// Lets sounds out, unless `TAU_SOUND` (`said`) says no or the ears are at the other end of a link.
    pub fn open(self: *Speaker, io: Io, said: ?[]const u8, remote: bool) void {
        const off = if (said) |s| std.mem.eql(u8, s, "off") or std.mem.eql(u8, s, "0") else false;
        if (!off and !remote) self.io = io;
    }

    /// Stops at once.
    pub fn deinit(self: *Speaker) void {
        const io = self.io orelse return;
        if (self.worker) |*w| w.cancel(io);
        self.* = .{};
    }

    /// Starts a sound over what already sounds. A film takes the place of the film before it.
    pub fn play(self: *Speaker, sound: Sound, gain: f32) void {
        const io = self.io orelse return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.broken) return;
        if (sound.isFilm()) self.cut(true);
        self.add(sound, gain);
        if (self.working) return;
        // The last worker is through: this only takes back what it held.
        if (self.worker) |*w| w.await(io);
        self.worker = io.concurrent(work, .{ self, io }) catch null;
        self.working = self.worker != null;
    }

    /// What sounds dies in an instant; with `films`, only the sound of a film.
    pub fn hush(self: *Speaker, films: bool) void {
        const io = self.io orelse return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.cut(films);
    }

    fn cut(self: *Speaker, films: bool) void {
        for (&self.voices) |*slot| if (slot.*) |*v| {
            if (v.dying == null and (!films or v.sound.isFilm())) v.dying = fade;
        };
    }

    fn add(self: *Speaker, sound: Sound, gain: f32) void {
        for (&self.voices) |*slot| if (slot.* == null) {
            slot.* = .{ .sound = sound, .reader = .init(sound.bytes()), .gain = gain * dose };
            return;
        };
    }

    /// The next block of all that sounds. Returns `false` when it is only silence.
    fn mix(self: *Speaker, out: *[block][2]i16) bool {
        var sum: [block][2]f32 = @splat(@splat(0));
        var any = false;
        for (&self.voices) |*slot| {
            const v = if (slot.*) |*v| v else continue;
            any = true;
            for (&sum) |*s| {
                const got = if (v.dying == 0) null else v.reader.next();
                const pair = got orelse {
                    slot.* = null;
                    break;
                };
                var g = v.gain;
                if (v.dying) |*left| {
                    g *= @as(f32, @floatFromInt(left.*)) / fade;
                    left.* -= 1;
                }
                for (s, pair) |*a, b| a.* += g * @as(f32, @floatFromInt(b));
            }
        }
        for (out, sum) |*o, s| for (o, s) |*a, b| {
            a.* = @intFromFloat(std.math.clamp(b, -32768, 32767));
        };
        return any;
    }

    /// Feeds one program from the first sound to a moment after the last one, again while there
    /// is something to say.
    fn work(self: *Speaker, io: Io) void {
        while (true) {
            const well = self.session(io);
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (!well) {
                self.broken = true;
                self.voices = @splat(null);
            }
            for (self.voices) |v| {
                if (v != null) break;
            } else {
                self.working = false;
                return;
            }
        }
    }

    /// Returns `false` when it could not play, or was told to stop.
    fn session(self: *Speaker, io: Io) bool {
        var child = for (players) |argv| {
            break std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch continue;
        } else return false;
        // What is not waited for below is stopped here.
        defer child.kill(io);
        const start = Io.Timestamp.now(io, .awake);
        var written_ms: i64 = 0;
        var idle: usize = 0;
        while (idle < linger_blocks) {
            var out: [block][2]i16 = undefined;
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                idle = if (self.mix(&out)) 0 else idle + 1;
            }
            child.stdin.?.writeStreamingAll(io, std.mem.asBytes(&out)) catch return false;
            written_ms += block_ms;
            const early = written_ms - ahead_ms - start.untilNow(io, .awake).toMilliseconds();
            if (early > 0) io.sleep(.fromMilliseconds(early), .awake) catch return false;
        }
        return true;
    }
};

test "every sound is there, ends, and is as long as it should be" {
    const films = @import("tui").widgets.films;
    var all: usize = 0;
    for (std.enums.values(Sound)) |s| {
        var r: codec.Reader = .init(s.bytes());
        var n: usize = 0;
        while (r.next()) |_| n += 1;
        try std.testing.expectEqual(codec.lengthMs(s.bytes()), n * 1000 / codec.rate);
        all += s.bytes().len;
        // The orchestra of a film goes on a little after the picture: baked for other cuts, it would not.
        const film = std.meta.stringToEnum(films.Name, @tagName(s)) orelse continue;
        if (s == .ask or s == .halt) continue;
        const over = @as(i64, @intCast(codec.lengthMs(s.bytes()))) - @as(i64, films.length(film)) * 80;
        try std.testing.expect(over == 1100 or over == 2300);
    }
    try std.testing.expect(all < 1_000_000);
}

test "sounds add up, a film makes the last one leave without a click, and silence is known" {
    var s: Speaker = .{};
    var out: [block][2]i16 = undefined;
    try std.testing.expect(!s.mix(&out));
    s.add(.opening, 1);
    s.add(.tick, 1);
    for (0..60) |_| try std.testing.expect(s.mix(&out));
    try std.testing.expectEqual(null, s.voices[1]);
    s.cut(true);
    s.add(.done, 1);
    try std.testing.expect(s.mix(&out));
    try std.testing.expectEqual(null, s.voices[0]);
    try std.testing.expectEqual(.done, s.voices[1].?.sound);
    s.cut(false);
    _ = s.mix(&out);
    try std.testing.expect(!s.mix(&out));
    for (out) |pair| try std.testing.expectEqual([2]i16{ 0, 0 }, pair);
}

test "off, far away or never opened: nothing is started" {
    var s: Speaker = .{};
    s.open(std.testing.io, "off", false);
    s.open(std.testing.io, null, true);
    s.play(.opening, 1);
    s.hush(false);
    try std.testing.expectEqual(null, s.io);
    try std.testing.expectEqual(null, s.worker);
    try std.testing.expectEqual(null, s.voices[0]);
}
