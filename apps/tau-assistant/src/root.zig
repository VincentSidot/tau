//! Native `tau-assistant` frontend host built on top of the shared `src/voice/`
//! conversation module (`#76`).
//!
//! Owns ONLY terminal UI state, PipeWire/PulseAudio/macOS audio I/O (`audio.zig`),
//! desktop screen capture (`devices.screen`), and daemon HTTP wiring (`daemon_backend.zig`).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const voice_mod = @import("voice");

/// Zero-libc PipeWire/PulseAudio/macOS audio capture & playback streams.
pub const audio = @import("devices").audio;
/// Re-export of shared `voice.splitter` for compatibility.
pub const splitter = voice_mod.splitter;
/// Voice-specific keymap and status-header adapter over `src/tui/`.
pub const tui = @import("ui.zig");
/// Zero-C-dep desktop screen capture (`grim` on Hyprland/Wayland, `screencapture` on macOS).
pub const screen = @import("devices").screen;
/// Headless one-shot / TTFA benchmark modes and daemon HTTP helpers.
pub const headless = @import("headless.zig");
/// Interactive `tui.app.App` model & key handler for `tau-assistant`.
pub const tui_loop = @import("tui_loop.zig");
/// Background daemon events & telemetry pollers.
pub const bg_workers = @import("bg_workers.zig");
/// HTTP `voice.Backend` adapter targeting `tau daemon`.
pub const daemon_backend = @import("daemon_backend.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Default concise spoken voice persona (shared from `src/voice/`).
pub const default_voice_persona = voice_mod.voices.default_voice_persona;
/// Built-in TTS voice cycle list (shared from `src/voice/`).
pub const available_voices = voice_mod.voices.available_voices;
/// Built-in reasoning effort cycle list (shared from `src/voice/`).
pub const thinking_levels = voice_mod.voices.thinking_levels;

/// Startup options for `tau-assistant`.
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

/// Maps shared `voice.State` to TUI `ui.VoiceState`.
pub fn mapState(st: voice_mod.State) tui.VoiceState {
    return switch (st) {
        .idle => .idle,
        .listening => .recording,
        .transcribing => .transcribing,
        .thinking => .thinking,
        .speaking => .speaking,
    };
}

/// Thin terminal + PipeWire host around the shared `voice.VoiceSession` engine.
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
    /// Completed async task results buffered while the user is actively listening (`#76`).
    pending_task_notes: std.ArrayList(u8) = .empty,

    quit_flag: std.atomic.Value(bool) = .init(false),
    hands_free: std.atomic.Value(bool) = .init(false),
    mic_muted: std.atomic.Value(bool) = .init(false),
    ptt_mic_open: std.atomic.Value(bool) = .init(false),

    // Shared voice conversation core (heap-allocated so internal pointers stay pinned).
    session: *voice_mod.VoiceSession,

    // OS audio handles (PipeWire / PulseAudio / macOS sox).
    mic_mu: std.Io.Mutex = .init,
    mic_stream: ?*audio.MicStream = null,
    player_mu: std.Io.Mutex = .init,
    active_player: ?audio.Player = null,

    // Auxiliary daemon pollers (TUI-only).
    events_thread: ?std.Thread = null,
    stats_thread: ?std.Thread = null,

    /// Allocates and initializes a pinned `VoiceApp` bound to `sid` (taking ownership of `sid`).
    pub fn create(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) Allocator.Error!*VoiceApp {
        const app = try gpa.create(VoiceApp);
        errdefer gpa.destroy(app);

        const sess = try gpa.create(voice_mod.VoiceSession);
        errdefer gpa.destroy(sess);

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

        app.* = .{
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
            .session = sess,
        };

        sess.* = try voice_mod.VoiceSession.init(
            gpa,
            io,
            .{
                .voice = opts.voice,
                .lang = opts.lang,
                .speed = app.speed,
                .thinking = thinking_levels[t_idx],
                .hands_free = opts.hands_free,
                .approvals = "deny",
            },
            daemon_backend.backendFor(app),
            app.hostSink(),
        );
        return app;
    }

    /// Starts the shared voice session workers and opens the OS microphone if hands-free is on.
    pub fn startSession(self: *VoiceApp) error{ThreadSpawnFailed}!void {
        try self.session.start();
        if (self.hands_free.load(.acquire)) {
            if (!self.ensureMicOpen()) {
                self.hands_free.store(false, .release);
                self.session.setHandsFree(false);
            }
        }
    }

    /// Stops all workers, closes PipeWire handles, and frees `self`.
    pub fn destroy(self: *VoiceApp) void {
        const gpa = self.gpa;
        self.quit_flag.store(true, .release);
        self.stopMic();
        self.abortPlayer();
        self.session.deinit();
        gpa.destroy(self.session);

        if (self.stats_thread) |t| t.join();
        if (self.events_thread) |t| t.join();

        self.pending_task_notes.deinit(gpa);
        self.renderer.deinit();
        for (self.items.items) |*it| it.deinit(gpa);
        self.items.deinit(gpa);
        gpa.free(self.session_id);
        gpa.destroy(self);
    }

    fn hostSink(self: *VoiceApp) voice_mod.HostSink {
        return .{
            .ctx = self,
            .onPcmFn = onSessionPcm,
            .onEventFn = onSessionEvent,
            .playedMsFn = onQueryPlayedMs,
            .onSpeechDoneFn = onSpeechDone,
        };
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
        self.session.setMuted(next_muted);
        self.mu.lockUncancelable(self.io);
        self.setNoticeLocked(if (next_muted) "mic muted" else "mic live");
        self.mu.unlock(self.io);
    }

    /// Enables or disables hands-free mode and opens/closes the OS microphone stream.
    pub fn setHandsFreeEnabled(self: *VoiceApp, next: bool) void {
        if (next) {
            if (!self.ensureMicOpen()) return;
            self.hands_free.store(true, .release);
            self.mic_muted.store(false, .release);
            self.session.setMuted(false);
            self.session.setHandsFree(true);
            self.mu.lockUncancelable(self.io);
            self.setNoticeLocked("hands-free: ON ([SPACE] mute)");
            self.mu.unlock(self.io);
        } else {
            self.hands_free.store(false, .release);
            self.mic_muted.store(false, .release);
            self.session.setHandsFree(false);
            if (!self.ptt_mic_open.load(.acquire)) self.stopMic();
            self.mu.lockUncancelable(self.io);
            self.setNoticeLocked("hands-free: OFF (PTT)");
            self.mu.unlock(self.io);
        }
    }

    /// Starts push-to-talk microphone capture (interrupting any active turn/TTS first).
    pub fn startRecording(self: *VoiceApp) void {
        if (self.ptt_mic_open.load(.acquire)) return;
        if (!self.ensureMicOpen()) return;
        self.ptt_mic_open.store(true, .release);
        self.session.setPtt(true);
        self.mu.lockUncancelable(self.io);
        self.notice_len = 0;
        self.mu.unlock(self.io);
    }

    /// Stops push-to-talk capture and submits the clip through `VoiceSession`.
    pub fn stopRecordingAndSubmit(self: *VoiceApp) void {
        if (!self.ptt_mic_open.swap(false, .acq_rel)) return;
        if (!self.hands_free.load(.acquire)) self.stopMic();
        self.session.setPtt(false);

        if (self.session.currentState() == .idle) {
            var deferred: ?[]u8 = null;
            self.mu.lockUncancelable(self.io);
            if (self.pending_task_notes.items.len > 0) {
                deferred = self.pending_task_notes.toOwnedSlice(self.gpa) catch null;
                self.pending_task_notes = .empty;
            } else {
                self.setNoticeLocked("too quiet / short");
            }
            self.mu.unlock(self.io);
            if (deferred) |note| {
                defer self.gpa.free(note);
                self.session.submitText(note, "task", "task");
            }
        }
    }

    /// Launches non-blocking TTS warmup on `tau daemon`.
    pub fn triggerTtsWarmAsync(self: *VoiceApp) void {
        self.session.warmAsync();
    }

    /// Interrupts active TTS + LLM turn via `VoiceSession`.
    pub fn interruptActive(self: *VoiceApp) void {
        self.session.interruptActive();
    }

    /// Drains any deferred async-task summaries buffered while listening and bundles
    /// them with the user's utterance text.
    pub fn drainAndBundlePendingTasks(self: *VoiceApp, user_text: []const u8) ?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.pending_task_notes.items.len == 0) return null;
        const bundled = self.gpa.print("{s}\n\n[user utterance]\n{s}", .{ self.pending_task_notes.items, user_text }) catch return null;
        self.pending_task_notes.clearRetainingCapacity();
        return bundled;
    }

    /// Spawns a main-model wakeup turn (`source` = `"task"` or `"task_progress"`).
    pub fn launchWakeupTurn(self: *VoiceApp, source: []const u8, tid: []const u8, note_owned: []u8) void {
        defer self.gpa.free(note_owned);
        self.session.submitText(note_owned, source, tid);
    }

    /// 3-state voice policy for async `delegate_async` completion (`#76`):
    /// - `.recording`: defer and bundle with user's upcoming utterance (never cut mic).
    /// - `.speaking` / `.thinking`: self-interrupt cleanly and re-trigger the main model.
    /// - `.idle`: immediately trigger a main-model wakeup turn (`source="task"`).
    pub fn handleTaskDone(self: *VoiceApp, tid: []const u8, status: []const u8, summary: []const u8) void {
        self.mu.lockUncancelable(self.io);
        if (self.active_tasks > 0) self.active_tasks -= 1;
        const cur_state = self.state;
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
            if (self.pending_task_notes.items.len > 0) {
                self.pending_task_notes.appendSlice(self.gpa, "\n\n") catch |err| {
                    log.warn("voice pending_task_notes sep failed: {t}", .{err});
                };
            }
            self.pending_task_notes.print(
                self.gpa,
                "[async task {s} ({s}) completed — terminal result; integrate naturally without re-delegating]\n{s}",
                .{ tid, status, summary },
            ) catch |err| {
                log.warn("voice pending_task_notes append failed: {t}", .{err});
            };
            var nbuf: [64]u8 = undefined;
            const nmsg = std.mem.print(&nbuf, "⚡ {s} done (queued)", .{tid}) catch "⚡ task done";
            self.setNoticeLocked(nmsg);
            self.mu.unlock(self.io);
            return;
        }
        self.mu.unlock(self.io);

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
        self.setNoticeLocked("replaying...");
        self.mu.unlock(self.io);
        defer self.gpa.free(raw_dup);

        self.session.replayText(raw_dup);
    }

    /// Resets the conversation to a fresh daemon session.
    pub fn resetNewSession(self: *VoiceApp) void {
        self.interruptActive();
        const new_sid = headless.createVoiceSession(self.gpa, self.io, self.endpoint, self.cwd, self.persona) catch {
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

    // ---- PipeWire audio I/O & VoiceSession sink callbacks ---------------------

    fn ensureMicOpen(self: *VoiceApp) bool {
        self.mic_mu.lockUncancelable(self.io);
        defer self.mic_mu.unlock(self.io);
        if (self.mic_stream != null) return true;
        self.mic_stream = audio.MicStream.start(self.gpa, self.io, .{
            .ctx = self,
            .onSamplesFn = onMicSamples,
        }) catch {
            self.mu.lockUncancelable(self.io);
            self.setNoticeLocked(if (comptime builtin.os.tag == .macos)
                "mic failed (brew install sox)"
            else
                "mic failed (need pw-cat or parec)");
            self.mu.unlock(self.io);
            return false;
        };
        return true;
    }

    fn stopMic(self: *VoiceApp) void {
        self.mic_mu.lockUncancelable(self.io);
        const m_opt = self.mic_stream;
        self.mic_stream = null;
        self.mic_mu.unlock(self.io);
        if (m_opt) |m| m.stop();
    }

    fn onMicSamples(raw: *anyopaque, samples: []const i16) void {
        const self: *VoiceApp = @ptrCast(@alignCast(raw));
        self.session.pushMicPcm(samples);
    }

    fn abortPlayer(self: *VoiceApp) void {
        self.player_mu.lockUncancelable(self.io);
        defer self.player_mu.unlock(self.io);
        if (self.active_player) |*p| {
            p.abort();
            self.active_player = null;
        }
    }

    fn onSessionPcm(raw: *anyopaque, bytes: []const u8) bool {
        const self: *VoiceApp = @ptrCast(@alignCast(raw));
        if (self.no_play or bytes.len == 0) return true;

        self.player_mu.lockUncancelable(self.io);
        defer self.player_mu.unlock(self.io);
        if (self.active_player == null) {
            const spawn_t0 = voice_mod.dsp.nowNs(self.io);
            self.active_player = audio.Player.start(self.io) catch {
                self.mu.lockUncancelable(self.io);
                self.setNoticeLocked(if (comptime builtin.os.tag == .macos)
                    "playback failed (brew install sox)"
                else
                    "playback failed (need pw-cat or pacat)");
                self.mu.unlock(self.io);
                return false;
            };
            const spawn_ms = voice_mod.dsp.elapsedMs(self.io, spawn_t0);
            self.mu.lockUncancelable(self.io);
            if (self.active_assistant_idx) |idx| {
                if (idx < self.items.items.len and self.items.items[idx].player_spawn_ms == null) {
                    self.items.items[idx].player_spawn_ms = spawn_ms;
                }
            }
            self.mu.unlock(self.io);
        }
        if (self.active_player) |*p| {
            p.writeBytes(bytes) catch return false;
            return true;
        }
        return false;
    }

    fn onQueryPlayedMs(raw: *anyopaque) u64 {
        const self: *VoiceApp = @ptrCast(@alignCast(raw));
        self.player_mu.lockUncancelable(self.io);
        defer self.player_mu.unlock(self.io);
        if (self.active_player) |*p| return p.playedMs();
        return 0;
    }

    fn onSpeechDone(raw: *anyopaque) void {
        const self: *VoiceApp = @ptrCast(@alignCast(raw));
        self.player_mu.lockUncancelable(self.io);
        defer self.player_mu.unlock(self.io);
        if (self.active_player) |*p| {
            p.finish();
            self.active_player = null;
        }
    }

    fn onSessionEvent(raw: *anyopaque, ev: voice_mod.VoiceEvent) void {
        const self: *VoiceApp = @ptrCast(@alignCast(raw));
        switch (ev) {
            .state => |st| {
                self.mu.lockUncancelable(self.io);
                self.state = mapState(st);
                self.mu.unlock(self.io);
            },
            .heard => |h| {
                self.mu.lockUncancelable(self.io);
                defer self.mu.unlock(self.io);
                if (!h.is_wakeup) {
                    var u_item: tui.TranscriptItem = .{
                        .role = .user,
                        .voice_ms = h.voice_ms,
                        .stt_ms = h.stt_ms,
                        .has_screen = h.has_screen,
                    };
                    const tag = if (h.mood_coarse.len > 0) h.mood_coarse else h.mood_label;
                    if (tag.len > 0) {
                        const mn = @min(tag.len, u_item.mood_buf.len);
                        @memcpy(u_item.mood_buf[0..mn], tag[0..mn]);
                        u_item.mood_len = mn;
                        const pct_f = std.math.clamp(@round(h.mood_confidence * 100.0), 0.0, 100.0);
                        u_item.mood_pct = @intFromFloat(pct_f);
                        u_item.mood_active = h.mood_active;
                        var jbuf: [64]u8 = undefined;
                        const jmsg = std.mem.print(&jbuf, "mood={s} ({d}%)", .{ tag, u_item.mood_pct }) catch "mood";
                        self.setJevStatusLocked(jmsg);
                    }
                    u_item.text.appendSlice(self.gpa, h.text) catch return;
                    self.items.append(self.gpa, u_item) catch {
                        u_item.deinit(self.gpa);
                        return;
                    };
                }
                self.items.append(self.gpa, .{ .role = .assistant }) catch return;
                self.active_assistant_idx = self.items.items.len - 1;
                self.scroll_offset = 0;
            },
            .assistant_delta => |d| {
                self.mu.lockUncancelable(self.io);
                if (self.active_assistant_idx) |idx| {
                    if (idx < self.items.items.len) {
                        self.items.items[idx].text.appendSlice(self.gpa, d.text) catch |err| {
                            log.warn("voice delta append failed: {t}", .{err});
                        };
                    }
                }
                self.mu.unlock(self.io);
            },
            .assistant_reasoning => |r| {
                self.mu.lockUncancelable(self.io);
                if (self.active_assistant_idx) |idx| {
                    if (idx < self.items.items.len) {
                        self.items.items[idx].thoughts.appendSlice(self.gpa, r.text) catch |err| {
                            log.warn("voice thoughts append failed: {t}", .{err});
                        };
                    }
                }
                self.mu.unlock(self.io);
            },
            .assistant_tool => |tl| {
                self.mu.lockUncancelable(self.io);
                if (std.mem.eql(u8, tl.name, "delegate_async")) self.active_tasks += 1;
                if (self.active_assistant_idx) |idx| {
                    if (idx < self.items.items.len) {
                        const it = &self.items.items[idx];
                        if (it.text.items.len > 0) {
                            const last = it.text.items[it.text.items.len - 1];
                            if (last != '\n' and last != ' ') {
                                it.text.append(self.gpa, '\n') catch |err| {
                                    log.warn("voice tool newline append failed: {t}", .{err});
                                };
                            }
                        }
                        if (it.tools_note.items.len > 0) {
                            it.tools_note.appendSlice(self.gpa, " · ") catch |err| {
                                log.warn("tools_note sep failed: {t}", .{err});
                            };
                        }
                        const icon: []const u8 = if (std.mem.eql(u8, tl.name, "delegate_async")) "⚡" else "⚙";
                        it.tools_note.print(self.gpa, "{s} {s}", .{ icon, tl.name }) catch |err| {
                            log.warn("tools_note append failed: {t}", .{err});
                        };
                    }
                }
                self.mu.unlock(self.io);
            },
            .assistant_usage => |u| {
                self.mu.lockUncancelable(self.io);
                if (self.active_assistant_idx) |idx| {
                    if (idx < self.items.items.len) {
                        self.items.items[idx].prompt_tokens = u.prompt_tokens;
                        self.items.items[idx].cached_tokens = u.cached_tokens;
                    }
                }
                self.mu.unlock(self.io);
            },
            .cut => |c| {
                self.abortPlayer();
                self.mu.lockUncancelable(self.io);
                if (self.active_assistant_idx) |idx| {
                    if (idx < self.items.items.len and self.items.items[idx].cut_bytes == null) {
                        if (c.heard_bytes) |hb| self.items.items[idx].cut_bytes = hb;
                    }
                }
                self.mu.unlock(self.io);
            },
            .jev_status => |j| {
                self.mu.lockUncancelable(self.io);
                self.eou_holding = j.eou_holding;
                if (j.text.len > 0) self.setJevStatusLocked(j.text);
                self.mu.unlock(self.io);
            },
            .metrics => |m| {
                self.mu.lockUncancelable(self.io);
                if (self.active_assistant_idx) |idx| {
                    if (idx < self.items.items.len) {
                        const it = &self.items.items[idx];
                        it.ttft_ms = m.ttft_ms;
                        it.first_chunk_ms = m.first_chunk_ms;
                        it.chunk0_bytes = m.chunk0_bytes;
                        it.tts_queue_wait_ms = m.tts_queue_wait_ms;
                        it.tts_http_first_byte_ms = m.tts_http_first_byte_ms;
                        it.ttfa_ms = m.ttfa_ms;
                        it.pcm_bytes = m.pcm_bytes;
                    }
                }
                self.mu.unlock(self.io);
            },
            .@"error" => |e| {
                self.mu.lockUncancelable(self.io);
                self.setNoticeLocked(e.message);
                self.mu.unlock(self.io);
            },
            .warming, .ready, .turn_started, .say => {},
        }
    }
};

/// Runs the interactive `tau-assistant` TUI (or `--once` / `--bench-*` headless modes)
/// and returns a POSIX exit code (`0` OK, `1` runtime error).
pub const run = tui_loop.run;

/// Returns current monotonic `awake` clock timestamp in nanoseconds.
pub const nowNs = voice_mod.dsp.nowNs;

/// Returns elapsed milliseconds since `start_ns` (clamped at 0).
pub const elapsedMs = voice_mod.dsp.elapsedMs;

test {
    _ = audio;
    _ = tui;
    _ = screen;
    _ = tui_loop;
    _ = @import("root_test.zig");
}
