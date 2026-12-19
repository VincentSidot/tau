//! `comptime` keybinding compiler for `src/tui/`: parses declarative key specs
//! (e.g. `"ctrl+c"`, `"shift+tab"`, `"space:release"`, `"alt+enter"`), detects
//! duplicate/conflicting bindings at compile time, compiles zero-overhead matchers,
//! and auto-generates formatted help legends at compile time.

const std = @import("std");
const input = @import("input.zig");

/// Declarative keybinding entry passed to `compile()`.
pub fn BindingSpec(Action: type) type {
    return struct {
        /// Key chord syntax: `[ctrl+][alt+][shift+][super+]<key>[:press|:repeat|:release|:any]`.
        chord: []const u8,
        /// Target application action emitted when this binding matches.
        action: Action,
        /// Short human-readable label included in the auto-generated comptime legend (empty omits from legend).
        label: []const u8 = "",
    };
}

/// Lifecycle match mode for a compiled keybinding.
pub const KindFilter = enum(u2) {
    press_only,
    release_only,
    repeat_only,
    any,
};

/// Compiled key chord representation.
pub const CompiledChord = struct {
    code: input.KeyCode,
    mods: input.Modifiers = .none,
    kind: KindFilter = .press_only,
    /// When `true`, matches both lower- and upper-case ASCII letters regardless of Shift.
    case_insensitive: bool = false,

    /// Returns `true` when `ev` matches this compiled chord.
    pub fn matches(self: CompiledChord, ev: input.KeyEvent) bool {
        const kind_ok = switch (self.kind) {
            .press_only => ev.kind == .press,
            .release_only => ev.kind == .release,
            .repeat_only => ev.kind == .repeat,
            .any => true,
        };
        if (!kind_ok) return false;

        if (self.case_insensitive and self.code == .char and ev.code == .char) {
            if (ev.mods.ctrl != self.mods.ctrl or ev.mods.alt != self.mods.alt or ev.mods.super != self.mods.super) {
                return false;
            }
            const a = toLowerAscii(self.code.char);
            const b = toLowerAscii(ev.code.char);
            return a == b;
        }
        return self.mods.eql(ev.mods) and self.code.eql(ev.code);
    }
};

/// Compiles a static keybinding table at `comptime` for `Action`.
///
/// Fails compilation on malformed chord syntax or duplicate/overlapping bindings,
/// exposes zero-overhead `match(ev)`, and generates a static `legend` string.
pub fn Keymap(Action: type, comptime specs: []const BindingSpec(Action)) type {
    const parsed_table = comptime blk: {
        @setEvalBranchQuota(20_000);
        var out: [specs.len]struct { chord: CompiledChord, action: Action } = undefined;
        for (specs, 0..) |s, i| {
            const c = parseChord(s.chord);
            for (out[0..i], 0..) |prev, j| {
                if (chordsConflict(prev.chord, c)) {
                    @compileError("tui.keymap.compile: conflicting keybinding '" ++ s.chord ++ "' conflicts with '" ++ specs[j].chord ++ "'");
                }
            }
            out[i] = .{ .chord = c, .action = s.action };
        }
        break :blk out;
    };

    const legend_str = comptime buildLegend(Action, specs);

    return struct {
        /// Auto-generated compact footer/help legend computed at compile time.
        pub const legend: []const u8 = legend_str;
        /// Number of compiled bindings.
        pub const count: usize = specs.len;

        /// Matches a normalized `input.KeyEvent` against the compiled keymap.
        pub fn match(ev: input.KeyEvent) ?Action {
            inline for (parsed_table) |entry| {
                if (entry.chord.matches(ev)) return entry.action;
            }
            return null;
        }
    };
}

/// Parses a single chord string at `comptime` into a `CompiledChord`.
pub fn parseChord(comptime spec: []const u8) CompiledChord {
    const trimmed = std.mem.trim(u8, spec, " \t");
    if (trimmed.len == 0) @compileError("tui.keymap: empty key chord");

    // Optional `:press` / `:repeat` / `:release` / `:any` suffix.
    var main_part = trimmed;
    var kind: KindFilter = .press_only;
    if (std.mem.findScalarLast(u8, trimmed, ':')) |colon| {
        // Ensure ':' is not the literal ':' character key itself.
        if (colon > 0 and trimmed[colon - 1] != '+') {
            const suffix = trimmed[colon + 1 ..];
            if (std.mem.eql(u8, suffix, "press")) {
                kind = .press_only;
                main_part = trimmed[0..colon];
            } else if (std.mem.eql(u8, suffix, "release")) {
                kind = .release_only;
                main_part = trimmed[0..colon];
            } else if (std.mem.eql(u8, suffix, "repeat")) {
                kind = .repeat_only;
                main_part = trimmed[0..colon];
            } else if (std.mem.eql(u8, suffix, "any")) {
                kind = .any;
                main_part = trimmed[0..colon];
            } else {
                @compileError("tui.keymap: unknown event kind suffix ':" ++ suffix ++ "' in '" ++ spec ++ "'");
            }
        }
    }

    var mods: input.Modifiers = .none;
    var rest = main_part;
    while (std.mem.findScalar(u8, rest, '+')) |plus| {
        if (plus == 0) break; // literal '+' key
        const mod_tok = rest[0..plus];
        if (std.mem.eql(u8, mod_tok, "ctrl") or std.mem.eql(u8, mod_tok, "c")) {
            mods.ctrl = true;
        } else if (std.mem.eql(u8, mod_tok, "alt") or std.mem.eql(u8, mod_tok, "meta") or std.mem.eql(u8, mod_tok, "m")) {
            mods.alt = true;
        } else if (std.mem.eql(u8, mod_tok, "shift") or std.mem.eql(u8, mod_tok, "s")) {
            mods.shift = true;
        } else if (std.mem.eql(u8, mod_tok, "super") or std.mem.eql(u8, mod_tok, "cmd")) {
            mods.super = true;
        } else {
            @compileError("tui.keymap: unknown modifier '" ++ mod_tok ++ "' in '" ++ spec ++ "'");
        }
        rest = rest[plus + 1 ..];
    }

    const code = parseKeyName(rest, spec);
    return .{ .code = code, .mods = mods, .kind = kind };
}

fn parseKeyName(comptime tok: []const u8, comptime full: []const u8) input.KeyCode {
    if (tok.len == 0) @compileError("tui.keymap: missing key name in '" ++ full ++ "'");
    if (tok.len == 1) return .{ .char = tok[0] };

    const named = .{
        .{ "space", input.KeyCode{ .char = ' ' } },
        .{ "plus", input.KeyCode{ .char = '+' } },
        .{ "minus", input.KeyCode{ .char = '-' } },
        .{ "enter", input.KeyCode.enter },
        .{ "return", input.KeyCode.enter },
        .{ "tab", input.KeyCode.tab },
        .{ "backspace", input.KeyCode.backspace },
        .{ "bs", input.KeyCode.backspace },
        .{ "delete", input.KeyCode.delete },
        .{ "del", input.KeyCode.delete },
        .{ "escape", input.KeyCode.escape },
        .{ "esc", input.KeyCode.escape },
        .{ "insert", input.KeyCode.insert },
        .{ "up", input.KeyCode.up },
        .{ "down", input.KeyCode.down },
        .{ "left", input.KeyCode.left },
        .{ "right", input.KeyCode.right },
        .{ "home", input.KeyCode.home },
        .{ "end", input.KeyCode.end },
        .{ "page_up", input.KeyCode.page_up },
        .{ "pgup", input.KeyCode.page_up },
        .{ "page_down", input.KeyCode.page_down },
        .{ "pgdn", input.KeyCode.page_down },
        .{ "f1", input.KeyCode{ .f = 1 } },
        .{ "f2", input.KeyCode{ .f = 2 } },
        .{ "f3", input.KeyCode{ .f = 3 } },
        .{ "f4", input.KeyCode{ .f = 4 } },
        .{ "f5", input.KeyCode{ .f = 5 } },
        .{ "f6", input.KeyCode{ .f = 6 } },
        .{ "f7", input.KeyCode{ .f = 7 } },
        .{ "f8", input.KeyCode{ .f = 8 } },
        .{ "f9", input.KeyCode{ .f = 9 } },
        .{ "f10", input.KeyCode{ .f = 10 } },
        .{ "f11", input.KeyCode{ .f = 11 } },
        .{ "f12", input.KeyCode{ .f = 12 } },
    };
    inline for (named) |entry| {
        if (std.mem.eql(u8, tok, entry[0])) return entry[1];
    }
    @compileError("tui.keymap: unknown key name '" ++ tok ++ "' in '" ++ full ++ "'");
}

fn chordsConflict(comptime a: CompiledChord, comptime b: CompiledChord) bool {
    if (!a.code.eql(b.code)) return false;
    if (!a.mods.eql(b.mods)) return false;
    if (a.kind == .any or b.kind == .any) return true;
    return a.kind == b.kind;
}

fn buildLegend(Action: type, comptime specs: []const BindingSpec(Action)) []const u8 {
    @setEvalBranchQuota(20_000);
    var result: []const u8 = "";
    var first = true;
    for (specs) |s| {
        if (s.label.len == 0) continue;
        if (!first) result = result ++ " · ";
        // Strip `:press` / `:release` suffix in display legend.
        const disp = if (std.mem.findScalarLast(u8, s.chord, ':')) |c|
            (if (c > 0 and s.chord[c - 1] != '+') s.chord[0..c] else s.chord)
        else
            s.chord;
        result = result ++ "[" ++ disp ++ "] " ++ s.label;
        first = false;
    }
    return result;
}

fn toLowerAscii(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    return cp;
}

// ---- Unit tests ------------------------------------------------------------

test "compile parses chords, supports Kitty press/release, and generates comptime legend" {
    const Action = enum {
        quit,
        ptt_down,
        ptt_up,
        cycle_thinking,
        newline,
        scroll_up,
    };

    const keys = Keymap(Action, &.{
        .{ .chord = "ctrl+c", .action = .quit, .label = "Quit" },
        .{ .chord = "space:press", .action = .ptt_down, .label = "Talk" },
        .{ .chord = "space:release", .action = .ptt_up },
        .{ .chord = "shift+tab", .action = .cycle_thinking, .label = "Think" },
        .{ .chord = "alt+enter", .action = .newline },
        .{ .chord = "page_up", .action = .scroll_up },
    });

    try std.testing.expectEqual(@as(?Action, .quit), keys.match(.{ .code = .{ .char = 'c' }, .mods = .{ .ctrl = true } }));
    try std.testing.expectEqual(@as(?Action, .ptt_down), keys.match(.{ .code = .{ .char = ' ' }, .kind = .press, .is_kitty = true }));
    try std.testing.expectEqual(@as(?Action, .ptt_up), keys.match(.{ .code = .{ .char = ' ' }, .kind = .release, .is_kitty = true }));
    try std.testing.expectEqual(@as(?Action, .cycle_thinking), keys.match(.{ .code = .tab, .mods = .{ .shift = true } }));
    try std.testing.expectEqual(@as(?Action, .newline), keys.match(.{ .code = .enter, .mods = .{ .alt = true } }));
    try std.testing.expectEqual(@as(?Action, null), keys.match(.{ .code = .{ .char = 'z' } }));

    try std.testing.expectEqualStrings("[ctrl+c] Quit · [space] Talk · [shift+tab] Think", keys.legend);
}
