//! Packed TrueColor style primitives, `comptime` ANSI SGR & rich-markup
//! compilers, color-depth degradation, and semantic themes for `src/tui/`.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Terminal color capability tier used for automatic color degradation.
pub const ColorDepth = enum(u2) {
    none,
    ansi16,
    ansi256,
    truecolor,
};

/// Compact 32-bit terminal color supporting terminal default, ANSI 16,
/// xterm 256-color palette, and 24-bit TrueColor RGB inline.
pub const Color = packed struct(u32) {
    /// Encoding discriminator for `r`/`g`/`b`.
    tag: Tag = .default,
    /// Reserved padding bits (always zero for deterministic bitcast equality).
    _pad: u6 = 0,
    /// Red channel (for `.rgb`) or palette index (for `.ansi16` / `.indexed256`).
    r: u8 = 0,
    /// Green channel (for `.rgb`, zero otherwise).
    g: u8 = 0,
    /// Blue channel (for `.rgb`, zero otherwise).
    b: u8 = 0,

    /// Color representation tag.
    pub const Tag = enum(u2) {
        default = 0,
        ansi16 = 1,
        indexed256 = 2,
        rgb = 3,
    };

    /// Terminal default foreground/background color.
    pub const default: Color = .{};

    // ---- Standard ANSI 16 named colors -------------------------------------
    /// ANSI color 0 (black).
    pub const black: Color = ansi(0);
    /// ANSI color 1 (red).
    pub const red: Color = ansi(1);
    /// ANSI color 2 (green).
    pub const green: Color = ansi(2);
    /// ANSI color 3 (yellow).
    pub const yellow: Color = ansi(3);
    /// ANSI color 4 (blue).
    pub const blue: Color = ansi(4);
    /// ANSI color 5 (magenta).
    pub const magenta: Color = ansi(5);
    /// ANSI color 6 (cyan).
    pub const cyan: Color = ansi(6);
    /// ANSI color 7 (white).
    pub const white: Color = ansi(7);
    /// ANSI color 8 (bright black / gray).
    pub const bright_black: Color = ansi(8);
    /// ANSI color 9 (bright red).
    pub const bright_red: Color = ansi(9);
    /// ANSI color 10 (bright green).
    pub const bright_green: Color = ansi(10);
    /// ANSI color 11 (bright yellow).
    pub const bright_yellow: Color = ansi(11);
    /// ANSI color 12 (bright blue).
    pub const bright_blue: Color = ansi(12);
    /// ANSI color 13 (bright magenta).
    pub const bright_magenta: Color = ansi(13);
    /// ANSI color 14 (bright cyan).
    pub const bright_cyan: Color = ansi(14);
    /// ANSI color 15 (bright white).
    pub const bright_white: Color = ansi(15);

    /// Creates an ANSI 16 color from index `0..15`.
    pub fn ansi(index: u4) Color {
        return .{ .tag = .ansi16, .r = index };
    }

    /// Creates an xterm 256-color palette entry.
    pub fn indexed(index: u8) Color {
        return .{ .tag = .indexed256, .r = index };
    }

    /// Creates a 24-bit TrueColor RGB value.
    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .tag = .rgb, .r = r, .g = g, .b = b };
    }

    /// Creates a 24-bit TrueColor RGB value from a `0xRRGGBB` literal.
    pub fn hex(val: u24) Color {
        return .{
            .tag = .rgb,
            .r = @intCast((val >> 16) & 0xFF),
            .g = @intCast((val >> 8) & 0xFF),
            .b = @intCast(val & 0xFF),
        };
    }

    /// Returns `true` when two `Color` values are bit-for-bit identical.
    pub fn eql(self: Color, other: Color) bool {
        return @as(u32, @bitCast(self)) == @as(u32, @bitCast(other));
    }

    /// Degrades this color cleanly to fit within `depth`.
    pub fn degrade(self: Color, depth: ColorDepth) Color {
        return switch (depth) {
            .truecolor => self,
            .none => .default,
            .ansi256 => switch (self.tag) {
                .default, .ansi16, .indexed256 => self,
                .rgb => indexed(rgbTo256(self.r, self.g, self.b)),
            },
            .ansi16 => switch (self.tag) {
                .default, .ansi16 => self,
                .indexed256 => ansi(index256To16(self.r)),
                .rgb => ansi(rgbTo16(self.r, self.g, self.b)),
            },
        };
    }
};

/// Packed 16-bit text attribute bitset.
pub const Attrs = packed struct(u16) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    reverse: bool = false,
    hidden: bool = false,
    strike: bool = false,
    double_underline: bool = false,
    curly_underline: bool = false,
    _pad: u6 = 0,

    /// Default empty attribute bitset.
    pub const none: Attrs = .{};

    /// Bitwise equality check.
    pub fn eql(self: Attrs, other: Attrs) bool {
        return @as(u16, @bitCast(self)) == @as(u16, @bitCast(other));
    }

    /// Combines two attribute sets using bitwise OR.
    pub fn merge(self: Attrs, overlay: Attrs) Attrs {
        return @bitCast(@as(u16, @bitCast(self)) | @as(u16, @bitCast(overlay)));
    }
};

/// Complete cell style (`fg` + `bg` + `attrs`) packable inline inside a 128-bit `Cell`.
pub const Style = packed struct(u80) {
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attrs = .{},

    /// Terminal default unstyled text.
    pub const default: Style = .{};

    /// Returns `true` if two styles are bit-for-bit equal.
    pub fn eql(self: Style, other: Style) bool {
        return @as(u80, @bitCast(self)) == @as(u80, @bitCast(other));
    }

    /// Overlays `other` on top of `self` (non-default colors replace, attrs union).
    pub fn merge(self: Style, other: Style) Style {
        return .{
            .fg = if (other.fg.tag != .default) other.fg else self.fg,
            .bg = if (other.bg.tag != .default) other.bg else self.bg,
            .attrs = self.attrs.merge(other.attrs),
        };
    }

    /// Returns a copy with foreground replaced.
    pub fn withFg(self: Style, fg: Color) Style {
        var copy = self;
        copy.fg = fg;
        return copy;
    }

    /// Returns a copy with background replaced.
    pub fn withBg(self: Style, bg: Color) Style {
        var copy = self;
        copy.bg = bg;
        return copy;
    }

    /// Degrades both foreground and background to `depth`.
    pub fn degrade(self: Style, depth: ColorDepth) Style {
        if (depth == .none) return .{};
        return .{
            .fg = self.fg.degrade(depth),
            .bg = self.bg.degrade(depth),
            .attrs = self.attrs,
        };
    }
};

/// Formats the ANSI SGR reset + style sequence for `st` into `out` (zero-alloc when
/// `out` already has capacity).
pub fn appendSgr(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    st: Style,
    depth: ColorDepth,
) Allocator.Error!void {
    var stack_buf: [96]u8 = undefined;
    const seq = formatSgrBuf(&stack_buf, st, depth);
    try out.appendSlice(gpa, seq);
}

/// Formats an ANSI SGR sequence (starting with `\x1b[0` to reset prior state) into
/// `buf` and returns the written slice. Never allocates or fails (`buf.len >= 96`).
pub fn formatSgrBuf(buf: *[96]u8, raw_style: Style, depth: ColorDepth) []const u8 {
    if (depth == .none) {
        buf[0..4].* = "\x1b[0m".*;
        return buf[0..4];
    }
    const st = raw_style.degrade(depth);
    var pos: usize = 0;

    pos = pushLit(buf, pos, "\x1b[0");
    if (st.attrs.bold) pos = pushLit(buf, pos, ";1");
    if (st.attrs.dim) pos = pushLit(buf, pos, ";2");
    if (st.attrs.italic) pos = pushLit(buf, pos, ";3");
    if (st.attrs.underline) pos = pushLit(buf, pos, ";4");
    if (st.attrs.double_underline) pos = pushLit(buf, pos, ";4:2");
    if (st.attrs.curly_underline) pos = pushLit(buf, pos, ";4:3");
    if (st.attrs.blink) pos = pushLit(buf, pos, ";5");
    if (st.attrs.reverse) pos = pushLit(buf, pos, ";7");
    if (st.attrs.hidden) pos = pushLit(buf, pos, ";8");
    if (st.attrs.strike) pos = pushLit(buf, pos, ";9");

    pos = pushColorParam(buf, pos, st.fg, false);
    pos = pushColorParam(buf, pos, st.bg, true);

    buf[pos] = 'm';
    pos += 1;
    return buf[0..pos];
}

/// Compiles an ANSI SGR escape sequence literal for `st` at compile time.
pub fn sgr(comptime st: Style) []const u8 {
    return sgrWithDepth(st, .truecolor);
}

/// Compiles an ANSI SGR escape sequence literal for `st` and `depth` at compile time.
pub fn sgrWithDepth(comptime st: Style, comptime depth: ColorDepth) []const u8 {
    const computed = comptime blk: {
        var tmp: [96]u8 = undefined;
        const slice = formatSgrBuf(&tmp, st, depth);
        var out: [slice.len]u8 = undefined;
        @memcpy(&out, slice);
        break :blk out;
    };
    return &computed;
}

/// One styled text run produced by `markup()` or runtime styled text builders.
pub const StyledRun = struct {
    text: []const u8,
    style: Style = .{},
};

/// Parses a static rich-markup string into a compile-time `[]const StyledRun`.
///
/// Syntax:
/// - `[bold cyan]text[/]` — apply attributes/colors until `[/]` (reset to default)
/// - Foreground colors: `black`, `red`, `green`, `yellow`, `blue`, `magenta`,
///   `cyan`, `white`, `bright_<name>`, or `#RRGGBB`
/// - Background colors: `bg:<color>` (e.g. `bg:blue`, `bg:#1e1e2e`)
/// - Attributes: `bold`, `dim`, `italic`, `underline`, `reverse`, `strike`
/// - Escaped literal `[`: `[[`
pub fn markup(comptime spec: []const u8) []const StyledRun {
    const count = comptime parseMarkupCount(spec);
    const runs = comptime parseMarkupArray(spec, count);
    return &runs;
}

fn parseMarkupCount(comptime spec: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    var text_start: usize = 0;
    while (i < spec.len) {
        if (spec[i] == '[') {
            if (i + 1 < spec.len and spec[i + 1] == '[') {
                if (i > text_start) count += 1;
                count += 1;
                i += 2;
                text_start = i;
                continue;
            }
            if (i > text_start) count += 1;
            const close = findClosingBracket(spec, i + 1);
            _ = parseStyleTag(spec[i + 1 .. close], .{});
            i = close + 1;
            text_start = i;
        } else {
            i += 1;
        }
    }
    if (i > text_start) count += 1;
    return count;
}

fn parseMarkupArray(comptime spec: []const u8, comptime count: usize) [count]StyledRun {
    var out: [count]StyledRun = undefined;
    var out_idx: usize = 0;
    var cur: Style = .{};
    var i: usize = 0;
    var text_start: usize = 0;

    while (i < spec.len) {
        if (spec[i] == '[') {
            if (i + 1 < spec.len and spec[i + 1] == '[') {
                if (i > text_start) {
                    out[out_idx] = .{ .text = spec[text_start..i], .style = cur };
                    out_idx += 1;
                }
                out[out_idx] = .{ .text = "[", .style = cur };
                out_idx += 1;
                i += 2;
                text_start = i;
                continue;
            }
            if (i > text_start) {
                out[out_idx] = .{ .text = spec[text_start..i], .style = cur };
                out_idx += 1;
            }
            const close = findClosingBracket(spec, i + 1);
            cur = parseStyleTag(spec[i + 1 .. close], cur);
            i = close + 1;
            text_start = i;
        } else {
            i += 1;
        }
    }
    if (i > text_start) {
        out[out_idx] = .{ .text = spec[text_start..i], .style = cur };
        out_idx += 1;
    }
    return out;
}

fn findClosingBracket(comptime spec: []const u8, start: usize) usize {
    var i = start;
    while (i < spec.len) : (i += 1) {
        if (spec[i] == ']') return i;
    }
    @compileError("tui.style.markup: unclosed '[' tag in '" ++ spec ++ "'");
}

fn parseStyleTag(comptime body: []const u8, current: Style) Style {
    const trimmed = std.mem.trim(u8, body, " \t");
    if (trimmed.len == 0) {
        @compileError("tui.style.markup: empty '[]' tag");
    }
    if (std.mem.eql(u8, trimmed, "/") or std.mem.eql(u8, trimmed, "reset")) {
        return .{};
    }
    var st = current;
    var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "bold")) {
            st.attrs.bold = true;
        } else if (std.mem.eql(u8, tok, "dim")) {
            st.attrs.dim = true;
        } else if (std.mem.eql(u8, tok, "italic")) {
            st.attrs.italic = true;
        } else if (std.mem.eql(u8, tok, "underline")) {
            st.attrs.underline = true;
        } else if (std.mem.eql(u8, tok, "reverse")) {
            st.attrs.reverse = true;
        } else if (std.mem.eql(u8, tok, "strike")) {
            st.attrs.strike = true;
        } else if (std.mem.startsWith(u8, tok, "bg:")) {
            st.bg = parseColorToken(tok[3..]);
        } else if (std.mem.startsWith(u8, tok, "fg:")) {
            st.fg = parseColorToken(tok[3..]);
        } else {
            st.fg = parseColorToken(tok);
        }
    }
    return st;
}

fn parseColorToken(comptime tok: []const u8) Color {
    if (tok.len == 7 and tok[0] == '#') {
        const val = std.fmt.parseInt(u24, tok[1..], 16) catch
            @compileError("tui.style.markup: invalid hex color '" ++ tok ++ "'");
        return Color.hex(val);
    }
    const named = .{
        .{ "default", Color.default },
        .{ "black", Color.black },
        .{ "red", Color.red },
        .{ "green", Color.green },
        .{ "yellow", Color.yellow },
        .{ "blue", Color.blue },
        .{ "magenta", Color.magenta },
        .{ "cyan", Color.cyan },
        .{ "white", Color.white },
        .{ "bright_black", Color.bright_black },
        .{ "gray", Color.bright_black },
        .{ "bright_red", Color.bright_red },
        .{ "bright_green", Color.bright_green },
        .{ "bright_yellow", Color.bright_yellow },
        .{ "bright_blue", Color.bright_blue },
        .{ "bright_magenta", Color.bright_magenta },
        .{ "bright_cyan", Color.bright_cyan },
        .{ "bright_white", Color.bright_white },
    };
    inline for (named) |entry| {
        if (std.mem.eql(u8, tok, entry[0])) return entry[1];
    }
    @compileError("tui.style.markup: unknown style token '" ++ tok ++ "'");
}

/// Semantic UI theme shared across widgets and frontends (`tau chat`, `tau-assistant`).
pub const Theme = struct {
    text: Style = .{},
    muted: Style = .{ .attrs = .{ .dim = true } },
    accent: Style = .{ .fg = .cyan, .attrs = .{ .bold = true } },
    accent_soft: Style = .{ .fg = .cyan },
    border: Style = .{ .fg = .bright_black },
    border_focus: Style = .{ .fg = .cyan },
    selection: Style = .{ .bg = Color.hex(0x264F78), .fg = .bright_white, .attrs = .{ .bold = true } },
    status_bar: Style = .{ .bg = Color.hex(0x1E222A), .fg = .white },
    panel_bg: Style = .{},
    success: Style = .{ .fg = .green },
    warning: Style = .{ .fg = .yellow },
    err: Style = .{ .fg = .red, .attrs = .{ .bold = true } },
    info: Style = .{ .fg = .blue },
    code_inline: Style = .{ .fg = .bright_cyan, .bg = Color.hex(0x242833) },
    code_block: Style = .{ .fg = .white, .bg = Color.hex(0x1B1F27) },
    diff_add: Style = .{ .fg = .green },
    diff_del: Style = .{ .fg = .red },
    thought: Style = .{ .attrs = .{ .dim = true, .italic = true } },
    tool: Style = .{ .fg = .yellow },
    user_label: Style = .{ .fg = .blue, .attrs = .{ .bold = true } },
    assistant_label: Style = .{ .fg = .green, .attrs = .{ .bold = true } },

    /// Default modern dark theme (TrueColor with automatic degradation).
    pub const dark: Theme = .{};

    /// High-legibility light theme.
    pub const light: Theme = .{
        .text = .{ .fg = .black },
        .muted = .{ .fg = .bright_black },
        .accent = .{ .fg = .blue, .attrs = .{ .bold = true } },
        .accent_soft = .{ .fg = .blue },
        .border = .{ .fg = .bright_black },
        .border_focus = .{ .fg = .blue },
        .selection = .{ .bg = Color.hex(0xCDE3FF), .fg = .black, .attrs = .{ .bold = true } },
        .status_bar = .{ .bg = Color.hex(0xE8ECF2), .fg = .black },
        .code_inline = .{ .fg = .magenta, .bg = Color.hex(0xEFF2F6) },
        .code_block = .{ .fg = .black, .bg = Color.hex(0xF5F7FA) },
    };

    /// Pure ANSI-16 theme (zero TrueColor escapes).
    pub const ansi16: Theme = dark.adapt(.ansi16);

    /// Monochrome / `NO_COLOR` accessible theme (uses bold/dim/reverse only).
    pub const mono: Theme = .{
        .text = .{},
        .muted = .{ .attrs = .{ .dim = true } },
        .accent = .{ .attrs = .{ .bold = true } },
        .accent_soft = .{},
        .border = .{ .attrs = .{ .dim = true } },
        .border_focus = .{ .attrs = .{ .bold = true } },
        .selection = .{ .attrs = .{ .reverse = true, .bold = true } },
        .status_bar = .{ .attrs = .{ .reverse = true } },
        .success = .{ .attrs = .{ .bold = true } },
        .warning = .{ .attrs = .{ .bold = true, .underline = true } },
        .err = .{ .attrs = .{ .reverse = true, .bold = true } },
        .info = .{ .attrs = .{ .italic = true } },
        .code_inline = .{ .attrs = .{ .bold = true } },
        .code_block = .{},
        .diff_add = .{ .attrs = .{ .bold = true } },
        .diff_del = .{ .attrs = .{ .dim = true } },
        .thought = .{ .attrs = .{ .dim = true, .italic = true } },
        .tool = .{ .attrs = .{ .bold = true } },
        .user_label = .{ .attrs = .{ .bold = true } },
        .assistant_label = .{ .attrs = .{ .bold = true, .underline = true } },
    };

    /// Returns a copy of this theme adapted to `depth` (usable at comptime or runtime).
    pub fn adapt(self: Theme, depth: ColorDepth) Theme {
        if (depth == .none) return .mono;
        var out = self;
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            @field(out, name) = @field(self, name).degrade(depth);
        }
        return out;
    }
};

// ---- Internal SGR & color quantization helpers -----------------------------

fn pushLit(buf: *[96]u8, pos: usize, lit: []const u8) usize {
    @memcpy(buf[pos .. pos + lit.len], lit);
    return pos + lit.len;
}

fn pushU8(buf: *[96]u8, start: usize, v: u8) usize {
    var pos = start;
    if (v >= 100) {
        buf[pos] = '0' + (v / 100);
        pos += 1;
    }
    if (v >= 10) {
        buf[pos] = '0' + ((v / 10) % 10);
        pos += 1;
    }
    buf[pos] = '0' + (v % 10);
    return pos + 1;
}

fn pushColorParam(buf: *[96]u8, start: usize, c: Color, is_bg: bool) usize {
    var pos = start;
    switch (c.tag) {
        .default => return pos,
        .ansi16 => {
            const idx = c.r & 0x0F;
            const code: u8 = if (idx < 8)
                (if (is_bg) 40 + idx else 30 + idx)
            else
                (if (is_bg) 100 + (idx - 8) else 90 + (idx - 8));
            buf[pos] = ';';
            pos += 1;
            return pushU8(buf, pos, code);
        },
        .indexed256 => {
            pos = pushLit(buf, pos, if (is_bg) ";48;5;" else ";38;5;");
            return pushU8(buf, pos, c.r);
        },
        .rgb => {
            pos = pushLit(buf, pos, if (is_bg) ";48;2;" else ";38;2;");
            pos = pushU8(buf, pos, c.r);
            buf[pos] = ';';
            pos += 1;
            pos = pushU8(buf, pos, c.g);
            buf[pos] = ';';
            pos += 1;
            return pushU8(buf, pos, c.b);
        },
    }
}

/// Maps 24-bit RGB to nearest xterm 256-color index (6x6x6 cube + 24-step gray ramp).
fn rgbTo256(r: u8, g: u8, b: u8) u8 {
    // Check if near-grayscale first.
    const max_c = @max(r, @max(g, b));
    const min_c = @min(r, @min(g, b));
    if (max_c - min_c < 10) {
        if (r < 8) return 16;
        if (r > 248) return 231;
        const gray_idx: u8 = @intCast((@as(u16, r - 8) * 24) / 247);
        return @as(u8, 232) + @min(gray_idx, @as(u8, 23));
    }
    const ri: u8 = @intCast((@as(u16, r) * 5 + 127) / 255);
    const gi: u8 = @intCast((@as(u16, g) * 5 + 127) / 255);
    const bi: u8 = @intCast((@as(u16, b) * 5 + 127) / 255);
    return 16 + 36 * ri + 6 * gi + bi;
}

const ansi16_palette = [16][3]u8{
    .{ 0, 0, 0 },     .{ 170, 0, 0 },    .{ 0, 170, 0 },    .{ 170, 85, 0 },
    .{ 0, 0, 170 },   .{ 170, 0, 170 },  .{ 0, 170, 170 },  .{ 170, 170, 170 },
    .{ 85, 85, 85 },  .{ 255, 85, 85 },  .{ 85, 255, 85 },  .{ 255, 255, 85 },
    .{ 85, 85, 255 }, .{ 255, 85, 255 }, .{ 85, 255, 255 }, .{ 255, 255, 255 },
};

fn rgbTo16(r: u8, g: u8, b: u8) u4 {
    var best: u4 = 0;
    var best_dist: u32 = std.math.maxInt(u32);
    for (ansi16_palette, 0..) |p, idx| {
        const dr: i32 = @as(i32, r) - @as(i32, p[0]);
        const dg: i32 = @as(i32, g) - @as(i32, p[1]);
        const db: i32 = @as(i32, b) - @as(i32, p[2]);
        const d: u32 = @intCast(dr * dr + dg * dg + db * db);
        if (d < best_dist) {
            best_dist = d;
            best = @intCast(idx);
        }
    }
    return best;
}

fn index256To16(idx: u8) u4 {
    if (idx < 16) return @intCast(idx);
    if (idx >= 232) {
        const gray: u8 = 8 + (idx - 232) * 10;
        return rgbTo16(gray, gray, gray);
    }
    const cube = idx - 16;
    const ri = cube / 36;
    const gi = (cube / 6) % 6;
    const bi = cube % 6;
    const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
    return rgbTo16(levels[ri], levels[gi], levels[bi]);
}

// ---- Unit tests ------------------------------------------------------------

test "Color and Style pack tightly and compile SGR literals at comptime" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Color));
    try std.testing.expectEqual(@as(usize, 2), @sizeOf(Attrs));
    try std.testing.expectEqual(@as(usize, 80), @bitSizeOf(Style));

    const bold_cyan = sgr(.{ .fg = .cyan, .attrs = .{ .bold = true } });
    try std.testing.expectEqualStrings("\x1b[0;1;36m", bold_cyan);

    const rgb_seq = sgr(.{ .fg = Color.hex(0xFF8010), .bg = Color.indexed(235), .attrs = .{ .italic = true } });
    try std.testing.expectEqualStrings("\x1b[0;3;38;2;255;128;16;48;5;235m", rgb_seq);

    const degraded = sgrWithDepth(.{ .fg = Color.hex(0xFF0000) }, .ansi16);
    try std.testing.expectEqualStrings("\x1b[0;31m", degraded);
    const degraded_bright = sgrWithDepth(.{ .fg = Color.hex(0xFF5555) }, .ansi16);
    try std.testing.expectEqualStrings("\x1b[0;91m", degraded_bright);
}

test "comptime markup parses rich spans, hex colors, bg, and escaped brackets" {
    const runs = markup("[bold cyan]tau[/] [dim bg:#102030]v2[/] [[ok]]");
    try std.testing.expectEqual(@as(usize, 6), runs.len);
    try std.testing.expectEqualStrings("tau", runs[0].text);
    try std.testing.expect(runs[0].style.attrs.bold);
    try std.testing.expect(runs[0].style.fg.eql(.cyan));
    try std.testing.expectEqualStrings(" ", runs[1].text);
    try std.testing.expect(runs[1].style.eql(.default));
    try std.testing.expectEqualStrings("v2", runs[2].text);
    try std.testing.expect(runs[2].style.attrs.dim);
    try std.testing.expect(runs[2].style.bg.eql(Color.hex(0x102030)));
    try std.testing.expectEqualStrings(" ", runs[3].text);
    try std.testing.expectEqualStrings("[", runs[4].text);
    try std.testing.expectEqualStrings("ok]]", runs[5].text);
}

test "Theme.adapt degrades cleanly across color depths" {
    const t256 = Theme.dark.adapt(.ansi256);
    try std.testing.expectEqual(Color.Tag.indexed256, t256.selection.bg.tag);
    const t16 = Theme.dark.adapt(.ansi16);
    try std.testing.expectEqual(Color.Tag.ansi16, t16.selection.bg.tag);
    const tnone = Theme.dark.adapt(.none);
    try std.testing.expect(tnone.selection.attrs.reverse);
}
