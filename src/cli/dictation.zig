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
const mute_after_ms = 3000;
/// Nothing was said for so long: the microphone was forgotten.
const forgotten = 60 * rate;

/// How loud each of the last moments was, 20 ms each.
pub const Levels = struct {
    /// Moments that are kept.
    pub const count = 512;

    values: [count]f32 = @splat(0),
    /// Moments since the beginning.
    n: usize = 0,

    /// Adds the moments in `samples`.
    fn add(self: *Levels, samples: []const i16) f32 {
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
        var turns: usize = 0;
        while (true) : (turns += 1) {
            const waited = self.ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(every_ms), .clock = .awake } });
            if (waited) |_| break else |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    mic.stop();
                    return;
                },
            }
            const now = self.look(shown.len > 0);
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
        if (!self.alive) return self.tell(&settled, "", .no_sound);
        if (left < shortest or (!self.spoke and shown.len == 0)) return self.tell(&settled, shown, .well);
        const last = self.read(left) catch |err| {
            log.debug("the last words were not written down: {t}", .{err});
            return self.tell(&settled, shown, .no_answer);
        };
        defer self.gpa.free(last);
        self.tell(&settled, last, .well);
    }

    const Look = struct { alive: bool = true, samples: ?usize = null, settles: bool = false, forgotten: bool = false };

    fn look(self: *Dictation, has_words: bool) Look {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.hush > forgotten) return .{ .forgotten = true };
        const n = self.sound.items.len;
        if (n < shortest) return .{ .alive = self.alive };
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
            break :blk try voice.dsp.encodePcm16Wav(gpa, self.sound.items[0..n], rate);
        };
        defer gpa.free(wav);
        var resp = http.postAudioWav(gpa, self.io, self.endpoint, "/v1/audio/transcriptions", wav, null) catch return error.NotRead;
        defer resp.deinit(gpa);
        return wordsOf(gpa, resp.status, resp.body);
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
