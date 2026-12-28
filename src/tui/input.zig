//! Zero-allocation incremental VT / Kitty CSI-u / UTF-8 / Bracketed Paste /
//! SGR Mouse / Focus / APC / DA1 input parser for `src/tui/`.

const std = @import("std");

/// Keyboard modifier bitmask (compatible with Kitty CSI-u `mods - 1` layout).
pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _pad: u4 = 0,

    /// No modifiers pressed.
    pub const none: Modifiers = .{};

    /// Bitwise equality comparison.
    pub fn eql(self: Modifiers, other: Modifiers) bool {
        return @as(u8, @bitCast(self)) == @as(u8, @bitCast(other));
    }

    /// Decodes a Kitty/xterm 1-based modifier integer (`mods >= 1`).
    pub fn fromXterm(mods: u32) Modifiers {
        if (mods <= 1) return .none;
        const bits = mods - 1;
        return .{
            .shift = (bits & 1) != 0,
            .alt = (bits & 2) != 0,
            .ctrl = (bits & 4) != 0,
            .super = (bits & 8) != 0,
        };
    }
};

/// Key event lifecycle reported by Kitty keyboard protocol (`CSI u` / `CSI ~`).
pub const KeyEventKind = enum(u2) {
    press,
    repeat,
    release,
};

/// Normalized keyboard key identifier.
pub const KeyCode = union(enum) {
    /// Printable Unicode scalar value (including `' '`).
    char: u21,
    enter,
    tab,
    backspace,
    delete,
    escape,
    insert,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    /// Function keys F1..F12.
    f: u8,

    /// Equality comparison for key codes.
    pub fn eql(self: KeyCode, other: KeyCode) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .char => |c| c == other.char,
            .f => |n| n == other.f,
            else => true,
        };
    }
};

/// Normalized keyboard event.
pub const KeyEvent = struct {
    code: KeyCode,
    mods: Modifiers = .none,
    kind: KeyEventKind = .press,
    is_kitty: bool = false,

    /// Returns `true` if `self` is `Ctrl+C` (press or legacy).
    pub fn isCtrlC(self: KeyEvent) bool {
        return self.mods.ctrl and !self.mods.alt and !self.mods.super and
            self.code == .char and (self.code.char == 'c' or self.code.char == 'C');
    }
};

/// Mouse button or scroll wheel axis.
pub const MouseButton = enum(u4) {
    left,
    middle,
    right,
    none,
    wheel_up,
    wheel_down,
    wheel_left,
    wheel_right,
};

/// Mouse interaction kind.
pub const MouseKind = enum(u3) {
    press,
    release,
    drag,
    move,
    scroll,
};

/// Normalized 0-based SGR mouse event.
pub const MouseEvent = struct {
    kind: MouseKind,
    button: MouseButton,
    col: u16,
    row: u16,
    mods: Modifiers = .none,
};

/// Decoded terminal input event emitted by `Parser`.
pub const InputEvent = union(enum) {
    key: KeyEvent,
    mouse: MouseEvent,
    paste_start,
    /// Borrowed slice into the caller's read chunk (valid until next `feed`).
    paste_chunk: []const u8,
    paste_end,
    focus_gained,
    focus_lost,
    /// Kitty graphics APC reply `;OK` with image ID.
    kitty_graphics_ok: u32,
    /// Kitty graphics APC error reply with image ID.
    kitty_graphics_err: u32,
    /// Primary Device Attributes (`DA1`) sentinel reply used during capability probing.
    da1_response,
    /// `OSC 11` reply: the terminal's own background color as `r, g, b`.
    ground_color: [3]u8,
};

/// Streaming byte-by-byte terminal input parser with zero heap allocations.
///
/// Handles split reads, coalesced multi-event bursts, multi-byte UTF-8, Kitty CSI-u,
/// xterm CSI/SS3 keys, SGR mouse (`\x1b[<...M/m`), bracketed paste (`200~`/`201~`),
/// focus in/out (`\x1b[I`/`\x1b[O`), Kitty Graphics APC replies, and DA1 probes.
pub const Parser = struct {
    state: State = .ground,
    csi_buf: [64]u8 = undefined,
    csi_len: usize = 0,
    /// Shared by APC and OSC string sequences (never open at the same time).
    apc_buf: [128]u8 = undefined,
    apc_len: usize = 0,
    utf8_buf: [4]u8 = undefined,
    utf8_len: u8 = 0,
    utf8_need: u8 = 0,
    paste_esc_buf: [8]u8 = undefined,
    paste_esc_len: u8 = 0,

    const State = enum {
        ground,
        utf8,
        esc,
        csi,
        ss3,
        apc,
        apc_esc,
        osc,
        osc_esc,
        paste,
        paste_esc,
    };

    /// Returns `true` when the parser is waiting on a potential escape continuation
    /// (caller may wait a short timeout before calling `flushPendingEscape`).
    pub fn hasPendingEscape(self: *const Parser) bool {
        return self.state == .esc;
    }

    /// Flushes a standalone `Escape` key if the parser was waiting in `.esc` state.
    pub fn flushPendingEscape(self: *Parser) ?InputEvent {
        if (self.state != .esc) return null;
        self.state = .ground;
        return .{ .key = .{ .code = .escape } };
    }

    /// Creates a zero-allocation iterator that yields every `InputEvent` decoded
    /// from `bytes` while updating `self`'s incremental state.
    pub fn feed(self: *Parser, bytes: []const u8) EventIterator {
        return .{ .parser = self, .bytes = bytes, .pos = 0 };
    }
};

/// Zero-allocation iterator over events parsed from one raw `stdin` chunk.
pub const EventIterator = struct {
    parser: *Parser,
    bytes: []const u8,
    pos: usize,

    /// Advances the parser until the next `InputEvent` is produced or `bytes` is exhausted.
    pub fn next(self: *EventIterator) ?InputEvent {
        const p = self.parser;
        while (self.pos < self.bytes.len) {
            // Fast path inside bracketed paste: emit contiguous chunks up to next 0x1b.
            if (p.state == .paste) {
                const start = self.pos;
                while (self.pos < self.bytes.len and self.bytes[self.pos] != 0x1b) : (self.pos += 1) {}
                if (self.pos > start) {
                    return .{ .paste_chunk = self.bytes[start..self.pos] };
                }
                // Hit 0x1b: start matching `\x1b[201~`.
                p.state = .paste_esc;
                p.paste_esc_buf[0] = 0x1b;
                p.paste_esc_len = 1;
                self.pos += 1;
                continue;
            }

            const b = self.bytes[self.pos];
            self.pos += 1;

            switch (p.state) {
                .ground => {
                    if (decodeGroundByte(p, b)) |ev| return ev;
                },
                .utf8 => {
                    if ((b & 0xC0) != 0x80) {
                        // Broken UTF-8 continuation: reset and reprocess byte in ground.
                        p.state = .ground;
                        p.utf8_len = 0;
                        p.utf8_need = 0;
                        self.pos -= 1;
                        continue;
                    }
                    p.utf8_buf[p.utf8_len] = b;
                    p.utf8_len += 1;
                    if (p.utf8_len == p.utf8_need) {
                        const cp: u21 = switch (p.utf8_len) {
                            2 => std.unicode.utf8Decode2(p.utf8_buf[0..2].*) catch 0xFFFD,
                            3 => std.unicode.utf8Decode3(p.utf8_buf[0..3].*) catch 0xFFFD,
                            4 => std.unicode.utf8Decode4(p.utf8_buf[0..4].*) catch 0xFFFD,
                            else => 0xFFFD,
                        };
                        p.state = .ground;
                        p.utf8_len = 0;
                        p.utf8_need = 0;
                        return .{ .key = .{ .code = .{ .char = cp } } };
                    }
                },
                .esc => {
                    if (b == '[') {
                        p.state = .csi;
                        p.csi_len = 0;
                    } else if (b == 'O') {
                        p.state = .ss3;
                    } else if (b == '_') {
                        p.state = .apc;
                        p.apc_len = 0;
                    } else if (b == ']') {
                        p.state = .osc;
                        p.apc_len = 0;
                    } else if (b == 0x1b) {
                        // Double ESC: emit first ESC and stay in `.esc` for the second.
                        return .{ .key = .{ .code = .escape } };
                    } else {
                        p.state = .ground;
                        if (decodeAltByte(b)) |ev| return ev;
                    }
                },
                .csi => {
                    if (b >= 0x40 and b <= 0x7E) {
                        const params = p.csi_buf[0..p.csi_len];
                        p.state = .ground;
                        p.csi_len = 0;
                        if (decodeCsi(p, params, b)) |ev| return ev;
                    } else if (p.csi_len < p.csi_buf.len) {
                        p.csi_buf[p.csi_len] = b;
                        p.csi_len += 1;
                    } else {
                        // Overlong malformed CSI: abort safely back to ground.
                        p.state = .ground;
                        p.csi_len = 0;
                    }
                },
                .ss3 => {
                    p.state = .ground;
                    if (decodeSs3(b)) |ev| return ev;
                },
                .apc => {
                    if (b == 0x1b) {
                        p.state = .apc_esc;
                    } else if (p.apc_len < p.apc_buf.len) {
                        p.apc_buf[p.apc_len] = b;
                        p.apc_len += 1;
                    }
                },
                .apc_esc => {
                    if (b == '\\') {
                        const body = p.apc_buf[0..p.apc_len];
                        p.state = .ground;
                        p.apc_len = 0;
                        if (decodeApc(body)) |ev| return ev;
                    } else {
                        p.state = .apc;
                        if (p.apc_len < p.apc_buf.len) {
                            p.apc_buf[p.apc_len] = b;
                            p.apc_len += 1;
                        }
                    }
                },
                .osc => {
                    if (b == 0x07) {
                        p.state = .ground;
                        if (decodeOsc(p.apc_buf[0..p.apc_len])) |ev| return ev;
                    } else if (b == 0x1b) {
                        p.state = .osc_esc;
                    } else if (p.apc_len < p.apc_buf.len) {
                        p.apc_buf[p.apc_len] = b;
                        p.apc_len += 1;
                    }
                },
                .osc_esc => {
                    // `ESC \` ends the reply; anything else is a new sequence cutting it short.
                    if (b == '\\') {
                        p.state = .ground;
                        if (decodeOsc(p.apc_buf[0..p.apc_len])) |ev| return ev;
                    } else {
                        p.state = .esc;
                        self.pos -= 1;
                    }
                },
                .paste => unreachable,
                .paste_esc => {
                    const end_seq = "\x1b[201~";
                    if (b == end_seq[p.paste_esc_len]) {
                        p.paste_esc_buf[p.paste_esc_len] = b;
                        p.paste_esc_len += 1;
                        if (p.paste_esc_len == end_seq.len) {
                            p.state = .ground;
                            p.paste_esc_len = 0;
                            return .paste_end;
                        }
                    } else {
                        // Not the paste terminator: emit buffered bytes as literal paste text
                        // and reprocess current byte in `.paste`.
                        const len = p.paste_esc_len;
                        p.paste_esc_len = 0;
                        p.state = .paste;
                        self.pos -= 1;
                        return .{ .paste_chunk = p.paste_esc_buf[0..len] };
                    }
                },
            }
        }
        return null;
    }
};

fn decodeGroundByte(p: *Parser, b: u8) ?InputEvent {
    switch (b) {
        0x1b => {
            p.state = .esc;
            return null;
        },
        '\r', '\n' => return .{ .key = .{ .code = .enter } },
        '\t' => return .{ .key = .{ .code = .tab } },
        0x7f, 0x08 => return .{ .key = .{ .code = .backspace } },
        0x01...0x07, 0x0b...0x0c, 0x0e...0x1a => {
            const letter: u21 = 'a' + (b - 1);
            return .{ .key = .{ .code = .{ .char = letter }, .mods = .{ .ctrl = true } } };
        },
        0x20...0x7e => return .{ .key = .{ .code = .{ .char = b } } },
        0xC0...0xF7 => {
            const need = std.unicode.utf8ByteSequenceLength(b) catch return null;
            p.utf8_buf[0] = b;
            p.utf8_len = 1;
            p.utf8_need = @intCast(need);
            p.state = .utf8;
            return null;
        },
        else => return null,
    }
}

fn decodeAltByte(b: u8) ?InputEvent {
    return switch (b) {
        '\r', '\n' => .{ .key = .{ .code = .enter, .mods = .{ .alt = true } } },
        '\t' => .{ .key = .{ .code = .tab, .mods = .{ .alt = true } } },
        0x7f, 0x08 => .{ .key = .{ .code = .backspace, .mods = .{ .alt = true } } },
        0x20...0x7e => .{ .key = .{ .code = .{ .char = b }, .mods = .{ .alt = true } } },
        else => null,
    };
}

/// Decodes an `OSC 11` color reply (`11;rgb:RRRR/GGGG/BBBB`, 1 to 4 hex digits per channel).
fn decodeOsc(body: []const u8) ?InputEvent {
    const spec = if (std.mem.startsWith(u8, body, "11;rgb:"))
        body["11;rgb:".len..]
    else if (std.mem.startsWith(u8, body, "11;rgba:"))
        body["11;rgba:".len..]
    else
        return null;
    var out: [3]u8 = undefined;
    var it = std.mem.splitScalar(u8, spec, '/');
    for (&out) |*ch| {
        const part = it.next() orelse return null;
        if (part.len == 0 or part.len > 4) return null;
        const v = std.fmt.parseInt(u32, part, 16) catch return null;
        const max: u32 = (@as(u32, 1) << @intCast(part.len * 4)) - 1;
        ch.* = @intCast((v * 255 + max / 2) / max);
    }
    return .{ .ground_color = out };
}

fn decodeSs3(final: u8) ?InputEvent {
    const code: KeyCode = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .{ .f = 1 },
        'Q' => .{ .f = 2 },
        'R' => .{ .f = 3 },
        'S' => .{ .f = 4 },
        else => return null,
    };
    return .{ .key = .{ .code = code } };
}

fn decodeCsi(p: *Parser, params: []const u8, final: u8) ?InputEvent {
    // SGR mouse: `\x1b[<b;x;yM` or `m`.
    if (params.len > 0 and params[0] == '<' and (final == 'M' or final == 'm')) {
        return decodeSgrMouse(params[1..], final == 'm');
    }
    // Primary Device Attributes (DA1) probe sentinel: `\x1b[?...c`.
    if (params.len > 0 and params[0] == '?' and final == 'c') {
        return .da1_response;
    }
    // Focus events.
    if (params.len == 0 and final == 'I') return .focus_gained;
    if (params.len == 0 and final == 'O') return .focus_lost;
    // Shift+Tab (`CSI Z`).
    if (params.len == 0 and final == 'Z') {
        return .{ .key = .{ .code = .tab, .mods = .{ .shift = true } } };
    }
    // Kitty CSI-u (`\x1b[<codepoint>[:...];[<mods>[:<event_type>]]u`).
    if (final == 'u') {
        return decodeKittyCsiU(params);
    }
    // Bracketed paste start (`\x1b[200~`) / end (`\x1b[201~`).
    if (final == '~' and std.mem.eql(u8, params, "200")) {
        p.state = .paste;
        return .paste_start;
    }
    if (final == '~' and std.mem.eql(u8, params, "201")) {
        return .paste_end;
    }

    // Standard / Kitty-extended CSI functional keys (`\x1b[1;<mods>[:<ev>]A`, `\x1b[5;<mods>~`, etc.).
    var semi = std.mem.splitScalar(u8, params, ';');
    const first_part = semi.next() orelse "";
    const second_part = semi.next() orelse "";

    const parsed_mod = parseModsAndKind(second_part);
    const key_num = parseFirstInt(first_part);

    const code: ?KeyCode = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .{ .f = 1 },
        'Q' => .{ .f = 2 },
        'R' => .{ .f = 3 },
        'S' => .{ .f = 4 },
        '~' => switch (key_num) {
            1, 7 => .home,
            2 => .insert,
            3 => .delete,
            4, 8 => .end,
            5 => .page_up,
            6 => .page_down,
            // tmux, screen and rxvt; Kitty for F3 alone.
            11 => .{ .f = 1 },
            12 => .{ .f = 2 },
            13 => .{ .f = 3 },
            14 => .{ .f = 4 },
            15 => .{ .f = 5 },
            17 => .{ .f = 6 },
            18 => .{ .f = 7 },
            19 => .{ .f = 8 },
            20 => .{ .f = 9 },
            21 => .{ .f = 10 },
            23 => .{ .f = 11 },
            24 => .{ .f = 12 },
            else => null,
        },
        else => null,
    };
    const k = code orelse return null;
    return .{ .key = .{
        .code = k,
        .mods = parsed_mod.mods,
        .kind = parsed_mod.kind,
        .is_kitty = parsed_mod.has_event_type,
    } };
}

fn decodeKittyCsiU(params: []const u8) ?InputEvent {
    var semi = std.mem.splitScalar(u8, params, ';');
    const key_part = semi.next() orelse return null;
    const mod_part = semi.next() orelse "";
    const text_part = semi.next() orelse "";

    const key_fields = parseKeySubParams(key_part);
    const cp = key_fields.base;
    if (cp == 0) return null;
    var parsed_mod = parseModsAndKind(mod_part);
    const text_cp = parseFirstInt(text_part);

    // Control, navigation, function, and keypad keys take priority over text_cp.
    const special: ?KeyCode = switch (cp) {
        9 => .tab,
        13, 57414 => .enter,
        27 => .escape,
        127, 8 => .backspace,
        57348, 57425 => .insert,
        57349, 57426 => .delete,
        57350, 57417 => .left,
        57351, 57418 => .right,
        57352, 57419 => .up,
        57353, 57420 => .down,
        57354, 57421 => .page_up,
        57355, 57422 => .page_down,
        57356, 57423 => .home,
        57357, 57424 => .end,
        57364...57375 => .{ .f = @intCast(cp - 57363) },
        57399...57408 => .{ .char = @intCast('0' + (cp - 57399)) }, // KP_0..KP_9
        57409 => .{ .char = '.' }, // KP_DECIMAL
        57410 => .{ .char = '/' }, // KP_DIVIDE
        57411 => .{ .char = '*' }, // KP_MULTIPLY
        57412 => .{ .char = '-' }, // KP_SUBTRACT
        57413 => .{ .char = '+' }, // KP_ADD
        57415 => .{ .char = '=' }, // KP_EQUAL
        else => null,
    };
    if (special) |code| {
        return .{ .key = .{
            .code = code,
            .mods = parsed_mod.mods,
            .kind = parsed_mod.kind,
            .is_kitty = true,
        } };
    }

    // Drop Kitty functional Private-Use Area keys (e.g. standalone Left/Right Shift 57441/57447,
    // Ctrl, Alt, Super, CapsLock, NumLock, Media keys) so they never leak as `◆`/`` glyphs.
    if (cp >= 0xE000 and cp <= 0xF8FF) return null;

    // Resolve printable character with full layout awareness (AZERTY `Shift+:` -> `/`, `AltGr`, dead keys):
    // 1. Prefer Kitty flag-16 associated text (`;text_cp`) when Ctrl/Super are not held.
    // 2. Fall back to Kitty flag-4 shifted key (`base:shifted`) when Shift is held.
    // 3. Fall back to `base` codepoint.
    var resolved: u32 = cp;
    if (!parsed_mod.mods.ctrl and !parsed_mod.mods.super and parsed_mod.kind != .release) {
        if (isPrintableScalar(text_cp)) {
            if (parsed_mod.mods.alt and text_cp != cp) {
                // AltGr / macOS Option produced a composed printable character (e.g. `{`, `[`, `\`).
                parsed_mod.mods.alt = false;
            }
            resolved = text_cp;
        } else if (parsed_mod.mods.shift and isPrintableScalar(key_fields.shifted)) {
            resolved = key_fields.shifted;
        }
    }

    if (!isPrintableScalar(resolved)) return null;

    return .{ .key = .{
        .code = .{ .char = @intCast(resolved) },
        .mods = parsed_mod.mods,
        .kind = parsed_mod.kind,
        .is_kitty = true,
    } };
}

fn isPrintableScalar(cp: u32) bool {
    if (cp < 0x20 or cp == 0x7F or cp > 0x10FFFF) return false;
    if (cp >= 0xD800 and cp <= 0xDFFF) return false;
    if (cp >= 0xE000 and cp <= 0xF8FF) return false;
    return true;
}

fn parseKeySubParams(part: []const u8) struct { base: u32, shifted: u32 } {
    var it = std.mem.splitScalar(u8, part, ':');
    const base_s = it.next() orelse "";
    const shifted_s = it.next() orelse "";
    return .{
        .base = std.fmt.parseInt(u32, base_s, 10) catch 0,
        .shifted = std.fmt.parseInt(u32, shifted_s, 10) catch 0,
    };
}

fn decodeSgrMouse(body: []const u8, is_release: bool) ?InputEvent {
    var it = std.mem.splitScalar(u8, body, ';');
    const cb = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const cx = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    const cy = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;

    const mods: Modifiers = .{
        .shift = (cb & 4) != 0,
        .alt = (cb & 8) != 0,
        .ctrl = (cb & 16) != 0,
    };
    const is_motion = (cb & 32) != 0;
    const is_wheel = (cb & 64) != 0;
    const low = cb & 3;

    const col: u16 = if (cx > 0) cx - 1 else 0;
    const row: u16 = if (cy > 0) cy - 1 else 0;

    if (is_wheel) {
        const btn: MouseButton = switch (low) {
            0 => .wheel_up,
            1 => .wheel_down,
            2 => .wheel_left,
            3 => .wheel_right,
            else => .none,
        };
        return .{ .mouse = .{ .kind = .scroll, .button = btn, .col = col, .row = row, .mods = mods } };
    }

    const btn: MouseButton = switch (low) {
        0 => .left,
        1 => .middle,
        2 => .right,
        else => .none,
    };
    const kind: MouseKind = if (is_release)
        .release
    else if (is_motion)
        (if (btn == .none) .move else .drag)
    else
        .press;

    return .{ .mouse = .{ .kind = kind, .button = btn, .col = col, .row = row, .mods = mods } };
}

fn decodeApc(body: []const u8) ?InputEvent {
    // Kitty graphics reply: `Gi=<id>[,...];OK` or `Gi=<id>;<error>`
    if (body.len < 2 or body[0] != 'G') return null;
    const semi_idx = std.mem.findScalar(u8, body, ';') orelse return null;
    const meta = body[1..semi_idx];
    const msg = body[semi_idx + 1 ..];

    var img_id: u32 = 0;
    var kv_it = std.mem.splitScalar(u8, meta, ',');
    while (kv_it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "i=")) {
            img_id = std.fmt.parseInt(u32, kv[2..], 10) catch 0;
        }
    }
    if (std.mem.eql(u8, msg, "OK")) {
        return .{ .kitty_graphics_ok = img_id };
    }
    return .{ .kitty_graphics_err = img_id };
}

fn parseFirstInt(part: []const u8) u32 {
    if (part.len == 0) return 0;
    const end = std.mem.findScalar(u8, part, ':') orelse part.len;
    return std.fmt.parseInt(u32, part[0..end], 10) catch 0;
}

fn parseModsAndKind(part: []const u8) struct { mods: Modifiers, kind: KeyEventKind, has_event_type: bool } {
    if (part.len == 0) return .{ .mods = .none, .kind = .press, .has_event_type = false };
    var mods_val: u32 = 1;
    var ev_val: u32 = 1;
    var has_ev = false;
    if (std.mem.findScalar(u8, part, ':')) |colon| {
        mods_val = std.fmt.parseInt(u32, part[0..colon], 10) catch 1;
        ev_val = std.fmt.parseInt(u32, part[colon + 1 ..], 10) catch 1;
        has_ev = true;
    } else {
        mods_val = std.fmt.parseInt(u32, part, 10) catch 1;
    }
    const kind: KeyEventKind = switch (ev_val) {
        2 => .repeat,
        3 => .release,
        else => .press,
    };
    return .{ .mods = Modifiers.fromXterm(mods_val), .kind = kind, .has_event_type = has_ev };
}

// ---- Unit tests ------------------------------------------------------------

test "Parser decodes split UTF-8, Kitty CSI-u press/repeat/release, modifiers, and arrows" {
    var p: Parser = .{};

    // Split UTF-8 "é" (0xC3 0xA9) across two reads
    var it1 = p.feed("\xc3");
    try std.testing.expect(it1.next() == null);
    var it2 = p.feed("\xa9");
    const ev_e = it2.next().?;
    try std.testing.expectEqual(KeyCode{ .char = 0x00E9 }, ev_e.key.code);
    try std.testing.expect(it2.next() == null);

    // Coalesced Kitty press + repeat + release + Ctrl+C + Shift+Tab
    var it3 = p.feed("\x1b[32u\x1b[32;1:2u\x1b[32;1:3u\x1b[99;5u\x1b[Z");
    const e1 = it3.next().?.key;
    try std.testing.expect(e1.is_kitty and e1.kind == .press and e1.code.eql(.{ .char = ' ' }));
    const e2 = it3.next().?.key;
    try std.testing.expect(e2.is_kitty and e2.kind == .repeat);
    const e3 = it3.next().?.key;
    try std.testing.expect(e3.is_kitty and e3.kind == .release);
    const e4 = it3.next().?.key;
    try std.testing.expect(e4.isCtrlC());
    const e5 = it3.next().?.key;
    try std.testing.expect(e5.code == .tab and e5.mods.shift);
    try std.testing.expect(it3.next() == null);
}

test "Parser decodes SGR mouse, bracketed paste, focus, Kitty APC, and DA1" {
    var p: Parser = .{};

    // Mouse press left at (10, 5) + wheel up + paste + APC OK + DA1
    var it = p.feed("\x1b[<0;11;6M\x1b[<64;1;1M\x1b[200~hello\nworld\x1b[201~\x1b[I\x1b_Gi=31;OK\x1b\\\x1b[?62;c");

    const m1 = it.next().?.mouse;
    try std.testing.expectEqual(MouseKind.press, m1.kind);
    try std.testing.expectEqual(MouseButton.left, m1.button);
    try std.testing.expectEqual(@as(u16, 10), m1.col);
    try std.testing.expectEqual(@as(u16, 5), m1.row);

    const m2 = it.next().?.mouse;
    try std.testing.expectEqual(MouseKind.scroll, m2.kind);
    try std.testing.expectEqual(MouseButton.wheel_up, m2.button);

    try std.testing.expectEqual(InputEvent.paste_start, it.next().?);
    const chunk = it.next().?;
    try std.testing.expectEqualStrings("hello\nworld", chunk.paste_chunk);
    try std.testing.expectEqual(InputEvent.paste_end, it.next().?);
    try std.testing.expectEqual(InputEvent.focus_gained, it.next().?);
    try std.testing.expectEqual(@as(u32, 31), it.next().?.kitty_graphics_ok);
    try std.testing.expectEqual(InputEvent.da1_response, it.next().?);
    try std.testing.expect(it.next() == null);
}

test "Parser flushes pending standalone Escape after timeout" {
    var p: Parser = .{};
    var it = p.feed("\x1b");
    try std.testing.expect(it.next() == null);
    try std.testing.expect(p.hasPendingEscape());
    const esc = p.flushPendingEscape().?;
    try std.testing.expectEqual(KeyCode.escape, esc.key.code);
    try std.testing.expect(!p.hasPendingEscape());
}

test "Parser handles AZERTY Shift+: -> '/', ignores standalone Shift PUA, and decodes AltGr + Alt+M" {
    var p: Parser = .{};

    // 1. Standalone Left Shift (`57441`) and Right Shift (`57447`) press/release must be ignored (no `◆`).
    var it_mod = p.feed("\x1b[57441;2u\x1b[57441;2:3u\x1b[57447;2u\x1b[57442;5u");
    try std.testing.expect(it_mod.next() == null);

    // 2. AZERTY `Shift+:` with flag 16 text (`\x1b[58:47;2;47u`) AND flag 4 only (`\x1b[58:47;2u`) -> `'/'`.
    var it_slash = p.feed("\x1b[58:47;2;47u\x1b[58:47;2u\x1b[57410u");
    try std.testing.expectEqual(KeyCode{ .char = '/' }, it_slash.next().?.key.code);
    try std.testing.expectEqual(KeyCode{ .char = '/' }, it_slash.next().?.key.code);
    try std.testing.expectEqual(KeyCode{ .char = '/' }, it_slash.next().?.key.code); // KP_DIVIDE
    try std.testing.expect(it_slash.next() == null);

    // 3. AltGr / Option composed `{` (`\x1b[39;3;123u`) clears alt so Editor inserts `{`,
    //    while `Alt+M` (`\x1b[109;3u`) keeps `mods.alt = true` for shortcuts!
    var it_alt = p.feed("\x1b[39;3;123u\x1b[109;3u");
    const brace = it_alt.next().?.key;
    try std.testing.expectEqual(KeyCode{ .char = '{' }, brace.code);
    try std.testing.expect(!brace.mods.alt);
    const alt_m = it_alt.next().?.key;
    try std.testing.expectEqual(KeyCode{ .char = 'm' }, alt_m.code);
    try std.testing.expect(alt_m.mods.alt);
    try std.testing.expect(it_alt.next() == null);
}

test "Parser swallows OSC replies and decodes the terminal ground color" {
    var p: Parser = .{};
    var it = p.feed("\x1b]11;rgb:1010/2020/ffff\x07a\x1b]11;rgb:ec/ec/e9\x1b\\\x1b]52;c;xx\x07b");
    try std.testing.expectEqual([3]u8{ 0x10, 0x20, 0xff }, it.next().?.ground_color);
    try std.testing.expectEqual(@as(u21, 'a'), it.next().?.key.code.char);
    try std.testing.expectEqual([3]u8{ 0xec, 0xec, 0xe9 }, it.next().?.ground_color);
    try std.testing.expectEqual(@as(u21, 'b'), it.next().?.key.code.char);
    try std.testing.expect(it.next() == null);
}
