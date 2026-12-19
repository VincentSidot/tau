//! Portable `std.Io`-native raw-mode terminal backend (`VMIN=1`, `SIGWINCH`
//! self-pipe, `TermCaps` Kitty graphics/keyboard probe, `IOCGWINSZ` pixel
//! geometry, and `OSC 52` clipboard).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const style = @import("style.zig");
const input = @import("input.zig");
const graphics = @import("graphics.zig");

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

        if (opts.probe_kitty_graphics) {
            caps.kitty_graphics = probeKittyGraphics(io, stdin_f, stdout_f);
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
        };
    }

    /// Queries the current terminal geometry (`cols`, `rows`, `xpixel`, `ypixel`).
    pub fn geometry(self: *const RawTerminal, io: std.Io) TermGeometry {
        return queryGeometry(io, self.stdout_file);
    }

    /// Restores all terminal modes, deletes Kitty graphics, closes the `SIGWINCH`
    /// pipe, restores `termios`, and re-enables `stderr` logging.
    pub fn deinit(self: *RawTerminal, io: std.Io) void {
        if (!self.active) return;
        self.active = false;

        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        teardownSigwinchPipe(io, &self.resize_rd, &self.resize_wr_fd);

        var seq_buf: [256]u8 = undefined;
        var pos: usize = 0;
        if (self.caps.kitty_graphics) pushSeq(&seq_buf, &pos, "\x1b_Ga=d,d=A,q=2\x1b\\");
        if (self.opts.enable_mouse) pushSeq(&seq_buf, &pos, "\x1b[?1006l\x1b[?1003l\x1b[?1000l");
        if (self.opts.enable_focus) pushSeq(&seq_buf, &pos, "\x1b[?1004l");
        if (self.opts.enable_paste) pushSeq(&seq_buf, &pos, "\x1b[?2004l");
        if (self.opts.enable_kitty_keyboard) pushSeq(&seq_buf, &pos, "\x1b[<u");
        pushSeq(&seq_buf, &pos, "\x1b[0m\x1b[?25h");
        if (self.opts.alt_screen) pushSeq(&seq_buf, &pos, "\x1b[?1049l");
        self.stdout_file.writeStreamingAll(io, seq_buf[0..pos]) catch |err| {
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

fn pushSeq(buf: *[256]u8, pos: *usize, seq: []const u8) void {
    const avail = buf.len - pos.*;
    const n = @min(avail, seq.len);
    @memcpy(buf[pos.* .. pos.* + n], seq[0..n]);
    pos.* += n;
}

fn probeKittyGraphics(io: std.Io, stdin_file: std.Io.File, stdout_file: std.Io.File) bool {
    const query_id: u32 = 31;
    const probe = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c";
    stdout_file.writeStreamingAll(io, probe) catch return false;

    var parser: input.Parser = .{};
    var buf: [128]u8 = undefined;
    var supported = false;
    const deadline: std.Io.Timeout = .{
        .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(60), .clock = .awake }),
    };

    while (true) {
        const op_res = io.operateTimeout(.{ .file_read_streaming = .{
            .file = stdin_file,
            .data = &.{&buf},
        } }, deadline) catch break;
        const n = op_res.file_read_streaming catch break;
        if (n == 0) break;

        var it = parser.feed(buf[0..n]);
        while (it.next()) |ev| {
            switch (ev) {
                .kitty_graphics_ok => |id| {
                    if (id == query_id) supported = true;
                },
                .da1_response => return supported,
                else => {},
            }
        }
    }
    return supported;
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
