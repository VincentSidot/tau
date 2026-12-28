//! Writes down what is said: the microphone on one side, `POST /v1/audio/transcriptions` of the
//! daemon on the other. The sound stays in memory, and goes with the last word.

const std = @import("std");
const builtin = @import("builtin");
const devices = @import("devices");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const voice = @import("voice");
const chat_stream = @import("chat_stream.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Queue = Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const rate = devices.audio.capture_sample_rate;
const log = std.log.scoped(.dictation);

/// Below this loudness it is a silence.
const quiet = 0.012;
/// Time between two readings of what was said so far.
const every_ms = 420;
/// Once there is this much sound, a pause settles its words: a long dictation stays fast.
const settle_after = 9 * rate;
const pause = rate * 55 / 100;
/// Nobody paused for so long: they settle anyway.
const settle_at_last = 60 * rate;
/// Less than this is no word.
const shortest = rate / 4;
/// A microphone that gave nothing for so long never will. Some need a moment to wake up.
const mute_after_ms = 10_000;
/// Then one says so already.
const silent_after_ms = 1400;
/// Nothing was said for so long: the microphone was forgotten.
const forgotten = 60 * rate;

/// How loud each of the last moments was, 20 ms each.
pub const Levels = struct {
    /// Moments that are kept.
    pub const count = 512;

    values: [count]f32 = @splat(0),
    /// Moments since the beginning.
    n: usize = 0,

    /// Adds a moment, and tells how loud it is.
    pub fn add(self: *Levels, samples: []const i16) f32 {
        var sum: f32 = 0;
        for (samples) |s| {
            const v = @as(f32, @floatFromInt(s)) / 32768;
            sum += v * v;
        }
        const loud = @sqrt(sum / @as(f32, @floatFromInt(@max(1, samples.len))));
        self.values[self.n % count] = loud;
        self.n += 1;
        return loud;
    }

    /// `height` for who does not know what these are.
    pub fn heightOf(ctx: *const anyopaque, i: usize) f32 {
        const self: *const Levels = @ptrCast(@alignCast(ctx));
        return self.height(i);
    }

    /// The `i`th moment before the last one, as a height from 0 to 1.
    pub fn height(self: *const Levels, i: usize) f32 {
        if (i >= self.n or i >= count) return 0;
        const v = self.values[(self.n - 1 - i) % count];
        return if (v < quiet / 2.0) 0 else @min(1, @sqrt(v * 5));
    }
};

/// What came of a dictation, now or at its end.
pub const Heard = struct {
    /// Which dictation it belongs to.
    id: u32,
    text: []u8,
    over: ?End = null,

    /// Releases the words.
    pub fn deinit(self: *Heard, gpa: Allocator) void {
        gpa.free(self.text);
    }
};

/// How it ended.
pub const End = enum { well, no_microphone, no_sound, no_answer };

/// One dictation, from the moment the microphone opens.
pub const Dictation = struct {
    gpa: Allocator,
    io: Io,
    endpoint: protocol.Endpoint,
    queue: *Queue,
    id: u32,
    mutex: Io.Mutex = .init,
    ended: Io.Event = .unset,
    worker: ?Io.Future(void) = null,

    /// What was said since the last words that settled.
    sound: std.ArrayList(i16) = .empty,
    levels: Levels = .{},
    spoke: bool = false,
    hush: usize = 0,
    /// Something came out of the microphone.
    alive: bool = false,
    /// And it was not only zeros.
    sounds: bool = false,
    /// Since when words are asked for, in milliseconds.
    reads_since: ?i64 = null,
    /// What is wrong now, for the page.
    trouble: [120]u8 = undefined,
    trouble_len: usize = 0,
    closed: std.atomic.Value(bool) = .init(false),
    /// Nobody waits for the words any more.
    gone: std.atomic.Value(bool) = .init(false),

    /// Opens the microphone; words and levels come as events.
    pub fn start(gpa: Allocator, io: Io, endpoint: protocol.Endpoint, queue: *Queue, id: u32) (Allocator.Error || Io.ConcurrentError)!*Dictation {
        const self = try gpa.create(Dictation);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .endpoint = endpoint, .queue = queue, .id = id };
        self.worker = try io.concurrent(work, .{self});
        return self;
    }

    /// Closes the microphone. The last words still come.
    pub fn finish(self: *Dictation) void {
        self.closed.store(true, .release);
        self.ended.set(self.io);
    }

    /// Closes the microphone and forgets everything.
    pub fn drop(self: *Dictation) void {
        self.gone.store(true, .release);
        self.finish();
        if (self.worker) |*w| w.cancel(self.io);
        self.sound.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// How it goes.
    pub const Look = struct {
        /// The microphone gives something.
        opened: bool = false,
        /// How long the words have been asked for.
        waits_ms: i64 = 0,
        trouble: ?[]const u8 = null,
    };

    /// How it goes now. What is wrong is copied in `buf`.
    pub fn look(self: *Dictation, buf: []u8) Look {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const n = @min(buf.len, self.trouble_len);
        @memcpy(buf[0..n], self.trouble[0..n]);
        return .{
            .opened = self.alive,
            .waits_ms = if (self.reads_since) |t| self.nowMs() - t else 0,
            .trouble = if (n > 0) buf[0..n] else null,
        };
    }

    fn nowMs(self: *const Dictation) i64 {
        return @intCast(@divTrunc(Io.Timestamp.now(self.io, .awake).nanoseconds, std.time.ns_per_ms));
    }

    /// Says what is wrong; with no `why` all is well again.
    fn complain(self: *Dictation, what: []const u8, why: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.trouble_len = 0;
        if (why.len == 0) return;
        const cut = protocol.truncateUtf8(why, self.trouble.len - what.len);
        self.trouble_len = (std.mem.print(&self.trouble, "{s}{s}", .{ what, cut }) catch return).len;
    }

    /// How loud the last moments were.
    pub fn hearing(self: *Dictation) Levels {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.levels;
    }

    fn onSamples(ctx: *anyopaque, samples: []const i16) void {
        const self: *Dictation = @ptrCast(@alignCast(ctx));
        if (self.closed.load(.acquire) or samples.len == 0) return;
        const wake = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.sound.appendSlice(self.gpa, samples) catch return;
            self.alive = true;
            if (!self.sounds and std.mem.findNone(i16, samples, &.{0}) != null) {
                self.sounds = true;
                self.trouble_len = 0;
            }
            const loud = self.levels.add(samples);
            if (loud > quiet) {
                self.spoke = true;
                self.hush = 0;
            } else self.hush += samples.len;
            break :blk self.levels.n % 2 == 0;
        };
        // One that finds no place is not worth waiting for: the next one says more.
        if (wake) _ = self.queue.putUncancelable(self.io, &.{.{ .custom = .listening }}, 0) catch return;
    }

    fn work(self: *Dictation) void {
        const io = self.io;
        var settled: std.ArrayList(u8) = .empty;
        defer settled.deinit(self.gpa);
        const mic = devices.audio.MicStream.start(self.gpa, io, .{ .ctx = self, .onSamplesFn = onSamples }) catch {
            return self.tell(&settled, "", .no_microphone);
        };
        var shown: []u8 = &.{};
        defer self.gpa.free(shown);
        var turns: usize = 1;
        var named = false;
        while (true) : (turns += 1) {
            const waited = self.ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(every_ms), .clock = .awake } });
            if (waited) |_| break else |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    mic.stop();
                    return;
                },
            }
            const now = self.sofar(shown.len > 0);
            if (now.silent and !named and turns * every_ms >= silent_after_ms) {
                named = true;
                const name = devices.audio.microphoneName(self.gpa, io);
                defer if (name) |s| self.gpa.free(s);
                self.complain("No sound from ", name orelse "the microphone");
            }
            if (now.forgotten or (!now.alive and turns * every_ms > mute_after_ms)) break;
            const n = now.samples orelse continue;
            const words = self.read(n) catch continue;
            self.gpa.free(shown);
            shown = words;
            self.tell(&settled, words, null);
            if (!now.settles) continue;
            join(self.gpa, &settled, words) catch continue;
            self.gpa.free(shown);
            shown = &.{};
            self.forget(n);
        }
        self.closed.store(true, .release);
        mic.stop();

        if (self.gone.load(.acquire)) return;
        const left = self.sound.items.len;
        if (!self.sounds and named) return self.tell(&settled, "", .no_sound);
        if (left < shortest or (!self.spoke and shown.len == 0)) return self.tell(&settled, shown, .well);
        const last = self.read(left) catch |err| {
            log.debug("the last words were not written down: {t}", .{err});
            return self.tell(&settled, shown, .no_answer);
        };
        defer self.gpa.free(last);
        self.tell(&settled, last, .well);
    }

    const Sofar = struct { alive: bool = true, silent: bool = false, samples: ?usize = null, settles: bool = false, forgotten: bool = false };

    fn sofar(self: *Dictation, has_words: bool) Sofar {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.hush > forgotten) return .{ .forgotten = true };
        const n = self.sound.items.len;
        if (n < shortest or !self.sounds) return .{ .alive = self.alive, .silent = !self.sounds };
        // A silence says nothing, and long ones are not kept.
        if (!self.spoke and !has_words) {
            if (self.hush > settle_after) self.sound.replaceRangeAssumeCapacity(0, n - rate, &.{});
            return .{};
        }
        return .{ .samples = n, .settles = (n > settle_after and self.hush > pause) or n > settle_at_last };
    }

    fn forget(self: *Dictation, n: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.sound.replaceRangeAssumeCapacity(0, n, &.{});
        self.spoke = self.hush < self.sound.items.len;
    }

    const ReadError = Allocator.Error || error{NotRead};

    /// The words in the first `n` samples.
    fn read(self: *Dictation, n: usize) ReadError![]u8 {
        const gpa = self.gpa;
        const wav = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.reads_since = self.nowMs();
            break :blk try voice.dsp.encodePcm16Wav(gpa, self.sound.items[0..n], rate);
        };
        defer gpa.free(wav);
        defer {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.reads_since = null;
        }
        var resp = http.postAudioWav(gpa, self.io, self.endpoint, "/v1/audio/transcriptions", wav, null) catch {
            self.complain("Not written down: ", "the daemon does not answer");
            return error.NotRead;
        };
        defer resp.deinit(gpa);
        const words = wordsOf(gpa, resp.status, resp.body) catch |err| {
            var buf: [96]u8 = undefined;
            self.complain("Not written down: ", reasonIn(gpa, resp.status, resp.body, &buf));
            return err;
        };
        self.complain("", "");
        return words;
    }

    /// Says all that was heard so far.
    fn tell(self: *Dictation, settled: *const std.ArrayList(u8), words: []const u8, over: ?End) void {
        if (self.gone.load(.acquire)) return;
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(self.gpa);
        all.appendSlice(self.gpa, settled.items) catch return;
        join(self.gpa, &all, words) catch return;
        const text = all.toOwnedSlice(self.gpa) catch return;
        self.queue.putOne(self.io, .{ .custom = .{ .dictated = .{ .id = self.id, .text = text, .over = over } } }) catch self.gpa.free(text);
    }
};

fn join(gpa: Allocator, into: *std.ArrayList(u8), words: []const u8) Allocator.Error!void {
    if (words.len == 0) return;
    if (into.items.len > 0) try into.append(gpa, ' ');
    try into.appendSlice(gpa, words);
}

fn wordsOf(gpa: Allocator, status: u16, body: []const u8) Dictation.ReadError![]u8 {
    if (status != 200) return error.NotRead;
    const parsed = std.json.parseFromSlice(struct { text: []const u8 = "" }, gpa, body, .{ .ignore_unknown_fields = true }) catch return error.NotRead;
    defer parsed.deinit();
    const out = try gpa.dupe(u8, std.mem.trim(u8, parsed.value.text, " \t\r\n"));
    // One line of words: a line break would send them somewhere else than where they are read.
    for (out) |*c| if (std.ascii.isControl(c.*)) {
        c.* = ' ';
    };
    return out;
}

/// Why the daemon refused, in its own words when it has some.
fn reasonIn(gpa: Allocator, status: u16, body: []const u8, buf: []u8) []const u8 {
    const plain = std.mem.print(buf, "the daemon answers {d}", .{status}) catch "the daemon refused";
    const parsed = std.json.parseFromSlice(struct { @"error": std.json.Value = .null }, gpa, body, .{ .ignore_unknown_fields = true }) catch return plain;
    defer parsed.deinit();
    const said = switch (parsed.value.@"error") {
        .string => |s| s,
        .object => |o| if (o.get("message")) |v| (if (v == .string) v.string else return plain) else return plain,
        else => return plain,
    };
    const cut = protocol.truncateUtf8(said, buf.len);
    if (cut.len == 0) return plain;
    @memcpy(buf[0..cut.len], cut);
    return buf[0..cut.len];
}

/// What to say when no microphone could be opened.
pub const no_microphone = if (builtin.os.tag == .macos)
    "No microphone: sox or ffmpeg is needed"
else
    "No microphone: pw-cat or parec is needed";

test "levels are kept in order and a silence is flat" {
    var l: Levels = .{};
    _ = l.add(&@as([320]i16, @splat(0)));
    _ = l.add(&@as([320]i16, @splat(8000)));
    try std.testing.expect(l.height(0) > 0.9);
    try std.testing.expectEqual(0, l.height(1));
    try std.testing.expectEqual(0, l.height(2));
}

test "the words of the daemon are one clean line" {
    const gpa = std.testing.allocator;
    const got = try wordsOf(gpa, 200, "{\"text\":\" open the\\nfile. \",\"mood\":\"calm\"}");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("open the file.", got);
    try std.testing.expectError(error.NotRead, wordsOf(gpa, 503, "{\"error\":\"no\"}"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("no ear here", reasonIn(gpa, 503, "{\"error\":\"no ear here\"}", &buf));
    try std.testing.expectEqualStrings("not enough memory", reasonIn(gpa, 503, "{\"error\":{\"message\":\"not enough memory\"}}", &buf));
    try std.testing.expectEqualStrings("the daemon answers 502", reasonIn(gpa, 502, "<html>", &buf));
}

test "without a microphone a dictation ends and says why" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var buf: [4]tui.app.AppEvent(chat_stream.ChatAsyncEvent) = undefined;
    var queue: Queue = .init(&buf);
    const d = try Dictation.start(gpa, io, .{ .unix = "/nowhere" }, &queue, 7);
    var ev = try queue.getOne(io);
    defer ev.custom.deinit(gpa);
    try std.testing.expectEqual(7, ev.custom.dictated.id);
    try std.testing.expectEqual(End.no_microphone, ev.custom.dictated.over.?);
    d.drop();
}
