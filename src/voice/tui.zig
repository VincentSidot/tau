//! Minimalist full-screen ANSI TUI, raw-mode `termios` guard, and Kitty keyboard
//! protocol decoder for `tau voice` (pure Linux syscalls, zero libc).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

const log = std.log.scoped(.tui);
const Allocator = std.mem.Allocator;

/// High-level input event decoded from `stdin`.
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

/// One conversation item rendered in the scrollable transcript.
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
    /// Optional inline vocal mood label (e.g. `"neutral"`, `"frustrated"`, `"positive"`, `"worried_down"`).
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

    /// Frees all owned text buffers.
    pub fn deinit(self: *TranscriptItem, gpa: Allocator) void {
        self.text.deinit(gpa);
        self.thoughts.deinit(gpa);
        self.tools_note.deinit(gpa);
    }
};

/// Snapshot of UI state passed into `renderFrame`.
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
    notice: []const u8,
    scroll_offset: usize,
    items: []const TranscriptItem,
};

/// RAII raw-mode terminal handle (alt-screen + hidden cursor + Kitty keyboard).
pub const Terminal = struct {
    orig: std.posix.termios,
    active: bool = false,
    kitty_seen: bool = false,

    /// Enters raw mode, alternate screen, and Kitty keyboard protocol (`CSI > 11 u`).
    pub fn enter() error{NotATty}!Terminal {
        const orig = std.posix.tcgetattr(0) catch return error.NotATty;
        var raw = orig;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 0;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        std.posix.tcsetattr(0, .NOW, raw) catch return error.NotATty;

        // Alt-screen + hide cursor + Kitty keyboard protocol (disambiguate + event types + all keys).
        protocol.logging.enterTuiMode(null);
        writeStdoutAll("\x1b[?1049h\x1b[?25l\x1b[>11u");
        return .{ .orig = orig, .active = true };
    }

    /// Restores terminal mode, Kitty keyboard stack, cursor, and primary screen.
    pub fn deinit(self: *Terminal) void {
        if (!self.active) return;
        self.active = false;
        writeStdoutAll("\x1b[<u\x1b[?25h\x1b[?1049l");
        std.posix.tcsetattr(0, .NOW, self.orig) catch |err| {
            log.warn("failed to restore terminal settings: {t}", .{err});
        };
        protocol.logging.leaveTuiMode();
    }

    /// Polls `stdin` for up to `timeout_ms` and decodes the next `KeyEvent` if any.
    pub fn pollKey(self: *Terminal, timeout_ms: i32) ?KeyEvent {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
        var pfd = [_]std.posix.pollfd{.{
            .fd = 0,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, timeout_ms) catch return null;
        if (ready == 0) return null;
        if ((pfd[0].revents & std.posix.POLL.IN) == 0) return null;

        var buf: [64]u8 = undefined;
        const n_rc = std.posix.system.read(0, &buf, buf.len);
        if (std.posix.errno(n_rc) != .SUCCESS or n_rc == 0) return null;
        const n: usize = @intCast(n_rc);
        const parsed = decodeInput(buf[0..n]);
        if (parsed.is_kitty) self.kitty_seen = true;
        return parsed.event;
    }
};

/// Result of decoding one raw stdin read buffer.
pub const DecodedKey = struct {
    event: ?KeyEvent = null,
    is_kitty: bool = false,
};

/// Decodes a raw `stdin` slice (Kitty CSI-u or legacy terminal bytes) into a `KeyEvent`.
pub fn decodeInput(bytes: []const u8) DecodedKey {
    if (bytes.len == 0) return .{};

    // Escape sequence: Kitty CSI-u (`\x1b[...u`) or arrow keys (`\x1b[A`/`\x1b[B`).
    if (bytes[0] == 0x1b) {
        if (bytes.len >= 3 and bytes[1] == '[') {
            if (bytes[2] == 'A') return .{ .event = .scroll_up };
            if (bytes[2] == 'B') return .{ .event = .scroll_down };
            if (std.mem.findScalarPos(u8, bytes, 2, 'u')) |u_idx| {
                return decodeKittyCsiU(bytes[2..u_idx]);
            }
        }
        return .{};
    }

    return switch (bytes[0]) {
        0x03 => .{ .event = .quit }, // Ctrl-C
        ' ' => .{ .event = .space_legacy },
        'r', 'R' => .{ .event = .cycle_thinking },
        '+', '=' => .{ .event = .speed_up },
        '-', '_' => .{ .event = .speed_down },
        'v', 'V' => .{ .event = .cycle_voice },
        's', 'S' => .{ .event = .toggle_screen },
        'm', 'M' => .{ .event = .toggle_hands_free },
        'h', 'H' => .{ .event = .toggle_thoughts },
        'p', 'P' => .{ .event = .replay },
        'x', 'X' => .{ .event = .clear_session },
        'k', 'K' => .{ .event = .scroll_up },
        'j', 'J' => .{ .event = .scroll_down },
        'q', 'Q' => .{ .event = .quit },
        else => .{},
    };
}

/// Decodes Kitty CSI-u parameter body (`<codepoint>[:alt][;<mods>[:<event_type>]]`).
fn decodeKittyCsiU(params: []const u8) DecodedKey {
    var semi_it = std.mem.splitScalar(u8, params, ';');
    const key_part = semi_it.next() orelse return .{ .is_kitty = true };
    const mod_part = semi_it.next() orelse "";

    const key_colon = std.mem.findScalar(u8, key_part, ':') orelse key_part.len;
    const code = std.fmt.parseInt(u32, key_part[0..key_colon], 10) catch return .{ .is_kitty = true };

    var mods: u32 = 1;
    var ev_type: u32 = 1; // 1 = press, 2 = repeat, 3 = release
    if (mod_part.len > 0) {
        if (std.mem.findScalar(u8, mod_part, ':')) |c_idx| {
            mods = std.fmt.parseInt(u32, mod_part[0..c_idx], 10) catch 1;
            ev_type = std.fmt.parseInt(u32, mod_part[c_idx + 1 ..], 10) catch 1;
        } else {
            mods = std.fmt.parseInt(u32, mod_part, 10) catch 1;
        }
    }

    const ctrl_held = mods > 1 and (((mods - 1) & 4) != 0);
    if (ctrl_held and (code == 'c' or code == 'C') and ev_type == 1) {
        return .{ .event = .quit, .is_kitty = true };
    }

    if (code == 32) {
        return switch (ev_type) {
            1 => .{ .event = .space_press, .is_kitty = true },
            3 => .{ .event = .space_release, .is_kitty = true },
            else => .{ .event = null, .is_kitty = true }, // ignore key repeat while holding SPACE
        };
    }

    if (ev_type != 1) return .{ .is_kitty = true };
    const ev: ?KeyEvent = switch (code) {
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
    };
    return .{ .event = ev, .is_kitty = true };
}

/// Queries current terminal dimensions (`cols`, `rows`), falling back to `80x24`.
pub fn terminalSize() struct { cols: u16, rows: u16 } {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        const rc = if (comptime builtin.os.tag == .macos)
            std.c.ioctl(1, std.posix.T.IOCGWINSZ, &ws)
        else
            std.posix.system.ioctl(1, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));
        if (std.posix.errno(rc) == .SUCCESS and ws.col >= 20 and ws.row >= 8) {
            return .{ .cols = ws.col, .rows = ws.row };
        }
    }
    return .{ .cols = 80, .rows = 24 };
}

/// Renders one complete flicker-free TUI frame to `stdout`.
pub fn renderFrame(gpa: Allocator, snap: ViewSnapshot) Allocator.Error!void {
    const sz = terminalSize();
    const cols: usize = sz.cols;
    const rows: usize = sz.rows;
    const inner_w: usize = if (cols > 4) cols - 4 else 20;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, cols * rows * 2);

    // Home cursor + reset attributes.
    try out.appendSlice(gpa, "\x1b[H\x1b[0m");

    // ---- Header box (4 lines) -------------------------------------------------
    const short_sid = if (snap.session_id.len > 14) snap.session_id[0..14] else snap.session_id;
    try out.appendSlice(gpa, "\x1b[36m╭─ \x1b[1mtau voice\x1b[0;36m · ");
    try out.appendSlice(gpa, short_sid);
    try out.appendSlice(gpa, " \x1b[0m\x1b[K\r\n");

    // Status + VU line
    try out.appendSlice(gpa, "\x1b[36m│\x1b[0m ");
    const ptt_hint = if (snap.ptt_hold_mode) "HOLD [SPACE] talk" else "TAP [SPACE] talk";
    switch (snap.state) {
        .idle => {
            if (snap.hands_free) {
                if (snap.mic_muted) {
                    try out.appendSlice(gpa, "\x1b[1;31m🔇 MUTED\x1b[0m  \x1b[2m[SPACE] unmute\x1b[0m");
                } else {
                    try out.appendSlice(gpa, "\x1b[1;32m● listening\x1b[0m ");
                    try appendVuBar(gpa, &out, snap.vu_milli);
                    try out.appendSlice(gpa, " \x1b[2m[SPACE] mute\x1b[0m");
                }
            } else {
                try out.appendSlice(gpa, "\x1b[32m● idle\x1b[0m  \x1b[2m");
                try out.appendSlice(gpa, ptt_hint);
                try out.appendSlice(gpa, "\x1b[0m");
            }
        },
        .recording => {
            var rbuf: [64]u8 = undefined;
            const sec = @as(f64, @floatFromInt(snap.rec_ms)) / 1000.0;
            const lbl = std.mem.print(&rbuf, "\x1b[1;31m● REC {d:.1}s\x1b[0m ", .{sec}) catch "● REC ";
            try out.appendSlice(gpa, lbl);
            try appendVuBar(gpa, &out, snap.vu_milli);
            if (snap.eou_holding) {
                try out.appendSlice(gpa, " \x1b[1;33m⏳ EOU hold\x1b[0m");
            } else if (snap.hands_free) {
                try out.appendSlice(gpa, " \x1b[2m[SPACE] mute\x1b[0m");
            }
        },
        .transcribing => try out.appendSlice(gpa, "\x1b[1;33m◌ transcribing...\x1b[0m"),
        .thinking => try out.appendSlice(gpa, "\x1b[1;35m◌ thinking / streaming...\x1b[0m"),
        .speaking => {
            if (snap.hands_free) {
                if (snap.mic_muted) {
                    try out.appendSlice(gpa, "\x1b[1;36m▶ speaking\x1b[0m  \x1b[1;31m🔇 MUTED\x1b[0m \x1b[2m[SPACE] unmute\x1b[0m");
                } else {
                    try out.appendSlice(gpa, "\x1b[1;36m▶ speaking\x1b[0m ");
                    try appendVuBar(gpa, &out, snap.vu_milli);
                    try out.appendSlice(gpa, " \x1b[2mfull-duplex · [SPACE] mute\x1b[0m");
                }
            } else {
                try out.appendSlice(gpa, "\x1b[1;36m▶ speaking\x1b[0m  \x1b[2m[SPACE] interrupt\x1b[0m");
            }
        },
    }
    if (snap.active_tasks > 0) {
        var tbuf: [48]u8 = undefined;
        const ts = std.mem.print(&tbuf, "  \x1b[33m⚡ {d} async\x1b[0m", .{snap.active_tasks}) catch "";
        try out.appendSlice(gpa, ts);
    }
    try out.appendSlice(gpa, "\x1b[K\r\n");

    // Config & notice line
    try out.appendSlice(gpa, "\x1b[36m│\x1b[0m ");
    var cbuf: [160]u8 = undefined;
    const cfg_str = std.mem.print(
        &cbuf,
        "voice:\x1b[1m{s}\x1b[0m · {d:.1}x · thinking:\x1b[1m{s}\x1b[0m · lang:{s}",
        .{ snap.voice_name, snap.speed, snap.thinking, snap.lang },
    ) catch "";
    try out.appendSlice(gpa, cfg_str);
    if (snap.screen_vision) {
        try out.appendSlice(gpa, " · \x1b[1;36m👁 screen:on\x1b[0m");
    } else {
        try out.appendSlice(gpa, " · \x1b[2mscreen:off\x1b[0m");
    }
    if (snap.hands_free) {
        if (snap.mic_muted) {
            try out.appendSlice(gpa, " · \x1b[1;31m🔇 muted\x1b[0m");
        } else {
            try out.appendSlice(gpa, " · \x1b[1;32m🎙 auto:on\x1b[0m");
        }
    } else {
        try out.appendSlice(gpa, " · \x1b[2mauto:off\x1b[0m");
    }
    if (snap.jev_status.len > 0) {
        try out.appendSlice(gpa, " · \x1b[36mjev:\x1b[0m ");
        try out.appendSlice(gpa, snap.jev_status);
    }
    if (snap.notice.len > 0) {
        try out.appendSlice(gpa, "  \x1b[33m");
        try out.appendSlice(gpa, snap.notice);
        try out.appendSlice(gpa, "\x1b[0m");
    }
    try out.appendSlice(gpa, "\x1b[K\r\n");

    try out.appendSlice(gpa, "\x1b[36m╰");
    const bar_n = @min(inner_w + 2, 120);
    for (0..bar_n) |_| try out.appendSlice(gpa, "─");
    try out.appendSlice(gpa, "\x1b[0m\x1b[K\r\n");

    // ---- Transcript viewport --------------------------------------------------
    const header_lines: usize = 4;
    const footer_lines: usize = 2;
    const body_rows: usize = if (rows > header_lines + footer_lines) rows - header_lines - footer_lines else 4;

    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }

    for (snap.items) |item| {
        switch (item.role) {
            .user => {
                var hline: std.ArrayList(u8) = .empty;
                errdefer hline.deinit(gpa);
                if (item.voice_ms > 0) {
                    const sec = @as(f64, @floatFromInt(item.voice_ms)) / 1000.0;
                    const eye = if (item.has_screen) " 👁" else "";
                    if (item.mood_len > 0 and item.mood_active) {
                        try hline.print(gpa, "\x1b[1;34myou\x1b[0m \x1b[2m(voice {d:.1}s{s} · \x1b[1;33m{s} {d}%\x1b[0;2m)\x1b[0m", .{ sec, eye, item.mood_buf[0..item.mood_len], item.mood_pct });
                    } else {
                        try hline.print(gpa, "\x1b[1;34myou\x1b[0m \x1b[2m(voice {d:.1}s{s})\x1b[0m", .{ sec, eye });
                    }
                } else if (item.has_screen) {
                    try hline.appendSlice(gpa, "\x1b[1;34myou\x1b[0m \x1b[2m(👁)\x1b[0m");
                } else {
                    try hline.appendSlice(gpa, "\x1b[1;34myou\x1b[0m");
                }
                try lines.append(gpa, try hline.toOwnedSlice(gpa));

                try appendWrappedStyled(gpa, &lines, item.text.items, inner_w, "  ", "", "");
                if (item.stt_ms) |ms| {
                    if (item.mood_len > 0) {
                        try lines.append(gpa, try gpa.print("  \x1b[2mstt {d} ms · mood:{s} ({d}%)\x1b[0m", .{ ms, item.mood_buf[0..item.mood_len], item.mood_pct }));
                    } else {
                        try lines.append(gpa, try gpa.print("  \x1b[2mstt {d} ms\x1b[0m", .{ms}));
                    }
                }
                try lines.append(gpa, try gpa.dupe(u8, ""));
            },
            .assistant => {
                try lines.append(gpa, try gpa.dupe(u8, "\x1b[1;32mtau\x1b[0m"));
                if (item.thoughts.items.len > 0) {
                    try lines.append(gpa, try gpa.print("  \x1b[2mthoughts · {d} bytes\x1b[0m", .{item.thoughts.items.len}));
                    if (snap.show_thoughts) {
                        try appendWrappedStyled(gpa, &lines, item.thoughts.items, inner_w, "  ", "\x1b[2;3m", "\x1b[0m");
                    }
                }
                if (item.tools_note.items.len > 0) {
                    try appendWrappedStyled(gpa, &lines, item.tools_note.items, inner_w, "  ", "\x1b[33m", "\x1b[0m");
                }
                if (item.cut_bytes) |cut| {
                    const safe_cut = @min(cut, item.text.items.len);
                    var combined: std.ArrayList(u8) = .empty;
                    defer combined.deinit(gpa);
                    try combined.appendSlice(gpa, item.text.items[0..safe_cut]);
                    try combined.appendSlice(gpa, " \x1b[1;33m✂\x1b[0m\x1b[2;9m");
                    try combined.appendSlice(gpa, item.text.items[safe_cut..]);
                    try combined.appendSlice(gpa, "\x1b[0m");
                    // Emit cut line directly wrapped on raw pieces for visual clarity.
                    try appendWrappedStyled(gpa, &lines, combined.items, inner_w + 24, "  ", "", "");
                } else if (item.text.items.len > 0) {
                    try appendWrappedStyled(gpa, &lines, item.text.items, inner_w, "  ", "", "");
                }
                if (item.ttft_ms != null or item.ttfa_ms != null) {
                    var tline: std.ArrayList(u8) = .empty;
                    errdefer tline.deinit(gpa);
                    try tline.appendSlice(gpa, "  \x1b[2m");
                    if (item.ttft_ms) |ttft| try tline.print(gpa, "ttft {d} ms", .{ttft});
                    if (item.ttft_ms != null and item.ttfa_ms != null) try tline.appendSlice(gpa, " · ");
                    if (item.ttfa_ms) |ttfa| try tline.print(gpa, "ttfa {d} ms", .{ttfa});
                    try tline.appendSlice(gpa, "\x1b[0m");
                    try lines.append(gpa, try tline.toOwnedSlice(gpa));
                }
                try lines.append(gpa, try gpa.dupe(u8, ""));
            },
            .system => {
                try appendWrappedStyled(gpa, &lines, item.text.items, inner_w, "  ", "\x1b[33m", "\x1b[0m");
                try lines.append(gpa, try gpa.dupe(u8, ""));
            },
        }
    }

    const total_lines = lines.items.len;
    const max_scroll = if (total_lines > body_rows) total_lines - body_rows else 0;
    const clamped_scroll = @min(snap.scroll_offset, max_scroll);
    const start_line = max_scroll - clamped_scroll;
    const end_line = @min(total_lines, start_line + body_rows);

    var rendered_rows: usize = 0;
    for (lines.items[start_line..end_line]) |line| {
        try out.appendSlice(gpa, line);
        try out.appendSlice(gpa, "\x1b[K\r\n");
        rendered_rows += 1;
    }
    while (rendered_rows < body_rows) : (rendered_rows += 1) {
        try out.appendSlice(gpa, "\x1b[K\r\n");
    }

    // ---- Footer (2 lines) -----------------------------------------------------
    try out.appendSlice(gpa, "\x1b[2m");
    for (0..@min(cols, 120)) |_| try out.appendSlice(gpa, "─");
    try out.appendSlice(gpa, "\x1b[0m\x1b[K\r\n");
    if (snap.hands_free) {
        try out.appendSlice(
            gpa,
            "\x1b[2m[SPACE] mute/unmute  [m] ptt  [s] screen  [r] think  [-/+] speed  [v] voice  [h] thoughts  [p] replay  [x] clear  [q] quit\x1b[0m\x1b[K",
        );
    } else {
        try out.appendSlice(
            gpa,
            "\x1b[2m[SPACE] talk  [m] hands-free  [s] screen  [r] think  [-/+] speed  [v] voice  [h] thoughts  [p] replay  [x] clear  [q] quit\x1b[0m\x1b[K",
        );
    }

    writeStdoutAll(out.items);
}

fn appendVuBar(gpa: Allocator, out: *std.ArrayList(u8), vu_milli: u32) Allocator.Error!void {
    const width: u32 = 16;
    const filled: u32 = @min(width, (vu_milli * width + 500) / 1000);
    try out.appendSlice(gpa, "\x1b[32m");
    for (0..width) |i| {
        if (i == 11) try out.appendSlice(gpa, "\x1b[33m");
        if (i == 14) try out.appendSlice(gpa, "\x1b[31m");
        try out.appendSlice(gpa, if (i < filled) "█" else "░");
    }
    try out.appendSlice(gpa, "\x1b[0m");
}

fn appendWrappedStyled(
    gpa: Allocator,
    lines: *std.ArrayList([]u8),
    text: []const u8,
    max_w: usize,
    indent: []const u8,
    prefix: []const u8,
    suffix: []const u8,
) Allocator.Error!void {
    const width = @max(max_w, 16);
    var para_it = std.mem.splitScalar(u8, text, '\n');
    while (para_it.next()) |para| {
        if (para.len == 0) {
            try lines.append(gpa, try gpa.dupe(u8, ""));
            continue;
        }
        var cur: std.ArrayList(u8) = .empty;
        errdefer cur.deinit(gpa);
        try cur.appendSlice(gpa, indent);
        try cur.appendSlice(gpa, prefix);
        var cur_w: usize = 0;

        var word_it = std.mem.tokenizeScalar(u8, para, ' ');
        while (word_it.next()) |word| {
            const w_len = visibleByteEstimate(word);
            if (cur_w > 0 and cur_w + 1 + w_len > width) {
                try cur.appendSlice(gpa, suffix);
                try lines.append(gpa, try cur.toOwnedSlice(gpa));
                try cur.appendSlice(gpa, indent);
                try cur.appendSlice(gpa, prefix);
                cur_w = 0;
            }
            if (cur_w > 0) {
                try cur.append(gpa, ' ');
                cur_w += 1;
            }
            try cur.appendSlice(gpa, word);
            cur_w += w_len;
        }
        try cur.appendSlice(gpa, suffix);
        try lines.append(gpa, try cur.toOwnedSlice(gpa));
    }
}

/// Estimates visible column width of UTF-8 text (skipping ANSI escapes and counting codepoints).
fn visibleByteEstimate(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and s[i] != 'm') : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        if ((s[i] & 0xC0) != 0x80) count += 1;
        i += 1;
    }
    return count;
}

fn writeStdoutAll(bytes: []const u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = std.posix.system.write(1, bytes.ptr + off, bytes.len - off);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) break;
            off += @intCast(rc);
        }
    }
}

test "decodeInput parses Kitty press/repeat/release and legacy ASCII" {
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
