//! Plays a voice as it comes, and knows at any time how much of it was really heard.
//!
//! The sound is given to a program of the system a few blocks ahead, so that it stops in an
//! instant. What that program has not read yet is still in the pipe: counting it there tells
//! where the voice is, whatever the program needed to start or to catch up.

const std = @import("std");
const builtin = @import("builtin");
const audio = @import("audio.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Samples a second.
pub const rate = audio.playback_sample_rate;
/// Samples written at once: 20 ms.
pub const block = rate / 50;
const block_ms = 20;
/// Blocks written before they are asked for.
const ahead = 3;
/// What the sound still goes through once it left the pipe: the buffer that was asked for, and the
/// one the system fills meanwhile.
const after_pipe_ms = 2 * audio.playback_latency_ms;
/// How long the program stays when nothing is said, for the next words to start at once.
const linger_blocks = 1200 / block_ms;
/// A program that reads nothing for so long does not play.
const stuck_ms = 3000;

/// Which moment of the voice is in each block that was written.
const Track = struct {
    const kept = 64;

    /// Samples of the voice up to the end of each of the last blocks.
    ends: [kept]u64 = @splat(0),
    blocks: u64 = 0,

    fn wrote(t: *Track, voice_end: u64) void {
        t.ends[t.blocks % kept] = voice_end;
        t.blocks += 1;
    }

    fn endOf(t: *const Track, n: u64) u64 {
        return if (n >= t.blocks or n + kept < t.blocks) 0 else t.ends[n % kept];
    }

    /// Samples of the voice that were heard once `heard` samples of all that was written were.
    fn at(t: *const Track, heard: u64) ?u64 {
        const n = heard / block;
        if (t.blocks == 0) return null;
        if (n >= t.blocks) return t.endOf(t.blocks - 1);
        if (n > 0 and n - 1 + kept < t.blocks) return null;
        const from = if (n == 0) 0 else t.endOf(n - 1);
        return @min(t.endOf(n), from + heard % block);
    }
};

/// Told every 20 ms while the program runs, from its thread.
pub const Host = struct {
    ctx: *anyopaque,
    /// `busy`: some of the voice is still to be heard.
    step: *const fn (ctx: *anyopaque, heard_ms: u64, busy: bool) void,
    /// Nothing here can play.
    mute: *const fn (ctx: *anyopaque) void,
};

/// The loudspeaker of one conversation.
pub const VoiceOut = struct {
    gpa: Allocator,
    io: Io,
    host: Host,
    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    thread: ?std.Thread = null,
    closing: bool = false,
    broken: bool = false,

    /// Received and not written yet, from `head` on.
    waiting: std.ArrayList(i16) = .empty,
    head: usize = 0,
    /// A byte that came without its other half.
    carry: ?u8 = null,
    /// Samples received, written and heard since the answer began.
    came: u64 = 0,
    wrote: u64 = 0,
    heard: u64 = 0,
    cutting: bool = false,
    track: Track = .{},
    /// The last moments written, silences included: what the ear is at.
    recent: [recent_len]i16 = @splat(0),
    /// Samples heard of all that was written.
    ear: u64 = 0,

    const recent_len = 1 << 13;

    /// Starts the thread; the program only starts with the first sound.
    pub fn start(gpa: Allocator, io: Io, host: Host) (Allocator.Error || std.Thread.SpawnError)!*VoiceOut {
        const self = try gpa.create(VoiceOut);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .host = host };
        self.thread = try std.Thread.spawn(.{}, work, .{self});
        return self;
    }

    /// Silence, then nothing is left of it.
    pub fn close(self: *VoiceOut) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.wake.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |t| t.join();
        self.waiting.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Adds what was received, `s16le` mono at 24 kHz, cut anywhere.
    pub fn push(self: *VoiceOut, bytes: []const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.broken) return;
        try self.waiting.ensureUnusedCapacity(self.gpa, bytes.len / 2 + 1);
        const was = self.waiting.items.len;
        for (bytes) |b| {
            const low = self.carry orelse {
                self.carry = b;
                continue;
            };
            self.waiting.appendAssumeCapacity(@bitCast(@as(u16, b) << 8 | low));
            self.carry = null;
        }
        self.came += self.waiting.items.len - was;
        self.wake.signal(self.io);
    }

    /// Silence at once. Returns how much of the answer had been heard, in milliseconds.
    pub fn cut(self: *VoiceOut) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.drop();
        self.came = self.heard;
        self.wrote = self.heard;
        return self.heard * 1000 / rate;
    }

    /// Another answer begins: its time starts at zero.
    pub fn fresh(self: *VoiceOut) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.wrote > self.heard or self.head < self.waiting.items.len) self.drop();
        self.came = 0;
        self.wrote = 0;
        self.heard = 0;
        // What was written before belongs to the last one.
        self.track.ends = @splat(0);
    }

    fn drop(self: *VoiceOut) void {
        self.waiting.clearRetainingCapacity();
        self.head = 0;
        self.carry = null;
        self.cutting = true;
        self.wake.signal(self.io);
    }

    /// Milliseconds of the answer heard, and received.
    pub fn place(self: *VoiceOut) [2]u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ self.heard * 1000 / rate, self.came * 1000 / rate };
    }

    /// The sound that reaches the ear now, the newest sample last.
    pub fn hearing(self: *VoiceOut, into: []f32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const from = self.ear -| into.len;
        for (into, from..) |*o, i| o.* = @as(f32, @floatFromInt(self.recent[i % recent_len])) / 32768;
    }

    /// The next 20 ms, silence where there is no voice. Returns whether there was some.
    fn next(self: *VoiceOut, out: *[block]i16) bool {
        const n = @min(block, self.waiting.items.len - self.head);
        @memcpy(out[0..n], self.waiting.items[self.head..][0..n]);
        @memset(out[n..], 0);
        self.head += n;
        if (self.head == self.waiting.items.len) {
            self.waiting.clearRetainingCapacity();
            self.head = 0;
        }
        self.wrote += n;
        for (out, self.track.blocks * block..) |s, i| self.recent[i % recent_len] = s;
        self.track.wrote(self.wrote);
        return n > 0;
    }

    fn listened(self: *VoiceOut, unread: usize) void {
        const all = self.track.blocks * block;
        self.ear = @max(self.ear, all -| (unread / 2 + after_pipe_ms * rate / 1000));
        if (self.track.at(self.ear)) |v| self.heard = @max(self.heard, v);
    }

    fn work(self: *VoiceOut) void {
        const io = self.io;
        while (true) {
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                self.cutting = false;
                self.track = .{};
                self.ear = 0;
                while (!self.closing and (self.broken or self.head == self.waiting.items.len)) self.wake.waitUncancelable(io, &self.mutex);
                if (self.closing) return;
            }
            if (self.session()) continue;
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                self.broken = true;
                self.waiting.clearRetainingCapacity();
                self.head = 0;
            }
            self.host.mute(self.host.ctx);
        }
    }

    /// One program, from the first words to a moment after the last ones. Returns `false` when it
    /// does not play.
    fn session(self: *VoiceOut) bool {
        const io = self.io;
        var child = audio.spawnPlayback(io, 1, audio.playback_latency_ms) catch return false;
        defer child.kill(io);
        const began = Io.Timestamp.now(io, .awake);
        var idle: usize = 0;
        var still_ms: usize = 0;
        while (true) {
            const written = self.track.blocks * block * 2;
            const unread = inPipe(child.stdin.?, written, began.untilNow(io, .awake).toMilliseconds());
            var out: [block]i16 = undefined;
            const full = unread >= ahead * block * 2;
            var busy = false;
            var heard_ms: u64 = 0;
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.cutting or self.closing) return true;
                self.listened(unread);
                if (!full) idle = if (self.next(&out)) 0 else idle + 1;
                busy = self.heard < self.came;
                heard_ms = self.heard * 1000 / rate;
            }
            if (full) {
                still_ms += block_ms / 2;
                if (still_ms > stuck_ms) return false;
                io.sleep(.fromMilliseconds(block_ms / 2), .awake) catch return true;
                continue;
            }
            still_ms = 0;
            self.host.step(self.host.ctx, heard_ms, busy);
            if (idle > linger_blocks and !busy) return true;
            child.stdin.?.writeStreamingAll(io, std.mem.asBytes(&out)) catch return false;
        }
    }
};

/// Bytes that were written and not read yet.
fn inPipe(pipe: Io.File, written: u64, since_ms: i64) usize {
    if (comptime builtin.os.tag == .linux) {
        var n: c_int = 0;
        const rc = std.os.linux.ioctl(pipe.handle, std.os.linux.T.FIONREAD, @intFromPtr(&n));
        if (std.posix.errno(rc) == .SUCCESS) return @intCast(@max(0, n));
    }
    // Elsewhere the clock tells: silence fills the gaps, so the program never waits.
    const read = @as(u64, @intCast(@max(0, since_ms))) * rate / 1000 * 2;
    return @intCast(written -| read);
}

test "what was heard is known through the gaps between the words" {
    var t: Track = .{};
    try std.testing.expectEqual(null, t.at(0));
    // One block and a half of voice, a silence, then voice again.
    for ([_]u64{ block, block + block / 2, block + block / 2, 2 * block + block / 2 }) |end| t.wrote(end);
    try std.testing.expectEqual(0, t.at(0));
    try std.testing.expectEqual(10, t.at(10));
    try std.testing.expectEqual(block + block / 2, t.at(2 * block - 1));
    try std.testing.expectEqual(block + block / 2, t.at(2 * block + 100));
    try std.testing.expectEqual(block + block / 2 + 100, t.at(3 * block + 100));
    try std.testing.expectEqual(2 * block + block / 2, t.at(9 * block));
    for (0..200) |i| t.wrote(3 * block + i * block);
    try std.testing.expectEqual((3 + 197) * block + 7, t.at((4 + 198) * block + 7));
}

test "a voice cut anywhere is put back together, and a machine that cannot play says so" {
    const io = std.testing.io;
    const Told = struct {
        mute: std.atomic.Value(bool) = .init(false),

        fn step(_: *anyopaque, _: u64, _: bool) void {
            unreachable;
        }

        fn muted(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mute.store(true, .release);
        }
    };
    var told: Told = .{};
    var out: VoiceOut = .{ .gpa = std.testing.allocator, .io = io, .host = .{ .ctx = &told, .step = Told.step, .mute = Told.muted } };
    defer out.waiting.deinit(std.testing.allocator);
    try out.push(&.{ 1, 0, 2 });
    try out.push(&.{0});
    try out.push(&.{ 3, 0 });
    try std.testing.expectEqualSlices(i16, &.{ 1, 2, 3 }, out.waiting.items);
    var got: [block]i16 = undefined;
    try std.testing.expect(out.next(&got));
    try std.testing.expectEqualSlices(i16, &.{ 1, 2, 3, 0 }, got[0..4]);
    try std.testing.expect(!out.next(&got));
    out.listened(0);
    try std.testing.expectEqual(0, out.heard);
    try std.testing.expectEqual(0, out.cut());

    // No program is ever started by a test.
    const real = try VoiceOut.start(std.testing.allocator, io, out.host);
    try real.push(&.{ 1, 0 });
    while (!told.mute.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    real.close();
}
