//! Pure offline voice DSP & RIFF WAV encoding shared across `tau-assistant`
//! and `tau daemon` WebSocket voice (`#76`, `#77`):
//! VU metering, DC-offset removal, silence trimming, peak normalization, and PCM16 WAV framing.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Capture sample rate expected by Cohere Transcribe 2.0 Nano STT (`16 kHz` mono s16le).
pub const capture_sample_rate: u32 = 16_000;
/// Playback sample rate emitted by VoXtream3 + Mimi TTS (`24 kHz` mono s16le).
pub const playback_sample_rate: u32 = 24_000;

/// Result of finishing a voice capture segment.
pub const RecordedClip = struct {
    /// Complete PCM16 mono 16 kHz RIFF WAV bytes ready for STT.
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

/// Returns current monotonic `awake` clock timestamp in nanoseconds.
pub fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

/// Returns elapsed milliseconds since `start_ns` (clamped at 0).
pub fn elapsedMs(io: std.Io, start_ns: i96) u64 {
    const now = nowNs(io);
    return if (now > start_ns) @intCast(@divTrunc(now - start_ns, std.time.ns_per_ms)) else 0;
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

/// Decodes raw little-endian s16le bytes into `out` samples (carrying any trailing odd byte).
pub fn decodePcm16Le(bytes: []const u8, carry: *?u8, out: []i16) usize {
    if (bytes.len == 0 or out.len == 0) return 0;
    var s_count: usize = 0;
    var pos: usize = 0;
    if (carry.*) |lo| {
        out[s_count] = std.mem.readInt(i16, &.{ lo, bytes[0] }, .little);
        s_count += 1;
        pos = 1;
        carry.* = null;
    }
    while (pos + 1 < bytes.len and s_count < out.len) : (pos += 2) {
        out[s_count] = std.mem.readInt(i16, bytes[pos .. pos + 2][0..2], .little);
        s_count += 1;
    }
    if (pos < bytes.len) carry.* = bytes[pos];
    return s_count;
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
