//! Portable `std.Io`-native raw-mode terminal backend (`VMIN=1`, `SIGWINCH`
//! self-pipe, `TermCaps` Kitty graphics/keyboard probe, `IOCGWINSZ` pixel
//! geometry, and `OSC 52` clipboard).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const style = @import("style.zig");
const input = @import("input.zig");
const graphics = @import("graphics.zig");
const guard = @import("guard.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.tui);

/// Terminal viewport dimensions in character cells and pixels.
pub const TermGeometry = struct {
    cols: u16,
    rows: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,

    /// Derives exact cell pixel dimensions (falling back to 8x16 when unreported).
    pub fn cellMetrics(self: TermGeometry) graphics.CellMetrics {
        return graphics.CellMetrics.fromWinsize(self.cols, self.rows, self.xpixel, self.ypixel);
    }
};

/// Detected terminal capabilities driving color degradation and protocol usage.
pub const TermCaps = struct {
    color_depth: style.ColorDepth = .truecolor,
    kitty_keyboard: bool = false,
    kitty_graphics: bool = false,
    sync_output: bool = true,
    mouse_sgr: bool = false,
    bracketed_paste: bool = true,
    focus_events: bool = true,
    cell_metrics: graphics.CellMetrics = .{},
    /// Background the terminal had when we entered (`OSC 11`), `null` when it does not say.
    ground: ?[3]u8 = null,

    /// `true` when the terminal reported a light background.
    pub fn isLight(self: TermCaps) bool {
        const g = self.ground orelse return false;
        return @as(u32, g[0]) * 299 + @as(u32, g[1]) * 587 + @as(u32, g[2]) * 114 > 128 * 1000;
    }
};

/// What the environment says about the terminal, read once at start-up.
pub const TermEnv = struct {
    colorterm: ?[]const u8 = null,
    term_name: ?[]const u8 = null,
    no_color: bool = false,
    /// The terminal is on the other side of an SSH link: fewer bytes, no sound.
    remote: bool = false,
    /// Raw `TAU_MOTION` value (`off`, `small`, `all`), see `cli/chat_motion.zig`.
    motion: ?[]const u8 = null,
    /// Raw `TAU_SOUND` value (`off`, `on`).
    sound: ?[]const u8 = null,

    /// Reads the variables that matter from `map` (slices borrow from it).
    pub fn fromMap(map: *const std.process.Environ.Map) TermEnv {
        const nc = map.get("NO_COLOR");
        return .{
            .colorterm = map.get("COLORTERM"),
            .term_name = map.get("TERM"),
            .no_color = nc != null and nc.?.len > 0,
            .remote = map.get("SSH_CONNECTION") != null or map.get("SSH_TTY") != null,
            .motion = map.get("TAU_MOTION"),
            .sound = map.get("TAU_SOUND"),
        };
    }
};

/// Configuration passed to `RawTerminal.enter`.
pub const EnterOptions = struct {
    alt_screen: bool = true,
    enable_mouse: bool = true,
    enable_paste: bool = true,
    enable_focus: bool = true,
    enable_kitty_keyboard: bool = true,
    probe_kitty_graphics: bool = true,
    color_depth_override: ?style.ColorDepth = null,
    no_color: bool = false,
    colorterm: ?[]const u8 = null,
    term_name: ?[]const u8 = null,
    /// The terminal answers from far away: wait longer for its replies.
    remote: bool = false,
    /// Our own background for a dark and a light terminal (`OSC 11`), given back on exit.
    /// Left alone when `null`, without 256 colors, or when the terminal does not answer.
    ground_dark: ?[3]u8 = null,
    ground_light: ?[3]u8 = null,
    /// Color of the block cursor over our own background, given back with it.
    cursor_dark: [3]u8 = .{ 0xF5, 0xF5, 0xF0 },
    cursor_light: [3]u8 = .{ 0x05, 0x05, 0x05 },
    /// What the terminal answered the first time: it is not asked again.
    known: ?TermCaps = null,

    /// Fills the color and distance fields from `env`.
    pub fn withEnv(self: EnterOptions, env: TermEnv) EnterOptions {
        var out = self;
        out.colorterm = env.colorterm;
        out.term_name = env.term_name;
        out.no_color = env.no_color;
        out.remote = env.remote;
        return out;
    }
};

/// Errors returned when entering raw terminal mode.
pub const EnterError = error{
    NotATty,
    PipeFailed,
} || std.Io.Cancelable;

/// Async-signal-safe `SIGWINCH` self-pipe write fd (`-1` when inactive).
const sigwinch_pipe = struct {
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static atomic
    var write_fd = std.atomic.Value(i32).init(-1);

    fn handleSigwinch(_: std.posix.SIG) callconv(.c) void {
        const fd = write_fd.load(.acquire);
        if (fd < 0) return;
        const byte = [_]u8{1};
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            _ = std.posix.system.write(fd, &byte, 1);
        }
    }
};

/// `std.Io`-native RAII raw-mode terminal handle (`VMIN=1, VTIME=0`) suitable
/// for both `std.Io.Threaded` and `std.Io.Evented` (`io_uring` / `Dispatch`).
pub const RawTerminal = struct {
    orig: std.posix.termios,
    active: bool = false,
    opts: EnterOptions,
    caps: TermCaps,
    stdin_file: std.Io.File,
    stdout_file: std.Io.File,
    /// Read end of the `SIGWINCH` self-pipe (read via `std.Io.File.readStreaming`).
    resize_rd: ?std.Io.File = null,
    resize_wr_fd: i32 = -1,
    /// `true` once our own background replaced the terminal's.
    ground_set: bool = false,
    ground: ?[3]u8 = null,

    /// Enters raw mode (`VMIN=1`), sets up the `SIGWINCH` self-pipe, detects
    /// terminal capabilities (including optional Kitty Graphics probe), and
    /// switches into the requested terminal modes.
    pub fn enter(io: std.Io, opts: EnterOptions) EnterError!RawTerminal {
        const stdin_f = std.Io.File.stdin();
        const stdout_f = std.Io.File.stdout();
        if (!(try stdin_f.isTty(io))) return error.NotATty;

        const orig = std.posix.tcgetattr(0) catch return error.NotATty;
        var raw = orig;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        // Blocking 1-byte read so `std.Io` (`Threaded` or `Evented`/`io_uring`)
        // suspends cleanly with 0% CPU and cancels cleanly via `Group.cancel`.
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        std.posix.tcsetattr(0, .NOW, raw) catch return error.NotATty;

        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        protocol.logging.enterTuiMode(null);

        const geom = queryGeometry(io, stdout_f);
        var caps: TermCaps = .{
            .color_depth = opts.color_depth_override orelse detectColorDepth(opts.no_color, opts.colorterm, opts.term_name),
            .mouse_sgr = opts.enable_mouse,
            .bracketed_paste = opts.enable_paste,
            .focus_events = opts.enable_focus,
            .cell_metrics = geom.cellMetrics(),
        };

        var seq_buf: [256]u8 = undefined;
        var pos: usize = 0;
        if (opts.alt_screen) pushSeq(&seq_buf, &pos, "\x1b[?1049h");
        pushSeq(&seq_buf, &pos, "\x1b[?25l");
        // Kitty Keyboard Protocol flags `31 = 1|2|4|8|16`:
        // disambiguate + event types + alternate/shifted keys + all keys + associated text
        // (essential for non-US layouts like AZERTY `Shift+:` -> `/` and `AltGr` symbols).
        if (opts.enable_kitty_keyboard) pushSeq(&seq_buf, &pos, "\x1b[>31u");
        if (opts.enable_paste) pushSeq(&seq_buf, &pos, "\x1b[?2004h");
        if (opts.enable_focus) pushSeq(&seq_buf, &pos, "\x1b[?1004h");
        if (opts.enable_mouse) pushSeq(&seq_buf, &pos, "\x1b[?1000h\x1b[?1003h\x1b[?1006h");
        stdout_f.writeStreamingAll(io, seq_buf[0..pos]) catch |err| {
            log.warn("failed to write terminal enter sequences: {t}", .{err});
        };

        if (opts.known) |k| {
            caps.kitty_graphics = k.kitty_graphics;
            caps.ground = k.ground;
        } else probeTerminal(io, stdin_f, stdout_f, opts, &caps);

        // Everything this program changed is now known: from here on a kill, a crash or a
        // panic gives the terminal back as well (`guard.zig`).
        var leave_buf: [256]u8 = undefined;
        // tmux may not know the ground it is on, yet it can hold one of ours.
        const has_ground = caps.ground != null or isMultiplexer(opts.term_name);
        const wants_ground = has_ground and (caps.color_depth == .truecolor or caps.color_depth == .ansi256);
        const ours: ?[3]u8 = if (!wants_ground) null else if (caps.isLight()) opts.ground_light else opts.ground_dark;
        guard.arm(leaveSequence(&leave_buf, opts, caps, ours != null), orig);
        if (ours) |g| {
            var gbuf: [32]u8 = undefined;
            var cbuf: [48]u8 = undefined;
            for ([_][]const u8{ groundSequence(&gbuf, g), cursorSequence(&cbuf, if (caps.isLight()) opts.cursor_light else opts.cursor_dark) }) |seq| {
                stdout_f.writeStreamingAll(io, seq) catch |err| {
                    log.warn("failed to set the terminal background: {t}", .{err});
                };
            }
        }

        const pipe_fds = setupSigwinchPipe();

        return .{
            .orig = orig,
            .active = true,
            .opts = opts,
            .caps = caps,
            .stdin_file = stdin_f,
            .stdout_file = stdout_f,
            .resize_rd = pipe_fds.rd,
            .resize_wr_fd = pipe_fds.wr_fd,
            .ground_set = ours != null,
            .ground = ours,
        };
    }

    /// Queries the current terminal geometry (`cols`, `rows`, `xpixel`, `ypixel`).
    pub fn geometry(self: *const RawTerminal, io: std.Io) TermGeometry {
        return queryGeometry(io, self.stdout_file);
    }

    /// Enters again after `deinit`, once another program had the terminal. It may have left it in
    /// any state: ours is found again first.
    pub fn takeBack(self: *RawTerminal, io: std.Io) EnterError!void {
        std.posix.tcsetattr(0, .NOW, self.orig) catch |err| log.warn("failed to restore terminal settings: {t}", .{err});
        var opts = self.opts;
        opts.known = self.caps;
        self.* = try enter(io, opts);
    }

    /// Restores all terminal modes, deletes Kitty graphics, closes the `SIGWINCH`
    /// pipe, restores `termios`, and re-enables `stderr` logging.
    pub fn deinit(self: *RawTerminal, io: std.Io) void {
        if (!self.active) return;
        self.active = false;

        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        teardownSigwinchPipe(io, &self.resize_rd, &self.resize_wr_fd);

        guard.disarm();
        var seq_buf: [256]u8 = undefined;
        self.stdout_file.writeStreamingAll(io, leaveSequence(&seq_buf, self.opts, self.caps, self.ground_set)) catch |err| {
            log.warn("failed to write terminal leave sequences: {t}", .{err});
        };

        std.posix.tcsetattr(0, .NOW, self.orig) catch |err| {
            log.warn("failed to restore terminal settings: {t}", .{err});
        };
        protocol.logging.leaveTuiMode();
    }
};

/// Queries terminal cell & pixel geometry via `std.Io` `device_io_control` (`IOCGWINSZ`),
/// falling back safely to `80x24`.
pub fn queryGeometry(io: std.Io, stdout_file: std.Io.File) TermGeometry {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        const res = io.operate(.{ .device_io_control = .{
            .file = stdout_file,
            .code = std.posix.T.IOCGWINSZ,
            .arg = &ws,
        } }) catch return .{ .cols = 80, .rows = 24 };
        if (res.device_io_control == 0 and ws.col >= 20 and ws.row >= 8) {
            return .{
                .cols = ws.col,
                .rows = ws.row,
                .xpixel = ws.xpixel,
                .ypixel = ws.ypixel,
            };
        }
    }
    return .{ .cols = 80, .rows = 24 };
}

/// Copies `text` to the system clipboard via `OSC 52` (`\x1b]52;c;<base64>\x07`).
pub fn copyToClipboardOsc52(
    gpa: Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    text: []const u8,
) (Allocator.Error || std.Io.File.Writer.Error)!void {
    const enc_len = std.base64.standard.Encoder.calcSize(text.len);
    const total = "\x1b]52;c;".len + enc_len + 1;
    const buf = try gpa.alloc(u8, total);
    defer gpa.free(buf);
    @memcpy(buf[0..7], "\x1b]52;c;");
    _ = std.base64.standard.Encoder.encode(buf[7 .. 7 + enc_len], text);
    buf[7 + enc_len] = 0x07;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    try stdout_file.writeStreamingAll(io, buf);
}

/// Detects terminal `ColorDepth` from `NO_COLOR`, `COLORTERM`, and `TERM`.
pub fn detectColorDepth(no_color: bool, colorterm: ?[]const u8, term_name: ?[]const u8) style.ColorDepth {
    if (no_color) return .none;
    if (colorterm) |ct| {
        if (std.mem.find(u8, ct, "truecolor") != null or std.mem.find(u8, ct, "24bit") != null) {
            return .truecolor;
        }
    }
    if (term_name) |t| {
        if (std.mem.eql(u8, t, "dumb")) return .none;
        if (std.mem.find(u8, t, "direct") != null or
            std.mem.find(u8, t, "kitty") != null or
            std.mem.find(u8, t, "ghostty") != null or
            std.mem.find(u8, t, "wezterm") != null)
        {
            return .truecolor;
        }
        if (std.mem.find(u8, t, "256color") != null) return .ansi256;
    }
    return .ansi16;
}

/// Bytes that undo everything `RawTerminal.enter` switched on.
fn leaveSequence(buf: *[256]u8, opts: EnterOptions, caps: TermCaps, ground_set: bool) []const u8 {
    var pos: usize = 0;
    if (caps.sync_output) pushSeq(buf, &pos, "\x1b[?2026l");
    if (caps.kitty_graphics) pushSeq(buf, &pos, "\x1b_Ga=d,d=A,q=2\x1b\\");
    if (ground_set) pushSeq(buf, &pos, "\x1b]111\x07\x1b]112\x07\x1b[0 q");
    if (opts.enable_mouse) pushSeq(buf, &pos, "\x1b[?1006l\x1b[?1003l\x1b[?1000l");
    if (opts.enable_focus) pushSeq(buf, &pos, "\x1b[?1004l");
    if (opts.enable_paste) pushSeq(buf, &pos, "\x1b[?2004l");
    if (opts.enable_kitty_keyboard) pushSeq(buf, &pos, "\x1b[<u");
    pushSeq(buf, &pos, "\x1b[0m\x1b[?25h");
    if (opts.alt_screen) pushSeq(buf, &pos, "\x1b[?1049l");
    return buf[0..pos];
}

/// `OSC 11` sequence setting the terminal background to `g`.
pub fn groundSequence(buf: *[32]u8, g: [3]u8) []const u8 {
    return std.mem.print(buf, "\x1b]11;#{x:0>2}{x:0>2}{x:0>2}\x07", .{ g[0], g[1], g[2] }) catch "";
}

/// `OSC 12` and `DECSCUSR` sequence: a still block cursor of color `c`.
fn cursorSequence(buf: *[48]u8, c: [3]u8) []const u8 {
    return std.mem.print(buf, "\x1b]12;#{x:0>2}{x:0>2}{x:0>2}\x07\x1b[2 q", .{ c[0], c[1], c[2] }) catch "";
}

fn pushSeq(buf: *[256]u8, pos: *usize, seq: []const u8) void {
    const avail = buf.len - pos.*;
    const n = @min(avail, seq.len);
    @memcpy(buf[pos.* .. pos.* + n], seq[0..n]);
    pos.* += n;
}

/// Whether `TERM` is the one tmux or screen gives to the programs it holds.
fn isMultiplexer(term_name: ?[]const u8) bool {
    const t = term_name orelse return false;
    return std.mem.startsWith(u8, t, "tmux") or std.mem.startsWith(u8, t, "screen");
}

/// Asks the terminal for its background and for Kitty graphics, then for `DA1`, which every
/// terminal answers: the reply to the last question ends the wait.
fn probeTerminal(io: std.Io, stdin_file: std.Io.File, stdout_file: std.Io.File, opts: EnterOptions, caps: *TermCaps) void {
    const ask_ground = opts.ground_dark != null or opts.ground_light != null;
    // tmux shows no picture, and would take the question for the name of its window.
    const ask_pictures = opts.probe_kitty_graphics and !isMultiplexer(opts.term_name);
    if (!ask_ground and !ask_pictures) return;
    const query_id: u32 = 31;
    if (ask_ground) stdout_file.writeStreamingAll(io, "\x1b]11;?\x07") catch return;
    if (ask_pictures) stdout_file.writeStreamingAll(io, "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\") catch return;
    stdout_file.writeStreamingAll(io, "\x1b[c") catch return;

    var parser: input.Parser = .{};
    var buf: [128]u8 = undefined;
    const wait_ms: i64 = if (opts.remote) 400 else 100;
    const deadline: std.Io.Timeout = .{
        .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake }),
    };

    while (true) {
        const op_res = io.operateTimeout(.{ .file_read_streaming = .{
            .file = stdin_file,
            .data = &.{&buf},
        } }, deadline) catch return;
        const n = op_res.file_read_streaming catch return;
        if (n == 0) return;

        var it = parser.feed(buf[0..n]);
        while (it.next()) |ev| {
            switch (ev) {
                .kitty_graphics_ok => |id| {
                    if (id == query_id) caps.kitty_graphics = true;
                },
                .ground_color => |g| caps.ground = g,
                .da1_response => return,
                else => {},
            }
        }
    }
}

fn setupSigwinchPipe() struct { rd: ?std.Io.File, wr_fd: i32 } {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) {
        return .{ .rd = null, .wr_fd = -1 };
    }
    var fds: [2]std.posix.fd_t = undefined;
    const rc = if (comptime builtin.os.tag == .linux)
        std.os.linux.pipe2(&fds, .{ .CLOEXEC = true })
    else
        std.c.pipe(&fds);
    if (std.posix.errno(rc) != .SUCCESS) return .{ .rd = null, .wr_fd = -1 };

    // Make write end non-blocking so the signal handler can never block.
    const fl_rc = std.posix.system.fcntl(fds[1], std.posix.F.GETFL, @as(usize, 0));
    if (std.posix.errno(fl_rc) == .SUCCESS) {
        var o: std.posix.O = @bitCast(@as(u32, @intCast(fl_rc)));
        o.NONBLOCK = true;
        _ = std.posix.system.fcntl(fds[1], std.posix.F.SETFL, @as(usize, @as(u32, @bitCast(o))));
    }

    sigwinch_pipe.write_fd.store(fds[1], .release);
    const act = std.posix.Sigaction{
        .handler = .{ .handler = sigwinch_pipe.handleSigwinch },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(std.posix.SIG.WINCH, &act, null);

    return .{
        .rd = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
        .wr_fd = fds[1],
    };
}

fn teardownSigwinchPipe(io: std.Io, rd: *?std.Io.File, wr_fd: *i32) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const dfl = std.posix.Sigaction{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.WINCH, &dfl, null);
    }
    sigwinch_pipe.write_fd.store(-1, .release);
    if (rd.*) |f| {
        f.close(io);
        rd.* = null;
    }
    if (wr_fd.* >= 0) {
        const wf: std.Io.File = .{ .handle = wr_fd.*, .flags = .{ .nonblocking = true } };
        wf.close(io);
        wr_fd.* = -1;
    }
}

// ---- Unit tests ------------------------------------------------------------

test "detectColorDepth respects NO_COLOR, COLORTERM, and TERM" {
    try std.testing.expectEqual(style.ColorDepth.none, detectColorDepth(true, "truecolor", "xterm-256color"));
    try std.testing.expectEqual(style.ColorDepth.truecolor, detectColorDepth(false, "truecolor", "xterm"));
    try std.testing.expectEqual(style.ColorDepth.truecolor, detectColorDepth(false, null, "xterm-kitty"));
    try std.testing.expectEqual(style.ColorDepth.ansi256, detectColorDepth(false, null, "xterm-256color"));
    try std.testing.expectEqual(style.ColorDepth.ansi16, detectColorDepth(false, null, "vt100"));
    try std.testing.expectEqual(style.ColorDepth.none, detectColorDepth(false, null, "dumb"));
}

test "TermCaps.isLight follows the reported ground" {
    try std.testing.expect(!(TermCaps{}).isLight());
    try std.testing.expect(!(TermCaps{ .ground = .{ 0x10, 0x10, 0x10 } }).isLight());
    try std.testing.expect((TermCaps{ .ground = .{ 0xEC, 0xEC, 0xE9 } }).isLight());
}

test "leaveSequence gives the ground back only when it was ours" {
    var buf: [256]u8 = undefined;
    const with = leaveSequence(&buf, .{}, .{}, true);
    try std.testing.expect(std.mem.find(u8, with, "\x1b]111\x07\x1b]112\x07\x1b[0 q") != null);
    try std.testing.expect(std.mem.endsWith(u8, with, "\x1b[?25h\x1b[?1049l"));
    const without = leaveSequence(&buf, .{}, .{}, false);
    try std.testing.expect(std.mem.find(u8, without, "\x1b]111\x07") == null);
    var gbuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b]11;#0a0b0c\x07", groundSequence(&gbuf, .{ 0x0A, 0x0B, 0x0C }));
    var cbuf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b]12;#c8ff16\x07\x1b[2 q", cursorSequence(&cbuf, .{ 0xC8, 0xFF, 0x16 }));
}

test "tmux and screen are known by their name" {
    try std.testing.expect(isMultiplexer("tmux-256color"));
    try std.testing.expect(isMultiplexer("screen"));
    try std.testing.expect(!isMultiplexer("xterm-ghostty"));
    try std.testing.expect(!isMultiplexer(null));
}
