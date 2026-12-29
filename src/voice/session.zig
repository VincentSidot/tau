//! Host-agnostic voice conversation state machine (`VoiceSession`, `#76`, `#77`).
//!
//! Owns the full voice lifecycle without knowing anything about terminals,
//! PipeWire, HTTP sockets, or WebSockets:
//! - States: `idle`, `listening`, `transcribing`, `thinking`, `speaking`.
//! - Continuous VAD (`ContinuousRing`) + push-to-talk PCM buffer (`PttBuffer`).
//! - Semantic EOU & smart barge-in (`hands_free.zig`).
//! - STT + mood cue gating, LLM turn streaming, `[style]` tag filtering,
//!   word-level clause batching (`WordFeeder`), live streaming TTS + chunked
//!   `TtsQueue` fallback, exact `HeardMapper`, and per-turn timing logs.

const std = @import("std");
const dsp = @import("dsp.zig");
const vad_mod = @import("vad.zig");
const splitter = @import("splitter.zig");
const tts_queue = @import("tts_queue.zig");
const backend_mod = @import("backend.zig");
const hands_free_mod = @import("hands_free.zig");
const turn_mod = @import("turn.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Shared voice conversation controller reusable across `tau-assistant` and `tau daemon`.
pub const VoiceSession = struct {
    gpa: Allocator,
    io: std.Io,
    backend: backend_mod.Backend,
    sink: backend_mod.HostSink,
    detach_on_disconnect: bool,
    manual_tick: bool,

    mu: std.Io.Mutex = .init,
    state: backend_mod.State = .idle,
    voice_buf: [32]u8 = @splat(0),
    voice_len: usize = 0,
    lang_buf: [16]u8 = @splat(0),
    lang_len: usize = 0,
    thinking_buf: [16]u8 = @splat(0),
    thinking_len: usize = 0,
    approvals_buf: [16]u8 = @splat(0),
    approvals_len: usize = 0,
    speed: f32 = 1.0,
    hf_recording: bool = false,
    eou_holding: bool = false,
    turn_stream_done: bool = true,
    is_replaying: bool = false,
    active_assistant_text: std.ArrayList(u8) = .empty,
    active_cut_emitted: bool = false,
    heard_mapper: splitter.HeardMapper = .{},
    /// Preserved interrupted turn state so a post-cut `played` position refines `heard_bytes` (`#77`).
    last_cut_text: []u8 = &.{},
    last_cut_mapper: splitter.HeardMapper = .{},
    last_cut_heard_bytes: ?usize = null,
    awaiting_post_cut_played: bool = false,
    active_metrics: backend_mod.TurnMetrics = .{},

    vad_mu: std.Io.Mutex = .init,
    ring: vad_mod.ContinuousRing,
    ptt_buf: vad_mod.PttBuffer = .{},
    vu_milli: std.atomic.Value(u32) = .init(0),
    ptt_dur_ms: std.atomic.Value(u64) = .init(0),

    quit_flag: std.atomic.Value(bool) = .init(false),
    hands_free: std.atomic.Value(bool) = .init(false),
    mic_muted: std.atomic.Value(bool) = .init(false),
    ptt_active: std.atomic.Value(bool) = .init(false),
    epoch: std.atomic.Value(u64) = .init(1),
    turn_cancel: std.atomic.Value(bool) = .init(false),
    speech_cancel: std.atomic.Value(bool) = .init(false),
    transport_detached: std.atomic.Value(bool) = .init(false),
    speech_written_bytes: std.atomic.Value(u64) = .init(0),
    client_played_ms: std.atomic.Value(u64) = .init(0),

    tts_mu: std.Io.Mutex = .init,
    tts_cond: std.Io.Condition = .init,
    tts_q: tts_queue.TtsQueue = .{},
    tts_stream_mu: std.Io.Mutex = .init,
    active_tts_stream: ?backend_mod.TtsStream = null,

    turn_spawn_mu: std.Io.Mutex = .init,
    turn_thread: ?std.Thread = null,
    tts_thread: ?std.Thread = null,
    hands_free_thread: ?std.Thread = null,
    warm_thread: ?std.Thread = null,
    manual_tracker: hands_free_mod.HandsFreeTracker = .{},

    /// Allocates and initializes a `VoiceSession` (call `start()` to launch workers).
    pub fn init(
        gpa: Allocator,
        io: std.Io,
        cfg: backend_mod.Config,
        backend: backend_mod.Backend,
        sink: backend_mod.HostSink,
    ) Allocator.Error!VoiceSession {
        var ring = try vad_mod.ContinuousRing.init(gpa);
        errdefer ring.deinit(gpa);

        var sess: VoiceSession = .{
            .gpa = gpa,
            .io = io,
            .backend = backend,
            .sink = sink,
            .detach_on_disconnect = cfg.detach_on_disconnect,
            .manual_tick = cfg.manual_tick,
            .speed = std.math.clamp(cfg.speed, 0.5, 1.5),
            .ring = ring,
            .hands_free = .init(cfg.hands_free),
        };
        sess.copyFieldLocked(&sess.voice_buf, &sess.voice_len, cfg.voice);
        sess.copyFieldLocked(&sess.lang_buf, &sess.lang_len, cfg.lang);
        sess.copyFieldLocked(&sess.thinking_buf, &sess.thinking_len, cfg.thinking);
        sess.copyFieldLocked(&sess.approvals_buf, &sess.approvals_len, cfg.approvals);
        return sess;
    }

    /// Launches the background TTS worker and (unless `manual_tick`) the hands-free controller.
    pub fn start(self: *VoiceSession) error{ThreadSpawnFailed}!void {
        if (self.tts_thread == null) {
            self.tts_thread = std.Thread.spawn(.{}, ttsWorkerMain, .{self}) catch return error.ThreadSpawnFailed;
        }
        if (!self.manual_tick and self.hands_free_thread == null) {
            self.hands_free_thread = std.Thread.spawn(.{}, hands_free_mod.handsFreeWorkerMain, .{self}) catch return error.ThreadSpawnFailed;
        }
    }

    /// Stops all workers cleanly, aborts active speech, and releases owned memory.
    pub fn deinit(self: *VoiceSession) void {
        self.quit_flag.store(true, .release);
        self.hands_free.store(false, .release);
        _ = self.epoch.fetchAdd(1, .acq_rel);
        if (!self.transport_detached.load(.acquire)) {
            self.turn_cancel.store(true, .release);
        }
        self.speech_cancel.store(true, .release);
        self.abortActiveTtsStream();
        self.tts_mu.lockUncancelable(self.io);
        self.tts_cond.broadcast(self.io);
        self.tts_mu.unlock(self.io);

        if (self.hands_free_thread) |t| t.join();
        if (self.warm_thread) |t| t.join();
        if (self.turn_thread) |t| t.join();
        if (self.tts_thread) |t| t.join();

        self.tts_q.deinit(self.gpa);
        self.heard_mapper.deinit(self.gpa);
        self.last_cut_mapper.deinit(self.gpa);
        if (self.last_cut_text.len > 0) self.gpa.free(self.last_cut_text);
        self.active_assistant_text.deinit(self.gpa);
        self.ptt_buf.deinit(self.gpa);
        self.ring.deinit(self.gpa);
    }

    /// Detaches the client audio transport (e.g. WebSocket dropped mid-turn): stops
    /// speaking immediately while letting an in-flight detached turn complete as a written turn (`#77`).
    pub fn detachTransport(self: *VoiceSession) void {
        self.transport_detached.store(true, .release);
        self.speech_cancel.store(true, .release);
        self.hands_free.store(false, .release);
        self.abortActiveTtsStream();
        self.clearTtsQueue();
        self.tts_mu.lockUncancelable(self.io);
        self.tts_cond.broadcast(self.io);
        self.tts_mu.unlock(self.io);
    }

    /// Updates TTS voice name dynamically.
    pub fn setVoice(self: *VoiceSession, voice_name: []const u8) void {
        self.mu.lockUncancelable(self.io);
        self.copyFieldLocked(&self.voice_buf, &self.voice_len, voice_name);
        self.mu.unlock(self.io);
    }

    /// Updates STT/TTS language code dynamically.
    pub fn setLang(self: *VoiceSession, lang: []const u8) void {
        self.mu.lockUncancelable(self.io);
        self.copyFieldLocked(&self.lang_buf, &self.lang_len, lang);
        self.mu.unlock(self.io);
    }

    /// Updates TTS playback speed (`[0.5 .. 1.5]`).
    pub fn setSpeed(self: *VoiceSession, spd: f32) void {
        self.mu.lockUncancelable(self.io);
        self.speed = std.math.clamp(spd, 0.5, 1.5);
        self.mu.unlock(self.io);
    }

    /// Updates reasoning effort level (`"off"`, `"low"`, `"high"`, `"auto"`).
    pub fn setThinking(self: *VoiceSession, level: []const u8) void {
        self.mu.lockUncancelable(self.io);
        self.copyFieldLocked(&self.thinking_buf, &self.thinking_len, level);
        self.mu.unlock(self.io);
    }

    /// Updates tool approval mode (`"ask"` or `"deny"`).
    pub fn setApprovals(self: *VoiceSession, mode: []const u8) void {
        self.mu.lockUncancelable(self.io);
        self.copyFieldLocked(&self.approvals_buf, &self.approvals_len, mode);
        self.mu.unlock(self.io);
    }

    /// Enables or disables hands-free semantic EOU + smart barge-in.
    pub fn setHandsFree(self: *VoiceSession, on: bool) void {
        self.hands_free.store(on, .release);
        if (!on) {
            self.resetVadUtterance();
            var to_idle = false;
            self.mu.lockUncancelable(self.io);
            if (self.hf_recording) {
                self.hf_recording = false;
                self.eou_holding = false;
                if (self.state == .listening and !self.ptt_active.load(.acquire)) {
                    self.state = .idle;
                    to_idle = true;
                }
            }
            self.mu.unlock(self.io);
            if (to_idle) self.emitEvent(.{ .state = .idle });
        }
    }

    /// Mutes or unmutes microphone frame processing.
    pub fn setMuted(self: *VoiceSession, muted: bool) void {
        self.mic_muted.store(muted, .release);
        if (muted) {
            self.resetVadUtterance();
            var to_idle = false;
            self.mu.lockUncancelable(self.io);
            if (self.hf_recording) {
                self.hf_recording = false;
                self.eou_holding = false;
                if (self.state == .listening and !self.ptt_active.load(.acquire)) {
                    self.state = .idle;
                    to_idle = true;
                }
            }
            self.mu.unlock(self.io);
            if (to_idle) self.emitEvent(.{ .state = .idle });
        }
    }

    /// Returns the current lifecycle state.
    pub fn currentState(self: *VoiceSession) backend_mod.State {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.state;
    }

    /// Returns live VU meter reading in `[0..1000]`.
    pub fn vuMilli(self: *const VoiceSession) u32 {
        return self.vu_milli.load(.acquire);
    }

    /// Returns current listening/recording duration in milliseconds.
    pub fn listeningMs(self: *VoiceSession) u64 {
        if (self.ptt_active.load(.acquire)) return self.ptt_dur_ms.load(.acquire);
        return self.snapshotVad().speech_ms;
    }

    /// Feeds one 16 kHz mono PCM16 microphone frame (typically 20 ms = 320 samples).
    /// Zero steady-state heap allocations in hands-free mode; never written to disk or logs.
    pub fn pushMicPcm(self: *VoiceSession, samples: []const i16) void {
        if (samples.len == 0 or self.mic_muted.load(.acquire)) return;
        if (self.ptt_active.load(.acquire)) {
            self.vad_mu.lockUncancelable(self.io);
            self.ptt_buf.pushFrame(self.gpa, samples) catch |err| {
                log.warn("voice ptt frame append failed: {t}", .{err});
            };
            const vu = self.ptt_buf.last_vu_milli;
            const dur = self.ptt_buf.durationMs();
            self.vad_mu.unlock(self.io);
            self.vu_milli.store(vu, .release);
            self.ptt_dur_ms.store(dur, .release);
            return;
        }
        if (self.hands_free.load(.acquire)) {
            self.vad_mu.lockUncancelable(self.io);
            self.ring.pushFrame(samples);
            const vu = self.ring.last_vu_milli;
            self.vad_mu.unlock(self.io);
            self.vu_milli.store(vu, .release);
        }
    }

    /// Runs one deterministic hands-free EOU / smart barge-in step (for `manual_tick` tests).
    pub fn tickHandsFree(self: *VoiceSession) void {
        hands_free_mod.tickHandsFree(self, &self.manual_tracker);
    }

    /// Starts or stops push-to-talk capture (`talk: true|false`).
    /// Push-to-talk never queries Jev `eou` (`#77`).
    pub fn setPtt(self: *VoiceSession, on: bool) void {
        if (on) {
            if (self.ptt_active.swap(true, .acq_rel)) return;
            self.resetVadUtterance();

            self.mu.lockUncancelable(self.io);
            const busy = self.state == .speaking or self.state == .thinking or self.state == .transcribing;
            self.hf_recording = false;
            self.eou_holding = false;
            self.mu.unlock(self.io);
            if (busy) self.interruptActive();

            self.vad_mu.lockUncancelable(self.io);
            self.ptt_buf.reset();
            self.vad_mu.unlock(self.io);
            self.ptt_dur_ms.store(0, .release);

            self.setStateAndEmit(.listening);
        } else {
            if (!self.ptt_active.swap(false, .acq_rel)) return;
            self.vu_milli.store(0, .release);
            self.ptt_dur_ms.store(0, .release);

            self.vad_mu.lockUncancelable(self.io);
            var clip = self.ptt_buf.finishClip(self.gpa) catch {
                self.vad_mu.unlock(self.io);
                self.setStateAndEmit(.idle);
                self.emitEvent(.{ .@"error" = .{ .code = "oom", .message = "capture out of memory" } });
                return;
            };
            self.vad_mu.unlock(self.io);

            if (!clip.has_speech or clip.duration_ms < 150) {
                clip.deinit(self.gpa);
                self.setStateAndEmit(.idle);
                return;
            }
            self.launchTurnWorker(clip, null, null, null, 0);
        }
    }

    /// Updates playback position reported by host (`{"type":"played","ms":...}`), and
    /// refines `heard_bytes` on the store if a cut just occurred (`#77`).
    pub fn setPlayedMs(self: *VoiceSession, ms: u64) void {
        self.client_played_ms.store(ms, .release);

        var refine_hb: ?usize = null;
        self.mu.lockUncancelable(self.io);
        if (self.awaiting_post_cut_played and self.last_cut_text.len > 0) {
            const hb = self.last_cut_mapper.heardBytesAt(self.last_cut_text, ms);
            self.awaiting_post_cut_played = false;
            self.last_cut_heard_bytes = hb;
            refine_hb = hb;
        }
        self.mu.unlock(self.io);

        if (refine_hb) |hb| {
            self.backend.recordHeardFn(self.backend.ctx, self.gpa, hb);
        }
    }

    /// Returns `true` when the session is completely quiet (`.idle`, not PTT/VAD speaking,
    /// no active turn or queued TTS audio), safe for announcing a finished background task (`#90`).
    pub fn isIdleForAnnounce(self: *VoiceSession) bool {
        if (self.quit_flag.load(.acquire) or self.transport_detached.load(.acquire)) return false;
        if (self.ptt_active.load(.acquire)) return false;
        const vad = self.snapshotVad();
        if (vad.in_speech or vad.speech_ms > 0) return false;
        self.tts_mu.lockUncancelable(self.io);
        const q_empty = self.tts_q.isEmpty();
        self.tts_mu.unlock(self.io);
        if (!q_empty) return false;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.state == .idle and self.turn_stream_done and !self.hf_recording and !self.eou_holding;
    }

    /// Stops speaking / active turn / listening immediately and returns to `.idle` (`{"type":"stop"}`).
    pub fn stop(self: *VoiceSession) void {
        if (self.ptt_active.swap(false, .acq_rel)) {
            self.vad_mu.lockUncancelable(self.io);
            self.ptt_buf.reset();
            self.vad_mu.unlock(self.io);
            self.ptt_dur_ms.store(0, .release);
        }
        self.resetVadUtterance();
        self.interruptActive();
        self.mu.lockUncancelable(self.io);
        self.hf_recording = false;
        self.eou_holding = false;
        const changed = self.state != .idle;
        self.state = .idle;
        self.mu.unlock(self.io);
        if (changed) self.emitEvent(.{ .state = .idle });
    }

    /// Interrupts active TTS + LLM turn, emits `.cut`, cancels backend turn, and records `heard_bytes`.
    pub fn interruptActive(self: *VoiceSession) void {
        self.interruptActiveOpts(true, false);
    }

    /// Interrupts any active answer without appending a `.heard` node (used before `replay`, `#90`).
    pub fn interruptActiveNoHeard(self: *VoiceSession) void {
        self.interruptActiveOpts(false, true);
    }

    fn interruptActiveOpts(self: *VoiceSession, allow_record_heard: bool, reset_state_to_idle: bool) void {
        _ = self.epoch.fetchAdd(1, .acq_rel);
        self.turn_cancel.store(true, .release);
        self.speech_cancel.store(true, .release);
        self.abortActiveTtsStream();
        self.clearTtsQueue();

        const played_ms = self.currentPlayedMs();
        var heard_opt: ?usize = null;
        var should_emit_cut = false;
        var was_replaying = false;

        self.mu.lockUncancelable(self.io);
        was_replaying = self.is_replaying;
        self.is_replaying = false;
        const was_busy = self.state == .speaking or self.state == .thinking or self.state == .transcribing;
        if (self.active_assistant_text.items.len > 0 and !self.active_cut_emitted) {
            const hb = self.heard_mapper.heardBytesAt(self.active_assistant_text.items, played_ms);
            self.active_cut_emitted = true;
            if (allow_record_heard and !was_replaying and hb < self.active_assistant_text.items.len) {
                heard_opt = hb;
            }
            if (allow_record_heard and !was_replaying) {
                if (self.last_cut_text.len > 0) {
                    self.gpa.free(self.last_cut_text);
                    self.last_cut_text = &.{};
                }
                self.last_cut_mapper.deinit(self.gpa);
                self.last_cut_mapper = .{};
                if (self.gpa.dupe(u8, self.active_assistant_text.items)) |dup_txt| {
                    if (self.heard_mapper.cloneAlloc(self.gpa)) |cloned| {
                        self.last_cut_text = dup_txt;
                        self.last_cut_mapper = cloned;
                        self.last_cut_heard_bytes = hb;
                        self.awaiting_post_cut_played = true;
                    } else |err| {
                        log.warn("voice cut mapper clone failed: {t}", .{err});
                        self.gpa.free(dup_txt);
                    }
                } else |err| {
                    log.warn("voice cut text dupe failed: {t}", .{err});
                }
            }
            should_emit_cut = true;
        } else if (was_busy) {
            should_emit_cut = true;
        }
        if (reset_state_to_idle and was_busy) {
            self.state = .idle;
        }
        self.turn_stream_done = true;
        self.mu.unlock(self.io);

        if (should_emit_cut) {
            self.emitEvent(.{ .cut = .{ .heard_bytes = heard_opt, .played_ms = played_ms } });
        }
        if (!was_replaying) {
            self.backend.cancelTurnFn(self.backend.ctx, self.gpa);
        }
        if (heard_opt) |hb| {
            self.backend.recordHeardFn(self.backend.ctx, self.gpa, hb);
        }
    }

    /// Runs model warmup asynchronously (or synchronously via `warmSync()`), emitting
    /// `.warming` if needed and `.ready` (or `.@"error"` with `"insufficient_memory"` on OOM).
    pub fn warmAsync(self: *VoiceSession) void {
        if (self.warm_thread) |t| {
            t.join();
            self.warm_thread = null;
        }
        self.warm_thread = std.Thread.spawn(.{}, warmWorkerMain, .{self}) catch null;
    }

    /// Runs model warmup synchronously on the caller's thread (used by WebSocket `start` handshake, `#77`, `#93`).
    pub fn warmSync(self: *VoiceSession) backend_mod.WarmStatus {
        const needs_warm = if (self.backend.needsWarmFn) |f| f(self.backend.ctx) else false;
        if (needs_warm) {
            self.emitEvent(.warming);
        }
        var vbuf: [32]u8 = undefined;
        var lbuf: [16]u8 = undefined;
        const vl = self.copyVoiceLang(&vbuf, &lbuf);
        var outcome: backend_mod.WarmOutcome = if (self.backend.warmFn) |wf|
            wf(self.backend.ctx, self.gpa, vl.voice, vl.lang)
        else
            .ready;
        defer outcome.deinit(self.gpa);

        switch (outcome) {
            .ready => self.emitEvent(.{ .ready = .{ .voice = vl.voice } }),
            .insufficient_memory => self.emitEvent(.{ .@"error" = .{
                .code = "insufficient_memory",
                .message = "not enough memory to load voice models",
            } }),
            .failed => |f| self.emitEvent(.{ .@"error" = .{
                .code = "voice_failed",
                .message = f.message orelse f.component.defaultMessage(),
                .component = f.component.wireName(),
            } }),
        }
        return std.meta.activeTag(outcome);
    }

    /// Submits a pre-known text prompt directly (used by `--bench-text` and async task wakeups).
    pub fn submitText(
        self: *VoiceSession,
        text: []const u8,
        source_opt: ?[]const u8,
        task_id_opt: ?[]const u8,
    ) void {
        const empty_wav = self.gpa.alloc(u8, 0) catch return;
        const text_dup = self.gpa.dupe(u8, text) catch {
            self.gpa.free(empty_wav);
            return;
        };
        const src_dup: ?[]u8 = if (source_opt) |s| self.gpa.dupe(u8, s) catch {
            self.gpa.free(text_dup);
            self.gpa.free(empty_wav);
            return;
        } else null;
        const tid_dup: ?[]u8 = if (task_id_opt) |t| self.gpa.dupe(u8, t) catch {
            if (src_dup) |s| self.gpa.free(s);
            self.gpa.free(text_dup);
            self.gpa.free(empty_wav);
            return;
        } else null;
        self.launchTurnWorker(.{
            .wav = empty_wav,
            .duration_ms = 0,
            .has_speech = true,
        }, text_dup, src_dup, tid_dup, 0);
    }

    /// Submits a pre-encoded 16 kHz RIFF WAV buffer directly (used by `--bench-wav`).
    pub fn submitWav(self: *VoiceSession, wav: []const u8, duration_ms: u64) void {
        const dup = self.gpa.dupe(u8, wav) catch return;
        self.launchTurnWorker(.{
            .wav = dup,
            .duration_ms = duration_ms,
            .has_speech = true,
        }, null, null, null, 0);
    }

    /// Replays `raw_text` via TTS without invoking the LLM or adding thread nodes,
    /// emitting the same `state`, `say`, `cut`, and `played` lifecycle as the first time (`#90`).
    pub fn replayText(self: *VoiceSession, raw_text: []const u8) void {
        if (raw_text.len == 0) return;
        self.interruptActiveNoHeard();
        const ep = self.epoch.fetchAdd(1, .acq_rel) + 1;
        self.turn_cancel.store(false, .release);
        self.speech_cancel.store(false, .release);
        self.speech_written_bytes.store(0, .release);
        self.client_played_ms.store(0, .release);

        const cleaned = splitter.cleanForSpeech(self.gpa, raw_text) catch return;
        if (cleaned.len == 0) {
            self.gpa.free(cleaned);
            return;
        }
        self.mu.lockUncancelable(self.io);
        self.active_assistant_text.clearRetainingCapacity();
        self.active_assistant_text.appendSlice(self.gpa, raw_text) catch |err| {
            log.warn("voice replay text copy failed: {t}", .{err});
        };
        self.active_cut_emitted = false;
        self.heard_mapper.reset();
        self.awaiting_post_cut_played = false;
        self.is_replaying = true;
        self.turn_stream_done = true;
        self.mu.unlock(self.io);
        self.setStateAndEmit(.speaking);
        self.enqueueTts(ep, .{
            .text = cleaned,
            .src_start = 0,
            .src_end = raw_text.len,
        }, dsp.nowNs(self.io), true);
    }

    /// Waits until any active turn thread and TTS queue finish draining and state is `.idle`.
    pub fn waitIdle(self: *VoiceSession, max_wait_ms: u64) void {
        const start_ns = dsp.nowNs(self.io);
        while (dsp.elapsedMs(self.io, start_ns) < max_wait_ms) {
            self.tts_mu.lockUncancelable(self.io);
            const q_empty = self.tts_q.isEmpty();
            self.tts_mu.unlock(self.io);
            self.mu.lockUncancelable(self.io);
            const idle = (self.state == .idle and self.turn_stream_done);
            self.mu.unlock(self.io);
            if (q_empty and idle) break;
            self.io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        self.turn_spawn_mu.lockUncancelable(self.io);
        const th = self.turn_thread;
        self.turn_thread = null;
        self.turn_spawn_mu.unlock(self.io);
        if (th) |t| t.join();
    }

    // ---- Internal helpers shared with `hands_free.zig` ------------------------

    /// Returns a point-in-time VAD snapshot from `ContinuousRing`.
    pub fn snapshotVad(self: *VoiceSession) vad_mod.VadSnapshot {
        self.vad_mu.lockUncancelable(self.io);
        defer self.vad_mu.unlock(self.io);
        return self.ring.snapshot();
    }

    /// Resets the continuous VAD utterance cursor.
    pub fn resetVadUtterance(self: *VoiceSession) void {
        self.vad_mu.lockUncancelable(self.io);
        self.ring.resetUtterance();
        self.vad_mu.unlock(self.io);
    }

    /// Extracts up to the last `max_ms` of the active utterance as WAV for Jev decisions.
    pub fn extractTailDecisionWav(self: *VoiceSession, max_ms: u64) Allocator.Error!?[]u8 {
        self.vad_mu.lockUncancelable(self.io);
        defer self.vad_mu.unlock(self.io);
        return self.ring.extractTailDecisionWav(self.gpa, max_ms);
    }

    /// Extracts and DSP-processes the full active utterance from `ContinuousRing`.
    pub fn takeUtteranceClip(self: *VoiceSession) Allocator.Error!?dsp.RecordedClip {
        self.vad_mu.lockUncancelable(self.io);
        defer self.vad_mu.unlock(self.io);
        return self.ring.takeUtteranceClip(self.gpa);
    }

    /// Transitions state to `to` only if currently `from`, emitting `.state` on change.
    pub fn transitionStateIf(self: *VoiceSession, from: backend_mod.State, to: backend_mod.State) void {
        var changed = false;
        self.mu.lockUncancelable(self.io);
        if (self.state == from and from != to) {
            self.state = to;
            changed = true;
        }
        self.mu.unlock(self.io);
        if (changed) self.emitEvent(.{ .state = to });
    }

    /// Emits a `VoiceEvent` to the host sink if transport is still attached.
    pub fn emitEvent(self: *VoiceSession, ev: backend_mod.VoiceEvent) void {
        if (self.transport_detached.load(.acquire)) return;
        self.sink.onEventFn(self.sink.ctx, ev);
    }

    /// Spawns a fresh turn worker thread for `clip` or `preset_text`.
    pub fn launchTurnWorker(
        self: *VoiceSession,
        clip: dsp.RecordedClip,
        preset_text: ?[]u8,
        source_opt: ?[]u8,
        task_id_opt: ?[]u8,
        eou_ms: u64,
    ) void {
        self.turn_spawn_mu.lockUncancelable(self.io);
        defer self.turn_spawn_mu.unlock(self.io);

        if (self.turn_thread) |t| {
            t.join();
            self.turn_thread = null;
        }

        const new_epoch = self.epoch.fetchAdd(1, .acq_rel) + 1;
        self.turn_cancel.store(false, .release);
        self.speech_cancel.store(false, .release);
        self.speech_written_bytes.store(0, .release);
        self.client_played_ms.store(0, .release);

        const next_state: backend_mod.State = if (preset_text != null) .thinking else .transcribing;
        self.mu.lockUncancelable(self.io);
        const state_changed = self.state != next_state;
        self.state = next_state;
        self.turn_stream_done = false;
        self.is_replaying = false;
        self.active_assistant_text.clearRetainingCapacity();
        self.active_cut_emitted = false;
        self.heard_mapper.reset();
        self.awaiting_post_cut_played = false;
        self.active_metrics = .{ .eou_ms = eou_ms };
        self.mu.unlock(self.io);
        if (state_changed) self.emitEvent(.{ .state = next_state });

        const ctx = self.gpa.create(turn_mod.TurnJobCtx) catch {
            var c = clip;
            c.deinit(self.gpa);
            if (preset_text) |pt| self.gpa.free(pt);
            if (source_opt) |s| self.gpa.free(s);
            if (task_id_opt) |t| self.gpa.free(t);
            self.setStateAndEmit(.idle);
            return;
        };
        ctx.* = .{
            .sess = self,
            .clip = clip,
            .preset_text = preset_text,
            .source = source_opt,
            .task_id = task_id_opt,
            .epoch = new_epoch,
            .eou_ms = eou_ms,
        };
        self.turn_thread = std.Thread.spawn(.{}, turn_mod.turnWorkerMain, .{ctx}) catch {
            ctx.deinit();
            self.setStateAndEmit(.idle);
            return;
        };
    }

    fn setStateAndEmit(self: *VoiceSession, next: backend_mod.State) void {
        self.mu.lockUncancelable(self.io);
        const changed = self.state != next;
        self.state = next;
        self.mu.unlock(self.io);
        if (changed) self.emitEvent(.{ .state = next });
    }

    /// Updates state to `next` if `epoch` still matches `ep`, emitting `.state` on change.
    pub fn setStateIfEpoch(self: *VoiceSession, ep: u64, next: backend_mod.State) void {
        var changed = false;
        self.mu.lockUncancelable(self.io);
        if (self.epoch.load(.acquire) == ep and self.state != next) {
            self.state = next;
            changed = true;
        }
        self.mu.unlock(self.io);
        if (changed) self.emitEvent(.{ .state = next });
    }

    fn currentPlayedMs(self: *VoiceSession) u64 {
        if (self.sink.playedMsFn) |f| return f(self.sink.ctx);
        return self.client_played_ms.load(.acquire);
    }

    /// Returns total duration of speech audio emitted during the active turn in ms.
    pub fn writtenSpeechMs(self: *const VoiceSession) u64 {
        const bytes = self.speech_written_bytes.load(.acquire);
        return (bytes / 2) * 1000 / dsp.playback_sample_rate;
    }

    fn copyFieldLocked(self: *VoiceSession, dst: []u8, len_out: *usize, src: []const u8) void {
        _ = self;
        const n = @min(src.len, dst.len);
        @memcpy(dst[0..n], src[0..n]);
        len_out.* = n;
    }

    /// Copies the currently configured voice, language, and speed under `mu`.
    pub fn copyVoiceLang(self: *VoiceSession, vbuf: *[32]u8, lbuf: *[16]u8) struct { voice: []const u8, lang: []const u8, speed: f32 } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        @memcpy(vbuf[0..self.voice_len], self.voice_buf[0..self.voice_len]);
        @memcpy(lbuf[0..self.lang_len], self.lang_buf[0..self.lang_len]);
        return .{
            .voice = vbuf[0..self.voice_len],
            .lang = lbuf[0..self.lang_len],
            .speed = self.speed,
        };
    }

    /// Sets or clears the active streaming TTS handle for instant barge-in abort.
    pub fn setActiveTtsStream(self: *VoiceSession, s: ?backend_mod.TtsStream) void {
        self.tts_stream_mu.lockUncancelable(self.io);
        self.active_tts_stream = s;
        self.tts_stream_mu.unlock(self.io);
    }

    fn abortActiveTtsStream(self: *VoiceSession) void {
        self.tts_stream_mu.lockUncancelable(self.io);
        if (self.active_tts_stream) |s| s.abort();
        self.tts_stream_mu.unlock(self.io);
    }

    fn clearTtsQueue(self: *VoiceSession) void {
        self.tts_mu.lockUncancelable(self.io);
        defer self.tts_mu.unlock(self.io);
        self.tts_q.clearRetainingCapacity(self.gpa);
    }

    /// Enqueues a chunked TTS job onto the O(1) ring FIFO and wakes `ttsWorkerMain`.
    pub fn enqueueTts(
        self: *VoiceSession,
        ep: u64,
        chunk: splitter.SpeechChunk,
        turn_start_ns: i96,
        track_heard: bool,
    ) void {
        var vbuf: [32]u8 = @splat(0);
        var lbuf: [16]u8 = @splat(0);
        const vl = self.copyVoiceLang(&vbuf, &lbuf);

        var job: tts_queue.TtsJob = .{
            .epoch = ep,
            .chunk = chunk,
            .voice = vbuf,
            .voice_len = vl.voice.len,
            .lang = lbuf,
            .lang_len = vl.lang.len,
            .speed = vl.speed,
            .turn_start_ns = turn_start_ns,
            .enqueue_ns = dsp.nowNs(self.io),
            .track_heard = track_heard,
        };

        self.tts_mu.lockUncancelable(self.io);
        self.tts_q.push(self.gpa, job) catch |err| {
            log.warn("voice tts queue push failed: {t}", .{err});
            job.deinit(self.gpa);
        };
        self.tts_cond.signal(self.io);
        self.tts_mu.unlock(self.io);
    }

    fn warmWorkerMain(self: *VoiceSession) void {
        _ = self.warmSync();
    }

    fn ttsWorkerMain(self: *VoiceSession) void {
        while (!self.quit_flag.load(.acquire)) {
            self.tts_mu.lockUncancelable(self.io);
            const next_job = self.tts_q.pop();
            self.tts_mu.unlock(self.io);

            if (next_job == null) {
                self.drainOrWaitIdle();
                continue;
            }

            var job = next_job.?;
            defer job.deinit(self.gpa);

            if (job.epoch != self.epoch.load(.acquire) or self.speech_cancel.load(.acquire) or self.transport_detached.load(.acquire)) {
                continue;
            }
            self.processTtsJob(&job);
        }
    }

    fn drainOrWaitIdle(self: *VoiceSession) void {
        self.mu.lockUncancelable(self.io);
        const done_streaming = self.turn_stream_done;
        const cur_state = self.state;
        const wait_epoch = self.epoch.load(.acquire);
        self.mu.unlock(self.io);

        if (done_streaming and (cur_state == .speaking or cur_state == .thinking)) {
            if (self.sink.onSpeechDoneFn) |done_fn| {
                if (!self.transport_detached.load(.acquire) and !self.speech_cancel.load(.acquire)) {
                    done_fn(self.sink.ctx);
                }
            }
            var became_idle = false;
            var snap_metrics: backend_mod.TurnMetrics = .{};
            self.mu.lockUncancelable(self.io);
            if (self.epoch.load(.acquire) == wait_epoch and !self.speech_cancel.load(.acquire) and
                (self.state == .speaking or (self.state == .thinking and self.turn_stream_done)))
            {
                self.state = .idle;
                self.is_replaying = false;
                became_idle = true;
                snap_metrics = self.active_metrics;
            }
            self.mu.unlock(self.io);
            if (became_idle) {
                self.emitEvent(.{ .metrics = snap_metrics });
                self.emitEvent(.{ .state = .idle });
                logTurnTiming(snap_metrics);
            }
        }

        self.tts_mu.lockUncancelable(self.io);
        self.mu.lockUncancelable(self.io);
        const done_now = self.turn_stream_done;
        self.mu.unlock(self.io);
        if (self.tts_q.isEmpty() and !self.quit_flag.load(.acquire) and (done_streaming or !done_now)) {
            self.tts_cond.waitUncancelable(self.io, &self.tts_mu);
        }
        self.tts_mu.unlock(self.io);
    }

    fn processTtsJob(self: *VoiceSession, job: *const tts_queue.TtsJob) void {
        const q_wait_ms = dsp.elapsedMs(self.io, job.enqueue_ns);
        self.mu.lockUncancelable(self.io);
        if (self.active_metrics.tts_queue_wait_ms == null) {
            self.active_metrics.tts_queue_wait_ms = q_wait_ms;
        }
        self.mu.unlock(self.io);

        const chunk_start_ms = self.writtenSpeechMs();
        self.setStateIfEpoch(job.epoch, .speaking);

        const ChunkSink = struct {
            sess: *VoiceSession,
            epoch: u64,
            turn_start_ns: i96,
            tts_req_ns: i96,
            src_start: usize,
            src_end: usize,
            chunk_start_ms: u64,
            track_heard: bool,
            emitted_say: bool = false,
            got_first_audio: bool = false,
            span_idx: ?usize = null,

            fn onBytes(raw_ctx: *anyopaque, bytes: []const u8) bool {
                const st: *@This() = @ptrCast(@alignCast(raw_ctx));
                if (st.sess.epoch.load(.acquire) != st.epoch or st.sess.speech_cancel.load(.acquire) or st.sess.transport_detached.load(.acquire)) {
                    return false;
                }
                if (bytes.len == 0) return true;
                if (!st.emitted_say and st.track_heard) {
                    st.emitted_say = true;
                    st.sess.emitEvent(.{ .say = .{
                        .from = st.src_start,
                        .to = st.src_end,
                        .at_ms = st.chunk_start_ms,
                    } });
                }
                _ = st.sess.speech_written_bytes.fetchAdd(@intCast(bytes.len), .acq_rel);
                const end_ms = @max(st.sess.writtenSpeechMs(), st.chunk_start_ms + 80);
                st.sess.mu.lockUncancelable(st.sess.io);
                st.sess.active_metrics.pcm_bytes += bytes.len;
                if (!st.got_first_audio) {
                    st.got_first_audio = true;
                    if (st.sess.active_metrics.ttfa_ms == null) {
                        st.sess.active_metrics.ttfa_ms = dsp.elapsedMs(st.sess.io, st.turn_start_ns);
                    }
                    if (st.sess.active_metrics.tts_http_first_byte_ms == null) {
                        st.sess.active_metrics.tts_http_first_byte_ms = dsp.elapsedMs(st.sess.io, st.tts_req_ns);
                    }
                }
                if (st.track_heard and st.sess.epoch.load(.acquire) == st.epoch) {
                    if (st.span_idx) |idx| {
                        if (idx < st.sess.heard_mapper.spans.items.len) {
                            st.sess.heard_mapper.spans.items[idx].audio_end_ms = end_ms;
                        }
                    } else {
                        st.sess.heard_mapper.record(st.sess.gpa, .{
                            .src_start = st.src_start,
                            .src_end = st.src_end,
                            .audio_start_ms = st.chunk_start_ms,
                            .audio_end_ms = end_ms,
                        }) catch |err| {
                            log.warn("heard_mapper record failed: {t}", .{err});
                        };
                        if (st.sess.heard_mapper.spans.items.len > 0) {
                            st.span_idx = st.sess.heard_mapper.spans.items.len - 1;
                        }
                    }
                }
                st.sess.mu.unlock(st.sess.io);
                return st.sess.sink.onPcmFn(st.sess.sink.ctx, bytes);
            }
        };

        var cs: ChunkSink = .{
            .sess = self,
            .epoch = job.epoch,
            .turn_start_ns = job.turn_start_ns,
            .tts_req_ns = dsp.nowNs(self.io),
            .src_start = job.chunk.src_start,
            .src_end = job.chunk.src_end,
            .chunk_start_ms = chunk_start_ms,
            .track_heard = job.track_heard,
        };
        self.backend.streamTtsChunkFn(
            self.backend.ctx,
            self.gpa,
            job.chunk.text,
            job.voice[0..job.voice_len],
            job.lang[0..job.lang_len],
            job.speed,
            job.chunk.style,
            &self.speech_cancel,
            .{ .ctx = &cs, .onBytesFn = ChunkSink.onBytes },
        ) catch |err| {
            if (self.epoch.load(.acquire) == job.epoch and !self.speech_cancel.load(.acquire) and !self.transport_detached.load(.acquire)) {
                log.warn("voice TTS stream error: {t}", .{err});
                self.emitEvent(.{ .@"error" = .{ .code = "tts_error", .message = "TTS stream error" } });
            }
        };
    }
};

fn logTurnTiming(m: backend_mod.TurnMetrics) void {
    const stt = m.stt_ms orelse 0;
    const ttft = m.ttft_ms orelse 0;
    const ttfa = m.ttfa_ms orelse 0;
    log.info(
        "voice turn timing: eou_ms={d} stt_ms={d} ttft_ms={d} ttfa_ms={d} e2e_ms={d}",
        .{ m.eou_ms, stt, ttft, ttfa, m.eou_ms + stt + ttfa },
    );
}
