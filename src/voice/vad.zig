//! Pure-Zig adaptive RMS VAD, 30 s continuous ring buffer, and bounded push-to-talk
//! PCM accumulator (zero steady-state allocations on incoming mic frames, `#76`).

const std = @import("std");
const dsp = @import("dsp.zig");

const Allocator = std.mem.Allocator;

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
    pub const ring_cap: usize = dsp.capture_sample_rate * 30;
    /// Leading pre-roll kept before speech onset so opening syllables are never clipped (`240 ms`).
    pub const pre_roll_samples: u64 = dsp.capture_sample_rate * 240 / 1000;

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
                if (self.voiced_run_samples >= dsp.capture_sample_rate * 60 / 1000) {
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
            const max_utt: u64 = dsp.capture_sample_rate * 28;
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
            .speech_ms = speech_samps * 1000 / dsp.capture_sample_rate,
            .silence_ms = sil_samps * 1000 / dsp.capture_sample_rate,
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

    /// Extracts up to the last `max_ms` of the active utterance as raw PCM16 WAV (preserving trailing
    /// silence — required by Jev `eou` and `barge_in` decision models).
    pub fn extractTailDecisionWav(self: *const ContinuousRing, gpa: Allocator, max_ms: u64) Allocator.Error!?[]u8 {
        if (!self.in_speech) return null;
        const end_s = self.total_samples;
        const max_s = max_ms * dsp.capture_sample_rate / 1000;
        const start_s = @max(self.utt_start_sample, end_s -| max_s);
        const pcm = try self.copyRangeAlloc(gpa, start_s, end_s);
        defer gpa.free(pcm);
        if (pcm.len < 320) return null;
        return try dsp.encodePcm16Wav(gpa, pcm, dsp.capture_sample_rate);
    }

    /// Extracts and DSP-processes the full active utterance into a `RecordedClip` ready for STT,
    /// then resets the utterance cursor.
    pub fn takeUtteranceClip(self: *ContinuousRing, gpa: Allocator) Allocator.Error!?dsp.RecordedClip {
        if (!self.in_speech) return null;
        const start_s = self.utt_start_sample;
        const end_s = self.total_samples;
        const pcm = try self.copyRangeAlloc(gpa, start_s, end_s);
        self.resetUtterance();
        defer gpa.free(pcm);

        const dur_ms: u64 = @as(u64, pcm.len) * 1000 / dsp.capture_sample_rate;
        const processed = try dsp.processVoicePcm(gpa, pcm);
        defer gpa.free(processed.samples);
        const wav = try dsp.encodePcm16Wav(gpa, processed.samples, dsp.capture_sample_rate);
        return .{
            .wav = wav,
            .duration_ms = dur_ms,
            .has_speech = processed.has_speech,
        };
    }
};

/// Bounded push-to-talk PCM16 accumulator (capped at 120 s = 3.84 MB).
pub const PttBuffer = struct {
    /// Maximum samples kept in a single push-to-talk recording (`120 s`).
    pub const max_samples: usize = dsp.capture_sample_rate * 120;

    samples: std.ArrayList(i16) = .empty,
    last_vu_milli: u32 = 0,

    /// Releases accumulated samples.
    pub fn deinit(self: *PttBuffer, gpa: Allocator) void {
        self.samples.deinit(gpa);
    }

    /// Clears accumulated samples while retaining capacity across turns.
    pub fn reset(self: *PttBuffer) void {
        self.samples.clearRetainingCapacity();
        self.last_vu_milli = 0;
    }

    /// Appends one PCM16 frame while respecting the 120 s memory cap.
    pub fn pushFrame(self: *PttBuffer, gpa: Allocator, frame: []const i16) Allocator.Error!void {
        if (frame.len == 0) return;
        self.last_vu_milli = dsp.computeVuMilli(frame);
        if (self.samples.items.len + frame.len <= max_samples) {
            try self.samples.appendSlice(gpa, frame);
        }
    }

    /// Returns elapsed captured audio duration in milliseconds.
    pub fn durationMs(self: *const PttBuffer) u64 {
        return @as(u64, self.samples.items.len) * 1000 / dsp.capture_sample_rate;
    }

    /// DSP-processes and encodes the accumulated PTT samples into a `RecordedClip`, then resets.
    pub fn finishClip(self: *PttBuffer, gpa: Allocator) Allocator.Error!dsp.RecordedClip {
        const dur_ms = self.durationMs();
        const processed = try dsp.processVoicePcm(gpa, self.samples.items);
        defer gpa.free(processed.samples);
        self.reset();
        const wav = try dsp.encodePcm16Wav(gpa, processed.samples, dsp.capture_sample_rate);
        return .{
            .wav = wav,
            .duration_ms = dur_ms,
            .has_speech = processed.has_speech,
        };
    }
};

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
