//! Thin voice-specific UI adapter over `src/tui/`: maps generic `tui.term.DecodedKey`
//! events into `tau voice` actions and formats the voice header/footer into
//! reusable zero-steady-state-allocation buffers.

const std = @import("std");
const tui = @import("tui");

const Allocator = std.mem.Allocator;
const ansi = tui.ansi;

/// Re-exported shared transcript item model.
pub const TranscriptItem = tui.transcript.TranscriptItem;
/// Re-exported raw-mode terminal guard.
pub const Terminal = tui.term.Terminal;

/// High-level input action for `tau voice`.
pub const KeyEvent = union(enum) {
    /// Kitty protocol press on `[SPACE]` (true hold-to-talk).
    space_press,
    /// Kitty protocol release on `[SPACE]`.
    space_release,
    /// Legacy `[SPACE]` byte when terminal does not support Kitty event types.
    space_legacy,
    /// `[r]` cycle reasoning effort (`off` -> `low` -> `high`).
    cycle_thinking,
    /// `[+]` / `[=]` increase speaking speed.
    speed_up,
    /// `[-]` decrease speaking speed.
    speed_down,
    /// `[v]` cycle TTS voice (`amy` -> `gaspard` -> `jm` -> `larafale`).
    cycle_voice,
    /// `[s]` toggle live desktop screen vision (`screen:on` / `screen:off`).
    toggle_screen,
    /// `[m]` toggle hands-free full-duplex mode (`EOU` + smart barge-in via Jev).
    toggle_hands_free,
    /// `[h]` toggle dimmed reasoning trace visibility.
    toggle_thoughts,
    /// `[p]` replay last assistant response via TTS.
    replay,
    /// `[x]` start a fresh voice session on `tau daemon`.
    clear_session,
    /// Up arrow / `[k]` scroll transcript up.
    scroll_up,
    /// Down arrow / `[j]` scroll transcript down.
    scroll_down,
    /// `[q]` or `Ctrl-C` exit cleanly.
    quit,
};

/// Current lifecycle phase displayed in the top status header.
pub const VoiceState = enum {
    idle,
    recording,
    transcribing,
    thinking,
    speaking,

    /// Human-readable label for the status header.
    pub fn label(self: VoiceState) []const u8 {
        return switch (self) {
            .idle => "idle",
            .recording => "REC",
            .transcribing => "stt...",
            .thinking => "llm...",
            .speaking => "speaking",
        };
    }
};

/// Live aggregated LLM & multi-agent telemetry polled from `tau daemon` (`GET /llm/telemetry`).
pub const LiveTelemetry = struct {
    connected: bool = false,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,
    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,
    vram_used_mib: u64 = 0,
};

/// Snapshot of voice UI state passed into `VoiceRenderer.render`.
pub const ViewSnapshot = struct {
    session_id: []const u8,
    state: VoiceState,
    ptt_hold_mode: bool,
    voice_name: []const u8,
    lang: []const u8,
    speed: f32,
    thinking: []const u8,
    show_thoughts: bool,
    screen_vision: bool,
    hands_free: bool,
    mic_muted: bool,
    eou_holding: bool,
    jev_status: []const u8,
    vu_milli: u32,
    rec_ms: u64,
    active_tasks: u32,
    telemetry: LiveTelemetry = .{},
    notice: []const u8,
    scroll_offset: usize,
    items: []const TranscriptItem,
};

/// Maps a generic `tui.term.DecodedKey` into a voice-specific `KeyEvent`.
pub fn mapKey(decoded: tui.term.DecodedKey) ?KeyEvent {
    const key = decoded.key orelse return null;
    if (decoded.is_kitty) {
        if (key == .ctrl_c and decoded.kind == .press) return .quit;
        if (key == .char and key.char == ' ') {
            return switch (decoded.kind) {
                .press => .space_press,
                .release => .space_release,
                .repeat => null,
            };
        }
        if (decoded.kind != .press) return null;
        return mapCommonKey(key, true);
    }
    return mapCommonKey(key, false);
}

fn mapCommonKey(key: tui.term.Key, is_kitty: bool) ?KeyEvent {
    return switch (key) {
        .ctrl_c => .quit,
        .up => .scroll_up,
        .down => .scroll_down,
        .char => |cp| switch (cp) {
            ' ' => if (is_kitty) .space_press else .space_legacy,
            'r', 'R' => .cycle_thinking,
            '+', '=' => .speed_up,
            '-', '_' => .speed_down,
            'v', 'V' => .cycle_voice,
            's', 'S' => .toggle_screen,
            'm', 'M' => .toggle_hands_free,
            'h', 'H' => .toggle_thoughts,
            'p', 'P' => .replay,
            'x', 'X' => .clear_session,
            'k', 'K' => .scroll_up,
            'j', 'J' => .scroll_down,
            'q', 'Q' => .quit,
            else => null,
        },
        .enter, .backspace, .escape, .left, .right => null,
    };
}

/// Decodes raw `stdin` bytes directly into a voice `KeyEvent` (convenience/test helper).
pub fn decodeInput(bytes: []const u8) struct { event: ?KeyEvent = null, is_kitty: bool = false } {
    const d = tui.term.decodeKey(bytes);
    return .{ .event = mapKey(d), .is_kitty = d.is_kitty };
}

/// Persistent zero-steady-state-allocation renderer for `tau voice`.
pub const VoiceRenderer = struct {
    gpa: Allocator,
    core: tui.transcript.TuiRenderer,
    header_buf: std.ArrayList(u8) = .empty,
    footer_buf: std.ArrayList(u8) = .empty,

    /// Initializes a `VoiceRenderer` backed by `gpa`.
    pub fn init(gpa: Allocator) VoiceRenderer {
        return .{
            .gpa = gpa,
            .core = tui.transcript.TuiRenderer.init(gpa),
        };
    }

    /// Releases all retained frame buffers.
    pub fn deinit(self: *VoiceRenderer) void {
        self.header_buf.deinit(self.gpa);
        self.footer_buf.deinit(self.gpa);
        self.core.deinit();
    }

    /// Renders one complete flicker-free `tau voice` frame to `stdout`.
    pub fn renderFrame(self: *VoiceRenderer, snap: ViewSnapshot) Allocator.Error!void {
        const sz = tui.term.terminalSize();
        const bytes = try self.renderFrameToSlice(sz.cols, sz.rows, snap);
        tui.term.writeStdoutAll(bytes);
    }

    /// Renders one complete `tau voice` frame into the persistent output buffer.
    pub fn renderFrameToSlice(
        self: *VoiceRenderer,
        cols: u16,
        rows: u16,
        snap: ViewSnapshot,
    ) Allocator.Error![]const u8 {
        const inner_w: usize = if (cols > 4) cols - 4 else 20;
        try self.buildHeader(inner_w, snap);
        try self.buildFooter(cols, snap.hands_free);
        return self.core.renderFrameToSlice(
            cols,
            rows,
            4,
            2,
            self.header_buf.items,
            self.footer_buf.items,
            snap.items,
            snap.show_thoughts,
            snap.scroll_offset,
        );
    }

    fn buildHeader(self: *VoiceRenderer, inner_w: usize, snap: ViewSnapshot) Allocator.Error!void {
        self.header_buf.clearRetainingCapacity();
        const out = &self.header_buf;
        const gpa = self.gpa;

        const short_sid = if (snap.session_id.len > 14) snap.session_id[0..14] else snap.session_id;
        try out.appendSlice(gpa, ansi.cyan ++ "╭─ " ++ ansi.bold ++ "tau voice" ++ ansi.reset_cyan ++ " · ");
        try out.appendSlice(gpa, short_sid);
        if (snap.telemetry.connected) {
            const t = snap.telemetry;
            const main_busy: u32 = if (snap.state == .thinking) 1 else 0;
            const working_agents: u32 = @max(t.active_slots + t.queued_requests, t.running_tasks + main_busy);
            if (working_agents > 0) {
                if (t.max_slots > 0) {
                    try out.print(gpa, " · " ++ ansi.bold_green ++ "🤖 {d}/{d}" ++ ansi.reset_cyan, .{ working_agents, t.max_slots });
                } else {
                    try out.print(gpa, " · " ++ ansi.bold_green ++ "🤖 {d}" ++ ansi.reset_cyan, .{working_agents});
                }
            } else if (t.max_slots > 0) {
                try out.print(gpa, " · " ++ ansi.dim ++ "🤖 0/{d}" ++ ansi.reset_cyan, .{t.max_slots});
            }
            if (t.prefill_tps >= 1000.0) {
                try out.print(gpa, " · " ++ ansi.bold_yellow ++ "pre {d:.1}k t/s" ++ ansi.reset_cyan, .{t.prefill_tps / 1000.0});
            } else if (t.prefill_tps > 0.5) {
                try out.print(gpa, " · " ++ ansi.bold_yellow ++ "pre {d:.0} t/s" ++ ansi.reset_cyan, .{t.prefill_tps});
            }
            if (t.decode_tps > 0.5) {
                try out.print(gpa, " · " ++ ansi.bold_green ++ "dec {d:.1} t/s" ++ ansi.reset_cyan, .{t.decode_tps});
            } else if (working_agents > 0) {
                try out.appendSlice(gpa, " · " ++ ansi.dim ++ "dec …" ++ ansi.reset_cyan);
            }
            if (t.vram_used_mib > 0) {
                try out.print(gpa, " · " ++ ansi.dim ++ "{d:.1}G" ++ ansi.reset_cyan, .{@as(f64, @floatFromInt(t.vram_used_mib)) / 1024.0});
            }
        }
        try out.appendSlice(gpa, " " ++ ansi.reset ++ ansi.clear_eol ++ "\r\n");

        // Status + VU line
        try out.appendSlice(gpa, ansi.cyan ++ "│" ++ ansi.reset ++ " ");
        const ptt_hint = if (snap.ptt_hold_mode) "HOLD [SPACE] talk" else "TAP [SPACE] talk";
        switch (snap.state) {
            .idle => {
                if (snap.hands_free) {
                    if (snap.mic_muted) {
                        try out.appendSlice(gpa, ansi.bold_red ++ "🔇 MUTED" ++ ansi.reset ++ "  " ++ ansi.dim ++ "[SPACE] unmute" ++ ansi.reset);
                    } else {
                        try out.appendSlice(gpa, ansi.bold_green ++ "● listening" ++ ansi.reset ++ " ");
                        try ansi.appendVuBar(gpa, out, snap.vu_milli);
                        try out.appendSlice(gpa, " " ++ ansi.dim ++ "[SPACE] mute" ++ ansi.reset);
                    }
                } else {
                    try out.appendSlice(gpa, ansi.green ++ "● idle" ++ ansi.reset ++ "  " ++ ansi.dim);
                    try out.appendSlice(gpa, ptt_hint);
                    try out.appendSlice(gpa, ansi.reset);
                }
            },
            .recording => {
                const sec = @as(f64, @floatFromInt(snap.rec_ms)) / 1000.0;
                try out.print(gpa, ansi.bold_red ++ "● REC {d:.1}s" ++ ansi.reset ++ " ", .{sec});
                try ansi.appendVuBar(gpa, out, snap.vu_milli);
                if (snap.eou_holding) {
                    try out.appendSlice(gpa, " " ++ ansi.bold_yellow ++ "⏳ EOU hold" ++ ansi.reset);
                } else if (snap.hands_free) {
                    try out.appendSlice(gpa, " " ++ ansi.dim ++ "[SPACE] mute" ++ ansi.reset);
                }
            },
            .transcribing => try out.appendSlice(gpa, ansi.bold_yellow ++ "◌ transcribing..." ++ ansi.reset),
            .thinking => try out.appendSlice(gpa, ansi.bold_magenta ++ "◌ thinking / streaming..." ++ ansi.reset),
            .speaking => {
                if (snap.hands_free) {
                    if (snap.mic_muted) {
                        try out.appendSlice(gpa, ansi.bold_cyan ++ "▶ speaking" ++ ansi.reset ++ "  " ++ ansi.bold_red ++ "🔇 MUTED" ++ ansi.reset ++ " " ++ ansi.dim ++ "[SPACE] unmute" ++ ansi.reset);
                    } else {
                        try out.appendSlice(gpa, ansi.bold_cyan ++ "▶ speaking" ++ ansi.reset ++ " ");
                        try ansi.appendVuBar(gpa, out, snap.vu_milli);
                        try out.appendSlice(gpa, " " ++ ansi.dim ++ "full-duplex · [SPACE] mute" ++ ansi.reset);
                    }
                } else {
                    try out.appendSlice(gpa, ansi.bold_cyan ++ "▶ speaking" ++ ansi.reset ++ "  " ++ ansi.dim ++ "[SPACE] interrupt" ++ ansi.reset);
                }
            },
        }
        if (snap.active_tasks > 0) {
            try out.print(gpa, "  " ++ ansi.yellow ++ "⚡ {d} async" ++ ansi.reset, .{snap.active_tasks});
        }
        try out.appendSlice(gpa, ansi.clear_eol ++ "\r\n");

        // Config & notice line
        try out.appendSlice(gpa, ansi.cyan ++ "│" ++ ansi.reset ++ " ");
        try out.print(
            gpa,
            "voice:" ++ ansi.bold ++ "{s}" ++ ansi.reset ++ " · {d:.1}x · thinking:" ++ ansi.bold ++ "{s}" ++ ansi.reset ++ " · lang:{s}",
            .{ snap.voice_name, snap.speed, snap.thinking, snap.lang },
        );
        if (snap.screen_vision) {
            try out.appendSlice(gpa, " · " ++ ansi.bold_cyan ++ "👁 screen:on" ++ ansi.reset);
        } else {
            try out.appendSlice(gpa, " · " ++ ansi.dim ++ "screen:off" ++ ansi.reset);
        }
        if (snap.hands_free) {
            if (snap.mic_muted) {
                try out.appendSlice(gpa, " · " ++ ansi.bold_red ++ "🔇 muted" ++ ansi.reset);
            } else {
                try out.appendSlice(gpa, " · " ++ ansi.bold_green ++ "🎙 auto:on" ++ ansi.reset);
            }
        } else {
            try out.appendSlice(gpa, " · " ++ ansi.dim ++ "auto:off" ++ ansi.reset);
        }
        if (snap.jev_status.len > 0) {
            try out.appendSlice(gpa, " · " ++ ansi.cyan ++ "jev:" ++ ansi.reset ++ " ");
            try out.appendSlice(gpa, snap.jev_status);
        }
        if (snap.notice.len > 0) {
            try out.appendSlice(gpa, "  " ++ ansi.yellow);
            try out.appendSlice(gpa, snap.notice);
            try out.appendSlice(gpa, ansi.reset);
        }
        try out.appendSlice(gpa, ansi.clear_eol ++ "\r\n");

        try out.appendSlice(gpa, ansi.cyan ++ "╰");
        try ansi.appendRule(gpa, out, @min(inner_w + 2, 120));
        try out.appendSlice(gpa, ansi.reset ++ ansi.clear_eol ++ "\r\n");
    }

    fn buildFooter(self: *VoiceRenderer, cols: u16, hands_free: bool) Allocator.Error!void {
        self.footer_buf.clearRetainingCapacity();
        const out = &self.footer_buf;
        const gpa = self.gpa;

        try out.appendSlice(gpa, ansi.dim);
        try ansi.appendRule(gpa, out, @min(@as(usize, cols), 120));
        try out.appendSlice(gpa, ansi.reset ++ ansi.clear_eol ++ "\r\n");
        if (hands_free) {
            try out.appendSlice(
                gpa,
                ansi.dim ++ "[SPACE] mute/unmute  [m] ptt  [s] screen  [r] think  [-/+] speed  [v] voice  [h] thoughts  [p] replay  [x] clear  [q] quit" ++ ansi.reset ++ ansi.clear_eol,
            );
        } else {
            try out.appendSlice(
                gpa,
                ansi.dim ++ "[SPACE] talk  [m] hands-free  [s] screen  [r] think  [-/+] speed  [v] voice  [h] thoughts  [p] replay  [x] clear  [q] quit" ++ ansi.reset ++ ansi.clear_eol,
            );
        }
    }
};

test "decodeInput maps Kitty press/repeat/release and legacy ASCII into voice KeyEvents" {
    const p = decodeInput("\x1b[32u");
    try std.testing.expect(p.is_kitty);
    try std.testing.expectEqual(KeyEvent.space_press, p.event.?);

    const rep = decodeInput("\x1b[32;1:2u");
    try std.testing.expect(rep.is_kitty);
    try std.testing.expect(rep.event == null);

    const rel = decodeInput("\x1b[32;1:3u");
    try std.testing.expect(rel.is_kitty);
    try std.testing.expectEqual(KeyEvent.space_release, rel.event.?);

    const cc = decodeInput("\x1b[99;5u");
    try std.testing.expect(cc.is_kitty);
    try std.testing.expectEqual(KeyEvent.quit, cc.event.?);

    const leg = decodeInput(" ");
    try std.testing.expect(!leg.is_kitty);
    try std.testing.expectEqual(KeyEvent.space_legacy, leg.event.?);

    const r = decodeInput("r");
    try std.testing.expectEqual(KeyEvent.cycle_thinking, r.event.?);
}

test "VoiceRenderer renders live multi-agent count and aggregated prefill/decode tok/s" {
    const gpa = std.testing.allocator;
    var renderer = VoiceRenderer.init(gpa);
    defer renderer.deinit();

    const frame = try renderer.renderFrameToSlice(120, 24, .{
        .session_id = "s-demo-1",
        .state = .thinking,
        .ptt_hold_mode = false,
        .voice_name = "larafale",
        .lang = "fr",
        .speed = 1.0,
        .thinking = "off",
        .show_thoughts = false,
        .screen_vision = false,
        .hands_free = true,
        .mic_muted = false,
        .eou_holding = false,
        .jev_status = "",
        .vu_milli = 0,
        .rec_ms = 0,
        .active_tasks = 1,
        .telemetry = .{
            .connected = true,
            .active_slots = 2,
            .max_slots = 4,
            .queued_requests = 0,
            .running_tasks = 1,
            .decode_tps = 268.4,
            .prefill_tps = 4320.0,
            .vram_used_mib = 21_606,
        },
        .notice = "",
        .scroll_offset = 0,
        .items = &.{},
    });
    try std.testing.expect(std.mem.find(u8, frame, "2/4") != null);
    try std.testing.expect(std.mem.find(u8, frame, "pre 4.3k t/s") != null);
    try std.testing.expect(std.mem.find(u8, frame, "dec 268.4 t/s") != null);
    try std.testing.expect(std.mem.find(u8, frame, "21.1G") != null);
}
