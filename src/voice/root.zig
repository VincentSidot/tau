//! Native `tau voice` frontend orchestrator — pure-Zig replacement for `squawk`
//! talking exclusively to `tau daemon` (sessions, heard-boundary, async tasks,
//! and `/v1/audio/*` streaming relay).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
/// Zero-libc PipeWire/PulseAudio streaming capture, playback, and WAV DSP.
pub const audio = @import("audio.zig");
/// Streaming clause/sentence splitter and UTF-8 `heard_bytes` mapper.
pub const splitter = @import("splitter.zig");
/// Voice-specific keymap and status-header adapter over `src/tui/`.
pub const tui = @import("ui.zig");
/// Zero-C-dep desktop screen capture (`grim` on Hyprland/Wayland, `screencapture` on macOS).
pub const screen = @import("screen.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Default concise spoken voice persona when creating a new `tau voice` session.
pub const default_voice_persona: []const u8 =
    \\Tu es tau, un assistant vocal concis, naturel et direct.
    \\Réponds en français parlé clair et bref (1 à 3 phrases), sans markdown ni listes à puces sauf si demandé.
    \\Pour toute recherche lourde, lecture de code ou tâche multi-étapes, appelle delegate_async dans ce tour même avant de répondre en une courte phrase ; ne dis jamais que tu regardes ou vérifies si tu n'émets pas l'appel d'outil dans la même réponse.
    \\Si une capture d'écran est jointe, elle montre l'écran actuel de l'utilisateur en direct (avec son curseur).
    \\Si un préfixe [ton vocal: ...] précède la phrase de l'utilisateur, adapte subtilement ton calme, ta concision ou ton urgence sans jamais le mentionner ni commenter son humeur sur une simple salutation.
;

const available_voices = [_][]const u8{ "amy", "gaspard", "jm", "larafale" };
const thinking_levels = [_][]const u8{ "off", "low", "high" };

/// Startup options for `tau voice`.
pub const VoiceOptions = struct {
    endpoint: protocol.Endpoint,
    session_id: ?[]const u8 = null,
    cwd: []const u8 = ".",
    persona: ?[]const u8 = null,
    voice: []const u8 = "amy",
    lang: []const u8 = "fr",
    speed: f32 = 1.0,
    thinking: []const u8 = "off",
    force_toggle: bool = false,
    once: bool = false,
    bench_text: ?[]const u8 = null,
    bench_wav: ?[]const u8 = null,
    no_play: bool = false,
    screen_vision: bool = false,
    hands_free: bool = false,
    log_path: ?[]const u8 = null,
};

const TtsJob = struct {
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

    fn deinit(self: *TtsJob, gpa: Allocator) void {
        self.chunk.deinit(gpa);
    }
};

const VoiceApp = struct {
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    cwd: []const u8,
    persona: []const u8,
    lang: []const u8,
    force_toggle: bool,
    no_play: bool = false,

    mu: std.Io.Mutex = .init,
    session_id: []u8,
    state: tui.VoiceState = .idle,
    voice_idx: usize = 0,
    custom_voice: ?[]const u8 = null,
    thinking_idx: usize = 0,
    speed: f32 = 1.0,
    show_thoughts: bool = false,
    screen_vision: bool = false,
    hf_recording: bool = false,
    eou_holding: bool = false,
    jev_status_buf: [64]u8 = @splat(0),
    jev_status_len: usize = 0,
    scroll_offset: usize = 0,
    active_tasks: u32 = 0,
    notice_buf: [128]u8 = @splat(0),
    notice_len: usize = 0,
    items: std.ArrayList(tui.TranscriptItem) = .empty,
    renderer: tui.VoiceRenderer,
    active_assistant_idx: ?usize = null,
    turn_stream_done: bool = true,
    heard_mapper: splitter.HeardMapper = .{},
    /// Completed async task results buffered while the user is actively `.recording` (`#76`).
    pending_task_notes: std.ArrayList(u8) = .empty,

    quit_flag: std.atomic.Value(bool) = .init(false),
    hands_free: std.atomic.Value(bool) = .init(false),
    mic_muted: std.atomic.Value(bool) = .init(false),
    ptt_active: std.atomic.Value(bool) = .init(false),
    epoch: std.atomic.Value(u64) = .init(1),
    turn_cancel: std.atomic.Value(bool) = .init(false),

    // Active playback & TTS queue.
    tts_mu: std.Io.Mutex = .init,
    tts_cond: std.Io.Condition = .init,
    tts_queue: std.ArrayList(TtsJob) = .empty,
    tts_stream_mu: std.Io.Mutex = .init,
    active_tts_stream: ?*http.TtsStreamClient = null,
    player_mu: std.Io.Mutex = .init,
    active_player: ?audio.Player = null,
    active_player_epoch: u64 = 0,

    // Active recording, hands-free continuous mic, & worker threads.
    recorder: ?*audio.Recorder = null,
    mic_mu: std.Io.Mutex = .init,
    continuous_mic: ?*audio.ContinuousMic = null,
    turn_spawn_mu: std.Io.Mutex = .init,
    turn_thread: ?std.Thread = null,
    tts_thread: ?std.Thread = null,
    events_thread: ?std.Thread = null,
    hands_free_thread: ?std.Thread = null,
    warm_thread: ?std.Thread = null,

    fn init(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) VoiceApp {
        var v_idx: usize = 0;
        var custom_v: ?[]const u8 = opts.voice;
        for (available_voices, 0..) |v, i| {
            if (std.mem.eql(u8, v, opts.voice)) {
                v_idx = i;
                custom_v = null;
                break;
            }
        }
        var t_idx: usize = 0;
        for (thinking_levels, 0..) |lvl, i| {
            if (std.mem.eql(u8, lvl, opts.thinking)) {
                t_idx = i;
                break;
            }
        }
        return .{
            .gpa = gpa,
            .io = io,
            .endpoint = opts.endpoint,
            .cwd = opts.cwd,
            .persona = opts.persona orelse default_voice_persona,
            .lang = opts.lang,
            .force_toggle = opts.force_toggle,
            .no_play = opts.no_play,
            .session_id = sid,
            .voice_idx = v_idx,
            .custom_voice = custom_v,
            .thinking_idx = t_idx,
            .speed = std.math.clamp(opts.speed, 0.5, 1.5),
            .screen_vision = opts.screen_vision,
            .hands_free = .init(opts.hands_free),
            .renderer = tui.VoiceRenderer.init(gpa),
        };
    }

    fn deinit(self: *VoiceApp) void {
        self.quit_flag.store(true, .release);
        self.hands_free.store(false, .release);
        _ = self.epoch.fetchAdd(1, .acq_rel);
        self.turn_cancel.store(true, .release);
        self.abortActiveTtsStream();
        self.tts_mu.lockUncancelable(self.io);
        self.tts_cond.broadcast(self.io);
        self.tts_mu.unlock(self.io);

        if (self.recorder) |rec| {
            rec.abort();
            self.recorder = null;
        }
        self.abortPlayer();

        if (self.hands_free_thread) |t| t.join();
        self.stopContinuousMic();
        if (self.warm_thread) |t| t.join();
        if (self.turn_thread) |t| t.join();
        if (self.tts_thread) |t| t.join();
        if (self.events_thread) |t| t.join();

        for (self.tts_queue.items) |*j| j.deinit(self.gpa);
        self.tts_queue.deinit(self.gpa);
        self.heard_mapper.deinit(self.gpa);
        self.pending_task_notes.deinit(self.gpa);
        self.renderer.deinit();
        for (self.items.items) |*it| it.deinit(self.gpa);
        self.items.deinit(self.gpa);
        self.gpa.free(self.session_id);
    }

    fn currentVoiceLocked(self: *const VoiceApp) []const u8 {
        return self.custom_voice orelse available_voices[self.voice_idx];
    }

    fn currentThinkingLocked(self: *const VoiceApp) []const u8 {
        return thinking_levels[self.thinking_idx];
    }

    fn setNoticeLocked(self: *VoiceApp, msg: []const u8) void {
        const n = @min(msg.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..n], msg[0..n]);
        self.notice_len = n;
    }

    fn setJevStatusLocked(self: *VoiceApp, msg: []const u8) void {
        const n = @min(msg.len, self.jev_status_buf.len);
        @memcpy(self.jev_status_buf[0..n], msg[0..n]);
        self.jev_status_len = n;
    }

    fn toggleHandsFreeMute(self: *VoiceApp) void {
        const next_muted = !self.mic_muted.load(.acquire);
        self.mic_muted.store(next_muted, .release);
        self.mic_mu.lockUncancelable(self.io);
        if (self.continuous_mic) |m| m.setPaused(next_muted);
        self.mic_mu.unlock(self.io);

        self.mu.lockUncancelable(self.io);
        if (next_muted and self.hf_recording) {
            self.hf_recording = false;
            self.eou_holding = false;
            if (self.state == .recording) self.state = .idle;
        }
        self.setNoticeLocked(if (next_muted) "mic muted" else "mic live");
        self.mu.unlock(self.io);
    }

    fn abortPlayer(self: *VoiceApp) void {
        self.player_mu.lockUncancelable(self.io);
        defer self.player_mu.unlock(self.io);
        if (self.active_player) |*p| {
            p.abort();
            self.active_player = null;
            self.active_player_epoch = 0;
        }
    }

    fn setActiveTtsStream(self: *VoiceApp, s: ?*http.TtsStreamClient) void {
        self.tts_stream_mu.lockUncancelable(self.io);
        self.active_tts_stream = s;
        self.tts_stream_mu.unlock(self.io);
    }

    fn abortActiveTtsStream(self: *VoiceApp) void {
        self.tts_stream_mu.lockUncancelable(self.io);
        if (self.active_tts_stream) |s| s.abort();
        self.tts_stream_mu.unlock(self.io);
    }

    fn ensurePlayerForEpoch(self: *VoiceApp, ep: u64, turn_idx: usize) bool {
        if (self.no_play) return true;
        self.player_mu.lockUncancelable(self.io);
        defer self.player_mu.unlock(self.io);
        if (self.active_player != null and self.active_player_epoch != ep) {
            self.active_player.?.abort();
            self.active_player = null;
        }
        if (self.active_player == null) {
            const spawn_t0 = nowNs(self.io);
            self.active_player = audio.Player.start(self.io) catch {
                self.mu.lockUncancelable(self.io);
                self.setNoticeLocked(if (comptime builtin.os.tag == .macos)
                    "playback failed (brew install sox)"
                else
                    "playback failed (need pw-cat or pacat)");
                self.mu.unlock(self.io);
                return false;
            };
            const spawn_ms = elapsedMs(self.io, spawn_t0);
            self.mu.lockUncancelable(self.io);
            if (turn_idx < self.items.items.len and self.items.items[turn_idx].player_spawn_ms == null) {
                self.items.items[turn_idx].player_spawn_ms = spawn_ms;
            }
            self.mu.unlock(self.io);
            self.active_player_epoch = ep;
        }
        return true;
    }

    fn clearTtsQueue(self: *VoiceApp) void {
        self.tts_mu.lockUncancelable(self.io);
        defer self.tts_mu.unlock(self.io);
        for (self.tts_queue.items) |*j| j.deinit(self.gpa);
        self.tts_queue.clearRetainingCapacity();
    }

    fn enqueueTts(
        self: *VoiceApp,
        ep: u64,
        turn_idx: usize,
        chunk: splitter.SpeechChunk,
        turn_start_ns: i96,
        track_heard: bool,
    ) void {
        self.mu.lockUncancelable(self.io);
        const v_name = self.currentVoiceLocked();
        const spd = self.speed;
        self.mu.unlock(self.io);

        var job: TtsJob = .{
            .epoch = ep,
            .turn_idx = turn_idx,
            .chunk = chunk,
            .voice = @splat(0),
            .voice_len = @min(v_name.len, 32),
            .lang = @splat(0),
            .lang_len = @min(self.lang.len, 16),
            .speed = spd,
            .turn_start_ns = turn_start_ns,
            .enqueue_ns = nowNs(self.io),
            .track_heard = track_heard,
        };
        @memcpy(job.voice[0..job.voice_len], v_name[0..job.voice_len]);
        @memcpy(job.lang[0..job.lang_len], self.lang[0..job.lang_len]);

        self.tts_mu.lockUncancelable(self.io);
        self.tts_queue.append(self.gpa, job) catch |err| {
            log.warn("voice tts queue append failed: {t}", .{err});
            job.deinit(self.gpa);
        };
        self.tts_cond.signal(self.io);
        self.tts_mu.unlock(self.io);
    }

    /// Launches a non-blocking `POST /v1/audio/warm` request so VoXtream3 GPU
    /// weights & voice prefix caches warm in parallel with startup or LLM prefill (`#79`).
    fn triggerTtsWarmAsync(self: *VoiceApp) void {
        if (self.warm_thread) |t| {
            t.join();
            self.warm_thread = null;
        }
        self.warm_thread = std.Thread.spawn(.{}, warmWorkerMain, .{self}) catch null;
    }

    /// Interrupts active TTS playback + LLM turn, computes exact `heard_bytes`,
    /// marks the `✂` cut in the TUI, and notifies `tau daemon` (`cancel` + `heard`).
    fn interruptActive(self: *VoiceApp) void {
        _ = self.epoch.fetchAdd(1, .acq_rel);
        self.turn_cancel.store(true, .release);
        self.abortActiveTtsStream();
        self.clearTtsQueue();

        // Measure played duration and cut PipeWire playback in < 5 ms.
        var played_ms: u64 = 0;
        self.player_mu.lockUncancelable(self.io);
        if (self.active_player) |*p| {
            played_ms = p.playedMs();
            p.abort();
            self.active_player = null;
            self.active_player_epoch = 0;
        }
        self.player_mu.unlock(self.io);

        var heard_opt: ?usize = null;
        var sid_copy: ?[]u8 = null;
        self.mu.lockUncancelable(self.io);
        if (self.active_assistant_idx) |a_idx| {
            if (a_idx < self.items.items.len) {
                const it = &self.items.items[a_idx];
                if (it.text.items.len > 0 and it.cut_bytes == null) {
                    const hb = self.heard_mapper.heardBytesAt(it.text.items, played_ms);
                    if (hb < it.text.items.len) {
                        it.cut_bytes = hb;
                        heard_opt = hb;
                    }
                }
            }
        }
        self.turn_stream_done = true;
        sid_copy = self.gpa.dupe(u8, self.session_id) catch null;
        self.mu.unlock(self.io);

        if (sid_copy) |sid| {
            defer self.gpa.free(sid);
            sendDaemonCancelAndHeard(self.gpa, self.io, self.endpoint, sid, heard_opt);
        }
    }

    fn stopContinuousMic(self: *VoiceApp) void {
        self.mic_mu.lockUncancelable(self.io);
        const mic_opt = self.continuous_mic;
        self.continuous_mic = null;
        self.mic_mu.unlock(self.io);
        if (mic_opt) |m| m.stop();
    }

    fn startRecording(self: *VoiceApp) void {
        if (self.recorder != null) return;
        self.ptt_active.store(true, .release);
        self.mic_mu.lockUncancelable(self.io);
        if (self.continuous_mic) |m| m.setPaused(true);
        self.mic_mu.unlock(self.io);

        self.mu.lockUncancelable(self.io);
        const busy = self.state == .speaking or self.state == .thinking or self.state == .transcribing;
        self.hf_recording = false;
        self.mu.unlock(self.io);
        if (busy) self.interruptActive();

        const rec = audio.Recorder.start(self.gpa, self.io) catch {
            self.ptt_active.store(false, .release);
            self.mic_mu.lockUncancelable(self.io);
            if (self.continuous_mic) |m| m.setPaused(false);
            self.mic_mu.unlock(self.io);
            self.mu.lockUncancelable(self.io);
            self.setNoticeLocked(if (comptime builtin.os.tag == .macos)
                "mic failed (brew install sox)"
            else
                "mic failed (need pw-cat or parec)");
            self.mu.unlock(self.io);
            return;
        };
        self.recorder = rec;
        self.mu.lockUncancelable(self.io);
        self.state = .recording;
        self.notice_len = 0;
        self.mu.unlock(self.io);
    }

    fn stopRecordingAndSubmit(self: *VoiceApp) void {
        const rec = self.recorder orelse return;
        self.recorder = null;
        defer {
            self.ptt_active.store(false, .release);
            self.mic_mu.lockUncancelable(self.io);
            if (self.continuous_mic) |m| m.setPaused(false);
            self.mic_mu.unlock(self.io);
        }

        var clip = rec.stopAndFinish() catch {
            self.mu.lockUncancelable(self.io);
            self.state = .idle;
            self.setNoticeLocked("capture OOM");
            self.mu.unlock(self.io);
            return;
        };
        if (!clip.has_speech or clip.duration_ms < 150) {
            clip.deinit(self.gpa);
            var deferred: ?[]u8 = null;
            self.mu.lockUncancelable(self.io);
            self.state = .idle;
            if (self.pending_task_notes.items.len > 0) {
                deferred = self.pending_task_notes.toOwnedSlice(self.gpa) catch null;
                self.pending_task_notes = .empty;
            } else {
                self.setNoticeLocked("too quiet / short");
            }
            self.mu.unlock(self.io);
            if (deferred) |note| {
                self.launchTaskWakeupTurn("task", note);
            }
            return;
        }

        self.launchTurnWorker(clip, null, null, null);
    }

    /// Appends a completed async task note while `.recording` so it bundles onto the
    /// user's upcoming utterance without ever interrupting mic capture (`#76`).
    fn appendPendingTaskNoteLocked(self: *VoiceApp, tid: []const u8, status: []const u8, summary: []const u8) void {
        if (self.pending_task_notes.items.len > 0) {
            self.pending_task_notes.appendSlice(self.gpa, "\n\n") catch return;
        }
        self.pending_task_notes.print(
            self.gpa,
            "[async task {s} ({s}) completed — terminal result; integrate naturally without re-delegating]\n{s}",
            .{ tid, status, summary },
        ) catch |err| {
            log.warn("voice pending_task_notes append failed: {t}", .{err});
        };
    }

    /// Drains any deferred async task notes and bundles them ahead of `user_text` (`#76`).
    fn drainAndBundlePendingTasks(self: *VoiceApp, user_text: []const u8) ?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.pending_task_notes.items.len == 0) return null;
        const bundled = self.gpa.print("{s}\n\n[user utterance]\n{s}", .{ self.pending_task_notes.items, user_text }) catch return null;
        self.pending_task_notes.clearRetainingCapacity();
        return bundled;
    }

    /// Spawns a main-model wakeup turn (`source="task"`) owning `note_owned` (`#76`).
    fn launchTaskWakeupTurn(self: *VoiceApp, tid: []const u8, note_owned: []u8) void {
        const empty_wav = self.gpa.alloc(u8, 0) catch {
            self.gpa.free(note_owned);
            return;
        };
        const src_dup = self.gpa.dupe(u8, "task") catch {
            self.gpa.free(empty_wav);
            self.gpa.free(note_owned);
            return;
        };
        const tid_dup = self.gpa.dupe(u8, tid) catch {
            self.gpa.free(src_dup);
            self.gpa.free(empty_wav);
            self.gpa.free(note_owned);
            return;
        };
        self.launchTurnWorker(.{
            .wav = empty_wav,
            .duration_ms = 0,
            .has_speech = true,
        }, note_owned, src_dup, tid_dup);
    }

    /// Serialized helper that joins any previous `turn_thread` and spawns a fresh turn worker.
    fn launchTurnWorker(
        self: *VoiceApp,
        clip: audio.RecordedClip,
        preset_text: ?[]u8,
        source_opt: ?[]u8,
        task_id_opt: ?[]u8,
    ) void {
        self.turn_spawn_mu.lockUncancelable(self.io);
        defer self.turn_spawn_mu.unlock(self.io);

        if (self.turn_thread) |t| {
            t.join();
            self.turn_thread = null;
        }

        const new_epoch = self.epoch.fetchAdd(1, .acq_rel) + 1;
        self.turn_cancel.store(false, .release);
        self.mu.lockUncancelable(self.io);
        self.state = if (preset_text != null) .thinking else .transcribing;
        self.turn_stream_done = false;
        self.heard_mapper.reset();
        self.scroll_offset = 0;
        self.mu.unlock(self.io);

        const ctx = self.gpa.create(TurnCtx) catch {
            var c = clip;
            c.deinit(self.gpa);
            if (preset_text) |pt| self.gpa.free(pt);
            if (source_opt) |s| self.gpa.free(s);
            if (task_id_opt) |t| self.gpa.free(t);
            return;
        };
        ctx.* = .{
            .app = self,
            .clip = clip,
            .preset_text = preset_text,
            .source = source_opt,
            .task_id = task_id_opt,
            .epoch = new_epoch,
        };
        self.turn_thread = std.Thread.spawn(.{}, turnWorkerMain, .{ctx}) catch {
            ctx.clip.deinit(self.gpa);
            if (ctx.preset_text) |pt| self.gpa.free(pt);
            if (ctx.source) |s| self.gpa.free(s);
            if (ctx.task_id) |t| self.gpa.free(t);
            self.gpa.destroy(ctx);
            self.mu.lockUncancelable(self.io);
            self.state = .idle;
            self.mu.unlock(self.io);
            return;
        };
    }

    /// 3-state voice policy for async `delegate_async` completion (`#76`):
    /// - `.recording`: defer and bundle with user's upcoming utterance (never cut mic).
    /// - `.speaking` / `.thinking`: self-interrupt cleanly (`heard_bytes` + `✂` + cancel)
    ///   and re-trigger the main model so it pivots/rewrites in its own voice.
    /// - `.idle`: immediately trigger a main-model wakeup turn (`source="task"`).
    fn handleTaskDone(self: *VoiceApp, tid: []const u8, status: []const u8, summary: []const u8) void {
        var cur_state: tui.VoiceState = .idle;
        self.mu.lockUncancelable(self.io);
        if (self.active_tasks > 0) self.active_tasks -= 1;
        cur_state = self.state;
        var item: tui.TranscriptItem = .{ .role = .system };
        item.text.print(self.gpa, "⚡ [{s}·{s}] {s}", .{ tid, status, summary }) catch |err| {
            log.warn("async event append failed: {t}", .{err});
        };
        self.items.append(self.gpa, item) catch {
            item.deinit(self.gpa);
            self.mu.unlock(self.io);
            return;
        };
        if (cur_state == .recording) {
            self.appendPendingTaskNoteLocked(tid, status, summary);
            var nbuf: [64]u8 = undefined;
            const nmsg = std.mem.print(&nbuf, "⚡ {s} done (queued)", .{tid}) catch "⚡ task done";
            self.setNoticeLocked(nmsg);
            self.mu.unlock(self.io);
            return;
        }
        self.mu.unlock(self.io);

        // Self-interrupt if assistant is mid-reply (`speaking`/`thinking`) so `heard_bytes`
        // truncates the spoken boundary before the main model wakes up and rewrites/pivots.
        if (cur_state == .speaking or cur_state == .thinking) {
            self.interruptActive();
        }

        const wakeup_body = self.gpa.print(
            "[async task {s} ({s}) completed — terminal result; announce naturally in your own voice and pivot/resume if you were interrupted, without re-delegating]\n{s}",
            .{ tid, status, summary },
        ) catch return;
        self.launchTaskWakeupTurn(tid, wakeup_body);
    }

    fn replayLastAssistant(self: *VoiceApp) void {
        self.mu.lockUncancelable(self.io);
        var last_idx: ?usize = null;
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            if (self.items.items[i].role == .assistant and self.items.items[i].text.items.len > 0) {
                last_idx = i;
                break;
            }
        }
        const idx = last_idx orelse {
            self.setNoticeLocked("nothing to replay");
            self.mu.unlock(self.io);
            return;
        };
        const raw_dup = self.gpa.dupe(u8, self.items.items[idx].text.items) catch {
            self.mu.unlock(self.io);
            return;
        };
        self.mu.unlock(self.io);
        defer self.gpa.free(raw_dup);

        self.interruptActive();
        const ep = self.epoch.fetchAdd(1, .acq_rel) + 1;
        self.turn_cancel.store(false, .release);

        const cleaned = splitter.cleanForSpeech(self.gpa, raw_dup) catch return;
        if (cleaned.len == 0) {
            self.gpa.free(cleaned);
            return;
        }
        self.mu.lockUncancelable(self.io);
        self.state = .speaking;
        self.turn_stream_done = true;
        self.setNoticeLocked("replaying...");
        self.mu.unlock(self.io);

        self.enqueueTts(ep, idx, .{
            .text = cleaned,
            .src_start = 0,
            .src_end = raw_dup.len,
        }, nowNs(self.io), false);
    }

    fn resetNewSession(self: *VoiceApp) void {
        self.interruptActive();
        const new_sid = createVoiceSession(self.gpa, self.io, self.endpoint, self.cwd, self.persona) catch {
            self.mu.lockUncancelable(self.io);
            self.setNoticeLocked("failed creating new session");
            self.mu.unlock(self.io);
            return;
        };
        self.mu.lockUncancelable(self.io);
        self.gpa.free(self.session_id);
        self.session_id = new_sid;
        for (self.items.items) |*it| it.deinit(self.gpa);
        self.items.clearRetainingCapacity();
        self.active_assistant_idx = null;
        self.scroll_offset = 0;
        self.state = .idle;
        self.setNoticeLocked("new session");
        self.mu.unlock(self.io);
    }

    fn render(self: *VoiceApp, kitty_seen: bool) void {
        var vu: u32 = 0;
        var rec_ms: u64 = 0;
        if (self.recorder) |r| {
            vu = r.vuMilli();
            rec_ms = r.durationMs();
        } else if (self.hands_free.load(.acquire)) {
            self.mic_mu.lockUncancelable(self.io);
            if (self.continuous_mic) |m| {
                const vs = m.snapshot();
                vu = vs.vu_milli;
                rec_ms = vs.speech_ms;
            }
            self.mic_mu.unlock(self.io);
        }

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const snap: tui.ViewSnapshot = .{
            .session_id = self.session_id,
            .state = self.state,
            .ptt_hold_mode = kitty_seen and !self.force_toggle,
            .voice_name = self.currentVoiceLocked(),
            .lang = self.lang,
            .speed = self.speed,
            .thinking = self.currentThinkingLocked(),
            .show_thoughts = self.show_thoughts,
            .screen_vision = self.screen_vision,
            .hands_free = self.hands_free.load(.acquire),
            .mic_muted = self.mic_muted.load(.acquire),
            .eou_holding = self.eou_holding,
            .jev_status = self.jev_status_buf[0..self.jev_status_len],
            .vu_milli = vu,
            .rec_ms = rec_ms,
            .active_tasks = self.active_tasks,
            .notice = self.notice_buf[0..self.notice_len],
            .scroll_offset = self.scroll_offset,
            .items = self.items.items,
        };
        self.renderer.renderFrame(snap) catch |err| {
            log.warn("tui render failed: {t}", .{err});
        };
    }
};

const TurnCtx = struct {
    app: *VoiceApp,
    clip: audio.RecordedClip,
    preset_text: ?[]u8 = null,
    source: ?[]u8 = null,
    task_id: ?[]u8 = null,
    epoch: u64,
};

fn turnWorkerMain(ctx: *TurnCtx) void {
    const app = ctx.app;
    const ep = ctx.epoch;
    defer {
        ctx.clip.deinit(app.gpa);
        if (ctx.preset_text) |pt| app.gpa.free(pt);
        if (ctx.source) |s| app.gpa.free(s);
        if (ctx.task_id) |t| app.gpa.free(t);
        app.gpa.destroy(ctx);
    }

    // 0. If live desktop vision is enabled (and this is a user utterance, not an async wakeup),
    // capture a fresh desktop screenshot in parallel with STT so it adds ~0 ms to TTFA.
    const ScreenCapJob = struct {
        gpa: Allocator,
        io: std.Io,
        uri: ?[]u8 = null,

        fn run(job: *@This()) void {
            job.uri = screen.captureDesktopDataUri(job.gpa, job.io) catch null;
        }
    };
    const is_wakeup_pre = ctx.source != null and std.mem.eql(u8, ctx.source.?, "task");
    var want_screen = false;
    if (!is_wakeup_pre) {
        app.mu.lockUncancelable(app.io);
        want_screen = app.screen_vision;
        app.mu.unlock(app.io);
    }
    var cap_job: ScreenCapJob = .{ .gpa = app.gpa, .io = app.io };
    var cap_thread: ?std.Thread = if (want_screen)
        std.Thread.spawn(.{}, ScreenCapJob.run, .{&cap_job}) catch null
    else
        null;
    defer {
        if (cap_thread) |t| t.join();
        if (cap_job.uri) |u| app.gpa.free(u);
    }

    // 1. Transcribe recorded WAV via `tau daemon` -> `neutrino-serve` STT + optional Jev vocal mood.
    const MoodJson = struct {
        label: []const u8 = "",
        coarse: []const u8 = "",
        confidence: f32 = 0.0,
    };
    const SttJson = struct {
        text: []const u8 = "",
        mood: ?MoodJson = null,
    };
    var stt_ms: ?u64 = null;
    var stt_parsed_opt: ?std.json.Parsed(SttJson) = null;
    defer if (stt_parsed_opt) |p| p.deinit();
    var stt_resp_opt: ?http.HttpResponse = null;
    defer if (stt_resp_opt) |*r| r.deinit(app.gpa);

    const transcript: []const u8 = blk: {
        if (ctx.preset_text) |pt| {
            break :blk std.mem.trim(u8, pt, " \t\r\n");
        }
        const stt_t0 = nowNs(app.io);
        stt_resp_opt = http.postAudioWav(app.gpa, app.io, app.endpoint, "/v1/audio/transcriptions?mood=true", ctx.clip.wav, app.lang) catch {
            app.mu.lockUncancelable(app.io);
            if (app.epoch.load(.acquire) == ep) {
                app.state = .idle;
                app.setNoticeLocked("STT request failed");
            }
            app.mu.unlock(app.io);
            return;
        };
        stt_ms = elapsedMs(app.io, stt_t0);

        if (app.epoch.load(.acquire) != ep or app.quit_flag.load(.acquire)) return;

        if (stt_resp_opt.?.status != 200) {
            app.mu.lockUncancelable(app.io);
            if (app.epoch.load(.acquire) == ep) {
                app.state = .idle;
                var ebuf: [48]u8 = undefined;
                const emsg = std.mem.print(&ebuf, "STT HTTP {d}", .{stt_resp_opt.?.status}) catch "STT HTTP error";
                app.setNoticeLocked(emsg);
            }
            app.mu.unlock(app.io);
            return;
        }

        stt_parsed_opt = std.json.parseFromSlice(SttJson, app.gpa, stt_resp_opt.?.body, .{ .ignore_unknown_fields = true }) catch {
            app.mu.lockUncancelable(app.io);
            if (app.epoch.load(.acquire) == ep) {
                app.state = .idle;
                app.setNoticeLocked("bad STT JSON");
            }
            app.mu.unlock(app.io);
            return;
        };
        break :blk std.mem.trim(u8, stt_parsed_opt.?.value.text, " \t\r\n");
    };
    if (transcript.len == 0) {
        app.mu.lockUncancelable(app.io);
        if (app.epoch.load(.acquire) == ep) {
            app.state = .idle;
            app.setNoticeLocked("empty transcription");
        }
        app.mu.unlock(app.io);
        return;
    }

    const is_task_wakeup = if (ctx.source) |s| std.mem.eql(u8, s, "task") else false;
    const mood_info: ?MoodJson = if (!is_task_wakeup and stt_parsed_opt != null) stt_parsed_opt.?.value.mood else null;
    const mood_words: usize = blk: {
        var wc: usize = 0;
        var it = std.mem.tokenizeAny(u8, transcript, " \t\r\n");
        while (it.next() != null) wc += 1;
        break :blk wc;
    };
    const is_short_utt = ctx.clip.duration_ms < 1000 or mood_words < 3;
    const mood_min_conf: f32 = if (is_short_utt) 0.92 else 0.80;
    const mood_active: bool = if (mood_info) |m|
        (m.confidence >= mood_min_conf and m.coarse.len > 0 and !std.mem.eql(u8, m.coarse, "neutral"))
    else
        false;

    var mood_prefixed: ?[]u8 = null;
    defer if (mood_prefixed) |mp| app.gpa.free(mp);
    const user_for_llm: []const u8 = if (mood_active) blk: {
        const mc = mood_info.?.coarse;
        mood_prefixed = app.gpa.print("[ton vocal: {s}]\n{s}", .{ mc, transcript }) catch break :blk transcript;
        break :blk mood_prefixed.?;
    } else transcript;

    var bundled_content: ?[]u8 = null;
    defer if (bundled_content) |bc| app.gpa.free(bc);
    const effective_content: []const u8 = if (!is_task_wakeup) blk: {
        bundled_content = app.drainAndBundlePendingTasks(user_for_llm);
        break :blk bundled_content orelse user_for_llm;
    } else transcript;

    // Collect parallel desktop capture before posting turn.
    if (cap_thread) |t| {
        t.join();
        cap_thread = null;
    }
    const has_screen_img = cap_job.uri != null;

    // Append user turn (skipped on internal `source="task"` wakeups) + placeholder assistant turn.
    var sid_copy: []u8 = undefined;
    var effort_str: []const u8 = undefined;
    var assistant_idx: usize = 0;
    {
        app.mu.lockUncancelable(app.io);
        defer app.mu.unlock(app.io);
        if (app.epoch.load(.acquire) != ep) return;

        if (!is_task_wakeup) {
            var u_item: tui.TranscriptItem = .{
                .role = .user,
                .voice_ms = ctx.clip.duration_ms,
                .stt_ms = stt_ms,
                .has_screen = has_screen_img,
            };
            if (mood_info) |m| {
                const tag = if (m.coarse.len > 0) m.coarse else m.label;
                if (tag.len > 0) {
                    const mn = @min(tag.len, u_item.mood_buf.len);
                    @memcpy(u_item.mood_buf[0..mn], tag[0..mn]);
                    u_item.mood_len = mn;
                    const pct_f = std.math.clamp(@round(m.confidence * 100.0), 0.0, 100.0);
                    u_item.mood_pct = @intFromFloat(pct_f);
                    u_item.mood_active = mood_active;
                    var jbuf: [64]u8 = undefined;
                    const jmsg = std.mem.print(&jbuf, "mood={s} ({d}%)", .{ tag, u_item.mood_pct }) catch "mood";
                    app.setJevStatusLocked(jmsg);
                }
            }
            u_item.text.appendSlice(app.gpa, transcript) catch return;
            app.items.append(app.gpa, u_item) catch {
                u_item.deinit(app.gpa);
                return;
            };
        }

        const a_item: tui.TranscriptItem = .{ .role = .assistant };
        app.items.append(app.gpa, a_item) catch return;
        assistant_idx = app.items.items.len - 1;
        app.active_assistant_idx = assistant_idx;
        app.state = .thinking;
        sid_copy = app.gpa.dupe(u8, app.session_id) catch return;
        effort_str = app.currentThinkingLocked();
    }
    defer app.gpa.free(sid_copy);

    // 2. Stream LLM turn from `tau daemon` (`POST /sessions/:id/turns`).
    const turn_start_ns = nowNs(app.io);
    const turn_path = app.gpa.print("/sessions/{s}/turns", .{sid_copy}) catch return;
    defer app.gpa.free(turn_path);
    var img_arr: [1][]const u8 = undefined;
    var imgs_slice: []const []const u8 = &.{};
    if (cap_job.uri) |u| {
        img_arr[0] = u;
        imgs_slice = &img_arr;
    }
    const req_payload: protocol.TurnRequest = .{
        .content = effective_content,
        .images = imgs_slice,
        .reasoning_effort = effort_str,
        .source = ctx.source,
        .task_id = ctx.task_id,
    };
    const req_body = std.json.Stringify.valueAlloc(app.gpa, req_payload, .{ .emit_null_optional_fields = false }) catch return;
    defer app.gpa.free(req_body);

    const LiveTtsSession = struct {
        app: *VoiceApp,
        epoch: u64,
        assistant_idx: usize,
        turn_start_ns: i96,
        tts_req_ns: i96,
        client: http.TtsStreamClient,
        reader_thread: ?std.Thread = null,
        finish_sent: bool = false,

        fn start(
            app_ptr: *VoiceApp,
            ep_id: u64,
            a_idx: usize,
            t_start_ns: i96,
        ) ?*@This() {
            app_ptr.mu.lockUncancelable(app_ptr.io);
            const v_name = app_ptr.currentVoiceLocked();
            var v_buf: [32]u8 = @splat(0);
            const v_len = @min(v_name.len, v_buf.len);
            @memcpy(v_buf[0..v_len], v_name[0..v_len]);
            const spd = app_ptr.speed;
            app_ptr.mu.unlock(app_ptr.io);

            const req_ns = nowNs(app_ptr.io);
            const client = http.TtsStreamClient.open(app_ptr.io, app_ptr.endpoint, v_buf[0..v_len], app_ptr.lang, spd) catch return null;
            const sess = app_ptr.gpa.create(@This()) catch {
                var c = client;
                c.close();
                return null;
            };
            sess.* = .{
                .app = app_ptr,
                .epoch = ep_id,
                .assistant_idx = a_idx,
                .turn_start_ns = t_start_ns,
                .tts_req_ns = req_ns,
                .client = client,
            };
            app_ptr.setActiveTtsStream(&sess.client);
            sess.reader_thread = std.Thread.spawn(.{}, readerMain, .{sess}) catch {
                app_ptr.setActiveTtsStream(null);
                sess.client.close();
                app_ptr.gpa.destroy(sess);
                return null;
            };
            return sess;
        }

        fn readerMain(self: *@This()) void {
            const app_ptr = self.app;
            if (!app_ptr.ensurePlayerForEpoch(self.epoch, self.assistant_idx)) {
                self.client.abort();
                return;
            }
            app_ptr.mu.lockUncancelable(app_ptr.io);
            if (app_ptr.epoch.load(.acquire) == self.epoch) app_ptr.state = .speaking;
            app_ptr.mu.unlock(app_ptr.io);

            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(app_ptr.gpa);
            var got_first_audio = false;
            var prev_src_end: usize = 0;

            while (app_ptr.epoch.load(.acquire) == self.epoch and !app_ptr.turn_cancel.load(.acquire)) {
                const frame = self.client.readFrame(app_ptr.gpa, &scratch) orelse break;
                if (frame.tag == 0x11 or frame.tag == 0x12) break;
                if (frame.tag != 0x10 or frame.payload.len == 0) continue;

                app_ptr.mu.lockUncancelable(app_ptr.io);
                if (self.assistant_idx < app_ptr.items.items.len) {
                    const it = &app_ptr.items.items[self.assistant_idx];
                    it.pcm_bytes += frame.payload.len;
                    if (!got_first_audio) {
                        got_first_audio = true;
                        const ttfa = elapsedMs(app_ptr.io, self.turn_start_ns);
                        const http_fb = elapsedMs(app_ptr.io, self.tts_req_ns);
                        if (it.ttfa_ms == null) it.ttfa_ms = ttfa;
                        if (it.tts_http_first_byte_ms == null) it.tts_http_first_byte_ms = http_fb;
                        if (it.tts_queue_wait_ms == null) it.tts_queue_wait_ms = 0;
                    }
                }
                app_ptr.mu.unlock(app_ptr.io);

                var start_ms: u64 = 0;
                var end_ms: u64 = 0;
                if (!app_ptr.no_play) {
                    app_ptr.player_mu.lockUncancelable(app_ptr.io);
                    if (app_ptr.active_player) |*p| {
                        start_ms = p.writtenMs();
                        p.writeBytes(frame.payload) catch {
                            app_ptr.player_mu.unlock(app_ptr.io);
                            break;
                        };
                        end_ms = p.writtenMs();
                    }
                    app_ptr.player_mu.unlock(app_ptr.io);
                } else {
                    const dur_ms: u64 = (frame.payload.len / 2) * 1000 / audio.playback_sample_rate;
                    end_ms = start_ms + dur_ms;
                }

                // Exact frame-level spoken byte alignment from VoXtream3 `phone_emb_max_idx` (`#80`).
                const spoken_end: usize = @intCast(frame.spoken_src_end);
                if (spoken_end >= prev_src_end and end_ms > start_ms) {
                    app_ptr.mu.lockUncancelable(app_ptr.io);
                    app_ptr.heard_mapper.record(app_ptr.gpa, .{
                        .src_start = prev_src_end,
                        .src_end = spoken_end,
                        .audio_start_ms = start_ms,
                        .audio_end_ms = end_ms,
                    }) catch |err| {
                        log.warn("stream heard_mapper record failed: {t}", .{err});
                    };
                    app_ptr.mu.unlock(app_ptr.io);
                    prev_src_end = spoken_end;
                }
            }
        }

        fn sendFinish(self: *@This()) void {
            if (!self.finish_sent) {
                self.finish_sent = true;
                _ = self.client.sendFinish();
            }
        }

        fn joinAndDestroy(self: *@This()) void {
            self.sendFinish();
            if (self.reader_thread) |t| t.join();
            self.app.setActiveTtsStream(null);
            self.client.close();
            self.app.gpa.destroy(self);
        }
    };

    const TurnStreamState = struct {
        app: *VoiceApp,
        epoch: u64,
        assistant_idx: usize,
        turn_start_ns: i96,
        got_first_tok: bool = false,
        wf: splitter.WordFeeder = .{},
        chunks: std.ArrayList(splitter.SpeechChunk) = .empty,
        live_tts: ?*LiveTtsSession = null,
        stream_unsupported: bool = false,

        fn dispatchWordChunk(self: *@This(), ch: splitter.SpeechChunk) void {
            self.app.mu.lockUncancelable(self.app.io);
            if (self.assistant_idx < self.app.items.items.len) {
                const it = &self.app.items.items[self.assistant_idx];
                if (it.first_chunk_ms == null) {
                    it.first_chunk_ms = elapsedMs(self.app.io, self.turn_start_ns);
                    it.chunk0_bytes = ch.text.len;
                }
            }
            self.app.mu.unlock(self.app.io);

            // If previous segment finished (e.g. pre-tool announcement), wait for it cleanly
            // before opening the next continuous stream segment.
            if (self.live_tts) |lt| {
                if (lt.finish_sent) {
                    lt.joinAndDestroy();
                    self.live_tts = null;
                }
            }
            if (self.live_tts == null and !self.stream_unsupported) {
                if (LiveTtsSession.start(self.app, self.epoch, self.assistant_idx, self.turn_start_ns)) |sess| {
                    self.live_tts = sess;
                } else {
                    self.stream_unsupported = true;
                }
            }
            if (self.live_tts) |lt| {
                const ok = lt.client.sendText(ch.text, @intCast(ch.src_end));
                var owned = ch;
                owned.deinit(self.app.gpa);
                if (!ok) {
                    lt.joinAndDestroy();
                    self.live_tts = null;
                }
                return;
            }
            // Fallback to chunked `POST /v1/audio/speech` if server does not support `#80` upgrade.
            self.app.enqueueTts(self.epoch, self.assistant_idx, ch, self.turn_start_ns, true);
        }

        fn onJsonLine(raw_ctx: *anyopaque, json_payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            if (self.app.epoch.load(.acquire) != self.epoch) return;

            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.app.gpa, json_payload, .{
                .ignore_unknown_fields = true,
            }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;

            switch (ev.type) {
                .reasoning => {
                    if (ev.text) |t| {
                        self.app.mu.lockUncancelable(self.app.io);
                        if (self.assistant_idx < self.app.items.items.len) {
                            const it = &self.app.items.items[self.assistant_idx];
                            if (!self.got_first_tok) {
                                self.got_first_tok = true;
                                it.ttft_ms = elapsedMs(self.app.io, self.turn_start_ns);
                            }
                            it.thoughts.appendSlice(self.app.gpa, t) catch |err| {
                                log.warn("voice thoughts append failed: {t}", .{err});
                            };
                        }
                        self.app.mu.unlock(self.app.io);
                    }
                },
                .delta => {
                    if (ev.text) |t| {
                        self.app.mu.lockUncancelable(self.app.io);
                        if (self.assistant_idx < self.app.items.items.len) {
                            const it = &self.app.items.items[self.assistant_idx];
                            if (!self.got_first_tok) {
                                self.got_first_tok = true;
                                it.ttft_ms = elapsedMs(self.app.io, self.turn_start_ns);
                            }
                            it.text.appendSlice(self.app.gpa, t) catch |err| {
                                log.warn("voice delta append failed: {t}", .{err});
                            };
                        }
                        self.app.mu.unlock(self.app.io);

                        self.chunks.clearRetainingCapacity();
                        self.wf.pushDelta(self.app.gpa, t, &self.chunks) catch return;
                        for (self.chunks.items) |ch| {
                            self.dispatchWordChunk(ch);
                        }
                        self.chunks.clearRetainingCapacity();
                    }
                },
                .tool_start, .tool_call_request => {
                    // Flush any pre-tool announcement words and close the current TTS segment
                    // immediately so the user hears it while the tool executes on CPU.
                    self.chunks.clearRetainingCapacity();
                    self.wf.finish(self.app.gpa, &self.chunks) catch |err| {
                        log.warn("voice pre-tool word feeder finish failed: {t}", .{err});
                    };
                    for (self.chunks.items) |ch| {
                        self.dispatchWordChunk(ch);
                    }
                    self.chunks.clearRetainingCapacity();
                    if (self.live_tts) |lt| lt.sendFinish();

                    var added_sep = false;
                    self.app.mu.lockUncancelable(self.app.io);
                    if (ev.name) |n| {
                        if (std.mem.eql(u8, n, "delegate_async")) self.app.active_tasks += 1;
                    }
                    if (self.assistant_idx < self.app.items.items.len) {
                        const it = &self.app.items.items[self.assistant_idx];
                        if (it.text.items.len > 0) {
                            const last = it.text.items[it.text.items.len - 1];
                            if (last != '\n' and last != ' ') {
                                if (it.text.append(self.app.gpa, '\n')) |_| {
                                    added_sep = true;
                                } else |err| {
                                    log.warn("voice pre-tool newline append failed: {t}", .{err});
                                }
                            }
                        }
                        if (ev.name) |n| {
                            if (it.tools_note.items.len > 0) it.tools_note.appendSlice(self.app.gpa, " · ") catch |err| {
                                log.warn("tools_note sep failed: {t}", .{err});
                            };
                            const icon: []const u8 = if (std.mem.eql(u8, n, "delegate_async")) "⚡" else "⚙";
                            it.tools_note.print(self.app.gpa, "{s} {s}", .{ icon, n }) catch |err| {
                                log.warn("tools_note append failed: {t}", .{err});
                            };
                        }
                    }
                    self.app.mu.unlock(self.app.io);
                    // Keep word feeder's `raw` byte offsets 1:1 aligned with `it.text`.
                    if (added_sep) {
                        self.wf.raw.append(self.app.gpa, '\n') catch |err| {
                            log.warn("voice feeder sep align failed: {t}", .{err});
                        };
                        self.wf.cursor = self.wf.raw.items.len;
                    }
                },
                .@"error" => {
                    self.app.mu.lockUncancelable(self.app.io);
                    self.app.setNoticeLocked(ev.message orelse "turn error");
                    self.app.mu.unlock(self.app.io);
                },
                .usage, .turn_done => {
                    self.app.mu.lockUncancelable(self.app.io);
                    if (self.assistant_idx < self.app.items.items.len) {
                        const it = &self.app.items.items[self.assistant_idx];
                        if (ev.prompt_tokens) |pt| it.prompt_tokens = pt;
                        if (ev.cached_tokens) |ct| it.cached_tokens = ct;
                    }
                    self.app.mu.unlock(self.app.io);
                },
                .tool_end, .task_done => {},
            }
        }
    };

    var st: TurnStreamState = .{
        .app = app,
        .epoch = ep,
        .assistant_idx = assistant_idx,
        .turn_start_ns = turn_start_ns,
    };
    defer {
        if (st.live_tts) |lt| lt.joinAndDestroy();
        for (st.chunks.items) |*c| c.deinit(app.gpa);
        st.chunks.deinit(app.gpa);
        st.wf.deinit(app.gpa);
    }

    http.postSseCancelable(
        app.gpa,
        app.io,
        app.endpoint,
        turn_path,
        req_body,
        &app.turn_cancel,
        .{ .ctx = &st, .onJsonLineFn = TurnStreamState.onJsonLine },
    ) catch |err| {
        if (app.epoch.load(.acquire) == ep) {
            app.mu.lockUncancelable(app.io);
            app.setNoticeLocked(switch (err) {
                error.DaemonNotRunning => "tau daemon disconnected",
                else => "LLM stream error",
            });
            app.mu.unlock(app.io);
        }
    };

    // Flush trailing words into the active continuous TTS stream (or fallback queue).
    if (app.epoch.load(.acquire) == ep and !app.turn_cancel.load(.acquire)) {
        st.chunks.clearRetainingCapacity();
        st.wf.finish(app.gpa, &st.chunks) catch |err| {
            log.warn("word feeder finish failed: {t}", .{err});
        };
        for (st.chunks.items) |ch| {
            st.dispatchWordChunk(ch);
        }
        st.chunks.clearRetainingCapacity();
    }
    if (st.live_tts) |lt| {
        lt.joinAndDestroy();
        st.live_tts = null;
    }

    app.mu.lockUncancelable(app.io);
    if (app.epoch.load(.acquire) == ep) {
        app.turn_stream_done = true;
    }
    app.mu.unlock(app.io);
    app.tts_mu.lockUncancelable(app.io);
    app.tts_cond.signal(app.io);
    app.tts_mu.unlock(app.io);
}

fn warmWorkerMain(app: *VoiceApp) void {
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

fn ttsWorkerMain(app: *VoiceApp) void {
    while (!app.quit_flag.load(.acquire)) {
        var next_job: ?TtsJob = null;
        app.tts_mu.lockUncancelable(app.io);
        if (app.tts_queue.items.len > 0) {
            next_job = app.tts_queue.orderedRemove(0);
        }
        app.tts_mu.unlock(app.io);

        if (next_job == null) {
            // If no more jobs and the current turn finished streaming, drain player cleanly.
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
            // Instant wakeup via condition variable (`#79`, 0 ms queue wait instead of 15 ms poll).
            // Re-check `turn_stream_done` after acquiring `tts_mu` so a signal from `turnWorkerMain`
            // setting `turn_stream_done = true` can never be missed.
            app.tts_mu.lockUncancelable(app.io);
            app.mu.lockUncancelable(app.io);
            const done_now = app.turn_stream_done;
            app.mu.unlock(app.io);
            if (app.tts_queue.items.len == 0 and !app.quit_flag.load(.acquire) and (done_streaming or !done_now)) {
                app.tts_cond.waitUncancelable(app.io, &app.tts_mu);
            }
            app.tts_mu.unlock(app.io);
            continue;
        }

        var job = next_job.?;
        defer job.deinit(app.gpa);

        if (job.epoch != app.epoch.load(.acquire) or app.turn_cancel.load(.acquire)) {
            continue;
        }

        const q_wait_ms = elapsedMs(app.io, job.enqueue_ns);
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
                const spawn_t0 = nowNs(app.io);
                app.active_player = audio.Player.start(app.io) catch {
                    app.mu.lockUncancelable(app.io);
                    app.setNoticeLocked(if (comptime builtin.os.tag == .macos)
                        "playback failed (brew install sox)"
                    else
                        "playback failed (need pw-cat or pacat)");
                    app.mu.unlock(app.io);
                    continue;
                };
                const spawn_ms = elapsedMs(app.io, spawn_t0);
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

        // Stream raw s16le 24 kHz PCM from `tau daemon` `/v1/audio/speech`.
        const SpeechPayload = struct {
            model: []const u8 = "voxtream3",
            input: []const u8,
            voice: []const u8,
            language: []const u8,
            response_format: []const u8 = "pcm",
            speed: f32,
        };
        const speech_json = std.json.Stringify.valueAlloc(app.gpa, SpeechPayload{
            .input = job.chunk.text,
            .voice = job.voice[0..job.voice_len],
            .language = job.lang[0..job.lang_len],
            .speed = job.speed,
        }, .{}) catch continue;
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
                            const ttfa = elapsedMs(self.app.io, self.turn_start_ns);
                            const http_fb = elapsedMs(self.app.io, self.tts_req_ns);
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
            .tts_req_ns = nowNs(app.io),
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

        // Record audio span for accurate barge-in `heard_bytes`.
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
}

fn eventsWorkerMain(app: *VoiceApp) void {
    var cursor: u64 = 0;
    while (!app.quit_flag.load(.acquire)) {
        app.mu.lockUncancelable(app.io);
        const sid = app.gpa.dupe(u8, app.session_id) catch {
            app.mu.unlock(app.io);
            return;
        };
        app.mu.unlock(app.io);
        defer app.gpa.free(sid);

        const path = app.gpa.print("/sessions/{s}/events?after={d}&wait_ms=2500", .{ sid, cursor }) catch return;
        defer app.gpa.free(path);

        const EvSink = struct {
            app: *VoiceApp,
            cursor: *u64,

            fn onJsonLine(raw_ctx: *anyopaque, payload: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx));
                const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.app.gpa, payload, .{
                    .ignore_unknown_fields = true,
                }) catch return;
                defer parsed.deinit();
                const ev = parsed.value;
                self.cursor.* += 1;

                if (ev.type == .task_done) {
                    const summary = ev.text orelse ev.message orelse "tâche terminée";
                    const tid = ev.task_id orelse "task";
                    const status = ev.status orelse "done";
                    self.app.handleTaskDone(tid, status, summary);
                }
            }
        };

        var ev_sink: EvSink = .{ .app = app, .cursor = &cursor };
        http.getSseCancelable(
            app.gpa,
            app.io,
            app.endpoint,
            path,
            &app.quit_flag,
            .{ .ctx = &ev_sink, .onJsonLineFn = EvSink.onJsonLine },
        ) catch {
            app.io.sleep(.fromMilliseconds(400), .awake) catch |err| {
                log.warn("events worker backoff sleep interrupted: {t}", .{err});
            };
        };
    }
}

/// Background full-duplex hands-free controller (headset target):
/// - Tier 2: Semantic EOU (`POST /v1/audio/decide?preset=eou`, ~10 ms) on pauses >= 360 ms so
///   mid-thought hesitations ("euh...") stay open while completed turns trigger STT immediately.
/// - Tier 3: Smart barge-in (`POST /v1/audio/decide?preset=barge_in`, ~10 ms) while `tau` is
///   `.speaking` / `.thinking`: ignores brief backchannels ("ouais", "ok", "mmh") and cuts TTS
///   immediately on real interruptions while preserving the opening words for STT.
fn handsFreeWorkerMain(app: *VoiceApp) void {
    var eou_checked_voice: u64 = 0;
    var eou_rechecked: bool = false;
    var barge_checked_start: u64 = 0;

    while (!app.quit_flag.load(.acquire)) {
        const enabled = app.hands_free.load(.acquire);
        if (!enabled) {
            app.stopContinuousMic();
            eou_checked_voice = 0;
            eou_rechecked = false;
            barge_checked_start = 0;
            app.io.sleep(.fromMilliseconds(50), .awake) catch break;
            continue;
        }

        // Lazily start continuous mic once hands-free is active.
        var mic: *audio.ContinuousMic = undefined;
        {
            app.mic_mu.lockUncancelable(app.io);
            if (app.continuous_mic == null) {
                if (audio.ContinuousMic.start(app.gpa, app.io)) |m| {
                    app.continuous_mic = m;
                } else |_| {
                    app.mic_mu.unlock(app.io);
                    app.hands_free.store(false, .release);
                    app.mu.lockUncancelable(app.io);
                    app.setNoticeLocked("hands-free mic failed");
                    app.mu.unlock(app.io);
                    continue;
                }
            }
            mic = app.continuous_mic.?;
            app.mic_mu.unlock(app.io);
        }

        if (app.ptt_active.load(.acquire) or app.mic_muted.load(.acquire)) {
            app.io.sleep(.fromMilliseconds(25), .awake) catch break;
            continue;
        }

        const vad = mic.snapshot();
        app.mu.lockUncancelable(app.io);
        const cur_state = app.state;
        const is_hf_rec = app.hf_recording;
        app.mu.unlock(app.io);

        switch (cur_state) {
            .idle => {
                if (vad.in_speech) {
                    app.mu.lockUncancelable(app.io);
                    if (app.state == .idle and !app.ptt_active.load(.acquire) and !app.mic_muted.load(.acquire)) {
                        app.state = .recording;
                        app.hf_recording = true;
                        app.eou_holding = false;
                        app.notice_len = 0;
                    }
                    app.mu.unlock(app.io);
                    eou_checked_voice = 0;
                    eou_rechecked = false;
                }
            },
            .recording => {
                if (is_hf_rec and vad.in_speech) {
                    // User resumed speaking after an EOU hold -> clear hold badge.
                    if (vad.silence_ms < 200) {
                        app.mu.lockUncancelable(app.io);
                        app.eou_holding = false;
                        app.mu.unlock(app.io);
                    }
                    var should_commit = false;
                    if (vad.speech_ms >= 26_000 or vad.silence_ms >= 1800) {
                        should_commit = true;
                        app.mu.lockUncancelable(app.io);
                        app.setJevStatusLocked("EOU timeout -> send");
                        app.mu.unlock(app.io);
                    } else if (vad.silence_ms >= 360 and vad.speech_ms >= 220) {
                        const first_check = (vad.last_voice_sample != eou_checked_voice);
                        const second_check = (!eou_rechecked and vad.silence_ms >= 1200);
                        if (first_check or second_check) {
                            if (mic.extractTailDecisionWav(app.gpa, 8000) catch null) |wav| {
                                defer app.gpa.free(wav);
                                if (http.postAudioDecide(app.gpa, app.io, app.endpoint, "eou", wav)) |dec| {
                                    const thresh: f32 = if (second_check) 0.40 else 0.50;
                                    var jbuf: [64]u8 = undefined;
                                    if (dec.probability >= thresh) {
                                        should_commit = true;
                                        const jmsg = std.mem.print(&jbuf, "EOU ✓ p={d:.2} ({d:.0}ms)", .{ dec.probability, dec.elapsed_ms }) catch "EOU ✓";
                                        app.mu.lockUncancelable(app.io);
                                        app.eou_holding = false;
                                        app.setJevStatusLocked(jmsg);
                                        app.mu.unlock(app.io);
                                    } else {
                                        const jmsg = std.mem.print(&jbuf, "EOU hold p={d:.2} ({d:.0}ms)", .{ dec.probability, dec.elapsed_ms }) catch "EOU hold";
                                        app.mu.lockUncancelable(app.io);
                                        if (app.state == .recording and app.hf_recording) {
                                            app.eou_holding = true;
                                            app.setJevStatusLocked(jmsg);
                                        }
                                        app.mu.unlock(app.io);
                                    }
                                    eou_checked_voice = vad.last_voice_sample;
                                    if (second_check) eou_rechecked = true;
                                } else |_| {
                                    // Jev unavailable on server -> clean silence-based fallback (850 ms).
                                    if (vad.silence_ms >= 850) {
                                        should_commit = true;
                                        app.mu.lockUncancelable(app.io);
                                        app.setJevStatusLocked("EOU offline (silence)");
                                        app.mu.unlock(app.io);
                                    }
                                }
                            }
                        }
                    }

                    if (should_commit) {
                        var clip_opt = mic.takeUtteranceClip(app.gpa) catch null;
                        app.mu.lockUncancelable(app.io);
                        app.hf_recording = false;
                        app.eou_holding = false;
                        app.mu.unlock(app.io);
                        eou_checked_voice = 0;
                        eou_rechecked = false;

                        if (clip_opt) |*clip| {
                            if (clip.has_speech and clip.duration_ms >= 150) {
                                app.launchTurnWorker(clip.*, null, null, null);
                            } else {
                                clip.deinit(app.gpa);
                                app.mu.lockUncancelable(app.io);
                                if (app.state == .recording) app.state = .idle;
                                app.mu.unlock(app.io);
                            }
                        } else {
                            app.mu.lockUncancelable(app.io);
                            if (app.state == .recording) app.state = .idle;
                            app.mu.unlock(app.io);
                        }
                    }
                }
            },
            .speaking, .thinking => {
                // Tier 3: Full-duplex smart barge-in vs backchannel (`preset=barge_in`).
                if (vad.in_speech and vad.speech_ms >= 260 and vad.utt_start_sample != barge_checked_start) {
                    const brief_done = vad.silence_ms >= 160;
                    const sustained = vad.speech_ms >= 700;
                    if (brief_done or sustained) {
                        barge_checked_start = vad.utt_start_sample;
                        var is_backchannel = false;
                        var dec_opt: ?http.AudioDecideResult = null;
                        if (vad.speech_ms < 1200) {
                            if (mic.extractTailDecisionWav(app.gpa, 4000) catch null) |wav| {
                                defer app.gpa.free(wav);
                                if (http.postAudioDecide(app.gpa, app.io, app.endpoint, "barge_in", wav)) |dec| {
                                    dec_opt = dec;
                                    if (dec.probability >= 0.60) {
                                        is_backchannel = true;
                                    }
                                } else |_| {
                                    // Jev unavailable -> treat sustained speech as normal barge-in.
                                }
                            }
                        }

                        var jbuf: [64]u8 = undefined;
                        if (is_backchannel) {
                            mic.resetUtterance();
                            const jmsg = if (dec_opt) |d|
                                std.mem.print(&jbuf, "backchannel ✓ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "backchannel ✓"
                            else
                                "backchannel ✓";
                            app.mu.lockUncancelable(app.io);
                            app.setJevStatusLocked(jmsg);
                            app.mu.unlock(app.io);
                        } else {
                            // Real interruption: cut TTS (<5 ms, exact heard_bytes) and keep
                            // capturing the user's ongoing utterance seamlessly!
                            app.interruptActive();
                            const jmsg = if (dec_opt) |d|
                                std.mem.print(&jbuf, "barge-in ✂ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "barge-in ✂"
                            else
                                "barge-in ✂";
                            app.mu.lockUncancelable(app.io);
                            app.state = .recording;
                            app.hf_recording = true;
                            app.eou_holding = false;
                            app.setJevStatusLocked(jmsg);
                            app.mu.unlock(app.io);
                            eou_checked_voice = 0;
                            eou_rechecked = false;
                        }
                    }
                }
            },
            .transcribing => {
                // Avoid double-triggering while previous clip is transcribing (~150 ms).
            },
        }

        app.io.sleep(.fromMilliseconds(25), .awake) catch break;
    }

    app.stopContinuousMic();
}

fn openTuiLogFile(io: std.Io, path_opt: ?[]const u8) ?std.Io.File {
    const path = path_opt orelse return null;
    if (std.Io.Dir.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch return null;
    }
    return std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch null;
}

/// Runs the interactive `tau voice` TUI (or `--once` headless one-shot mode) and
/// returns a POSIX exit code (`0` OK, `1` runtime error).
pub fn run(gpa: Allocator, io: std.Io, opts: VoiceOptions) u8 {
    // 1. Verify `tau daemon` is reachable before entering alt-screen.
    var health = http.requestJson(gpa, io, opts.endpoint, "GET", "/health", null) catch {
        writeErr("tau voice: daemon is not running (start with: tau daemon)\n");
        return 1;
    };
    defer health.deinit(gpa);
    if (health.status != 200) {
        writeErr("tau voice: daemon /health returned non-200\n");
        return 1;
    }

    // 2. Resume explicit `-s <id>` or create a fresh voice-persona session on `tau daemon`.
    const sid = if (opts.session_id) |existing|
        gpa.dupe(u8, existing) catch return 1
    else
        createVoiceSession(gpa, io, opts.endpoint, opts.cwd, opts.persona orelse default_voice_persona) catch {
            writeErr("tau voice: failed to create voice session on tau daemon\n");
            return 1;
        };

    if (opts.bench_text != null or opts.bench_wav != null) {
        return runBench(gpa, io, opts, sid);
    }

    if (opts.once) {
        return runOnce(gpa, io, opts, sid);
    }

    const tui_log_file: ?std.Io.File = openTuiLogFile(io, opts.log_path);
    defer if (tui_log_file) |f| f.close(io);
    if (tui_log_file) |f| {
        protocol.logging.enterTuiMode(f.handle);
    }

    var term = tui.Terminal.enter() catch {
        protocol.logging.leaveTuiMode();
        gpa.free(sid);
        writeErr("tau voice: stdout/stdin is not a TTY (use --once for headless mode)\n");
        return 1;
    };
    defer term.deinit();

    var app = VoiceApp.init(gpa, io, opts, sid);
    defer app.deinit();

    app.tts_thread = std.Thread.spawn(.{}, ttsWorkerMain, .{&app}) catch {
        writeErr("tau voice: failed to start TTS worker thread\n");
        return 1;
    };
    app.events_thread = std.Thread.spawn(.{}, eventsWorkerMain, .{&app}) catch null;
    app.hands_free_thread = std.Thread.spawn(.{}, handsFreeWorkerMain, .{&app}) catch null;
    app.triggerTtsWarmAsync();

    app.render(term.kitty_seen);

    while (!app.quit_flag.load(.acquire)) {
        const raw_key = term.pollKey(33); // ~30 fps UI refresh for VU meter & streaming text
        const key_opt = if (raw_key) |dk| tui.mapKey(dk) else null;
        if (key_opt) |key| {
            switch (key) {
                .quit => {
                    app.quit_flag.store(true, .release);
                    break;
                },
                .space_press => {
                    if (app.hands_free.load(.acquire)) {
                        app.toggleHandsFreeMute();
                    } else if (app.force_toggle) {
                        if (app.recorder != null) app.stopRecordingAndSubmit() else app.startRecording();
                    } else {
                        app.startRecording();
                    }
                },
                .space_release => {
                    if (!app.hands_free.load(.acquire) and !app.force_toggle and app.recorder != null) {
                        app.stopRecordingAndSubmit();
                    }
                },
                .space_legacy => {
                    if (app.hands_free.load(.acquire)) {
                        app.toggleHandsFreeMute();
                    } else if (app.recorder != null) {
                        app.stopRecordingAndSubmit();
                    } else {
                        app.startRecording();
                    }
                },
                .cycle_thinking => {
                    app.mu.lockUncancelable(io);
                    app.thinking_idx = (app.thinking_idx + 1) % thinking_levels.len;
                    var nbuf: [48]u8 = undefined;
                    const msg = std.mem.print(&nbuf, "thinking: {s}", .{app.currentThinkingLocked()}) catch "thinking updated";
                    app.setNoticeLocked(msg);
                    app.mu.unlock(io);
                },
                .speed_up => {
                    app.mu.lockUncancelable(io);
                    app.speed = @min(1.5, @round((app.speed + 0.1) * 10.0) / 10.0);
                    var nbuf: [48]u8 = undefined;
                    const msg = std.mem.print(&nbuf, "speed: {d:.1}x", .{app.speed}) catch "speed updated";
                    app.setNoticeLocked(msg);
                    app.mu.unlock(io);
                },
                .speed_down => {
                    app.mu.lockUncancelable(io);
                    app.speed = @max(0.5, @round((app.speed - 0.1) * 10.0) / 10.0);
                    var nbuf: [48]u8 = undefined;
                    const msg = std.mem.print(&nbuf, "speed: {d:.1}x", .{app.speed}) catch "speed updated";
                    app.setNoticeLocked(msg);
                    app.mu.unlock(io);
                },
                .cycle_voice => {
                    app.mu.lockUncancelable(io);
                    app.custom_voice = null;
                    app.voice_idx = (app.voice_idx + 1) % available_voices.len;
                    var nbuf: [48]u8 = undefined;
                    const msg = std.mem.print(&nbuf, "voice: {s}", .{app.currentVoiceLocked()}) catch "voice updated";
                    app.setNoticeLocked(msg);
                    app.mu.unlock(io);
                },
                .toggle_screen => {
                    app.mu.lockUncancelable(io);
                    app.screen_vision = !app.screen_vision;
                    app.setNoticeLocked(if (app.screen_vision) "live desktop vision: ON" else "live desktop vision: OFF");
                    app.mu.unlock(io);
                },
                .toggle_hands_free => {
                    const next = !app.hands_free.load(.acquire);
                    app.hands_free.store(next, .release);
                    app.mic_muted.store(false, .release);
                    app.mu.lockUncancelable(io);
                    if (!next and app.hf_recording) {
                        app.hf_recording = false;
                        app.eou_holding = false;
                        if (app.state == .recording) app.state = .idle;
                    }
                    app.setNoticeLocked(if (next) "hands-free: ON ([SPACE] mute)" else "hands-free: OFF (PTT)");
                    app.mu.unlock(io);
                },
                .toggle_thoughts => {
                    app.mu.lockUncancelable(io);
                    app.show_thoughts = !app.show_thoughts;
                    app.setNoticeLocked(if (app.show_thoughts) "thoughts: shown" else "thoughts: hidden");
                    app.mu.unlock(io);
                },
                .replay => app.replayLastAssistant(),
                .clear_session => app.resetNewSession(),
                .scroll_up => {
                    app.mu.lockUncancelable(io);
                    app.scroll_offset += 3;
                    app.mu.unlock(io);
                },
                .scroll_down => {
                    app.mu.lockUncancelable(io);
                    app.scroll_offset = if (app.scroll_offset >= 3) app.scroll_offset - 3 else 0;
                    app.mu.unlock(io);
                },
            }
        }
        app.render(term.kitty_seen);
    }

    return 0;
}

/// Headless one-shot mode (`tau voice --once`): records until Enter, transcribes,
/// streams reply to speakers, prints transcript to stdout, and exits.
fn runOnce(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) u8 {
    var app = VoiceApp.init(gpa, io, opts, sid);
    defer app.deinit();

    app.tts_thread = std.Thread.spawn(.{}, ttsWorkerMain, .{&app}) catch return 1;
    writeErr("tau voice --once: recording... press Enter to send\n");
    app.startRecording();
    if (app.recorder == null) return 1;

    var buf: [16]u8 = undefined;
    readStdinOnce(&buf);
    app.stopRecordingAndSubmit();

    if (app.turn_thread) |t| {
        t.join();
        app.turn_thread = null;
    }
    // Wait for TTS queue + playback to finish cleanly.
    while (true) {
        app.tts_mu.lockUncancelable(io);
        const q_empty = app.tts_queue.items.len == 0;
        app.tts_mu.unlock(io);
        app.mu.lockUncancelable(io);
        const idle = (app.state == .idle);
        app.mu.unlock(io);
        if (q_empty and idle) break;
        io.sleep(.fromMilliseconds(25), .awake) catch break;
    }

    app.mu.lockUncancelable(io);
    defer app.mu.unlock(io);
    for (app.items.items) |it| {
        if (it.role == .assistant and it.text.items.len > 0) {
            writeOut(it.text.items);
            writeOut("\n");
        }
    }
    return 0;
}

/// Reproducible headless TTFA benchmark (`--bench-text` / `--bench-wav`, `#78`):
/// executes the exact `VoiceApp` pipeline and prints a structured hop-by-hop latency
/// breakdown to stdout.
fn runBench(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) u8 {
    var app = VoiceApp.init(gpa, io, opts, sid);
    defer app.deinit();

    app.tts_thread = std.Thread.spawn(.{}, ttsWorkerMain, .{&app}) catch return 1;
    app.triggerTtsWarmAsync();

    var clip: audio.RecordedClip = .{
        .wav = gpa.alloc(u8, 0) catch return 1,
        .duration_ms = 0,
        .has_speech = true,
    };
    var preset_text: ?[]u8 = null;

    if (opts.bench_wav) |wav_path| {
        gpa.free(clip.wav);
        clip.wav = std.Io.Dir.cwd().readFileAlloc(io, wav_path, gpa, .limited(32 << 20)) catch {
            writeErr("tau voice --bench-wav: failed reading WAV file\n");
            return 1;
        };
    } else if (opts.bench_text) |txt| {
        preset_text = gpa.dupe(u8, txt) catch {
            clip.deinit(gpa);
            return 1;
        };
    }

    const new_epoch = app.epoch.fetchAdd(1, .acq_rel) + 1;
    app.turn_cancel.store(false, .release);
    app.mu.lockUncancelable(io);
    app.state = if (preset_text != null) .thinking else .transcribing;
    app.turn_stream_done = false;
    app.heard_mapper.reset();
    app.mu.unlock(io);

    const ctx = gpa.create(TurnCtx) catch {
        clip.deinit(gpa);
        if (preset_text) |pt| gpa.free(pt);
        return 1;
    };
    ctx.* = .{
        .app = &app,
        .clip = clip,
        .preset_text = preset_text,
        .epoch = new_epoch,
    };
    app.turn_thread = std.Thread.spawn(.{}, turnWorkerMain, .{ctx}) catch {
        ctx.clip.deinit(gpa);
        if (ctx.preset_text) |pt| gpa.free(pt);
        gpa.destroy(ctx);
        return 1;
    };

    if (app.turn_thread) |t| {
        t.join();
        app.turn_thread = null;
    }
    while (true) {
        app.tts_mu.lockUncancelable(io);
        const q_empty = app.tts_queue.items.len == 0;
        app.tts_mu.unlock(io);
        app.mu.lockUncancelable(io);
        const idle = (app.state == .idle);
        app.mu.unlock(io);
        if (q_empty and idle) break;
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }

    app.mu.lockUncancelable(io);
    defer app.mu.unlock(io);
    var stt_ms: u64 = 0;
    for (app.items.items) |it| {
        if (it.role == .user) {
            if (it.stt_ms) |ms| stt_ms = ms;
        } else if (it.role == .assistant) {
            const ttft = it.ttft_ms orelse 0;
            const first_chunk = it.first_chunk_ms orelse 0;
            const split_wait = if (first_chunk > ttft) first_chunk - ttft else 0;
            const q_wait = it.tts_queue_wait_ms orelse 0;
            const p_spawn = it.player_spawn_ms orelse 0;
            const tts_http = it.tts_http_first_byte_ms orelse 0;
            const ttfa = it.ttfa_ms orelse 0;
            const pct: u64 = if (it.prompt_tokens > 0) @as(u64, it.cached_tokens) * 100 / it.prompt_tokens else 0;
            const audio_ms = (it.pcm_bytes / 2) * 1000 / audio.playback_sample_rate;
            const line = gpa.print(
                "session={s} stt={d}ms ttft={d}ms (kv={d}/{d} {d}%) split_wait={d}ms (chunk0={d}B) q_wait={d}ms player_spawn={d}ms tts_http_fb={d}ms ttfa={d}ms e2e={d}ms audio={d}ms\nreply: {s}\n",
                .{
                    app.session_id,
                    stt_ms,
                    ttft,
                    it.cached_tokens,
                    it.prompt_tokens,
                    pct,
                    split_wait,
                    it.chunk0_bytes,
                    q_wait,
                    p_spawn,
                    tts_http,
                    ttfa,
                    stt_ms + ttfa,
                    audio_ms,
                    it.text.items,
                },
            ) catch return 1;
            defer gpa.free(line);
            writeOut(line);
        }
    }
    return 0;
}

fn createVoiceSession(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    cwd: []const u8,
    persona: []const u8,
) error{ OutOfMemory, RequestFailed }![]u8 {
    const req: protocol.CreateSessionRequest = .{
        .cwd = cwd,
        .persona = persona,
    };
    const body = try std.json.Stringify.valueAlloc(gpa, req, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/sessions", body) catch return error.RequestFailed;
    defer resp.deinit(gpa);
    if (resp.status != 200 and resp.status != 201) return error.RequestFailed;

    const parsed = std.json.parseFromSlice(protocol.SessionSummary, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return error.RequestFailed;
    defer parsed.deinit();
    return try gpa.dupe(u8, parsed.value.id);
}

fn sendDaemonCancelAndHeard(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    sid: []const u8,
    heard_opt: ?usize,
) void {
    const cancel_path = gpa.print("/sessions/{s}/cancel", .{sid}) catch return;
    defer gpa.free(cancel_path);
    if (http.requestJson(gpa, io, endpoint, "POST", cancel_path, "{}")) |*r_const| {
        var r = r_const.*;
        r.deinit(gpa);
    } else |err| {
        log.warn("voice cancel notify failed: {t}", .{err});
    }

    if (heard_opt) |hb| {
        const heard_path = gpa.print("/sessions/{s}/heard", .{sid}) catch return;
        defer gpa.free(heard_path);
        const hbody = std.json.Stringify.valueAlloc(gpa, protocol.HeardRequest{
            .heard_bytes = hb,
        }, .{ .emit_null_optional_fields = false }) catch return;
        defer gpa.free(hbody);
        if (http.requestJson(gpa, io, endpoint, "PATCH", heard_path, hbody)) |*r_const| {
            var r = r_const.*;
            r.deinit(gpa);
        } else |err| {
            log.warn("voice heard notify failed: {t}", .{err});
        }
    }
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn elapsedMs(io: std.Io, start_ns: i96) u64 {
    const now = nowNs(io);
    return if (now > start_ns) @intCast(@divTrunc(now - start_ns, std.time.ns_per_ms)) else 0;
}

fn readStdinOnce(buf: []u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.read(0, buf.ptr, buf.len);
    }
}

fn writeOut(msg: []const u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.write(1, msg.ptr, msg.len);
    }
}

fn writeErr(msg: []const u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.write(2, msg.ptr, msg.len);
    }
}

test "VoiceApp recording deferral buffers task_done and bundles onto user utterance (#76)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = try gpa.dupe(u8, "s-test-rec");
    var app = VoiceApp.init(gpa, io, .{
        .endpoint = .{ .unix = "/tmp/nonexistent-tau-test.sock" },
        .no_play = true,
    }, sid);
    defer app.deinit();

    // Simulate user actively holding [SPACE] (`state == .recording`).
    app.state = .recording;
    app.active_tasks = 1;
    app.handleTaskDone("t-7", "done", "Le build passe enfin.");

    // Recording must NOT be interrupted; task note is buffered for bundling.
    try std.testing.expectEqual(tui.VoiceState.recording, app.state);
    try std.testing.expectEqual(@as(u32, 0), app.active_tasks);
    try std.testing.expect(app.pending_task_notes.items.len > 0);
    try std.testing.expect(app.turn_thread == null);

    // When user finishes speaking, pending task notes bundle ahead of the utterance and clear.
    const bundled = app.drainAndBundlePendingTasks("Quoi de neuf sur le build ?").?;
    defer gpa.free(bundled);
    try std.testing.expect(std.mem.find(u8, bundled, "[async task t-7 (done) completed") != null);
    try std.testing.expect(std.mem.find(u8, bundled, "Le build passe enfin.") != null);
    try std.testing.expect(std.mem.find(u8, bundled, "[user utterance]\nQuoi de neuf sur le build ?") != null);
    try std.testing.expectEqual(@as(usize, 0), app.pending_task_notes.items.len);
}

test "VoiceApp speaking self-interrupt records exact heard_bytes cut on active assistant item (#76)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = try gpa.dupe(u8, "s-test-cut");
    var app = VoiceApp.init(gpa, io, .{
        .endpoint = .{ .unix = "/tmp/nonexistent-tau-test.sock" },
        .no_play = true,
    }, sid);
    defer app.deinit();

    var it: tui.TranscriptItem = .{ .role = .assistant };
    const full = "Bonjour, je vérifie la configuration de ton serveur maintenant.";
    try it.text.appendSlice(gpa, full);
    try app.items.append(gpa, it);
    app.active_assistant_idx = 0;
    app.state = .speaking;

    // Record two spoken spans (0..25 bytes = 0..1000ms, 25..full.len = 1000..2500ms).
    try app.heard_mapper.record(gpa, .{ .src_start = 0, .src_end = 25, .audio_start_ms = 0, .audio_end_ms = 1000 });
    try app.heard_mapper.record(gpa, .{ .src_start = 25, .src_end = full.len, .audio_start_ms = 1000, .audio_end_ms = 2500 });

    // Verify HeardMapper lands on a valid UTF-8 boundary strictly before end when cut at 1000ms.
    const hb = app.heard_mapper.heardBytesAt(full, 1000);
    try std.testing.expect(hb > 0 and hb < full.len);
    try std.testing.expect((full[hb] & 0xC0) != 0x80);

    // Calling interruptActive increments epoch, sets turn_cancel, and marks cut_bytes cleanly.
    const ep_before = app.epoch.load(.acquire);
    app.interruptActive();
    try std.testing.expectEqual(ep_before + 1, app.epoch.load(.acquire));
    try std.testing.expect(app.turn_cancel.load(.acquire));
    try std.testing.expect(app.items.items[0].cut_bytes != null);
    try std.testing.expect(app.items.items[0].cut_bytes.? < full.len);
}

test {
    _ = audio;
    _ = splitter;
    _ = tui;
    _ = screen;
}
