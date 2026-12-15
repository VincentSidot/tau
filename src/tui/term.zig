//! Portable raw-mode terminal guard, `IOCGWINSZ` sizing, `stdout` writer, and
//! generic Kitty keyboard + legacy escape sequence decoder shared across `tau`
//! frontends (pure syscalls on Linux, `std.c` on macOS).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

const log = std.log.scoped(.tui);

/// Event lifecycle type reported by Kitty keyboard protocol (`CSI u`).
pub const KeyEventKind = enum {
    press,
    repeat,
    release,
};

/// Generic terminal key primitive decoupled from frontend-specific keymaps.
pub const Key = union(enum) {
    /// Printable Unicode/ASCII character (including space `' '`).
    char: u21,
    /// `Ctrl+C` interrupt key.
    ctrl_c,
    /// `Enter` / `Return`.
    enter,
    /// `Backspace` / `DEL`.
    backspace,
    /// Standalone `Escape`.
    escape,
    /// Up arrow.
    up,
    /// Down arrow.
    down,
    /// Left arrow.
    left,
    /// Right arrow.
    right,
};

/// Result of decoding one raw `stdin` read buffer.
pub const DecodedKey = struct {
    key: ?Key = null,
    kind: KeyEventKind = .press,
    is_kitty: bool = false,
};

/// Terminal viewport dimensions in character cells.
pub const TermSize = struct {
    cols: u16,
    rows: u16,
};

/// RAII raw-mode terminal handle (alt-screen + hidden cursor + Kitty keyboard
/// protocol + TUI-safe log sink activation).
pub const Terminal = struct {
    orig: std.posix.termios,
    active: bool = false,
    kitty_seen: bool = false,

    /// Enters raw mode, alternate screen, TUI-safe log redirection, and Kitty
    /// keyboard protocol (`CSI > 11 u`).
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

        protocol.logging.enterTuiMode(null);
        // Alt-screen + hide cursor + Kitty keyboard protocol (disambiguate + event types + all keys).
        writeStdoutAll("\x1b[?1049h\x1b[?25l\x1b[>11u");
        return .{ .orig = orig, .active = true };
    }

    /// Restores Kitty keyboard stack, cursor, primary screen, terminal attributes,
    /// and `stderr` log sink.
    pub fn deinit(self: *Terminal) void {
        if (!self.active) return;
        self.active = false;
        writeStdoutAll("\x1b[<u\x1b[?25h\x1b[?1049l");
        std.posix.tcsetattr(0, .NOW, self.orig) catch |err| {
            log.warn("failed to restore terminal settings: {t}", .{err});
        };
        protocol.logging.leaveTuiMode();
    }

    /// Polls `stdin` for up to `timeout_ms` and decodes the next `DecodedKey` if any.
    pub fn pollKey(self: *Terminal, timeout_ms: i32) ?DecodedKey {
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
        const parsed = decodeKey(buf[0..n]);
        if (parsed.is_kitty) self.kitty_seen = true;
        return parsed;
    }
};

/// Decodes a raw `stdin` slice (Kitty CSI-u or legacy terminal bytes) into a generic `DecodedKey`.
pub fn decodeKey(bytes: []const u8) DecodedKey {
    if (bytes.len == 0) return .{};

    // Escape sequence: Kitty CSI-u (`\x1b[...u`) or arrow keys (`\x1b[A/B/C/D`).
    if (bytes[0] == 0x1b) {
        if (bytes.len == 1) return .{ .key = .escape };
        if (bytes.len >= 3 and bytes[1] == '[') {
            switch (bytes[2]) {
                'A' => return .{ .key = .up },
                'B' => return .{ .key = .down },
                'C' => return .{ .key = .right },
                'D' => return .{ .key = .left },
                else => {},
            }
            if (std.mem.findScalarPos(u8, bytes, 2, 'u')) |u_idx| {
                return decodeKittyCsiU(bytes[2..u_idx]);
            }
        }
        return .{};
    }

    return switch (bytes[0]) {
        0x03 => .{ .key = .ctrl_c },
        '\r', '\n' => .{ .key = .enter },
        0x7f, 0x08 => .{ .key = .backspace },
        0x20...0x7e => |ch| .{ .key = .{ .char = ch } },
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

    const kind: KeyEventKind = switch (ev_type) {
        1 => .press,
        2 => .repeat,
        3 => .release,
        else => .press,
    };

    const ctrl_held = mods > 1 and (((mods - 1) & 4) != 0);
    if (ctrl_held and (code == 'c' or code == 'C')) {
        return .{ .key = .ctrl_c, .kind = kind, .is_kitty = true };
    }

    const key: ?Key = switch (code) {
        13 => .enter,
        27 => .escape,
        127, 8 => .backspace,
        0x20...0x7e, 0x80...0x10ffff => .{ .char = @intCast(code) },
        else => null,
    };
    return .{ .key = key, .kind = kind, .is_kitty = true };
}

/// Queries current terminal dimensions (`cols`, `rows`), falling back to `80x24`.
pub fn terminalSize() TermSize {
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

/// Writes all bytes to `stdout` (`fd 1`), retrying on `EINTR`.
pub fn writeStdoutAll(bytes: []const u8) void {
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

test "decodeKey parses Kitty press/repeat/release, Ctrl-C, arrows & legacy ASCII" {
    const p = decodeKey("\x1b[32u");
    try std.testing.expect(p.is_kitty);
    try std.testing.expectEqual(KeyEventKind.press, p.kind);
    try std.testing.expectEqual(Key{ .char = ' ' }, p.key.?);

    const rep = decodeKey("\x1b[32;1:2u");
    try std.testing.expect(rep.is_kitty);
    try std.testing.expectEqual(KeyEventKind.repeat, rep.kind);
    try std.testing.expectEqual(Key{ .char = ' ' }, rep.key.?);

    const rel = decodeKey("\x1b[32;1:3u");
    try std.testing.expect(rel.is_kitty);
    try std.testing.expectEqual(KeyEventKind.release, rel.kind);
    try std.testing.expectEqual(Key{ .char = ' ' }, rel.key.?);

    const cc = decodeKey("\x1b[99;5u");
    try std.testing.expect(cc.is_kitty);
    try std.testing.expectEqual(Key.ctrl_c, cc.key.?);

    try std.testing.expectEqual(Key.up, decodeKey("\x1b[A").key.?);
    try std.testing.expectEqual(Key.down, decodeKey("\x1b[B").key.?);
    try std.testing.expectEqual(Key.enter, decodeKey("\r").key.?);
    try std.testing.expectEqual(Key.backspace, decodeKey("\x7f").key.?);
    try std.testing.expectEqual(Key.ctrl_c, decodeKey("\x03").key.?);

    const leg = decodeKey(" ");
    try std.testing.expect(!leg.is_kitty);
    try std.testing.expectEqual(Key{ .char = ' ' }, leg.key.?);
}
