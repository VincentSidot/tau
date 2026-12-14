//! Zero-C-dependency PipeWire (`pw-cat`) / PulseAudio (`parec`/`pacat`) streaming
//! audio capture, playback, lightweight voice DSP, and RIFF WAV encoding for `tau voice`.
//!
//! Keeps `tau` as a pure static ELF (`abi = .none`, zero libc) while achieving
//! `< 20 ms` capture latency, `80 ms` gapless streaming PCM playback, and `< 5 ms`
//! barge-in cut via immediate child termination.

const std = @import("std");
const builtin = @import("builtin");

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
                        std.log.warn("voice capture append failed: {t}", .{err});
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
            std.log.warn("voice player wait failed: {t}", .{err});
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

    // Noise floor gate: anything below -44 dBFS peak (~0.006) is pure silence.
    const speech_thresh: f32 = 0.008;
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

    if (first_active == null or global_peak < 0.01) {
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
