//! Self-contained XKB keymap generator and key-combo / UTF-8 codepoint mapper
//! for Wayland `zwp_virtual_keyboard_v1`. Works identically regardless of the
//! host keyboard layout (French AZERTY, US QWERTY, etc.) without clobbering
//! the user's clipboard.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Standard XKB modifier bitmasks sent via `zwp_virtual_keyboard_v1.modifiers`.
pub const mod_mask = struct {
    /// Shift modifier bit.
    pub const shift: u32 = 1 << 0;
    /// CapsLock modifier bit.
    pub const caps: u32 = 1 << 1;
    /// Control modifier bit.
    pub const ctrl: u32 = 1 << 2;
    /// Alt / Mod1 modifier bit.
    pub const alt: u32 = 1 << 3;
    /// Super / Mod4 modifier bit.
    pub const super: u32 = 1 << 6;
};

/// Resolved virtual keystroke (Wayland evdev keycode + XKB modifier bitmask).
/// Note: Wayland `zwp_virtual_keyboard_v1.key` takes `xkb_keycode - 8`.
pub const KeyStroke = struct {
    /// Evdev keycode passed to `zwp_virtual_keyboard_v1.key` (`xkb_code - 8`).
    evdev_code: u32,
    /// Modifier bitmask passed to `zwp_virtual_keyboard_v1.modifiers`.
    mods: u32 = 0,
};

/// One entry in the static virtual XKB keymap.
const KeyEntry = struct {
    xkb_code: u16,
    sym: []const u8,
    shift_sym: ?[]const u8 = null,
    cp: u21 = 0,
    shift_cp: u21 = 0,
    alias: ?[]const u8 = null,
};

/// Dynamic Unicode codepoint slot (`xkb_code = 230`, `evdev_code = 222`).
pub const dynamic_unicode_xkb_code: u16 = 230;
/// Evdev code corresponding to `dynamic_unicode_xkb_code`.
pub const dynamic_unicode_evdev_code: u32 = dynamic_unicode_xkb_code - 8;

/// Static key table covering modifiers, navigation, function keys, ASCII,
/// and French/Latin-1 accented characters + typographic symbols.
const static_keys = [_]KeyEntry{
    // Core special & navigation keys (standard XKB keycodes = evdev + 8)
    .{ .xkb_code = 9, .sym = "Escape", .alias = "escape" },
    .{ .xkb_code = 22, .sym = "BackSpace", .alias = "backspace" },
    .{ .xkb_code = 23, .sym = "Tab", .cp = '\t', .alias = "tab" },
    .{ .xkb_code = 36, .sym = "Return", .cp = '\n', .alias = "return" },
    .{ .xkb_code = 37, .sym = "Control_L", .alias = "ctrl" },
    .{ .xkb_code = 50, .sym = "Shift_L", .alias = "shift" },
    .{ .xkb_code = 64, .sym = "Alt_L", .alias = "alt" },
    .{ .xkb_code = 65, .sym = "space", .cp = ' ', .alias = "space" },
    .{ .xkb_code = 67, .sym = "F1", .alias = "f1" },
    .{ .xkb_code = 68, .sym = "F2", .alias = "f2" },
    .{ .xkb_code = 69, .sym = "F3", .alias = "f3" },
    .{ .xkb_code = 70, .sym = "F4", .alias = "f4" },
    .{ .xkb_code = 71, .sym = "F5", .alias = "f5" },
    .{ .xkb_code = 72, .sym = "F6", .alias = "f6" },
    .{ .xkb_code = 73, .sym = "F7", .alias = "f7" },
    .{ .xkb_code = 74, .sym = "F8", .alias = "f8" },
    .{ .xkb_code = 75, .sym = "F9", .alias = "f9" },
    .{ .xkb_code = 76, .sym = "F10", .alias = "f10" },
    .{ .xkb_code = 95, .sym = "F11", .alias = "f11" },
    .{ .xkb_code = 96, .sym = "F12", .alias = "f12" },
    .{ .xkb_code = 110, .sym = "Home", .alias = "home" },
    .{ .xkb_code = 111, .sym = "Up", .alias = "up" },
    .{ .xkb_code = 112, .sym = "Prior", .alias = "page_up" },
    .{ .xkb_code = 113, .sym = "Left", .alias = "left" },
    .{ .xkb_code = 114, .sym = "Right", .alias = "right" },
    .{ .xkb_code = 115, .sym = "End", .alias = "end" },
    .{ .xkb_code = 116, .sym = "Down", .alias = "down" },
    .{ .xkb_code = 117, .sym = "Next", .alias = "page_down" },
    .{ .xkb_code = 118, .sym = "Insert", .alias = "insert" },
    .{ .xkb_code = 119, .sym = "Delete", .alias = "delete" },
    .{ .xkb_code = 133, .sym = "Super_L", .alias = "super" },

    // Digits & shifted symbols (10..21)
    .{ .xkb_code = 10, .sym = "1", .shift_sym = "exclam", .cp = '1', .shift_cp = '!' },
    .{ .xkb_code = 11, .sym = "2", .shift_sym = "at", .cp = '2', .shift_cp = '@' },
    .{ .xkb_code = 12, .sym = "3", .shift_sym = "numbersign", .cp = '3', .shift_cp = '#' },
    .{ .xkb_code = 13, .sym = "4", .shift_sym = "dollar", .cp = '4', .shift_cp = '$' },
    .{ .xkb_code = 14, .sym = "5", .shift_sym = "percent", .cp = '5', .shift_cp = '%' },
    .{ .xkb_code = 15, .sym = "6", .shift_sym = "asciicircum", .cp = '6', .shift_cp = '^' },
    .{ .xkb_code = 16, .sym = "7", .shift_sym = "ampersand", .cp = '7', .shift_cp = '&' },
    .{ .xkb_code = 17, .sym = "8", .shift_sym = "asterisk", .cp = '8', .shift_cp = '*' },
    .{ .xkb_code = 18, .sym = "9", .shift_sym = "parenleft", .cp = '9', .shift_cp = '(' },
    .{ .xkb_code = 19, .sym = "0", .shift_sym = "parenright", .cp = '0', .shift_cp = ')' },
    .{ .xkb_code = 20, .sym = "minus", .shift_sym = "underscore", .cp = '-', .shift_cp = '_' },
    .{ .xkb_code = 21, .sym = "equal", .shift_sym = "plus", .cp = '=', .shift_cp = '+' },

    // Letters a..z / A..Z (24..33, 38..46, 52..58)
    .{ .xkb_code = 24, .sym = "q", .shift_sym = "Q", .cp = 'q', .shift_cp = 'Q' },
    .{ .xkb_code = 25, .sym = "w", .shift_sym = "W", .cp = 'w', .shift_cp = 'W' },
    .{ .xkb_code = 26, .sym = "e", .shift_sym = "E", .cp = 'e', .shift_cp = 'E' },
    .{ .xkb_code = 27, .sym = "r", .shift_sym = "R", .cp = 'r', .shift_cp = 'R' },
    .{ .xkb_code = 28, .sym = "t", .shift_sym = "T", .cp = 't', .shift_cp = 'T' },
    .{ .xkb_code = 29, .sym = "y", .shift_sym = "Y", .cp = 'y', .shift_cp = 'Y' },
    .{ .xkb_code = 30, .sym = "u", .shift_sym = "U", .cp = 'u', .shift_cp = 'U' },
    .{ .xkb_code = 31, .sym = "i", .shift_sym = "I", .cp = 'i', .shift_cp = 'I' },
    .{ .xkb_code = 32, .sym = "o", .shift_sym = "O", .cp = 'o', .shift_cp = 'O' },
    .{ .xkb_code = 33, .sym = "p", .shift_sym = "P", .cp = 'p', .shift_cp = 'P' },
    .{ .xkb_code = 34, .sym = "bracketleft", .shift_sym = "braceleft", .cp = '[', .shift_cp = '{' },
    .{ .xkb_code = 35, .sym = "bracketright", .shift_sym = "braceright", .cp = ']', .shift_cp = '}' },
    .{ .xkb_code = 38, .sym = "a", .shift_sym = "A", .cp = 'a', .shift_cp = 'A' },
    .{ .xkb_code = 39, .sym = "s", .shift_sym = "S", .cp = 's', .shift_cp = 'S' },
    .{ .xkb_code = 40, .sym = "d", .shift_sym = "D", .cp = 'd', .shift_cp = 'D' },
    .{ .xkb_code = 41, .sym = "f", .shift_sym = "F", .cp = 'f', .shift_cp = 'F' },
    .{ .xkb_code = 42, .sym = "g", .shift_sym = "G", .cp = 'g', .shift_cp = 'G' },
    .{ .xkb_code = 43, .sym = "h", .shift_sym = "H", .cp = 'h', .shift_cp = 'H' },
    .{ .xkb_code = 44, .sym = "j", .shift_sym = "J", .cp = 'j', .shift_cp = 'J' },
    .{ .xkb_code = 45, .sym = "k", .shift_sym = "K", .cp = 'k', .shift_cp = 'K' },
    .{ .xkb_code = 46, .sym = "l", .shift_sym = "L", .cp = 'l', .shift_cp = 'L' },
    .{ .xkb_code = 47, .sym = "semicolon", .shift_sym = "colon", .cp = ';', .shift_cp = ':' },
    .{ .xkb_code = 48, .sym = "apostrophe", .shift_sym = "quotedbl", .cp = '\'', .shift_cp = '"' },
    .{ .xkb_code = 49, .sym = "grave", .shift_sym = "asciitilde", .cp = '`', .shift_cp = '~' },
    .{ .xkb_code = 51, .sym = "backslash", .shift_sym = "bar", .cp = '\\', .shift_cp = '|' },
    .{ .xkb_code = 52, .sym = "z", .shift_sym = "Z", .cp = 'z', .shift_cp = 'Z' },
    .{ .xkb_code = 53, .sym = "x", .shift_sym = "X", .cp = 'x', .shift_cp = 'X' },
    .{ .xkb_code = 54, .sym = "c", .shift_sym = "C", .cp = 'c', .shift_cp = 'C' },
    .{ .xkb_code = 55, .sym = "v", .shift_sym = "V", .cp = 'v', .shift_cp = 'V' },
    .{ .xkb_code = 56, .sym = "b", .shift_sym = "B", .cp = 'b', .shift_cp = 'B' },
    .{ .xkb_code = 57, .sym = "n", .shift_sym = "N", .cp = 'n', .shift_cp = 'N' },
    .{ .xkb_code = 58, .sym = "m", .shift_sym = "M", .cp = 'm', .shift_cp = 'M' },
    .{ .xkb_code = 59, .sym = "comma", .shift_sym = "less", .cp = ',', .shift_cp = '<' },
    .{ .xkb_code = 60, .sym = "period", .shift_sym = "greater", .cp = '.', .shift_cp = '>' },
    .{ .xkb_code = 61, .sym = "slash", .shift_sym = "question", .cp = '/', .shift_cp = '?' },

    // French / Latin-1 accents & common European typography (140..179)
    .{ .xkb_code = 140, .sym = "U00E9", .shift_sym = "U00C9", .cp = 0x00E9, .shift_cp = 0x00C9 }, // é / É
    .{ .xkb_code = 141, .sym = "U00E8", .shift_sym = "U00C8", .cp = 0x00E8, .shift_cp = 0x00C8 }, // è / È
    .{ .xkb_code = 142, .sym = "U00EA", .shift_sym = "U00CA", .cp = 0x00EA, .shift_cp = 0x00CA }, // ê / Ê
    .{ .xkb_code = 143, .sym = "U00EB", .shift_sym = "U00CB", .cp = 0x00EB, .shift_cp = 0x00CB }, // ë / Ë
    .{ .xkb_code = 144, .sym = "U00E0", .shift_sym = "U00C0", .cp = 0x00E0, .shift_cp = 0x00C0 }, // à / À
    .{ .xkb_code = 145, .sym = "U00E2", .shift_sym = "U00C2", .cp = 0x00E2, .shift_cp = 0x00C2 }, // â / Â
    .{ .xkb_code = 146, .sym = "U00E4", .shift_sym = "U00C4", .cp = 0x00E4, .shift_cp = 0x00C4 }, // ä / Ä
    .{ .xkb_code = 147, .sym = "U00F9", .shift_sym = "U00D9", .cp = 0x00F9, .shift_cp = 0x00D9 }, // ù / Ù
    .{ .xkb_code = 148, .sym = "U00FB", .shift_sym = "U00DB", .cp = 0x00FB, .shift_cp = 0x00DB }, // û / Û
    .{ .xkb_code = 149, .sym = "U00FC", .shift_sym = "U00DC", .cp = 0x00FC, .shift_cp = 0x00DC }, // ü / Ü
    .{ .xkb_code = 150, .sym = "U00F4", .shift_sym = "U00D4", .cp = 0x00F4, .shift_cp = 0x00D4 }, // ô / Ô
    .{ .xkb_code = 151, .sym = "U00F6", .shift_sym = "U00D6", .cp = 0x00F6, .shift_cp = 0x00D6 }, // ö / Ö
    .{ .xkb_code = 152, .sym = "U00EE", .shift_sym = "U00CE", .cp = 0x00EE, .shift_cp = 0x00CE }, // î / Î
    .{ .xkb_code = 153, .sym = "U00EF", .shift_sym = "U00CF", .cp = 0x00EF, .shift_cp = 0x00CF }, // ï / Ï
    .{ .xkb_code = 154, .sym = "U00E7", .shift_sym = "U00C7", .cp = 0x00E7, .shift_cp = 0x00C7 }, // ç / Ç
    .{ .xkb_code = 155, .sym = "U0153", .shift_sym = "U0152", .cp = 0x0153, .shift_cp = 0x0152 }, // œ / Œ
    .{ .xkb_code = 156, .sym = "U20AC", .cp = 0x20AC }, // €
    .{ .xkb_code = 157, .sym = "U00B0", .cp = 0x00B0 }, // °
    .{ .xkb_code = 158, .sym = "U00AB", .shift_sym = "U00BB", .cp = 0x00AB, .shift_cp = 0x00BB }, // « / »
    .{ .xkb_code = 159, .sym = "U2019", .cp = 0x2019 }, // ’
    .{ .xkb_code = 160, .sym = "U2026", .cp = 0x2026 }, // …
    .{ .xkb_code = 161, .sym = "U00A7", .cp = 0x00A7 }, // §
    .{ .xkb_code = 162, .sym = "U00A3", .cp = 0x00A3 }, // £
    .{ .xkb_code = 163, .sym = "U00B5", .cp = 0x00B5 }, // µ
    .{ .xkb_code = 164, .sym = "U00F1", .shift_sym = "U00D1", .cp = 0x00F1, .shift_cp = 0x00D1 }, // ñ / Ñ
};

/// Generates a NUL-terminated XKB v1 keymap string (`xkb_keymap { ... }`) suitable
/// for `zwp_virtual_keyboard_v1.keymap`. Pass `extra_cp` to bind one arbitrary
/// Unicode codepoint onto `dynamic_unicode_xkb_code`. Caller owns the slice.
pub fn buildXkbKeymap(gpa: Allocator, extra_cp: ?u21) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa,
        \\xkb_keymap {
        \\xkb_keycodes "tau_virtual" {
        \\  minimum = 8;
        \\  maximum = 255;
        \\
    );
    for (static_keys) |k| {
        try out.print(gpa, "  <K{d}> = {d};\n", .{ k.xkb_code, k.xkb_code });
    }
    if (extra_cp != null) {
        try out.print(gpa, "  <K{d}> = {d};\n", .{ dynamic_unicode_xkb_code, dynamic_unicode_xkb_code });
    }
    try out.appendSlice(gpa,
        \\};
        \\xkb_types "tau_virtual" {
        \\  virtual_modifiers Alt,Super;
        \\  type "ONE_LEVEL" {
        \\    modifiers = none;
        \\    level_name[Level1] = "Any";
        \\  };
        \\  type "TWO_LEVEL" {
        \\    modifiers = Shift;
        \\    map[Shift] = Level2;
        \\    level_name[Level1] = "Base";
        \\    level_name[Level2] = "Shift";
        \\  };
        \\};
        \\xkb_compatibility "tau_virtual" {
        \\  interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods); };
        \\};
        \\xkb_symbols "tau_virtual" {
        \\
    );
    for (static_keys) |k| {
        if (k.shift_sym) |ss| {
            try out.print(gpa, "  key <K{d}> {{ type=\"TWO_LEVEL\", [ {s}, {s} ] }};\n", .{ k.xkb_code, k.sym, ss });
        } else {
            try out.print(gpa, "  key <K{d}> {{ type=\"ONE_LEVEL\", [ {s} ] }};\n", .{ k.xkb_code, k.sym });
        }
    }
    if (extra_cp) |cp| {
        try out.print(gpa, "  key <K{d}> {{ type=\"ONE_LEVEL\", [ U{X:0>4} ] }};\n", .{ dynamic_unicode_xkb_code, @as(u32, cp) });
    }
    try out.appendSlice(gpa,
        \\  modifier_map Shift { <K50> };
        \\  modifier_map Control { <K37> };
        \\  modifier_map Mod1 { <K64> };
        \\  modifier_map Mod4 { <K133> };
        \\};
        \\};
        \\
    );
    try out.append(gpa, 0); // NUL terminator expected by libxkbcommon
    return out.toOwnedSlice(gpa);
}

/// Looks up a Unicode codepoint in the static virtual keymap. Returns `null` if
/// it needs the dynamic Unicode slot (`buildXkbKeymap(gpa, cp)`).
pub fn lookupCodepoint(cp: u21) ?KeyStroke {
    if (cp == '\r') return .{ .evdev_code = 36 - 8, .mods = 0 };
    for (static_keys) |k| {
        if (k.cp != 0 and k.cp == cp) {
            return .{ .evdev_code = k.xkb_code - 8, .mods = 0 };
        }
        if (k.shift_cp != 0 and k.shift_cp == cp) {
            return .{ .evdev_code = k.xkb_code - 8, .mods = mod_mask.shift };
        }
    }
    return null;
}

/// Parses a human key-combo string like `"Ctrl+Shift+t"`, `"Alt+Tab"`, `"Return"`,
/// `"Super+2"`, or `"Escape"` into a `KeyStroke`.
pub fn parseKeyCombo(combo: []const u8) ?KeyStroke {
    const trimmed = std.mem.trim(u8, combo, " \t\r\n");
    if (trimmed.len == 0) return null;

    var mods: u32 = 0;
    var key_tok: []const u8 = "";
    var it = std.mem.splitScalar(u8, trimmed, '+');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        if (eqlCi(part, "ctrl") or eqlCi(part, "control")) {
            mods |= mod_mask.ctrl;
        } else if (eqlCi(part, "shift")) {
            mods |= mod_mask.shift;
        } else if (eqlCi(part, "alt") or eqlCi(part, "mod1")) {
            mods |= mod_mask.alt;
        } else if (eqlCi(part, "super") or eqlCi(part, "meta") or eqlCi(part, "win") or eqlCi(part, "mod4")) {
            mods |= mod_mask.super;
        } else {
            key_tok = part;
        }
    }

    // Allow standalone modifier presses (e.g. "Super" to open launcher).
    if (key_tok.len == 0) {
        if (mods == mod_mask.super) return .{ .evdev_code = 133 - 8, .mods = 0 };
        if (mods == mod_mask.ctrl) return .{ .evdev_code = 37 - 8, .mods = 0 };
        if (mods == mod_mask.alt) return .{ .evdev_code = 64 - 8, .mods = 0 };
        if (mods == mod_mask.shift) return .{ .evdev_code = 50 - 8, .mods = 0 };
        return null;
    }

    // Named aliases (Enter/Return, Esc/Escape, PgUp/Page_Up, etc.).
    const canonical = normalizeKeyName(key_tok);
    for (static_keys) |k| {
        if (k.alias) |al| {
            if (eqlCi(canonical, al)) return .{ .evdev_code = k.xkb_code - 8, .mods = mods };
        }
        if (eqlCi(canonical, k.sym)) return .{ .evdev_code = k.xkb_code - 8, .mods = mods };
    }

    // Single UTF-8 character (e.g. "c", "1", "/").
    const view = std.unicode.Utf8View.init(key_tok) catch return null;
    var vit = view.iterator();
    if (vit.nextCodepoint()) |cp| {
        if (vit.nextCodepoint() == null) {
            if (lookupCodepoint(cp)) |ks| {
                return .{ .evdev_code = ks.evdev_code, .mods = mods | ks.mods };
            }
        }
    }
    return null;
}

fn normalizeKeyName(tok: []const u8) []const u8 {
    if (eqlCi(tok, "enter") or eqlCi(tok, "ret")) return "return";
    if (eqlCi(tok, "esc")) return "escape";
    if (eqlCi(tok, "bs") or eqlCi(tok, "bksp")) return "backspace";
    if (eqlCi(tok, "del")) return "delete";
    if (eqlCi(tok, "pgup") or eqlCi(tok, "pageup") or eqlCi(tok, "prior")) return "page_up";
    if (eqlCi(tok, "pgdn") or eqlCi(tok, "pagedown") or eqlCi(tok, "next")) return "page_down";
    if (eqlCi(tok, "ins")) return "insert";
    if (eqlCi(tok, "spc")) return "space";
    return tok;
}

fn eqlCi(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

test "keymap resolves ASCII, French accents, and modifier combos" {
    const gpa = std.testing.allocator;
    const km = try buildXkbKeymap(gpa, null);
    defer gpa.free(km);
    try std.testing.expect(km[km.len - 1] == 0);
    try std.testing.expect(std.mem.find(u8, km, "U00E9") != null);
    try std.testing.expect(std.mem.find(u8, km, "modifier_map Control") != null);

    const e_acute = lookupCodepoint(0x00E9).?;
    try std.testing.expectEqual(@as(u32, 0), e_acute.mods);
    const cap_e_acute = lookupCodepoint(0x00C9).?;
    try std.testing.expectEqual(mod_mask.shift, cap_e_acute.mods);

    const ctrl_c = parseKeyCombo("Ctrl+c").?;
    try std.testing.expectEqual(mod_mask.ctrl, ctrl_c.mods);
    try std.testing.expectEqual(@as(u32, 54 - 8), ctrl_c.evdev_code);

    const ret = parseKeyCombo("Enter").?;
    try std.testing.expectEqual(@as(u32, 36 - 8), ret.evdev_code);

    const super_2 = parseKeyCombo("Super+2").?;
    try std.testing.expectEqual(mod_mask.super, super_2.mods);
    try std.testing.expectEqual(@as(u32, 11 - 8), super_2.evdev_code);
}
