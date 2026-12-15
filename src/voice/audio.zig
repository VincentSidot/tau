//! Zero-C-dependency PipeWire (`pw-cat`) / PulseAudio (`parec`/`pacat`) streaming
//! audio capture, playback, lightweight voice DSP, and RIFF WAV encoding for `tau voice`.
//!
//! Keeps `tau` as a pure static ELF (`abi = .none`, zero libc) while achieving
//! `< 20 ms` capture latency, `80 ms` gapless streaming PCM playback, and `< 5 ms`
//! barge-in cut via immediate child termination.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.audio);
const Allocator = std.mem.Allocator;

/// Capture sample rate expected by Cohere Transcribe 2.0 Nano STT (`16 kHz` mono s16le).
pub const capture_sample_rate: u32 = 16_000;
/// Playback sample rate emitted by VoXtream3 + Mimi TTS (`24 kHz` mono s16le).
pub const playback_sample_rate: u32 = 24_000;
/// Configured PipeWire playback buffer latency in milliseconds (`#79`: 20 ms).
pub const playback_latency_ms: u64 = 20;

/// Errors returned while capturing or playing audio.
pub const AudioError = error{
    SpawnFailed,
    WriteFailed,
    OutOfMemory,
};

/// Result of stopping a voice capture session.
pub const RecordedClip = struct {
    /// Complete PCM16 mono 16 kHz RIFF WAV bytes ready for `POST /v1/audio/transcriptions`.
    wav: []u8,
    /// Original recorded duration in milliseconds (before silence trim).
    duration_ms: u64,
    /// True if the clip contained audible speech energy above the noise floor.
    has_speech: bool,

    /// Releases the WAV byte buffer.
    pub fn deinit(self: *RecordedClip, gpa: Allocator) void {
        gpa.free(self.wav);
    }
};

/// Active microphone capture backed by `pw-cat --record` (or `parec` fallback).
pub const Recorder = struct {
    gpa: Allocator,
    io: std.Io,
    child: std.process.Child,
    stop_flag: std.atomic.Value(bool) = .init(false),
    vu_milli: std.atomic.Value(u32) = .init(0),
    sample_count: std.atomic.Value(usize) = .init(0),
    mu: std.Io.Mutex = .init,
    samples: std.ArrayList(i16) = .empty,
    thread: ?std.Thread = null,

    /// Starts streaming microphone capture into a heap-allocated `Recorder`.
    pub fn start(gpa: Allocator, io: std.Io) AudioError!*Recorder {
        const rec = try gpa.create(Recorder);
        errdefer gpa.destroy(rec);

        const child = spawnCapture(io) catch return error.SpawnFailed;
        rec.* = .{
            .gpa = gpa,
            .io = io,
            .child = child,
        };
        rec.thread = std.Thread.spawn(.{}, readerMain, .{rec}) catch {
            rec.child.kill(io);
            return error.SpawnFailed;
        };
        return rec;
    }

    /// Returns the live normalized RMS level in `[0..1000]` for the VU meter.
    pub fn vuMilli(self: *const Recorder) u32 {
        return self.vu_milli.load(.acquire);
    }

    /// Returns elapsed captured audio duration in milliseconds.
    pub fn durationMs(self: *const Recorder) u64 {
        const n = self.sample_count.load(.acquire);
        return @as(u64, n) * 1000 / capture_sample_rate;
    }

    /// Stops capture, applies lightweight voice DSP (DC removal, silence trim,
    /// peak normalization), encodes a 16 kHz PCM16 RIFF WAV, and frees `self`.
    pub fn stopAndFinish(self: *Recorder) Allocator.Error!RecordedClip {
        const gpa = self.gpa;
        defer gpa.destroy(self);

        self.stop_flag.store(true, .release);
        terminateChild(self.io, &self.child);
        if (self.thread) |t| t.join();
        self.thread = null;

        const raw_count = self.samples.items.len;
        const duration_ms: u64 = @as(u64, raw_count) * 1000 / capture_sample_rate;
        defer self.samples.deinit(gpa);

        const processed = try processVoicePcm(gpa, self.samples.items);
        defer gpa.free(processed.samples);

        const wav = try encodePcm16Wav(gpa, processed.samples, capture_sample_rate);
        return .{
            .wav = wav,
            .duration_ms = duration_ms,
            .has_speech = processed.has_speech,
        };
    }

    /// Aborts capture without encoding audio and frees `self`.
    pub fn abort(self: *Recorder) void {
        const gpa = self.gpa;
        self.stop_flag.store(true, .release);
        terminateChild(self.io, &self.child);
        if (self.thread) |t| t.join();
        self.thread = null;
        self.samples.deinit(gpa);
        gpa.destroy(self);
    }

    fn readerMain(self: *Recorder) void {
        const stdout = self.child.stdout orelse return;
        var buf: [640]u8 = undefined; // 20 ms @ 16 kHz s16le
        var carry: ?u8 = null;
        var tmp_s: [321]i16 = undefined;

        while (!self.stop_flag.load(.acquire)) {
            const n = readFd(stdout.handle, &buf) orelse break;
            if (n == 0) break;

            var s_count: usize = 0;
            var pos: usize = 0;
            if (carry) |lo| {
                tmp_s[s_count] = std.mem.readInt(i16, &.{ lo, buf[0] }, .little);
                s_count += 1;
                pos = 1;
                carry = null;
            }
            while (pos + 1 < n) : (pos += 2) {
                tmp_s[s_count] = std.mem.readInt(i16, buf[pos .. pos + 2][0..2], .little);
                s_count += 1;
            }
            if (pos < n) carry = buf[pos];

            if (s_count > 0) {
                const slice = tmp_s[0..s_count];
                self.vu_milli.store(computeVuMilli(slice), .release);
                self.mu.lockUncancelable(self.io);
                // Cap single recording at 120 seconds (3.84 MB) to bound memory.
                if (self.samples.items.len + slice.len <= capture_sample_rate * 120) {
                    self.samples.appendSlice(self.gpa, slice) catch |err| {
                        log.warn("voice capture append failed: {t}", .{err});
                        self.mu.unlock(self.io);
                        break;
                    };
                }
                const total = self.samples.items.len;
                self.mu.unlock(self.io);
                self.sample_count.store(total, .release);
            }
        }
        self.vu_milli.store(0, .release);
    }
};

/// Snapshot of the continuous microphone's adaptive VAD & ring-buffer cursor.
pub const VadSnapshot = struct {
    in_speech: bool = false,
    utt_start_sample: u64 = 0,
    last_voice_sample: u64 = 0,
    total_samples: u64 = 0,
    speech_ms: u64 = 0,
    silence_ms: u64 = 0,
    vu_milli: u32 = 0,
};

/// Pure-Zig adaptive RMS VAD + fixed 30 s ring buffer (zero steady-state allocations).
/// Drives both hands-free semantic EOU (`preset=eou`) and full-duplex barge-in (`preset=barge_in`).
pub const ContinuousRing = struct {
    /// Fixed ring-buffer capacity in 16 kHz PCM16 samples (`30 s` = `960 KiB`).
    pub const ring_cap: usize = capture_sample_rate * 30;
    /// Leading pre-roll kept before speech onset so opening syllables are never clipped (`240 ms`).
    pub const pre_roll_samples: u64 = capture_sample_rate * 240 / 1000;

    ring: []i16,
    total_samples: u64 = 0,
    hpf_prev_x: f32 = 0.0,
    hpf_prev_y: f32 = 0.0,
    lpf_prev_y: f32 = 0.0,
    noise_floor: f32 = 0.0025,
    voiced_run_samples: u64 = 0,
    in_speech: bool = false,
    utt_start_sample: u64 = 0,
    speech_onset_sample: u64 = 0,
    last_voice_sample: u64 = 0,
    last_vu_milli: u32 = 0,

    /// Allocates the fixed 30 s ring buffer once.
    pub fn init(gpa: Allocator) Allocator.Error!ContinuousRing {
        const ring = try gpa.alloc(i16, ring_cap);
        @memset(ring, 0);
        return .{ .ring = ring };
    }

    /// Releases the fixed ring buffer.
    pub fn deinit(self: *ContinuousRing, gpa: Allocator) void {
        gpa.free(self.ring);
        self.* = undefined;
    }

    /// Pushes one captured PCM16 frame (typically 20 ms = 320 samples) with zero allocations.
    pub fn pushFrame(self: *ContinuousRing, samples: []const i16) void {
        if (samples.len == 0) return;

        // Voice-band bandpass (1-pole DC/rumble HPF + 1-pole ~3.8 kHz LPF) + ZCR anti-click guard (`tau#10`).
        var sum_sq: f64 = 0.0;
        var zero_crossings: usize = 0;
        var prev_sign = self.lpf_prev_y >= 0.0;
        for (samples) |s| {
            const idx: usize = @intCast(self.total_samples % ring_cap);
            self.ring[idx] = s;
            self.total_samples += 1;

            const x = @as(f32, @floatFromInt(s)) / 32768.0;
            const hp = x - self.hpf_prev_x + 0.992 * self.hpf_prev_y;
            self.hpf_prev_x = x;
            self.hpf_prev_y = hp;
            const bp = self.lpf_prev_y + 0.60 * (hp - self.lpf_prev_y);
            self.lpf_prev_y = bp;

            const cur_sign = bp >= 0.0;
            if (cur_sign != prev_sign) zero_crossings += 1;
            prev_sign = cur_sign;
            sum_sq += @as(f64, bp) * @as(f64, bp);
        }
        const rms: f32 = @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(samples.len))));
        const zcr: f32 = @as(f32, @floatFromInt(zero_crossings)) / @as(f32, @floatFromInt(samples.len));
        const boosted = @min(1.0, @sqrt(@as(f64, rms) * 3.0));
        self.last_vu_milli = @intFromFloat(@round(boosted * 1000.0));

        const enter_thresh: f32 = @max(0.0045, self.noise_floor * 2.6);
        const stay_thresh: f32 = enter_thresh * 0.60;

        if (!self.in_speech) {
            // Reject high-frequency hiss / keyboard clacks (`zcr > 0.60`) at speech onset
            // while keeping normal speech & fricatives responsive.
            if (rms >= enter_thresh and zcr <= 0.60) {
                self.voiced_run_samples += samples.len;
                self.last_voice_sample = self.total_samples;
                // Require >= 60 ms of voiced energy to reject keyboard clicks / plosives.
                if (self.voiced_run_samples >= capture_sample_rate * 60 / 1000) {
                    self.in_speech = true;
                    self.speech_onset_sample = self.total_samples -| self.voiced_run_samples;
                    self.utt_start_sample = self.speech_onset_sample -| pre_roll_samples;
                }
            } else {
                self.voiced_run_samples = 0;
                if (rms < enter_thresh) {
                    self.noise_floor = std.math.clamp(self.noise_floor * 0.96 + rms * 0.04, 0.0015, 0.025);
                }
            }
        } else {
            if (rms >= stay_thresh) {
                self.last_voice_sample = self.total_samples;
            }
            // Bound a single hands-free utterance to 28 s (inside our 30 s ring).
            const max_utt: u64 = capture_sample_rate * 28;
            if (self.total_samples -| self.utt_start_sample > max_utt) {
                self.utt_start_sample = self.total_samples - max_utt;
            }
        }
    }

    /// Returns a point-in-time VAD cursor snapshot.
    pub fn snapshot(self: *const ContinuousRing) VadSnapshot {
        const speech_samps = if (self.in_speech) self.total_samples -| self.speech_onset_sample else 0;
        const sil_samps = if (self.in_speech) self.total_samples -| self.last_voice_sample else 0;
        return .{
            .in_speech = self.in_speech,
            .utt_start_sample = self.utt_start_sample,
            .last_voice_sample = self.last_voice_sample,
            .total_samples = self.total_samples,
            .speech_ms = speech_samps * 1000 / capture_sample_rate,
            .silence_ms = sil_samps * 1000 / capture_sample_rate,
            .vu_milli = self.last_vu_milli,
        };
    }

    /// Clears the active utterance cursor (e.g., after submitting or ignoring a backchannel).
    pub fn resetUtterance(self: *ContinuousRing) void {
        self.in_speech = false;
        self.voiced_run_samples = 0;
        self.utt_start_sample = self.total_samples;
        self.speech_onset_sample = self.total_samples;
        self.last_voice_sample = self.total_samples;
    }

    /// Copies monotonic range `[start..end]` (clamped to live ring history) into a newly allocated slice.
    pub fn copyRangeAlloc(self: *const ContinuousRing, gpa: Allocator, start_sample: u64, end_sample: u64) Allocator.Error![]i16 {
        const oldest = self.total_samples -| ring_cap;
        const clamped_end = @min(end_sample, self.total_samples);
        const clamped_start = @min(@max(start_sample, oldest), clamped_end);
        const count: usize = @intCast(clamped_end - clamped_start);
        const out = try gpa.alloc(i16, count);
        if (count == 0) return out;
        const start_idx: usize = @intCast(clamped_start % ring_cap);
        const first_len = @min(count, ring_cap - start_idx);
        @memcpy(out[0..first_len], self.ring[start_idx .. start_idx + first_len]);
        if (count > first_len) {
            @memcpy(out[first_len..], self.ring[0 .. count - first_len]);
        }
        return out;
    }
};

/// Background full-duplex microphone monitor backed by `pw-cat --record` (`parec`/`rec` fallback)
/// and a fixed 30 s `ContinuousRing` buffer for hands-free EOU & smart barge-in.
pub const ContinuousMic = struct {
    gpa: Allocator,
    io: std.Io,
    child: std.process.Child,
    stop_flag: std.atomic.Value(bool) = .init(false),
    paused_flag: std.atomic.Value(bool) = .init(false),
    vu_milli: std.atomic.Value(u32) = .init(0),
    mu: std.Io.Mutex = .init,
    ring: ContinuousRing,
    thread: ?std.Thread = null,

    /// Starts continuous background microphone capture.
    pub fn start(gpa: Allocator, io: std.Io) AudioError!*ContinuousMic {
        const mic = try gpa.create(ContinuousMic);
        errdefer gpa.destroy(mic);

        var ring = try ContinuousRing.init(gpa);
        errdefer ring.deinit(gpa);

        const child = spawnCapture(io) catch return error.SpawnFailed;
        mic.* = .{
            .gpa = gpa,
            .io = io,
            .child = child,
            .ring = ring,
        };
        mic.thread = std.Thread.spawn(.{}, readerMain, .{mic}) catch {
            mic.child.kill(io);
            mic.ring.deinit(gpa);
            return error.SpawnFailed;
        };
        return mic;
    }

    /// Stops capture cleanly and frees all resources.
    pub fn stop(self: *ContinuousMic) void {
        const gpa = self.gpa;
        self.stop_flag.store(true, .release);
        terminateChild(self.io, &self.child);
        if (self.thread) |t| t.join();
        self.thread = null;
        self.ring.deinit(gpa);
        gpa.destroy(self);
    }

    /// Pauses or resumes VAD accumulation (e.g., while manual PTT `[SPACE]` owns the mic).
    pub fn setPaused(self: *ContinuousMic, paused: bool) void {
        self.paused_flag.store(paused, .release);
        if (paused) self.resetUtterance();
    }

    /// Returns the live `[0..1000]` VU reading without locking.
    pub fn vuMilli(self: *const ContinuousMic) u32 {
        return self.vu_milli.load(.acquire);
    }

    /// Returns a consistent snapshot of the VAD cursor and utterance timing.
    pub fn snapshot(self: *ContinuousMic) VadSnapshot {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.ring.snapshot();
    }

    /// Clears the current utterance state (after submitting or ignoring a backchannel).
    pub fn resetUtterance(self: *ContinuousMic) void {
        self.mu.lockUncancelable(self.io);
        self.ring.resetUtterance();
        self.mu.unlock(self.io);
    }

    /// Extracts up to the last `max_ms` of the active utterance as raw PCM16 WAV (preserving trailing
    /// silence — required by Jev `eou` and `barge_in` decision models!).
    pub fn extractTailDecisionWav(self: *ContinuousMic, gpa: Allocator, max_ms: u64) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        if (!self.ring.in_speech) {
            self.mu.unlock(self.io);
            return null;
        }
        const end_s = self.ring.total_samples;
        const max_s = max_ms * capture_sample_rate / 1000;
        const start_s = @max(self.ring.utt_start_sample, end_s -| max_s);
        const pcm = self.ring.copyRangeAlloc(gpa, start_s, end_s) catch |err| {
            self.mu.unlock(self.io);
            return err;
        };
        self.mu.unlock(self.io);
        defer gpa.free(pcm);
        if (pcm.len < 320) return null;
        return try encodePcm16Wav(gpa, pcm, capture_sample_rate);
    }

    /// Extracts and DSP-processes the full active utterance into a `RecordedClip` ready for STT,
    /// then resets the utterance cursor.
    pub fn takeUtteranceClip(self: *ContinuousMic, gpa: Allocator) Allocator.Error!?RecordedClip {
        self.mu.lockUncancelable(self.io);
        if (!self.ring.in_speech) {
            self.mu.unlock(self.io);
            return null;
        }
        const start_s = self.ring.utt_start_sample;
        const end_s = self.ring.total_samples;
        const pcm = self.ring.copyRangeAlloc(gpa, start_s, end_s) catch |err| {
            self.mu.unlock(self.io);
            return err;
        };
        self.ring.resetUtterance();
        self.mu.unlock(self.io);
        defer gpa.free(pcm);

        const dur_ms: u64 = @as(u64, pcm.len) * 1000 / capture_sample_rate;
        const processed = try processVoicePcm(gpa, pcm);
        defer gpa.free(processed.samples);
        const wav = try encodePcm16Wav(gpa, processed.samples, capture_sample_rate);
        return .{
            .wav = wav,
            .duration_ms = dur_ms,
            .has_speech = processed.has_speech,
        };
    }

    fn readerMain(self: *ContinuousMic) void {
        const stdout = self.child.stdout orelse return;
        var buf: [640]u8 = undefined; // 20 ms @ 16 kHz s16le
        var carry: ?u8 = null;
        var tmp_s: [321]i16 = undefined;

        while (!self.stop_flag.load(.acquire)) {
            const n = readFd(stdout.handle, &buf) orelse break;
            if (n == 0) break;

            var s_count: usize = 0;
            var pos: usize = 0;
            if (carry) |lo| {
                tmp_s[s_count] = std.mem.readInt(i16, &.{ lo, buf[0] }, .little);
                s_count += 1;
                pos = 1;
                carry = null;
            }
            while (pos + 1 < n) : (pos += 2) {
                tmp_s[s_count] = std.mem.readInt(i16, buf[pos .. pos + 2][0..2], .little);
                s_count += 1;
            }
            if (pos < n) carry = buf[pos];

            if (s_count > 0 and !self.paused_flag.load(.acquire)) {
                const slice = tmp_s[0..s_count];
                self.mu.lockUncancelable(self.io);
                self.ring.pushFrame(slice);
                const vu = self.ring.last_vu_milli;
                self.mu.unlock(self.io);
                self.vu_milli.store(vu, .release);
            }
        }
        self.vu_milli.store(0, .release);
    }
};

/// Streaming PCM16 24 kHz mono audio player backed by `pw-cat --playback` (or `pacat`).
pub const Player = struct {
    io: std.Io,
    child: std.process.Child,
    closed_stdin: bool = false,
    aborted: bool = false,
    first_write_ns: ?i96 = null,
    bytes_written: std.atomic.Value(u64) = .init(0),

    /// Spawns a low-latency streaming playback sink (`24 kHz` mono s16le).
    pub fn start(io: std.Io) AudioError!Player {
        const child = spawnPlayback(io) catch return error.SpawnFailed;
        return .{ .io = io, .child = child };
    }

    /// Streams raw `s16le` PCM bytes directly into PipeWire playback.
    pub fn writeBytes(self: *Player, bytes: []const u8) AudioError!void {
        if (self.aborted or self.closed_stdin or bytes.len == 0) return;
        const stdin = self.child.stdin orelse return error.WriteFailed;
        if (self.first_write_ns == null) {
            self.first_write_ns = nowNs(self.io);
        }
        var off: usize = 0;
        while (off < bytes.len) {
            const n = writeFd(stdin.handle, bytes[off..]) orelse return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            off += n;
        }
        _ = self.bytes_written.fetchAdd(@intCast(bytes.len), .acq_rel);
    }

    /// Total duration of audio written into the playback stream in milliseconds.
    pub fn writtenMs(self: *const Player) u64 {
        const bytes = self.bytes_written.load(.acquire);
        const samples = bytes / 2;
        return samples * 1000 / playback_sample_rate;
    }

    /// Estimated milliseconds of audio actually heard by the user (elapsed wall
    /// time since first audio minus PipeWire buffer latency, clamped to written).
    pub fn playedMs(self: *const Player) u64 {
        const start_ns = self.first_write_ns orelse return 0;
        const now = nowNs(self.io);
        const elapsed_ms: u64 = if (now > start_ns) @intCast(@divTrunc(now - start_ns, std.time.ns_per_ms)) else 0;
        const heard = if (elapsed_ms > playback_latency_ms) elapsed_ms - playback_latency_ms else 0;
        return @min(heard, self.writtenMs());
    }

    /// Immediately terminates playback (`< 5 ms` barge-in cut) without draining.
    pub fn abort(self: *Player) void {
        if (self.aborted) return;
        self.aborted = true;
        if (!self.closed_stdin) {
            if (self.child.stdin) |f| f.close(self.io);
            self.child.stdin = null;
            self.closed_stdin = true;
        }
        self.child.kill(self.io);
    }

    /// Closes stdin cleanly and waits for PipeWire to drain the remaining buffer.
    pub fn finish(self: *Player) void {
        if (self.aborted) return;
        if (!self.closed_stdin) {
            if (self.child.stdin) |f| f.close(self.io);
            self.child.stdin = null;
            self.closed_stdin = true;
        }
        _ = self.child.wait(self.io) catch |err| {
            log.warn("voice player wait failed: {t}", .{err});
        };
    }
};

fn spawnCapture(io: std.Io) std.process.SpawnError!std.process.Child {
    if (comptime builtin.os.tag == .macos) {
        return std.process.spawn(io, .{
            .argv = &.{
                "rec", "-q",             "--buffer", "1024",
                "-t",  "raw",            "-r",       "16000",
                "-c",  "1",              "-b",       "16",
                "-e",  "signed-integer", "-L",       "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch std.process.spawn(io, .{
            .argv = &.{
                "sox",   "-q", "--buffer",       "1024",
                "-d",    "-t", "raw",            "-r",
                "16000", "-c", "1",              "-b",
                "16",    "-e", "signed-integer", "-L",
                "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch std.process.spawn(io, .{
            .argv = &.{
                "ffmpeg",   "-loglevel",    "quiet",
                "-f",       "avfoundation", "-i",
                ":default", "-ar",          "16000",
                "-ac",      "1",            "-f",
                "s16le",    "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
    }
    return std.process.spawn(io, .{
        .argv = &.{
            "pw-cat",    "--record", "--raw",
            "--rate",    "16000",    "--channels",
            "1",         "--format", "s16",
            "--latency", "20ms",     "-",
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch std.process.spawn(io, .{
        .argv = &.{
            "parec",          "--raw",
            "--rate=16000",   "--channels=1",
            "--format=s16le", "--latency-msec=20",
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

fn spawnPlayback(io: std.Io) std.process.SpawnError!std.process.Child {
    if (comptime builtin.os.tag == .macos) {
        return std.process.spawn(io, .{
            .argv = &.{
                "play", "-q",             "--buffer", "1024",
                "-t",   "raw",            "-r",       "24000",
                "-c",   "1",              "-b",       "16",
                "-e",   "signed-integer", "-L",       "-",
            },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch std.process.spawn(io, .{
            .argv = &.{
                "sox", "-q",             "--buffer", "1024",
                "-t",  "raw",            "-r",       "24000",
                "-c",  "1",              "-b",       "16",
                "-e",  "signed-integer", "-L",       "-",
                "-d",
            },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }
    return std.process.spawn(io, .{
        .argv = &.{
            "pw-cat",    "--playback", "--raw",
            "--rate",    "24000",      "--channels",
            "1",         "--format",   "s16",
            "--latency", "20ms",       "-",
        },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch std.process.spawn(io, .{
        .argv = &.{
            "pacat",             "--playback",
            "--raw",             "--rate=24000",
            "--channels=1",      "--format=s16le",
            "--latency-msec=20",
        },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

fn terminateChild(io: std.Io, child: *std.process.Child) void {
    child.kill(io);
}

fn readFd(fd: std.posix.fd_t, buf: []u8) ?usize {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        while (true) {
            const rc = std.posix.system.read(fd, buf.ptr, buf.len);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            return @intCast(rc);
        }
    }
    return null;
}

fn writeFd(fd: std.posix.fd_t, buf: []const u8) ?usize {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        while (true) {
            const rc = std.posix.system.write(fd, buf.ptr, buf.len);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            return @intCast(rc);
        }
    }
    return null;
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

/// Computes a smoothed `[0..1000]` VU meter reading from a block of s16 samples.
pub fn computeVuMilli(samples: []const i16) u32 {
    if (samples.len == 0) return 0;
    var sum_sq: f64 = 0.0;
    for (samples) |s| {
        const f = @as(f64, @floatFromInt(s)) / 32768.0;
        sum_sq += f * f;
    }
    const rms = @sqrt(sum_sq / @as(f64, @floatFromInt(samples.len)));
    // Mild log-like boost so normal voice (~0.05..0.25 RMS) fills the bar nicely.
    const boosted = @min(1.0, @sqrt(rms * 3.0));
    return @intFromFloat(@round(boosted * 1000.0));
}

/// Processed PCM samples returned by `processVoicePcm`.
pub const ProcessedPcm = struct {
    samples: []i16,
    has_speech: bool,
};

/// Applies DC offset removal, leading/trailing silence trimming (keeping 120 ms
/// margins), and gentle peak normalization (`-1.5 dBFS`, max gain `6x`) so STT
/// receives crisp, consistent audio without heavy DSP dependencies.
pub fn processVoicePcm(gpa: Allocator, raw: []const i16) Allocator.Error!ProcessedPcm {
    if (raw.len == 0) {
        return .{ .samples = try gpa.alloc(i16, 0), .has_speech = false };
    }

    // 1. Compute DC mean and remove DC offset in float32.
    var sum: f64 = 0.0;
    for (raw) |s| sum += @floatFromInt(s);
    const mean: f32 = @floatCast(sum / @as(f64, @floatFromInt(raw.len)));

    const fbuf = try gpa.alloc(f32, raw.len);
    defer gpa.free(fbuf);
    var global_peak: f32 = 0.0;
    for (raw, 0..) |s, i| {
        const v = (@as(f32, @floatFromInt(s)) - mean) / 32768.0;
        fbuf[i] = v;
        global_peak = @max(global_peak, @abs(v));
    }

    // Noise floor gate: anything below -46 dBFS peak (~0.005) is pure silence.
    const speech_thresh: f32 = 0.0035;
    const frame_len: usize = 320; // 20 ms
    const pad_samples: usize = 1920; // 120 ms margin
    var first_active: ?usize = null;
    var last_active: usize = 0;

    var pos: usize = 0;
    while (pos < fbuf.len) : (pos += frame_len) {
        const end = @min(pos + frame_len, fbuf.len);
        var sum_sq: f32 = 0.0;
        for (fbuf[pos..end]) |v| sum_sq += v * v;
        const rms = @sqrt(sum_sq / @as(f32, @floatFromInt(end - pos)));
        if (rms >= speech_thresh) {
            if (first_active == null) first_active = pos;
            last_active = end;
        }
    }

    if (first_active == null or global_peak < 0.005) {
        return .{ .samples = try gpa.alloc(i16, 0), .has_speech = false };
    }

    const trim_start = if (first_active.? > pad_samples) first_active.? - pad_samples else 0;
    const trim_end = @min(fbuf.len, last_active + pad_samples);
    const trimmed = fbuf[trim_start..trim_end];

    var trim_peak: f32 = 0.0;
    for (trimmed) |v| trim_peak = @max(trim_peak, @abs(v));
    const target_peak: f32 = 0.84; // ~ -1.5 dBFS
    const gain: f32 = if (trim_peak > 1.0e-4) @min(6.0, target_peak / trim_peak) else 1.0;

    const out = try gpa.alloc(i16, trimmed.len);
    for (trimmed, 0..) |v, i| {
        const clamped = std.math.clamp(v * gain, -1.0, 1.0);
        const scaled: i32 = @intFromFloat(@round(clamped * 32767.0));
        out[i] = @intCast(std.math.clamp(scaled, -32768, 32767));
    }
    return .{ .samples = out, .has_speech = true };
}

/// Encodes mono PCM16 samples into a standard 44-byte-header RIFF WAV buffer.
pub fn encodePcm16Wav(gpa: Allocator, samples: []const i16, sample_rate: u32) Allocator.Error![]u8 {
    const data_bytes: u32 = @intCast(samples.len * 2);
    const total_len: usize = 44 + data_bytes;
    const out = try gpa.alloc(u8, total_len);

    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_bytes, .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little); // PCM fmt chunk size
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM linear
    std.mem.writeInt(u16, out[22..24], 1, .little); // mono
    std.mem.writeInt(u32, out[24..28], sample_rate, .little);
    std.mem.writeInt(u32, out[28..32], sample_rate * 2, .little); // byte rate
    std.mem.writeInt(u16, out[32..34], 2, .little); // block align
    std.mem.writeInt(u16, out[34..36], 16, .little); // bits per sample
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_bytes, .little);

    var off: usize = 44;
    for (samples) |s| {
        std.mem.writeInt(i16, out[off .. off + 2][0..2], s, .little);
        off += 2;
    }
    return out;
}

test "encodePcm16Wav writes valid 44-byte RIFF header and samples" {
    const gpa = std.testing.allocator;
    const pcm = [_]i16{ 0, 16384, -16384, 32767 };
    const wav = try encodePcm16Wav(gpa, &pcm, 16_000);
    defer gpa.free(wav);

    try std.testing.expectEqual(@as(usize, 44 + 8), wav.len);
    try std.testing.expectEqualStrings("RIFF", wav[0..4]);
    try std.testing.expectEqualStrings("WAVE", wav[8..12]);
    try std.testing.expectEqualStrings("data", wav[36..40]);
    try std.testing.expectEqual(@as(u32, 16_000), std.mem.readInt(u32, wav[24..28], .little));
    try std.testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, wav[40..44], .little));
    try std.testing.expectEqual(@as(i16, -16384), std.mem.readInt(i16, wav[48..50], .little));
}

test "processVoicePcm rejects pure silence and trims/normalizes speech" {
    const gpa = std.testing.allocator;
    const silent: [3200]i16 = @splat(5);
    const s_res = try processVoicePcm(gpa, &silent);
    defer gpa.free(s_res.samples);
    try std.testing.expect(!s_res.has_speech);
    try std.testing.expectEqual(@as(usize, 0), s_res.samples.len);

    // 1 second silence + 0.2s quiet tone + 1 second silence
    const clip = try gpa.alloc(i16, 16_000 + 3200 + 16_000);
    defer gpa.free(clip);
    @memset(clip, 100); // constant DC offset
    for (0..3200) |i| {
        clip[16_000 + i] = if (i % 2 == 0) 3100 else -2900;
    }
    const p_res = try processVoicePcm(gpa, clip);
    defer gpa.free(p_res.samples);
    try std.testing.expect(p_res.has_speech);
    // Trimmed significantly shorter than original 35,200 samples.
    try std.testing.expect(p_res.samples.len < 10_000);
    // Peak boosted by the capped 6x gain (`3000 * 6 = 18000`).
    var peak: i32 = 0;
    for (p_res.samples) |s| peak = @max(peak, if (s < 0) -@as(i32, s) else @as(i32, s));
    try std.testing.expect(peak >= 17_000 and peak <= 19_000);
}

test "ContinuousRing detects speech onset with pre-roll, tracks silence, and copies wrap-around range" {
    const gpa = std.testing.allocator;
    var ring = try ContinuousRing.init(gpa);
    defer ring.deinit(gpa);

    var quiet: [320]i16 = @splat(50); // constant DC offset (filtered by HPF)
    var high_freq_hiss: [320]i16 = undefined;
    for (&high_freq_hiss, 0..) |*s, i| s.* = if (i % 2 == 0) 4000 else -4000; // 8 kHz Nyquist hiss/click
    var voiced: [320]i16 = undefined;
    for (&voiced, 0..) |*s, i| s.* = if ((i / 16) % 2 == 0) 4000 else -4000; // 500 Hz voice-band square wave

    // 500 ms quiet -> stays idle
    for (0..25) |_| ring.pushFrame(&quiet);
    try std.testing.expect(!ring.snapshot().in_speech);

    // 200 ms high-frequency Nyquist hiss/click -> rejected by voice-band ZCR guard (`tau#10`)
    for (0..10) |_| ring.pushFrame(&high_freq_hiss);
    try std.testing.expect(!ring.snapshot().in_speech);

    // 200 ms voiced -> triggers speech with 240 ms pre-roll
    for (0..10) |_| ring.pushFrame(&voiced);
    const snap1 = ring.snapshot();
    try std.testing.expect(snap1.in_speech);
    try std.testing.expectEqual(@as(u64, 0), snap1.silence_ms);
    try std.testing.expect(snap1.speech_ms >= 180);
    try std.testing.expect(snap1.utt_start_sample < 35 * 320); // includes pre-roll!

    // 400 ms trailing silence -> silence_ms tracks pause (1-frame IIR ring-down = 380..400 ms)
    for (0..20) |_| ring.pushFrame(&quiet);
    const snap2 = ring.snapshot();
    try std.testing.expect(snap2.in_speech);
    try std.testing.expect(snap2.silence_ms >= 380 and snap2.silence_ms <= 400);

    const extracted = try ring.copyRangeAlloc(gpa, snap2.utt_start_sample, snap2.total_samples);
    defer gpa.free(extracted);
    try std.testing.expectEqual(@as(usize, @intCast(snap2.total_samples - snap2.utt_start_sample)), extracted.len);

    ring.resetUtterance();
    try std.testing.expect(!ring.snapshot().in_speech);
}
