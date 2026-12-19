//! Interactive `tui.app.App` glue for `tau-assistant`: maps `tui.input.KeyEvent`
//! and mouse wheel scrolling into `VoiceApp` state transitions and renders live
//! voice snapshots onto `tui.buffer.Surface`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui_lib = @import("tui");
const ui = @import("ui.zig");
const voice = @import("root.zig");
const headless = @import("headless.zig");
const tts_worker = @import("tts_worker.zig");
const turn = @import("turn.zig");
const hands_free = @import("hands_free.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.voice);

/// MVU model adapter connecting `VoiceApp` to `tui.app.App(VoiceTuiModel)`.
pub const VoiceTuiModel = struct {
    app: *voice.VoiceApp,
    kitty_seen: bool = false,

    /// No custom async queue events needed (audio/telemetry threads update `VoiceApp` under mutex + 33 ms tick).
    pub const CustomEvent = void;

    /// Dispatches keyboard, mouse scroll, resize, and 30 FPS VU/streaming ticks.
    pub fn update(
        self: *VoiceTuiModel,
        ev: tui_lib.app.AppEvent(void),
        ctx: *tui_lib.app.Context(void),
    ) Allocator.Error!void {
        if (self.app.quit_flag.load(.acquire)) {
            ctx.quit();
            return;
        }
        switch (ev) {
            .key => |k| {
                if (k.is_kitty) self.kitty_seen = true;
                if (ui.mapKeyEvent(k)) |action| {
                    if (handleVoiceKey(self.app, action)) {
                        ctx.quit();
                        return;
                    }
                    ctx.markDirty();
                }
            },
            .mouse => |m| {
                if (m.kind == .scroll) {
                    if (m.button == .wheel_up) {
                        _ = handleVoiceKey(self.app, .scroll_up);
                        ctx.markDirty();
                    } else if (m.button == .wheel_down) {
                        _ = handleVoiceKey(self.app, .scroll_down);
                        ctx.markDirty();
                    }
                }
            },
            .tick, .resize => ctx.markDirty(),
            else => {},
        }
    }

    /// Renders the voice header, stacked VRAM/RAM bars, VU meter, transcript, and footer onto `surf`.
    pub fn view(self: *const VoiceTuiModel, surf: tui_lib.buffer.Surface, theme: tui_lib.style.Theme) void {
        renderAppToSurface(self.app, surf, theme, self.kitty_seen);
    }
};

/// Snapshots `app` state and renders one frame onto `surf`.
pub fn renderAppToSurface(
    app: *voice.VoiceApp,
    surf: tui_lib.buffer.Surface,
    theme: tui_lib.style.Theme,
    kitty_seen: bool,
) void {
    var vu: u32 = 0;
    var rec_ms: u64 = 0;
    if (app.recorder) |r| {
        vu = r.vuMilli();
        rec_ms = r.durationMs();
    } else if (app.hands_free.load(.acquire)) {
        app.mic_mu.lockUncancelable(app.io);
        if (app.continuous_mic) |m| {
            const vs = m.snapshot();
            vu = vs.vu_milli;
            rec_ms = vs.speech_ms;
        }
        app.mic_mu.unlock(app.io);
    }

    app.mu.lockUncancelable(app.io);
    defer app.mu.unlock(app.io);

    const snap: ui.ViewSnapshot = .{
        .session_id = app.session_id,
        .state = app.state,
        .ptt_hold_mode = kitty_seen and !app.force_toggle,
        .voice_name = app.currentVoiceLocked(),
        .lang = app.lang,
        .speed = app.speed,
        .thinking = app.currentThinkingLocked(),
        .show_thoughts = app.show_thoughts,
        .show_mem_bars = app.show_mem_bars,
        .screen_vision = app.screen_vision,
        .hands_free = app.hands_free.load(.acquire),
        .mic_muted = app.mic_muted.load(.acquire),
        .eou_holding = app.eou_holding,
        .jev_status = app.jev_status_buf[0..app.jev_status_len],
        .vu_milli = vu,
        .rec_ms = rec_ms,
        .active_tasks = app.active_tasks,
        .telemetry = app.llm_telemetry,
        .notice = app.notice_buf[0..app.notice_len],
        .scroll_offset = app.scroll_offset,
        .items = app.items.items,
    };
    app.renderer.renderToSurface(surf, theme, snap) catch |err| {
        log.warn("tui render failed: {t}", .{err});
    };
}

/// Applies one voice `ui.KeyEvent` to `app`. Returns `true` when the user requested exit.
pub fn handleVoiceKey(app: *voice.VoiceApp, key: ui.KeyEvent) bool {
    const io = app.io;
    switch (key) {
        .quit => {
            app.quit_flag.store(true, .release);
            return true;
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
            app.thinking_idx = (app.thinking_idx + 1) % voice.thinking_levels.len;
            var nbuf: [48]u8 = undefined;
            app.setNoticeLocked(std.mem.print(&nbuf, "thinking: {s}", .{app.currentThinkingLocked()}) catch "thinking updated");
            app.mu.unlock(io);
        },
        .speed_up => {
            app.mu.lockUncancelable(io);
            app.speed = @min(1.5, @round((app.speed + 0.1) * 10.0) / 10.0);
            var nbuf: [48]u8 = undefined;
            app.setNoticeLocked(std.mem.print(&nbuf, "speed: {d:.1}x", .{app.speed}) catch "speed updated");
            app.mu.unlock(io);
        },
        .speed_down => {
            app.mu.lockUncancelable(io);
            app.speed = @max(0.5, @round((app.speed - 0.1) * 10.0) / 10.0);
            var nbuf: [48]u8 = undefined;
            app.setNoticeLocked(std.mem.print(&nbuf, "speed: {d:.1}x", .{app.speed}) catch "speed updated");
            app.mu.unlock(io);
        },
        .cycle_voice => {
            app.mu.lockUncancelable(io);
            app.custom_voice = null;
            app.voice_idx = (app.voice_idx + 1) % voice.available_voices.len;
            var nbuf: [48]u8 = undefined;
            app.setNoticeLocked(std.mem.print(&nbuf, "voice: {s}", .{app.currentVoiceLocked()}) catch "voice updated");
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
        .toggle_mem_bars => {
            app.mu.lockUncancelable(io);
            app.show_mem_bars = !app.show_mem_bars;
            app.setNoticeLocked(if (app.show_mem_bars) "mem bars: ON" else "mem bars: OFF");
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
            app.scroll_offset -|= 3;
            app.mu.unlock(io);
        },
    }
    return false;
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
pub fn run(gpa: Allocator, io: std.Io, opts: voice.VoiceOptions) u8 {
    var health = http.requestJson(gpa, io, opts.endpoint, "GET", "/health", null) catch {
        headless.writeErr("tau voice: daemon is not running (start with: tau daemon)\n");
        return 1;
    };
    defer health.deinit(gpa);
    if (health.status != 200) {
        headless.writeErr("tau voice: daemon /health returned non-200\n");
        return 1;
    }

    const sid = if (opts.session_id) |existing|
        gpa.dupe(u8, existing) catch return 1
    else
        headless.createVoiceSession(gpa, io, opts.endpoint, opts.cwd, opts.persona orelse voice.default_voice_persona) catch {
            headless.writeErr("tau voice: failed to create voice session on tau daemon\n");
            return 1;
        };

    if (opts.bench_text != null or opts.bench_wav != null) {
        return headless.runBench(gpa, io, opts, sid);
    }

    if (opts.once) {
        return headless.runOnce(gpa, io, opts, sid);
    }

    const tui_log_file: ?std.Io.File = openTuiLogFile(io, opts.log_path);
    defer if (tui_log_file) |f| f.close(io);
    if (tui_log_file) |f| {
        protocol.logging.enterTuiMode(f.handle);
    }

    var app = voice.VoiceApp.init(gpa, io, opts, sid);
    defer app.deinit();

    app.tts_thread = std.Thread.spawn(.{}, tts_worker.ttsWorkerMain, .{&app}) catch {
        headless.writeErr("tau voice: failed to start TTS worker thread\n");
        return 1;
    };
    app.events_thread = std.Thread.spawn(.{}, turn.eventsWorkerMain, .{&app}) catch null;
    app.stats_thread = std.Thread.spawn(.{}, turn.statsWorkerMain, .{&app}) catch null;
    app.hands_free_thread = std.Thread.spawn(.{}, hands_free.handsFreeWorkerMain, .{&app}) catch null;
    app.triggerTtsWarmAsync();

    var model: VoiceTuiModel = .{ .app = &app };
    tui_lib.app.App(VoiceTuiModel).run(gpa, io, &model, .{
        .tick_interval_ms = 33,
        .frame_budget_ms = 25,
    }) catch |err| switch (err) {
        error.NotATty => {
            headless.writeErr("tau voice: stdout/stdin is not a TTY (use --once for headless mode)\n");
            return 1;
        },
        else => {
            log.warn("tau voice TUI failed: {t}", .{err});
            return 1;
        },
    };
    app.quit_flag.store(true, .release);
    return 0;
}

test "VoiceTuiModel drives headless TestHarness with keymap toggles and scroll" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = try gpa.dupe(u8, "s-voice-tui-test");
    var app = voice.VoiceApp.init(gpa, io, .{
        .endpoint = .{ .unix = "/tmp/nonexistent-tau-test.sock" },
        .no_play = true,
    }, sid);
    defer app.deinit();

    var model: VoiceTuiModel = .{ .app = &app };
    var harness = try tui_lib.app.TestHarness(VoiceTuiModel).init(gpa, io, &model, 100, 24, false);
    defer harness.deinit();
    harness.start();

    _ = try harness.feedBytes("hrg");
    try std.testing.expect(app.show_thoughts);
    try std.testing.expect(!app.show_mem_bars);
    try std.testing.expectEqual(@as(usize, 1), app.thinking_idx);

    const row0 = try harness.rowTextAlloc(0);
    defer gpa.free(row0);
    try std.testing.expect(std.mem.find(u8, row0, "tau voice") != null);

    _ = try harness.feedBytes("q");
    try std.testing.expect(harness.should_quit);
}
