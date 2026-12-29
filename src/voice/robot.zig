//! Post-TTS robotic voice audio effect on mono 24 kHz PCM16 (`#126`).
//!
//! Pure DSP with zero heap allocations in the hot audio path:
//! 1. Feedback comb filter: `wet[n] = x[n] + 0.45 * wet[n - 98]` (~4.1 ms at 24 kHz).
//! 2. LFO-modulated doubler: `dbl[n] = x(n - (13 + 1.2 * sin(2*pi*0.6*t)) ms)` with linear interpolation.
//! 3. Mix: `y = 0.55*x + 0.45*wet + 0.30*dbl`.
//! 4. Cascaded EQ at 24 kHz: 2nd-order Butterworth HPF @ 130 Hz, RBJ peak +3 dB @ 2800 Hz (Q = 0.9),
//!    2nd-order Butterworth LPF @ 8500 Hz.
//! 5. Fixed makeup gain (0.88) + C1-smooth soft limiter keeping peak strictly under 0.95.
//!
//! Streaming state is preserved across arbitrarily sized blocks and flushed with a
//! 40 ms (960-sample) tail at end of answer, or cleared immediately on cut/new answer.

const std = @import("std");
const dsp = @import("dsp.zig");

/// Selectable post-TTS audio effect (`#126`).
pub const VoiceEffect = enum {
    none,
    robot,

    /// Parses a wire effect name; unknown values map to `.none` (never an error).
    pub fn parse(raw: []const u8) VoiceEffect {
        if (std.ascii.eqlIgnoreCase(raw, "robot")) return .robot;
        return .none;
    }

    /// Canonical wire string returned in `ready` frames and accepted by `start`.
    pub fn wireName(self: VoiceEffect) []const u8 {
        return @tagName(self);
    }
};

/// Metadata for one selectable voice effect returned by `GET /voices` (`#126`).
pub const EffectEntry = struct {
    id: []const u8,
    label: []const u8,
};

/// Canonical voice effects catalog exposed by `GET /voices` (`#126`).
pub const effects_catalog = [_]EffectEntry{
    .{ .id = "robot", .label = "Robotic" },
};

/// Sample rate of the TTS playback audio pipeline (24 kHz mono).
pub const sample_rate_hz: f64 = @floatFromInt(dsp.playback_sample_rate);
/// Tail duration flushed at the end of a spoken answer (~40 ms = 960 samples at 24 kHz).
pub const tail_samples: usize = 960;
/// Byte length of the 40 ms mono PCM16 tail (`960 * 2 = 1920` bytes).
pub const tail_bytes: usize = tail_samples * 2;

const comb_delay: usize = 98;
const comb_feedback: f64 = 0.45;
const dbl_buf_len: usize = 512;
const dbl_buf_mask: usize = dbl_buf_len - 1;
const dbl_base_ms: f64 = 13.0;
const dbl_depth_ms: f64 = 1.2;
const dbl_lfo_hz: f64 = 0.6;

const mix_dry: f64 = 0.55;
const mix_wet: f64 = 0.45;
const mix_dbl: f64 = 0.30;

/// Fixed loudness-matching gain measured across speech bands + voiced formants,
/// paired with a C1-smooth soft limiter strictly below `0.95` peak.
const fixed_gain: f64 = 0.88;
const limiter_knee: f64 = 0.80;
const limiter_ceiling: f64 = 0.95;
const limiter_headroom: f64 = limiter_ceiling - limiter_knee;

const BiquadCoeffs = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,

    fn highpassButterworth(fs: f64, fc: f64) BiquadCoeffs {
        const w0 = 2.0 * std.math.pi * fc / fs;
        const cw = @cos(w0);
        const sw = @sin(w0);
        const q = @sqrt(0.5);
        const alpha = sw / (2.0 * q);
        const a0 = 1.0 + alpha;
        return .{
            .b0 = ((1.0 + cw) * 0.5) / a0,
            .b1 = -(1.0 + cw) / a0,
            .b2 = ((1.0 + cw) * 0.5) / a0,
            .a1 = (-2.0 * cw) / a0,
            .a2 = (1.0 - alpha) / a0,
        };
    }

    fn lowpassButterworth(fs: f64, fc: f64) BiquadCoeffs {
        const w0 = 2.0 * std.math.pi * fc / fs;
        const cw = @cos(w0);
        const sw = @sin(w0);
        const q = @sqrt(0.5);
        const alpha = sw / (2.0 * q);
        const a0 = 1.0 + alpha;
        return .{
            .b0 = ((1.0 - cw) * 0.5) / a0,
            .b1 = (1.0 - cw) / a0,
            .b2 = ((1.0 - cw) * 0.5) / a0,
            .a1 = (-2.0 * cw) / a0,
            .a2 = (1.0 - alpha) / a0,
        };
    }

    fn peakingRbj(fs: f64, fc: f64, q: f64, gain_db: f64) BiquadCoeffs {
        const a_amp = std.math.pow(f64, 10.0, gain_db / 40.0);
        const w0 = 2.0 * std.math.pi * fc / fs;
        const cw = @cos(w0);
        const sw = @sin(w0);
        const alpha = sw / (2.0 * q);
        const a0 = 1.0 + alpha / a_amp;
        return .{
            .b0 = (1.0 + alpha * a_amp) / a0,
            .b1 = (-2.0 * cw) / a0,
            .b2 = (1.0 - alpha * a_amp) / a0,
            .a1 = (-2.0 * cw) / a0,
            .a2 = (1.0 - alpha / a_amp) / a0,
        };
    }
};

const BiquadState = struct {
    z1: f64 = 0.0,
    z2: f64 = 0.0,

    inline fn process(self: *BiquadState, c: BiquadCoeffs, x: f64) f64 {
        const y = c.b0 * x + self.z1;
        self.z1 = c.b1 * x - c.a1 * y + self.z2;
        self.z2 = c.b2 * x - c.a2 * y;
        return y;
    }

    fn reset(self: *BiquadState) void {
        self.z1 = 0.0;
        self.z2 = 0.0;
    }
};

const hpf_coeffs = BiquadCoeffs.highpassButterworth(sample_rate_hz, 130.0);
const peak_coeffs = BiquadCoeffs.peakingRbj(sample_rate_hz, 2800.0, 0.9, 3.0);
const lpf_coeffs = BiquadCoeffs.lowpassButterworth(sample_rate_hz, 8500.0);

/// Stateful streaming robotic voice DSP processor on mono 24 kHz PCM16 (`#126`).
pub const RobotFilter = struct {
    comb_buf: [comb_delay]f64 = @splat(0.0),
    comb_idx: usize = 0,
    dbl_buf: [dbl_buf_len]f64 = @splat(0.0),
    dbl_write: usize = 0,
    sample_idx: u64 = 0,
    hpf: BiquadState = .{},
    peak: BiquadState = .{},
    lpf: BiquadState = .{},
    carry: ?u8 = null,

    /// Clears all delay lines, biquad filter memory, oscillator phase, and byte carry.
    pub fn reset(self: *RobotFilter) void {
        @memset(&self.comb_buf, 0.0);
        self.comb_idx = 0;
        @memset(&self.dbl_buf, 0.0);
        self.dbl_write = 0;
        self.sample_idx = 0;
        self.hpf.reset();
        self.peak.reset();
        self.lpf.reset();
        self.carry = null;
    }

    /// Processes a single normalized `[-1, 1]` mono 24 kHz sample.
    pub fn processSample(self: *RobotFilter, x: f64) f64 {
        // 1. Feedback comb filter: wet[n] = x[n] + 0.45 * wet[n - 98]
        const prev_wet = self.comb_buf[self.comb_idx];
        const wet = x + comb_feedback * prev_wet;
        self.comb_buf[self.comb_idx] = wet;
        self.comb_idx += 1;
        if (self.comb_idx == comb_delay) self.comb_idx = 0;

        // 2. Modulated doubler: x read late by (13 + 1.2 * sin(2*pi*0.6*t)) ms
        const cycles = @mod(@as(f64, @floatFromInt(self.sample_idx)) * (dbl_lfo_hz / sample_rate_hz), 1.0);
        const lfo = @sin(2.0 * std.math.pi * cycles);
        const delay_samples = (dbl_base_ms + dbl_depth_ms * lfo) * (sample_rate_hz / 1000.0);
        const d0: usize = @intFromFloat(@floor(delay_samples));
        const frac = delay_samples - @as(f64, @floatFromInt(d0));

        self.dbl_buf[self.dbl_write] = x;
        const s0 = self.dbl_buf[(self.dbl_write -% d0) & dbl_buf_mask];
        const s1 = self.dbl_buf[(self.dbl_write -% (d0 + 1)) & dbl_buf_mask];
        self.dbl_write = (self.dbl_write + 1) & dbl_buf_mask;
        self.sample_idx +%= 1;

        const dbl = s0 * (1.0 - frac) + s1 * frac;

        // 3. Mix
        var y = mix_dry * x + mix_wet * wet + mix_dbl * dbl;

        // 4. Cascaded EQ: HPF 130 Hz -> Peak +3 dB @ 2800 Hz (Q 0.9) -> LPF 8500 Hz
        y = self.hpf.process(hpf_coeffs, y);
        y = self.peak.process(peak_coeffs, y);
        y = self.lpf.process(lpf_coeffs, y);

        // 5. Fixed makeup gain + C1-smooth soft limiter strictly below 0.95
        return softLimit(y * fixed_gain);
    }

    /// Processes mono 24 kHz `i16` samples (supports in-place `in.ptr == out.ptr`).
    pub fn processPcm16(self: *RobotFilter, in: []const i16, out: []i16) void {
        std.debug.assert(out.len >= in.len);
        for (in, 0..) |s, i| {
            const x = @as(f64, @floatFromInt(s)) / 32768.0;
            out[i] = floatToI16(self.processSample(x));
        }
    }

    /// Processes raw little-endian s16le bytes into `out_bytes`, carrying any trailing odd byte.
    /// `out_bytes.len` must be at least `in_bytes.len + 1`. Returns number of bytes written.
    pub fn processPcm16LeBytes(self: *RobotFilter, in_bytes: []const u8, out_bytes: []u8) usize {
        if (in_bytes.len == 0) return 0;
        var pos: usize = 0;
        var out_off: usize = 0;

        if (self.carry) |lo| {
            if (out_off + 2 <= out_bytes.len) {
                const sample = std.mem.readInt(i16, &.{ lo, in_bytes[0] }, .little);
                const y = floatToI16(self.processSample(@as(f64, @floatFromInt(sample)) / 32768.0));
                std.mem.writeInt(i16, out_bytes[out_off .. out_off + 2][0..2], y, .little);
                out_off += 2;
                pos = 1;
                self.carry = null;
            }
        }

        while (pos + 1 < in_bytes.len and out_off + 2 <= out_bytes.len) : (pos += 2) {
            const sample = std.mem.readInt(i16, in_bytes[pos .. pos + 2][0..2], .little);
            const y = floatToI16(self.processSample(@as(f64, @floatFromInt(sample)) / 32768.0));
            std.mem.writeInt(i16, out_bytes[out_off .. out_off + 2][0..2], y, .little);
            out_off += 2;
        }
        if (pos < in_bytes.len) self.carry = in_bytes[pos];
        return out_off;
    }

    /// Emits `out.len` tail samples (feeding zero input) so the comb & doubler decay cleanly.
    pub fn flushTailPcm16(self: *RobotFilter, out: []i16) void {
        for (out) |*dst| {
            dst.* = floatToI16(self.processSample(0.0));
        }
    }

    /// Emits the trailing comb/doubler tail as raw s16le bytes (`out_bytes.len / 2` samples).
    pub fn flushTailPcm16LeBytes(self: *RobotFilter, out_bytes: []u8) usize {
        const n_samples = out_bytes.len / 2;
        var off: usize = 0;
        for (0..n_samples) |_| {
            const y = floatToI16(self.processSample(0.0));
            std.mem.writeInt(i16, out_bytes[off .. off + 2][0..2], y, .little);
            off += 2;
        }
        self.carry = null;
        return off;
    }
};

/// Thread-safe streaming audio-effect pipeline owned by `VoiceSession` (`#126`).
///
/// Preserves DSP state smoothly across chunks of one answer, switches cleanly at
/// sentence boundaries when `effect` changes mid-conversation, emits the 40 ms
/// comb tail at end of answer, and clears all state on cut or new answer.
pub const AudioEffectPipeline = struct {
    mu: std.Io.Mutex = .init,
    fx: RobotFilter = .{},
    active: VoiceEffect = .none,
    emitted: bool = false,
    tail_flushed: bool = false,

    /// Clears all DSP state and latches `eff` for a fresh answer or after an interruption.
    pub fn reset(self: *AudioEffectPipeline, io: std.Io, eff: VoiceEffect) void {
        self.mu.lockUncancelable(io);
        self.fx.reset();
        self.active = eff;
        self.emitted = false;
        self.tail_flushed = false;
        self.mu.unlock(io);
    }

    /// Applies an effect change at a sentence boundary without disturbing state if unchanged.
    pub fn syncForSentence(self: *AudioEffectPipeline, io: std.Io, desired: VoiceEffect) void {
        self.mu.lockUncancelable(io);
        if (desired != self.active) {
            self.fx.reset();
            self.active = desired;
            self.emitted = false;
            self.tail_flushed = false;
        }
        self.mu.unlock(io);
    }

    /// Processes `raw_bytes` (or passes them through untouched when `.none`), adds the emitted
    /// byte count to `written_bytes`, and forwards to `onPcmFn` without holding `mu` during I/O.
    pub fn emitPcm(
        self: *AudioEffectPipeline,
        io: std.Io,
        raw_bytes: []const u8,
        written_bytes: *std.atomic.Value(u64),
        sink_ctx: *anyopaque,
        onPcmFn: *const fn (ctx: *anyopaque, pcm_bytes: []const u8) bool,
    ) bool {
        if (raw_bytes.len == 0) return true;
        self.mu.lockUncancelable(io);
        const eff = self.active;
        self.mu.unlock(io);

        if (eff == .none) {
            _ = written_bytes.fetchAdd(@intCast(raw_bytes.len), .acq_rel);
            return onPcmFn(sink_ctx, raw_bytes);
        }

        var out_buf: [4096]u8 = undefined;
        var pos: usize = 0;
        while (pos < raw_bytes.len) {
            const chunk_len = @min(raw_bytes.len - pos, out_buf.len - 2);
            self.mu.lockUncancelable(io);
            if (self.active != .robot) {
                self.mu.unlock(io);
                return true;
            }
            const out_len = self.fx.processPcm16LeBytes(raw_bytes[pos .. pos + chunk_len], &out_buf);
            if (out_len > 0) {
                self.emitted = true;
                self.tail_flushed = false;
            }
            self.mu.unlock(io);
            pos += chunk_len;

            if (out_len > 0) {
                _ = written_bytes.fetchAdd(@intCast(out_len), .acq_rel);
                if (!onPcmFn(sink_ctx, out_buf[0..out_len])) return false;
            }
        }
        return true;
    }

    /// Emits the 40 ms comb/doubler tail at the end of a robotic answer and resets the filter.
    pub fn flushTail(
        self: *AudioEffectPipeline,
        io: std.Io,
        written_bytes: *std.atomic.Value(u64),
        sink_ctx: *anyopaque,
        onPcmFn: *const fn (ctx: *anyopaque, pcm_bytes: []const u8) bool,
    ) void {
        var tail_buf: [tail_bytes]u8 = undefined;
        var out_len: usize = 0;
        self.mu.lockUncancelable(io);
        if (self.active == .robot and self.emitted and !self.tail_flushed) {
            out_len = self.fx.flushTailPcm16LeBytes(&tail_buf);
            self.tail_flushed = true;
            self.emitted = false;
            self.fx.reset();
        }
        self.mu.unlock(io);

        if (out_len > 0) {
            _ = written_bytes.fetchAdd(@intCast(out_len), .acq_rel);
            _ = onPcmFn(sink_ctx, tail_buf[0..out_len]);
        }
    }
};

fn softLimit(s: f64) f64 {
    const a = @abs(s);
    if (a <= limiter_knee) return s;
    const compressed = limiter_knee + limiter_headroom * std.math.tanh((a - limiter_knee) / limiter_headroom);
    return if (s < 0.0) -compressed else compressed;
}

fn floatToI16(y: f64) i16 {
    const clamped = std.math.clamp(y, -1.0, 1.0);
    const scaled: i32 = @intFromFloat(@round(clamped * 32767.0));
    return @intCast(std.math.clamp(scaled, -32768, 32767));
}

test "#126: VoiceEffect parses robot, none, and unknown values without error" {
    try std.testing.expectEqual(VoiceEffect.robot, VoiceEffect.parse("robot"));
    try std.testing.expectEqual(VoiceEffect.robot, VoiceEffect.parse("ROBOT"));
    try std.testing.expectEqual(VoiceEffect.none, VoiceEffect.parse("none"));
    try std.testing.expectEqual(VoiceEffect.none, VoiceEffect.parse(""));
    try std.testing.expectEqual(VoiceEffect.none, VoiceEffect.parse("helium"));
    try std.testing.expectEqualStrings("robot", VoiceEffect.robot.wireName());
    try std.testing.expectEqualStrings("none", VoiceEffect.none.wireName());
}

test "#126: RobotFilter produces identical samples regardless of block size (1, 7, 480, 4096) and odd byte splits" {
    const gpa = std.testing.allocator;
    const total_samples: usize = 6000;
    const input = try gpa.alloc(i16, total_samples);
    defer gpa.free(input);

    // Rich speech-like multi-harmonic waveform with varying amplitude.
    for (0..total_samples) |i| {
        const t = @as(f64, @floatFromInt(i)) / sample_rate_hz;
        const sig = 0.35 * @sin(2.0 * std.math.pi * 220.0 * t) +
            0.25 * @sin(2.0 * std.math.pi * 880.0 * t) +
            0.20 * @sin(2.0 * std.math.pi * 2600.0 * t);
        input[i] = floatToI16(sig);
    }

    // Reference: single whole block + 40 ms tail.
    const ref_out = try gpa.alloc(i16, total_samples + tail_samples);
    defer gpa.free(ref_out);
    var ref_fx: RobotFilter = .{};
    ref_fx.processPcm16(input, ref_out[0..total_samples]);
    ref_fx.flushTailPcm16(ref_out[total_samples..]);

    // Check every requested block size produces bit-for-bit identical output + tail.
    const block_sizes = [_]usize{ 1, 7, 480, 4096 };
    const chunked_out = try gpa.alloc(i16, total_samples + tail_samples);
    defer gpa.free(chunked_out);
    for (block_sizes) |bs| {
        var fx: RobotFilter = .{};
        var pos: usize = 0;
        while (pos < total_samples) {
            const end = @min(total_samples, pos + bs);
            fx.processPcm16(input[pos..end], chunked_out[pos..end]);
            pos = end;
        }
        fx.flushTailPcm16(chunked_out[total_samples..]);
        try std.testing.expectEqualSlices(i16, ref_out, chunked_out);
    }

    // Verify odd-byte splits via processPcm16LeBytes produce identical bytes.
    const raw_in = std.mem.sliceAsBytes(input);
    const ref_bytes = std.mem.sliceAsBytes(ref_out);
    var byte_out: std.ArrayList(u8) = .empty;
    defer byte_out.deinit(gpa);
    var bfx: RobotFilter = .{};
    var tmp: [32]u8 = undefined;
    var bpos: usize = 0;
    const odd_steps = [_]usize{ 1, 3, 5, 7, 13, 19 };
    var step_i: usize = 0;
    while (bpos < raw_in.len) {
        const step = odd_steps[step_i % odd_steps.len];
        step_i += 1;
        const bend = @min(raw_in.len, bpos + step);
        const n = bfx.processPcm16LeBytes(raw_in[bpos..bend], &tmp);
        try byte_out.appendSlice(gpa, tmp[0..n]);
        bpos = bend;
    }
    var tail_buf: [tail_bytes]u8 = undefined;
    const tn = bfx.flushTailPcm16LeBytes(&tail_buf);
    try byte_out.appendSlice(gpa, tail_buf[0..tn]);
    try std.testing.expectEqualSlices(u8, ref_bytes, byte_out.items);
}

test "#126: RobotFilter keeps peak strictly under 0.95, emits comb tail, and reset leaves zero state" {
    var fx: RobotFilter = .{};

    // Hot full-scale burst to test soft limiter ceiling (< 0.95) and non-zero tail.
    var max_abs: f64 = 0.0;
    var buf: [2400]i16 = undefined;
    for (0..buf.len) |i| {
        const t = @as(f64, @floatFromInt(i)) / sample_rate_hz;
        buf[i] = floatToI16(0.99 * @sin(2.0 * std.math.pi * 1000.0 * t));
    }
    var out: [2400]i16 = undefined;
    fx.processPcm16(&buf, &out);
    for (out) |s| {
        max_abs = @max(max_abs, @abs(@as(f64, @floatFromInt(s)) / 32768.0));
    }
    try std.testing.expect(max_abs > 0.50);
    try std.testing.expect(max_abs < 0.95);

    // Tail contains audible decaying comb/doubler energy, decaying toward zero by end of 40 ms.
    var tail: [tail_samples]i16 = undefined;
    fx.flushTailPcm16(&tail);
    var head_energy: f64 = 0.0;
    var end_energy: f64 = 0.0;
    for (tail[0..240]) |s| {
        const v = @as(f64, @floatFromInt(s)) / 32768.0;
        head_energy += v * v;
    }
    for (tail[tail_samples - 120 ..]) |s| {
        const v = @as(f64, @floatFromInt(s)) / 32768.0;
        end_energy += v * v;
    }
    try std.testing.expect(head_energy > 0.01);
    try std.testing.expect(end_energy < head_energy * 0.05);

    // Cut mid-sentence: reset leaves zero residue in a fresh silent answer.
    fx.processPcm16(&buf, &out);
    fx.reset();
    var zeros: [480]i16 = @splat(0);
    var after_reset: [480]i16 = undefined;
    fx.processPcm16(&zeros, &after_reset);
    for (after_reset) |s| {
        try std.testing.expectEqual(@as(i16, 0), s);
    }
}
