//! Voice-specific TUI adapter over `src/tui/`: owns `TranscriptItem` (keeping
//! voice telemetry out of generic `src/tui/`), compiles voice keybindings via
//! `tui.keymap.Keymap`, and renders the responsive 2-pass layout (`Header` +
//! `StackedBar` VRAM/RAM + `VuMeter` + `ScrollView` + `StatusBar`) onto a
//! `tui.buffer.Surface` with zero steady-state allocations.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");

const Allocator = std.mem.Allocator;

/// Voice-specific conversation entry rendered in `tau-assistant`'s transcript.
pub const TranscriptItem = struct {
    role: Role,
    text: std.ArrayList(u8) = .empty,
    thoughts: std.ArrayList(u8) = .empty,
    tools_note: std.ArrayList(u8) = .empty,
    /// Optional UTF-8 byte offset where the user barged in (`null` = heard in full).
    cut_bytes: ?usize = null,
    /// Captured audio duration (ms) for user voice turns.
    voice_ms: u64 = 0,
    /// STT latency (ms) for user turns.
    stt_ms: ?u64 = null,
    /// True when a live desktop screenshot was attached to this user turn.
    has_screen: bool = false,
    /// Optional inline vocal mood label (e.g. `"neutral"`, `"frustrated"`, `"positive"`).
    mood_buf: [24]u8 = @splat(0),
    mood_len: usize = 0,
    /// Confidence in `[0..100]` for `mood_buf` (0 = unavailable).
    mood_pct: u8 = 0,
    /// True when `mood_buf` is a non-neutral cue injected into the LLM prompt.
    mood_active: bool = false,
    /// LLM time-to-first-token (ms) for assistant turns.
    ttft_ms: ?u64 = null,
    /// End-to-end time-to-first-audio (ms) for assistant turns.
    ttfa_ms: ?u64 = null,
    /// Time from LLM request start to first speakable chunk emitted by splitter (ms).
    first_chunk_ms: ?u64 = null,
    /// Byte length of chunk #0 sent to TTS.
    chunk0_bytes: usize = 0,
    /// Time chunk #0 waited in `tts_queue` before `ttsWorkerMain` dequeued it (ms).
    tts_queue_wait_ms: ?u64 = null,
    /// Time spent spawning `pw-cat --playback` on the critical path (ms).
    player_spawn_ms: ?u64 = null,
    /// Time from `POST /v1/audio/speech` send to first PCM byte received (ms).
    tts_http_first_byte_ms: ?u64 = null,
    /// Prompt tokens reported by `.turn_done`.
    prompt_tokens: u32 = 0,
    /// KV prefix cache hit tokens reported by `.turn_done`.
    cached_tokens: u32 = 0,
    /// Total PCM bytes streamed for this assistant turn.
    pcm_bytes: u64 = 0,

    /// Sender role of a transcript entry.
    pub const Role = enum {
        user,
        assistant,
        system,
    };

    /// Releases all owned text buffers.
    pub fn deinit(self: *TranscriptItem, gpa: Allocator) void {
        self.text.deinit(gpa);
        self.thoughts.deinit(gpa);
        self.tools_note.deinit(gpa);
    }
};

/// High-level input action for `tau-assistant`.
pub const KeyEvent = enum {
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
    /// `[v]` cycle TTS voice.
    cycle_voice,
    /// `[s]` toggle live desktop screen vision.
    toggle_screen,
    /// `[m]` toggle hands-free full-duplex mode.
    toggle_hands_free,
    /// `[h]` toggle dimmed reasoning trace visibility.
    toggle_thoughts,
    /// `[g]` toggle live VRAM + Host RAM stacked progress bars in the header.
    toggle_mem_bars,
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

/// Comptime-compiled voice keymap (detects binding conflicts at compile time).
pub const voice_keys = tui.keymap.Keymap(KeyEvent, &.{
    .{ .chord = "ctrl+c", .action = .quit, .label = "quit" },
    .{ .chord = "q", .action = .quit },
    .{ .chord = "Q", .action = .quit },
    .{ .chord = "up", .action = .scroll_up },
    .{ .chord = "k", .action = .scroll_up },
    .{ .chord = "K", .action = .scroll_up },
    .{ .chord = "down", .action = .scroll_down },
    .{ .chord = "j", .action = .scroll_down },
    .{ .chord = "J", .action = .scroll_down },
    .{ .chord = "r", .action = .cycle_thinking, .label = "think" },
    .{ .chord = "R", .action = .cycle_thinking },
    .{ .chord = "plus", .action = .speed_up },
    .{ .chord = "=", .action = .speed_up },
    .{ .chord = "minus", .action = .speed_down },
    .{ .chord = "_", .action = .speed_down },
    .{ .chord = "v", .action = .cycle_voice, .label = "voice" },
    .{ .chord = "V", .action = .cycle_voice },
    .{ .chord = "s", .action = .toggle_screen, .label = "screen" },
    .{ .chord = "S", .action = .toggle_screen },
    .{ .chord = "m", .action = .toggle_hands_free, .label = "mode" },
    .{ .chord = "M", .action = .toggle_hands_free },
    .{ .chord = "h", .action = .toggle_thoughts, .label = "thoughts" },
    .{ .chord = "H", .action = .toggle_thoughts },
    .{ .chord = "g", .action = .toggle_mem_bars, .label = "mem" },
    .{ .chord = "G", .action = .toggle_mem_bars },
    .{ .chord = "p", .action = .replay, .label = "replay" },
    .{ .chord = "P", .action = .replay },
    .{ .chord = "x", .action = .clear_session, .label = "clear" },
    .{ .chord = "X", .action = .clear_session },
});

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

/// Live aggregated LLM, multi-agent, VRAM, and Host RAM telemetry polled from `tau daemon`.
pub const LiveTelemetry = struct {
    connected: bool = false,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,
    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,
    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,
    vis_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    aux_vram_mib: u64 = 0,
    aux_pinned_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
};

/// Snapshot of voice UI state passed into `VoiceRenderer.renderToSurface`.
pub const ViewSnapshot = struct {
    session_id: []const u8,
    state: VoiceState,
    ptt_hold_mode: bool,
    voice_name: []const u8,
    lang: []const u8,
    speed: f32,
    thinking: []const u8,
    show_thoughts: bool,
    show_mem_bars: bool = true,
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

/// Maps a normalized `tui.input.KeyEvent` into a voice `KeyEvent` (handling Kitty
/// press/release distinction on `[SPACE]` for true hold-to-talk).
pub fn mapKeyEvent(ev: tui.input.KeyEvent) ?KeyEvent {
    if (ev.code.eql(.{ .char = ' ' }) and ev.mods.eql(.none)) {
        if (ev.is_kitty) {
            return switch (ev.kind) {
                .press => .space_press,
                .release => .space_release,
                .repeat => null,
            };
        }
        return .space_legacy;
    }
    if (ev.is_kitty and ev.kind != .press) return null;
    if (ev.isCtrlC()) return .quit;
    return voice_keys.match(ev);
}

/// Decodes raw `stdin` bytes directly into a voice `KeyEvent` (unit-test helper).
pub fn decodeInput(bytes: []const u8) struct { event: ?KeyEvent = null, is_kitty: bool = false } {
    var parser: tui.input.Parser = .{};
    var it = parser.feed(bytes);
    const ev = it.next() orelse return .{};
    switch (ev) {
        .key => |k| return .{ .event = mapKeyEvent(k), .is_kitty = k.is_kitty },
        else => return .{},
    }
}

/// Persistent zero-steady-state-allocation renderer for `tau-assistant` built on
/// `tui.buffer.Screen`, `tui.layout.solveVertical`, `tui.widgets.ScrollView`,
/// `tui.widgets.StackedBar`, `tui.widgets.VuMeter`, and `tui.widgets.StatusBar`.
pub const VoiceRenderer = struct {
    gpa: Allocator,
    screen: tui.buffer.Screen,
    scroll: tui.widgets.ScrollView = .{},

    /// Initializes a `VoiceRenderer` backed by `gpa`.
    pub fn init(gpa: Allocator) VoiceRenderer {
        return .{
            .gpa = gpa,
            .screen = tui.buffer.Screen.init(gpa),
        };
    }

    /// Releases all retained screen and scroll buffers.
    pub fn deinit(self: *VoiceRenderer) void {
        self.scroll.deinit(self.gpa);
        self.screen.deinit();
    }

    /// Renders `snap` directly onto any `tui.buffer.Surface` using 2-pass responsive layout.
    pub fn renderToSurface(
        self: *VoiceRenderer,
        surf: tui.buffer.Surface,
        theme: tui.style.Theme,
        snap: ViewSnapshot,
    ) Allocator.Error!void {
        const full: tui.buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        if (full.isEmpty()) return;
        const avail = tui.layout.SizeLimits.fromRect(full);

        const show_vram = snap.show_mem_bars and snap.telemetry.connected and snap.telemetry.vram_total_mib > 0;
        const show_ram = snap.show_mem_bars and snap.telemetry.connected and snap.telemetry.ram_total_mib > 0;
        const pref_hdr: u16 = 4 + (if (show_vram) @as(u16, 1) else 0) + (if (show_ram) @as(u16, 1) else 0);

        const footer_text = if (snap.hands_free)
            "[SPACE] mute/unmute  [m] ptt  [s] screen  [r] think  [-/+] speed  [v] voice  [g] mem  [h] thoughts  [p] replay  [x] clear  [q] quit"
        else
            "[SPACE] talk  [m] hands-free  [s] screen  [r] think  [-/+] speed  [v] voice  [g] mem  [h] thoughts  [p] replay  [x] clear  [q] quit";

        const status: tui.widgets.StatusBar = .{ .left = footer_text };

        const rects = tui.layout.solveVertical(full, .{
            .header = tui.layout.SizeHint{
                .min = .{ .w = 20, .h = 2 },
                .preferred = .{ .w = avail.max_w, .h = pref_hdr },
                .max = .{ .w = avail.max_w, .h = pref_hdr },
                .priority = 130,
            },
            .body = self.scroll.measure(avail),
            .footer = status.measure(avail),
        });

        self.renderHeader(surf.sub(rects.header), theme, snap, show_vram, show_ram);

        if (!rects.body.isEmpty()) {
            self.scroll.last_viewport_rows = rects.body.h;
            self.scroll.scroll_from_bottom = snap.scroll_offset;
            const body_w: u16 = if (rects.body.w > 2) rects.body.w - 1 else rects.body.w;
            try self.populateTranscript(body_w, theme, snap.items, snap.show_thoughts);
            self.scroll.render(surf.sub(rects.body), theme);
        }

        if (!rects.footer.isEmpty()) {
            status.render(surf.sub(rects.footer), theme);
        }
    }

    /// Renders one complete `tau-assistant` frame into `self.screen`'s diff buffer
    /// (headless test & snapshot entry point).
    pub fn renderFrameToSlice(
        self: *VoiceRenderer,
        cols: u16,
        rows: u16,
        snap: ViewSnapshot,
    ) Allocator.Error![]const u8 {
        try self.screen.resize(cols, rows);
        self.screen.beginFrame();
        try self.renderToSurface(self.screen.surface(), tui.style.Theme.dark, snap);
        return self.screen.diffToSlice();
    }

    fn renderHeader(
        self: *const VoiceRenderer,
        surf: tui.buffer.Surface,
        theme: tui.style.Theme,
        snap: ViewSnapshot,
        show_vram: bool,
        show_ram: bool,
    ) void {
        _ = self;
        if (surf.width() == 0 or surf.height() == 0) return;

        var row: u16 = 0;
        // Row 0: title + session + live multi-agent & prefill/decode tok/s telemetry.
        var x: u16 = 0;
        x += surf.putText(x, row, "╭─ ", theme.accent_soft);
        x += surf.putText(x, row, "tau voice", theme.accent);
        x += surf.putText(x, row, " · ", theme.accent_soft);
        const short_sid = snap.session_id[0..@min(snap.session_id.len, 14)];
        x += surf.putText(x, row, short_sid, theme.accent_soft);

        if (snap.telemetry.connected) {
            const t = snap.telemetry;
            const main_busy: u32 = if (snap.state == .thinking) 1 else 0;
            const working: u32 = @max(t.active_slots + t.queued_requests, t.running_tasks + main_busy);
            var buf: [64]u8 = undefined;
            if (working > 0) {
                const ag = if (t.max_slots > 0)
                    std.mem.print(&buf, "🤖 {d}/{d}", .{ working, t.max_slots }) catch ""
                else
                    std.mem.print(&buf, "🤖 {d}", .{working}) catch "";
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, ag, theme.success.merge(.{ .attrs = .{ .bold = true } }));
            } else if (t.max_slots > 0) {
                const ag = std.mem.print(&buf, "🤖 0/{d}", .{t.max_slots}) catch "";
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, ag, theme.muted);
            }

            const pre_st = if (working > 0) theme.warning.merge(.{ .attrs = .{ .bold = true } }) else theme.muted;
            const dec_st = if (working > 0) theme.success.merge(.{ .attrs = .{ .bold = true } }) else theme.muted;
            if (t.prefill_tps >= 1000.0) {
                const s = std.mem.print(&buf, "pre {d:.1}k t/s", .{t.prefill_tps / 1000.0}) catch "";
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, s, pre_st);
            } else if (t.prefill_tps > 0.5) {
                const s = std.mem.print(&buf, "pre {d:.0} t/s", .{t.prefill_tps}) catch "";
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, s, pre_st);
            }
            if (t.decode_tps > 0.5) {
                const s = std.mem.print(&buf, "dec {d:.1} t/s", .{t.decode_tps}) catch "";
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, s, dec_st);
            } else if (working > 0) {
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, "dec …", theme.muted);
            }
            if (!show_vram and t.vram_used_mib > 0) {
                const s = protocol.fmt.formatMibShort(&buf, t.vram_used_mib);
                x += surf.putText(x, row, " · ", theme.accent_soft);
                x += surf.putText(x, row, s, theme.muted);
            }
        }
        row += 1;
        if (row >= surf.height()) return;

        // Optional VRAM + Host RAM stacked bars (using shared `tui.widgets.StackedBar`).
        const bar_w: u16 = if (surf.width() >= 100) 28 else if (surf.width() >= 76) 20 else 14;
        if (show_vram and row + 1 < surf.height()) {
            renderVramRow(surf, row, bar_w, snap.telemetry, theme);
            row += 1;
        }
        if (show_ram and row + 1 < surf.height()) {
            renderRamRow(surf, row, bar_w, snap.telemetry, theme);
            row += 1;
        }

        // Status + VuMeter line.
        if (row < surf.height()) {
            renderStateRow(surf, row, snap, theme);
            row += 1;
        }

        // Config + notice line.
        if (row + 1 < surf.height()) {
            renderConfigRow(surf, row, snap, theme);
            row += 1;
        }

        // Bottom rule.
        if (row < surf.height()) {
            surf.putChar(0, row, '╰', theme.accent_soft);
            surf.drawHLine(1, row, surf.width() -| 1, '─', theme.accent_soft);
        }
    }

    fn populateTranscript(
        self: *VoiceRenderer,
        max_w: u16,
        theme: tui.style.Theme,
        items: []const TranscriptItem,
        show_thoughts: bool,
    ) Allocator.Error!void {
        self.scroll.clearRetainingCapacity();
        var buf: [160]u8 = undefined;

        for (items) |item| {
            switch (item.role) {
                .user => {
                    _ = try self.scroll.beginLine(self.gpa, .default);
                    try self.scroll.pushRun(self.gpa, "you", theme.user_label);
                    if (item.voice_ms > 0) {
                        const sec = @as(f64, @floatFromInt(item.voice_ms)) / 1000.0;
                        const eye = if (item.has_screen) " 👁" else "";
                        const meta = if (item.mood_len > 0 and item.mood_active)
                            std.mem.print(&buf, " (voice {d:.1}s{s} · {s} {d}%)", .{
                                sec, eye, item.mood_buf[0..item.mood_len], item.mood_pct,
                            }) catch ""
                        else
                            std.mem.print(&buf, " (voice {d:.1}s{s})", .{ sec, eye }) catch "";
                        try self.scroll.pushRun(self.gpa, meta, theme.muted);
                    } else if (item.has_screen) {
                        try self.scroll.pushRun(self.gpa, " (👁)", theme.muted);
                    }

                    try self.scroll.pushWrapped(self.gpa, item.text.items, max_w, "  ", theme.text);
                    if (item.stt_ms) |ms| {
                        const stt_line = if (item.mood_len > 0)
                            std.mem.print(&buf, "  stt {d} ms · mood:{s} ({d}%)", .{
                                ms, item.mood_buf[0..item.mood_len], item.mood_pct,
                            }) catch ""
                        else
                            std.mem.print(&buf, "  stt {d} ms", .{ms}) catch "";
                        try self.scroll.pushLine(self.gpa, stt_line, theme.muted);
                    }
                    try self.scroll.pushBlank(self.gpa);
                },
                .assistant => {
                    try self.scroll.pushLine(self.gpa, "tau", theme.assistant_label);
                    if (item.thoughts.items.len > 0) {
                        const hdr = std.mem.print(&buf, "  thoughts · {d} bytes", .{item.thoughts.items.len}) catch "  thoughts";
                        try self.scroll.pushLine(self.gpa, hdr, theme.muted);
                        if (show_thoughts) {
                            try self.scroll.pushWrapped(self.gpa, item.thoughts.items, max_w, "  ", theme.thought);
                        }
                    }
                    if (item.tools_note.items.len > 0) {
                        try self.scroll.pushWrapped(self.gpa, item.tools_note.items, max_w, "  ", theme.tool);
                    }
                    if (item.cut_bytes) |cut| {
                        const safe = @min(cut, item.text.items.len);
                        _ = try self.scroll.beginLine(self.gpa, .default);
                        try self.scroll.pushRun(self.gpa, "  ", theme.text);
                        try self.scroll.pushRun(self.gpa, item.text.items[0..safe], theme.text);
                        try self.scroll.pushRun(self.gpa, " ✂ ", theme.warning.merge(.{ .attrs = .{ .bold = true } }));
                        try self.scroll.pushRun(self.gpa, item.text.items[safe..], theme.muted.merge(.{ .attrs = .{ .strike = true } }));
                    } else if (item.text.items.len > 0) {
                        try tui.widgets.markdown.appendMarkdown(self.gpa, &self.scroll, item.text.items, max_w, "  ", theme);
                    }
                    if (item.ttft_ms != null or item.ttfa_ms != null) {
                        _ = try self.scroll.beginLine(self.gpa, .default);
                        try self.scroll.pushRun(self.gpa, "  ", theme.muted);
                        if (item.ttft_ms) |ttft| {
                            const s = std.mem.print(&buf, "ttft {d} ms", .{ttft}) catch "";
                            try self.scroll.pushRun(self.gpa, s, theme.muted);
                        }
                        if (item.ttft_ms != null and item.ttfa_ms != null) {
                            try self.scroll.pushRun(self.gpa, " · ", theme.muted);
                        }
                        if (item.ttfa_ms) |ttfa| {
                            const s = std.mem.print(&buf, "ttfa {d} ms", .{ttfa}) catch "";
                            try self.scroll.pushRun(self.gpa, s, theme.muted);
                        }
                    }
                    try self.scroll.pushBlank(self.gpa);
                },
                .system => {
                    try self.scroll.pushWrapped(self.gpa, item.text.items, max_w, "  ", theme.warning);
                    try self.scroll.pushBlank(self.gpa);
                },
            }
        }
    }
};

fn renderStateRow(surf: tui.buffer.Surface, row: u16, snap: ViewSnapshot, theme: tui.style.Theme) void {
    var x: u16 = surf.putText(0, row, "│ ", theme.accent_soft);
    const ptt_hint = if (snap.ptt_hold_mode) "HOLD [SPACE] talk" else "TAP [SPACE] talk";
    const vu: tui.widgets.VuMeter = .{ .level_milli = snap.vu_milli, .width = 16 };
    var buf: [64]u8 = undefined;

    switch (snap.state) {
        .idle => {
            if (snap.hands_free) {
                if (snap.mic_muted) {
                    x += surf.putText(x, row, "🔇 MUTED  ", theme.err);
                    x += surf.putText(x, row, "[SPACE] unmute", theme.muted);
                } else {
                    x += surf.putText(x, row, "● listening ", theme.success.merge(.{ .attrs = .{ .bold = true } }));
                    vu.render(surf.sub(.{ .x = x, .y = row, .w = 16, .h = 1 }), theme);
                    x += 16;
                    x += surf.putText(x, row, " [SPACE] mute", theme.muted);
                }
            } else {
                x += surf.putText(x, row, "● idle  ", theme.success);
                x += surf.putText(x, row, ptt_hint, theme.muted);
            }
        },
        .recording => {
            const sec = @as(f64, @floatFromInt(snap.rec_ms)) / 1000.0;
            const rec_s = std.mem.print(&buf, "● REC {d:.1}s ", .{sec}) catch "● REC ";
            x += surf.putText(x, row, rec_s, theme.err);
            vu.render(surf.sub(.{ .x = x, .y = row, .w = 16, .h = 1 }), theme);
            x += 16;
            if (snap.eou_holding) {
                x += surf.putText(x, row, " ⏳ EOU hold", theme.warning.merge(.{ .attrs = .{ .bold = true } }));
            } else if (snap.hands_free) {
                x += surf.putText(x, row, " [SPACE] mute", theme.muted);
            }
        },
        .transcribing => x += surf.putText(x, row, "◌ transcribing...", theme.warning.merge(.{ .attrs = .{ .bold = true } })),
        .thinking => x += surf.putText(x, row, "◌ thinking / streaming...", .{ .fg = .magenta, .attrs = .{ .bold = true } }),
        .speaking => {
            if (snap.hands_free) {
                if (snap.mic_muted) {
                    x += surf.putText(x, row, "▶ speaking  ", theme.accent);
                    x += surf.putText(x, row, "🔇 MUTED ", theme.err);
                    x += surf.putText(x, row, "[SPACE] unmute", theme.muted);
                } else {
                    x += surf.putText(x, row, "▶ speaking ", theme.accent);
                    vu.render(surf.sub(.{ .x = x, .y = row, .w = 16, .h = 1 }), theme);
                    x += 16;
                    x += surf.putText(x, row, " full-duplex · [SPACE] mute", theme.muted);
                }
            } else {
                x += surf.putText(x, row, "▶ speaking  ", theme.accent);
                x += surf.putText(x, row, "[SPACE] interrupt", theme.muted);
            }
        },
    }
    if (snap.active_tasks > 0) {
        const ts = std.mem.print(&buf, "  ⚡ {d} async", .{snap.active_tasks}) catch "";
        _ = surf.putText(x, row, ts, theme.warning);
    }
}

fn renderConfigRow(surf: tui.buffer.Surface, row: u16, snap: ViewSnapshot, theme: tui.style.Theme) void {
    var x: u16 = surf.putText(0, row, "│ ", theme.accent_soft);
    var buf: [96]u8 = undefined;
    const cfg = std.mem.print(&buf, "voice:{s} · {d:.1}x · thinking:{s} · lang:{s}", .{
        snap.voice_name, snap.speed, snap.thinking, snap.lang,
    }) catch "";
    x += surf.putText(x, row, cfg, theme.text);
    x += surf.putText(x, row, " · ", theme.muted);
    x += surf.putText(x, row, if (snap.screen_vision) "👁 screen:on" else "screen:off", if (snap.screen_vision) theme.accent else theme.muted);
    x += surf.putText(x, row, " · ", theme.muted);
    if (snap.hands_free) {
        x += surf.putText(x, row, if (snap.mic_muted) "🔇 muted" else "🎙 auto:on", if (snap.mic_muted) theme.err else theme.success);
    } else {
        x += surf.putText(x, row, "auto:off", theme.muted);
    }
    if (snap.jev_status.len > 0) {
        x += surf.putText(x, row, " · jev: ", theme.accent_soft);
        x += surf.putText(x, row, snap.jev_status, theme.text);
    }
    if (snap.notice.len > 0) {
        x += surf.putText(x, row, "  ", theme.text);
        _ = surf.putText(x, row, snap.notice, theme.warning);
    }
}

fn renderVramRow(
    surf: tui.buffer.Surface,
    row: u16,
    bar_w: u16,
    t: LiveTelemetry,
    theme: tui.style.Theme,
) void {
    const tracked_aux = t.vis_vram_mib + t.stt_vram_mib + t.tts_vram_mib + t.jev_vram_mib + t.img_vram_mib;
    const aux_total = @max(tracked_aux, t.aux_vram_mib);
    const other_aux = aux_total -| tracked_aux;
    const core_mib = t.vram_used_mib -| (t.moe_vram_mib + t.kv_vram_mib + aux_total);

    const segs = [_]tui.widgets.bars.Segment{
        .{ .color = .blue, .value = core_mib },
        .{ .color = .cyan, .value = t.moe_vram_mib },
        .{ .color = .magenta, .value = t.kv_vram_mib },
        .{ .color = .green, .value = t.stt_vram_mib },
        .{ .color = .yellow, .value = t.tts_vram_mib },
        .{ .color = .red, .value = t.jev_vram_mib },
        .{ .color = .bright_magenta, .value = t.vis_vram_mib + t.img_vram_mib + other_aux },
    };

    var x: u16 = surf.putText(0, row, "│ ", theme.accent_soft);
    x += surf.putText(x, row, "VRAM ", theme.text.merge(.{ .attrs = .{ .bold = true } }));

    const bar: tui.widgets.StackedBar = .{
        .segments = &segs,
        .total = t.vram_total_mib,
        .ceiling = t.vram_ceiling_mib,
    };
    bar.render(surf.sub(.{ .x = x, .y = row, .w = bar_w, .h = 1 }), theme);
    x += bar_w;

    var buf: [48]u8 = undefined;
    const ratio = std.mem.print(&buf, " {d:.1}/{d:.1}G", .{
        @as(f64, @floatFromInt(t.vram_used_mib)) / 1024.0,
        @as(f64, @floatFromInt(t.vram_total_mib)) / 1024.0,
    }) catch "";
    x += surf.putText(x, row, ratio, theme.text);

    if (core_mib > 0) x += putSwatch(surf, x, row, .blue, "core", core_mib, theme);
    if (t.moe_vram_mib > 0) {
        x += putSwatch(surf, x, row, .cyan, "moe", t.moe_vram_mib, theme);
        if (t.moe_resident_pct > 0.0) {
            const pct = std.mem.print(&buf, "({d:.0}%)", .{t.moe_resident_pct}) catch "";
            x += surf.putText(x, row, pct, theme.muted);
        }
    }
    if (t.kv_vram_mib > 0) x += putSwatch(surf, x, row, .magenta, "kv", t.kv_vram_mib, theme);
    if (t.stt_vram_mib > 0) x += putSwatch(surf, x, row, .green, "stt", t.stt_vram_mib, theme);
    if (t.tts_vram_mib > 0) x += putSwatch(surf, x, row, .yellow, "tts", t.tts_vram_mib, theme);
    if (t.jev_vram_mib > 0) x += putSwatch(surf, x, row, .red, "jev", t.jev_vram_mib, theme);
    if (t.vis_vram_mib > 0) x += putSwatch(surf, x, row, .bright_magenta, "vis", t.vis_vram_mib, theme);
    if (t.img_vram_mib > 0) x += putSwatch(surf, x, row, .bright_magenta, "img", t.img_vram_mib, theme);
    if (other_aux > 0) x += putSwatch(surf, x, row, .bright_magenta, "aux", other_aux, theme);
    if (aux_total == 0) _ = surf.putText(x, row, " aux 0", theme.muted);
}

fn renderRamRow(
    surf: tui.buffer.Surface,
    row: u16,
    bar_w: u16,
    t: LiveTelemetry,
    theme: tui.style.Theme,
) void {
    const sys_mib = t.ram_used_mib -| (t.moe_host_mib + t.kv_host_mib + t.aux_pinned_mib);
    const segs = [_]tui.widgets.bars.Segment{
        .{ .color = .cyan, .value = t.moe_host_mib },
        .{ .color = .magenta, .value = t.kv_host_mib },
        .{ .color = .yellow, .value = t.aux_pinned_mib },
        .{ .color = .blue, .value = sys_mib },
    };

    var x: u16 = surf.putText(0, row, "│ ", theme.accent_soft);
    x += surf.putText(x, row, " RAM ", theme.text.merge(.{ .attrs = .{ .bold = true } }));

    const bar: tui.widgets.StackedBar = .{
        .segments = &segs,
        .total = t.ram_total_mib,
        .ceiling = 0,
    };
    bar.render(surf.sub(.{ .x = x, .y = row, .w = bar_w, .h = 1 }), theme);
    x += bar_w;

    var buf: [48]u8 = undefined;
    const ratio = std.mem.print(&buf, " {d:.1}/{d:.1}G", .{
        @as(f64, @floatFromInt(t.ram_used_mib)) / 1024.0,
        @as(f64, @floatFromInt(t.ram_total_mib)) / 1024.0,
    }) catch "";
    x += surf.putText(x, row, ratio, theme.text);

    if (t.moe_host_mib > 0) x += putSwatch(surf, x, row, .cyan, "moe", t.moe_host_mib, theme);
    if (t.kv_host_mib > 0) x += putSwatch(surf, x, row, .magenta, "kv", t.kv_host_mib, theme);
    if (t.aux_pinned_mib > 0) x += putSwatch(surf, x, row, .yellow, "aux", t.aux_pinned_mib, theme);
    if (sys_mib > 0) _ = putSwatch(surf, x, row, .blue, "sys", sys_mib, theme);
}

fn putSwatch(
    surf: tui.buffer.Surface,
    x0: u16,
    row: u16,
    color: tui.style.Color,
    label: []const u8,
    mib: u64,
    theme: tui.style.Theme,
) u16 {
    var x = x0;
    x += surf.putText(x, row, " ", theme.text);
    surf.putChar(x, row, '■', .{ .fg = color });
    x += 1;
    x += surf.putText(x, row, label, theme.text);
    var buf: [24]u8 = undefined;
    var val_buf: [20]u8 = undefined;
    const val = std.mem.print(&buf, " {s}", .{protocol.fmt.formatMibShort(&val_buf, mib)}) catch "";
    x += surf.putText(x, row, val, theme.text);
    return x - x0;
}

test {
    _ = @import("ui_test.zig");
}
