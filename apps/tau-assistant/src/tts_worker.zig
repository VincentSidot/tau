//! Background TTS worker, O(1) ring FIFO job queue, and TTS warmup worker
//! for `tau voice` (extracted from `src/voice/root.zig`).

const std = @import("std");
const builtin = @import("builtin");
const http = @import("http");
const audio = @import("audio.zig");
const splitter = @import("splitter.zig");
const voice = @import("root.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;
const VoiceApp = voice.VoiceApp;

/// One queued chunked-TTS playback job (fallback when `/v1/audio/speech/stream` is unavailable).
pub const TtsJob = struct {
    epoch: u64,
    turn_idx: usize,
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

/// Background warmup request so VoXtream3 voice weights are resident before first speech.
pub fn warmWorkerMain(app: *VoiceApp) void {
    app.mu.lockUncancelable(app.io);
    const v_name = app.currentVoiceLocked();
    var v_buf: [32]u8 = @splat(0);
    const v_len = @min(v_name.len, v_buf.len);
    @memcpy(v_buf[0..v_len], v_name[0..v_len]);
    app.mu.unlock(app.io);

    const WarmPayload = struct { voice: []const u8, language: []const u8 };
    const body = std.json.Stringify.valueAlloc(app.gpa, WarmPayload{
        .voice = v_buf[0..v_len],
        .language = app.lang,
    }, .{}) catch return;
    defer app.gpa.free(body);

    if (http.requestJson(app.gpa, app.io, app.endpoint, "POST", "/v1/audio/warm", body)) |*r_const| {
        var r = r_const.*;
        r.deinit(app.gpa);
    } else |err| {
        log.warn("voice tts warm failed: {t}", .{err});
    }
}

/// Drains `app.tts_queue` in FIFO order, streaming PCM chunks to `audio.Player`
/// and recording exact `heard_mapper` spans for barge-in alignment.
pub fn ttsWorkerMain(app: *VoiceApp) void {
    while (!app.quit_flag.load(.acquire)) {
        var next_job: ?TtsJob = null;
        app.tts_mu.lockUncancelable(app.io);
        next_job = app.tts_queue.pop();
        app.tts_mu.unlock(app.io);

        if (next_job == null) {
            drainOrWaitIdle(app);
            continue;
        }

        var job = next_job.?;
        defer job.deinit(app.gpa);

        if (job.epoch != app.epoch.load(.acquire) or app.turn_cancel.load(.acquire)) {
            continue;
        }
        processTtsJob(app, &job);
    }
}

fn drainOrWaitIdle(app: *VoiceApp) void {
    app.mu.lockUncancelable(app.io);
    const done_streaming = app.turn_stream_done;
    const cur_state = app.state;
    app.mu.unlock(app.io);

    if (done_streaming) {
        var drained = false;
        app.player_mu.lockUncancelable(app.io);
        if (app.active_player) |*p| {
            p.finish();
            app.active_player = null;
            app.active_player_epoch = 0;
            drained = true;
        }
        app.player_mu.unlock(app.io);

        if (drained or cur_state == .speaking or (cur_state == .thinking and done_streaming)) {
            app.mu.lockUncancelable(app.io);
            if (app.state == .speaking or (app.state == .thinking and app.turn_stream_done)) {
                app.state = .idle;
            }
            app.mu.unlock(app.io);
        }
    }

    // Re-check `turn_stream_done` under `tts_mu` so a signal from `turnWorkerMain`
    // setting `turn_stream_done = true` can never be missed.
    app.tts_mu.lockUncancelable(app.io);
    app.mu.lockUncancelable(app.io);
    const done_now = app.turn_stream_done;
    app.mu.unlock(app.io);
    if (app.tts_queue.isEmpty() and !app.quit_flag.load(.acquire) and (done_streaming or !done_now)) {
        app.tts_cond.waitUncancelable(app.io, &app.tts_mu);
    }
    app.tts_mu.unlock(app.io);
}

fn processTtsJob(app: *VoiceApp, job: *const TtsJob) void {
    const q_wait_ms = voice.elapsedMs(app.io, job.enqueue_ns);
    app.mu.lockUncancelable(app.io);
    if (job.turn_idx < app.items.items.len and app.items.items[job.turn_idx].tts_queue_wait_ms == null) {
        app.items.items[job.turn_idx].tts_queue_wait_ms = q_wait_ms;
    }
    app.mu.unlock(app.io);

    // Ensure a live gapless `audio.Player` exists for `job.epoch` (skipped in `--no-play` bench).
    var chunk_audio_start_ms: u64 = 0;
    if (!app.no_play) {
        app.player_mu.lockUncancelable(app.io);
        defer app.player_mu.unlock(app.io);
        if (app.active_player != null and app.active_player_epoch != job.epoch) {
            app.active_player.?.abort();
            app.active_player = null;
        }
        if (app.active_player == null) {
            const spawn_t0 = voice.nowNs(app.io);
            app.active_player = audio.Player.start(app.io) catch {
                app.mu.lockUncancelable(app.io);
                app.setNoticeLocked(if (comptime builtin.os.tag == .macos)
                    "playback failed (brew install sox)"
                else
                    "playback failed (need pw-cat or pacat)");
                app.mu.unlock(app.io);
                return;
            };
            const spawn_ms = voice.elapsedMs(app.io, spawn_t0);
            app.mu.lockUncancelable(app.io);
            if (job.turn_idx < app.items.items.len and app.items.items[job.turn_idx].player_spawn_ms == null) {
                app.items.items[job.turn_idx].player_spawn_ms = spawn_ms;
            }
            app.mu.unlock(app.io);
            app.active_player_epoch = job.epoch;
        }
        chunk_audio_start_ms = app.active_player.?.writtenMs();
    }

    app.mu.lockUncancelable(app.io);
    if (app.epoch.load(.acquire) == job.epoch) app.state = .speaking;
    app.mu.unlock(app.io);

    const SpeechPayload = struct {
        model: []const u8 = "voxtream3",
        input: []const u8,
        voice: []const u8,
        language: []const u8,
        response_format: []const u8 = "pcm",
        speed: f32,
        style: ?[]const u8 = null,
    };
    const speech_json = std.json.Stringify.valueAlloc(app.gpa, SpeechPayload{
        .input = job.chunk.text,
        .voice = job.voice[0..job.voice_len],
        .language = job.lang[0..job.lang_len],
        .speed = job.speed,
        .style = if (job.chunk.style) |s| s.asStr() else null,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer app.gpa.free(speech_json);

    const StreamSink = struct {
        app: *VoiceApp,
        epoch: u64,
        turn_idx: usize,
        turn_start_ns: i96,
        tts_req_ns: i96,
        got_first_audio: bool = false,

        fn onBytes(raw_ctx: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            if (self.app.epoch.load(.acquire) != self.epoch or self.app.turn_cancel.load(.acquire)) {
                return false;
            }
            if (bytes.len > 0) {
                self.app.mu.lockUncancelable(self.app.io);
                if (self.turn_idx < self.app.items.items.len) {
                    const it = &self.app.items.items[self.turn_idx];
                    it.pcm_bytes += bytes.len;
                    if (!self.got_first_audio) {
                        self.got_first_audio = true;
                        const ttfa = voice.elapsedMs(self.app.io, self.turn_start_ns);
                        const http_fb = voice.elapsedMs(self.app.io, self.tts_req_ns);
                        if (it.ttfa_ms == null) it.ttfa_ms = ttfa;
                        if (it.tts_http_first_byte_ms == null) it.tts_http_first_byte_ms = http_fb;
                    }
                }
                self.app.mu.unlock(self.app.io);
            }
            if (self.app.no_play) return true;
            self.app.player_mu.lockUncancelable(self.app.io);
            defer self.app.player_mu.unlock(self.app.io);
            if (self.app.active_player) |*p| {
                p.writeBytes(bytes) catch return false;
                return true;
            }
            return false;
        }
    };

    var sink: StreamSink = .{
        .app = app,
        .epoch = job.epoch,
        .turn_idx = job.turn_idx,
        .turn_start_ns = job.turn_start_ns,
        .tts_req_ns = voice.nowNs(app.io),
    };
    http.streamAudioPcm(
        app.gpa,
        app.io,
        app.endpoint,
        "/v1/audio/speech",
        speech_json,
        &app.turn_cancel,
        .{ .ctx = &sink, .onBytesFn = StreamSink.onBytes },
    ) catch |err| {
        if (app.epoch.load(.acquire) == job.epoch and !app.turn_cancel.load(.acquire)) {
            app.mu.lockUncancelable(app.io);
            app.setNoticeLocked("TTS stream error");
            app.mu.unlock(app.io);
            log.warn("voice TTS stream error: {t}", .{err});
        }
    };

    if (job.track_heard and app.epoch.load(.acquire) == job.epoch) {
        app.player_mu.lockUncancelable(app.io);
        const end_ms = if (app.active_player) |*p| p.writtenMs() else chunk_audio_start_ms;
        app.player_mu.unlock(app.io);
        app.mu.lockUncancelable(app.io);
        app.heard_mapper.record(app.gpa, .{
            .src_start = job.chunk.src_start,
            .src_end = job.chunk.src_end,
            .audio_start_ms = chunk_audio_start_ms,
            .audio_end_ms = @max(end_ms, chunk_audio_start_ms + 80),
        }) catch |err| {
            log.warn("heard_mapper record failed: {t}", .{err});
        };
        app.mu.unlock(app.io);
    }
}

test "TtsQueue ring FIFO preserves order across wrap-around and growth" {
    const gpa = std.testing.allocator;
    var q: TtsQueue = .{};
    defer q.deinit(gpa);

    // Push 12, pop 8 (advancing head), then push 20 (triggering wrap + resize).
    var seq: u64 = 0;
    for (0..12) |_| {
        seq += 1;
        try q.push(gpa, .{
            .epoch = seq,
            .turn_idx = 0,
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
            .turn_idx = 0,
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
