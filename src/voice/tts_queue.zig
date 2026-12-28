//! O(1) circular ring FIFO queue for chunked TTS fallback jobs (`#76`).

const std = @import("std");
const splitter = @import("splitter.zig");

const Allocator = std.mem.Allocator;

/// One queued chunked-TTS playback job (fallback when streaming TTS is unavailable).
pub const TtsJob = struct {
    epoch: u64,
    chunk: splitter.SpeechChunk,
    voice: [32]u8,
    voice_len: usize,
    lang: [16]u8,
    lang_len: usize,
    speed: f32,
    turn_start_ns: i96,
    enqueue_ns: i96,
    track_heard: bool,

    /// Releases owned chunk text memory.
    pub fn deinit(self: *TtsJob, gpa: Allocator) void {
        self.chunk.deinit(gpa);
    }
};

/// O(1) circular ring FIFO for `TtsJob` entries (eliminates `orderedRemove(0)`
/// shifting and retains backing capacity across turns for zero steady-state allocs).
pub const TtsQueue = struct {
    buf: []TtsJob = &.{},
    head: usize = 0,
    len: usize = 0,

    /// Returns `true` when no jobs are queued.
    pub fn isEmpty(self: *const TtsQueue) bool {
        return self.len == 0;
    }

    /// Pushes one job at the tail in O(1) amortized time.
    pub fn push(self: *TtsQueue, gpa: Allocator, job: TtsJob) Allocator.Error!void {
        if (self.len == self.buf.len) {
            const new_cap: usize = if (self.buf.len == 0) 16 else self.buf.len * 2;
            const next = try gpa.alloc(TtsJob, new_cap);
            for (0..self.len) |i| {
                next[i] = self.buf[(self.head + i) % self.buf.len];
            }
            if (self.buf.len > 0) gpa.free(self.buf);
            self.buf = next;
            self.head = 0;
        }
        const tail = (self.head + self.len) % self.buf.len;
        self.buf[tail] = job;
        self.len += 1;
    }

    /// Pops the oldest job from the head in O(1) time, or `null` if empty.
    pub fn pop(self: *TtsQueue) ?TtsJob {
        if (self.len == 0) return null;
        const job = self.buf[self.head];
        self.head = (self.head + 1) % self.buf.len;
        self.len -= 1;
        return job;
    }

    /// Frees all queued jobs while retaining the backing ring buffer capacity.
    pub fn clearRetainingCapacity(self: *TtsQueue, gpa: Allocator) void {
        while (self.pop()) |job_val| {
            var j = job_val;
            j.deinit(gpa);
        }
        self.head = 0;
    }

    /// Frees all queued jobs and releases the backing ring buffer.
    pub fn deinit(self: *TtsQueue, gpa: Allocator) void {
        self.clearRetainingCapacity(gpa);
        if (self.buf.len > 0) gpa.free(self.buf);
        self.buf = &.{};
    }
};

test "TtsQueue ring FIFO preserves order across wrap-around and growth" {
    const gpa = std.testing.allocator;
    var q: TtsQueue = .{};
    defer q.deinit(gpa);

    var seq: u64 = 0;
    for (0..12) |_| {
        seq += 1;
        try q.push(gpa, .{
            .epoch = seq,
            .chunk = .{ .text = try gpa.dupe(u8, "a"), .src_start = 0, .src_end = 1 },
            .voice = @splat(0),
            .voice_len = 0,
            .lang = @splat(0),
            .lang_len = 0,
            .speed = 1.0,
            .turn_start_ns = 0,
            .enqueue_ns = 0,
            .track_heard = false,
        });
    }
    for (1..9) |expected| {
        var j = q.pop().?;
        defer j.deinit(gpa);
        try std.testing.expectEqual(@as(u64, expected), j.epoch);
    }
    for (0..20) |_| {
        seq += 1;
        try q.push(gpa, .{
            .epoch = seq,
            .chunk = .{ .text = try gpa.dupe(u8, "b"), .src_start = 0, .src_end = 1 },
            .voice = @splat(0),
            .voice_len = 0,
            .lang = @splat(0),
            .lang_len = 0,
            .speed = 1.0,
            .turn_start_ns = 0,
            .enqueue_ns = 0,
            .track_heard = false,
        });
    }
    var expected: u64 = 9;
    while (q.pop()) |job_val| {
        var j = job_val;
        defer j.deinit(gpa);
        try std.testing.expectEqual(expected, j.epoch);
        expected += 1;
    }
    try std.testing.expectEqual(@as(u64, 33), expected);
    try std.testing.expect(q.isEmpty());
}
