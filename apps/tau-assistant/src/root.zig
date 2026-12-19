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
/// Background TTS worker, O(1) ring FIFO job queue, and TTS warmup worker.
pub const tts_worker = @import("tts_worker.zig");
/// Voice turn orchestration worker (`turnWorkerMain` + `eventsWorkerMain`).
pub const turn = @import("turn.zig");
/// Full-duplex hands-free voice controller (semantic EOU + smart barge-in).
pub const hands_free = @import("hands_free.zig");
/// Headless one-shot / TTFA benchmark modes and daemon HTTP helpers.
pub const headless = @import("headless.zig");
/// Interactive `tui.app.App` model & key handler for `tau-assistant`.
pub const tui_loop = @import("tui_loop.zig");

const TtsJob = tts_worker.TtsJob;
const TurnCtx = turn.TurnCtx;
const createVoiceSession = headless.createVoiceSession;
const sendDaemonCancelAndHeard = headless.sendDaemonCancelAndHeard;

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Default concise spoken voice persona when creating a new `tau voice` session.
pub const default_voice_persona: []const u8 =
    \\Tu es tau, un assistant vocal concis, naturel et direct.
    \\Réponds en français parlé clair et bref (1 à 3 phrases), sans markdown, sans blocs de code, sans chemins de fichiers bruts ni symboles techniques (`->`, `<=`) : formule nombres et unités à l'oral.
    \\Tu peux ouvrir une réponse par une balise optionnelle parmi [neutral], [warm], [excited], [calm], [serious] : utilise [calm] si le préfixe [ton vocal: ...] indique frustration ou inquiétude, [warm] ou [excited] sur un élan positif, et [serious] pour un diagnostic technique bref, sans jamais mentionner le préfixe ni commenter l'humeur sur une simple salutation.
    \\Pour 1 à 3 vérifications rapides (lister un dossier, grep, lire 1 ou 2 fichiers précis), appelle bash ou read directement. Réserve delegate_async aux enquêtes multi-fichiers, builds/tests, analyses longues ou réflexions approfondies ; annonce le lancement dans le même tour et ne dis jamais que tu vérifies sans émettre d'appel d'outil.
    \\Si l'utilisateur demande ce que fait un agent en cours, appelle toujours task_status avant de répondre (et message_task pour lui poser une question ou le recadrer). Ne prétends jamais avoir des outils absents (pas d'accès web ni contrôle téléphone).
    \\Si une capture d'écran est jointe, elle montre l'écran actuel de l'utilisateur en direct (avec son curseur).
;

/// Built-in TTS voice cycle list.
pub const available_voices = [_][]const u8{ "amy", "gaspard", "jm" };
/// Built-in reasoning effort cycle list.
pub const thinking_levels = [_][]const u8{ "off", "low", "high" };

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

/// Live stateful `tau voice` application shared across TUI, turn, TTS, and hands-free workers.
pub const VoiceApp = struct {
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
    show_mem_bars: bool = true,
    screen_vision: bool = false,
    hf_recording: bool = false,
    eou_holding: bool = false,
    jev_status_buf: [64]u8 = @splat(0),
    jev_status_len: usize = 0,
    scroll_offset: usize = 0,
    active_tasks: u32 = 0,
    llm_telemetry: tui.LiveTelemetry = .{},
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
    tts_queue: tts_worker.TtsQueue = .{},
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
    stats_thread: ?std.Thread = null,
    hands_free_thread: ?std.Thread = null,
    warm_thread: ?std.Thread = null,

    /// Initializes a `VoiceApp` bound to `sid` (taking ownership of `sid`).
    pub fn init(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) VoiceApp {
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

    /// Stops all workers, aborts active audio, and frees all owned memory.
    pub fn deinit(self: *VoiceApp) void {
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
        if (self.stats_thread) |t| t.join();
        if (self.events_thread) |t| t.join();

        self.tts_queue.deinit(self.gpa);
        self.heard_mapper.deinit(self.gpa);
        self.pending_task_notes.deinit(self.gpa);
        self.renderer.deinit();
        for (self.items.items) |*it| it.deinit(self.gpa);
        self.items.deinit(self.gpa);
        self.gpa.free(self.session_id);
    }

    /// Returns the currently selected TTS voice name (caller must hold `self.mu`).
    pub fn currentVoiceLocked(self: *const VoiceApp) []const u8 {
        return self.custom_voice orelse available_voices[self.voice_idx];
    }

    /// Returns the currently selected reasoning effort level (caller must hold `self.mu`).
    pub fn currentThinkingLocked(self: *const VoiceApp) []const u8 {
        return thinking_levels[self.thinking_idx];
    }

    /// Writes a short transient notice into the status header (caller must hold `self.mu`).
    pub fn setNoticeLocked(self: *VoiceApp, msg: []const u8) void {
        const n = @min(msg.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..n], msg[0..n]);
        self.notice_len = n;
    }

    /// Sets `.idle` and updates the notice bar if `self.epoch` still matches `ep`.
    pub fn setIdleNoticeIfEpoch(self: *VoiceApp, ep: u64, msg: []const u8) void {
        self.mu.lockUncancelable(self.io);
        if (self.epoch.load(.acquire) == ep) {
            self.state = .idle;
            self.setNoticeLocked(msg);
        }
        self.mu.unlock(self.io);
    }

    /// Updates the inline Jev telemetry badge in the status header (caller must hold `self.mu`).
    pub fn setJevStatusLocked(self: *VoiceApp, msg: []const u8) void {
        const n = @min(msg.len, self.jev_status_buf.len);
        @memcpy(self.jev_status_buf[0..n], msg[0..n]);
        self.jev_status_len = n;
    }

    /// Toggles microphone mute while in hands-free mode.
    pub fn toggleHandsFreeMute(self: *VoiceApp) void {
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

    /// Sets or clears the active streaming TTS client handle for instant barge-in abort.
    pub fn setActiveTtsStream(self: *VoiceApp, s: ?*http.TtsStreamClient) void {
        self.tts_stream_mu.lockUncancelable(self.io);
        self.active_tts_stream = s;
        self.tts_stream_mu.unlock(self.io);
    }

    fn abortActiveTtsStream(self: *VoiceApp) void {
        self.tts_stream_mu.lockUncancelable(self.io);
        if (self.active_tts_stream) |s| s.abort();
        self.tts_stream_mu.unlock(self.io);
    }

    /// Ensures a live gapless `audio.Player` is running for `ep`, spawning one if needed.
    pub fn ensurePlayerForEpoch(self: *VoiceApp, ep: u64, turn_idx: usize) bool {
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
        self.tts_queue.clearRetainingCapacity(self.gpa);
    }

    /// Enqueues a chunked TTS job onto the O(1) ring FIFO and wakes `ttsWorkerMain`.
    pub fn enqueueTts(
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
        self.tts_queue.push(self.gpa, job) catch |err| {
            log.warn("voice tts queue append failed: {t}", .{err});
            job.deinit(self.gpa);
        };
        self.tts_cond.signal(self.io);
        self.tts_mu.unlock(self.io);
    }

    /// Launches a non-blocking `POST /v1/audio/warm` request so VoXtream3 GPU
    /// weights & voice prefix caches warm in parallel with startup or LLM prefill (`#79`).
    pub fn triggerTtsWarmAsync(self: *VoiceApp) void {
        if (self.warm_thread) |t| {
            t.join();
            self.warm_thread = null;
        }
        self.warm_thread = std.Thread.spawn(.{}, tts_worker.warmWorkerMain, .{self}) catch null;
    }

    /// Interrupts active TTS playback + LLM turn, computes exact `heard_bytes`,
    /// marks the `✂` cut in the TUI, and notifies `tau daemon` (`cancel` + `heard`).
    pub fn interruptActive(self: *VoiceApp) void {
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

    /// Stops and destroys the continuous hands-free microphone stream if running.
    pub fn stopContinuousMic(self: *VoiceApp) void {
        self.mic_mu.lockUncancelable(self.io);
        const mic_opt = self.continuous_mic;
        self.continuous_mic = null;
        self.mic_mu.unlock(self.io);
        if (mic_opt) |m| m.stop();
    }

    /// Starts push-to-talk microphone capture (interrupting any active turn/TTS first).
    pub fn startRecording(self: *VoiceApp) void {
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

    /// Stops push-to-talk capture and dispatches the recorded clip to a turn worker.
    pub fn stopRecordingAndSubmit(self: *VoiceApp) void {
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
                self.launchWakeupTurn("task", "task", note);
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
    /// Drains any deferred async-task summaries buffered while recording and bundles
    /// them with the user's utterance text.
    pub fn drainAndBundlePendingTasks(self: *VoiceApp, user_text: []const u8) ?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.pending_task_notes.items.len == 0) return null;
        const bundled = self.gpa.print("{s}\n\n[user utterance]\n{s}", .{ self.pending_task_notes.items, user_text }) catch return null;
        self.pending_task_notes.clearRetainingCapacity();
        return bundled;
    }

    /// Spawns a main-model wakeup turn (`source` = `"task"` or `"task_progress"`) owning `note_owned` (`#76`).
    pub fn launchWakeupTurn(self: *VoiceApp, source: []const u8, tid: []const u8, note_owned: []u8) void {
        const empty_wav = self.gpa.alloc(u8, 0) catch {
            self.gpa.free(note_owned);
            return;
        };
        const src_dup = self.gpa.dupe(u8, source) catch {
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
    pub fn launchTurnWorker(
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
        self.turn_thread = std.Thread.spawn(.{}, turn.turnWorkerMain, .{ctx}) catch {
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
    pub fn handleTaskDone(self: *VoiceApp, tid: []const u8, status: []const u8, summary: []const u8) void {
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
        self.launchWakeupTurn("task", tid, wakeup_body);
    }

    /// Replays the most recent assistant message via TTS.
    pub fn replayLastAssistant(self: *VoiceApp) void {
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

    /// Resets the conversation to a fresh daemon session.
    pub fn resetNewSession(self: *VoiceApp) void {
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
};

/// Runs the interactive `tau voice` TUI (or `--once` headless one-shot mode) and
/// returns a POSIX exit code (`0` OK, `1` runtime error).
pub const run = tui_loop.run;

/// Returns current monotonic `awake` clock timestamp in nanoseconds.
pub const nowNs = audio.nowNs;

/// Returns elapsed milliseconds since `start_ns` (clamped at 0).
pub fn elapsedMs(io: std.Io, start_ns: i96) u64 {
    const now = nowNs(io);
    return if (now > start_ns) @intCast(@divTrunc(now - start_ns, std.time.ns_per_ms)) else 0;
}

test {
    _ = audio;
    _ = splitter;
    _ = tui;
    _ = screen;
    _ = tts_worker;
    _ = turn;
    _ = hands_free;
    _ = tui_loop;
    _ = @import("root_test.zig");
}
