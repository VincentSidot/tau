//! Pure-Zig zero-dependency anti-aliased vector math rasterizer and RFC-2083
//! RGBA8 PNG encoder powering `src/tui/widgets/math_png.zig`.
//!
//! Draws smooth SDF-antialiased strokes and quadratic Bézier curves at any
//! pixel size (supporting italic math variables, scaled superscripts/subscripts,
//! tall `∫`/`∑`/`∏`, diagonal `√` vinculums, and stretchable `\left...\right`
//! delimiters) with zero external font or image libraries.

const std = @import("std");
const graphics = @import("../graphics.zig");

const Allocator = std.mem.Allocator;

/// Premultiplied-ready 8-bit RGBA color.
pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    /// Fully transparent pixel (used for clipboard PNG exports).
    pub const transparent: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    /// Crisp off-white math ink for dark terminal themes.
    pub const ink_light: Rgba = .{ .r = 236, .g = 240, .b = 248, .a = 255 };
    /// Soft cyan accent ink for operators, delimiters, and radicals.
    pub const accent_cyan: Rgba = .{ .r = 128, .g = 206, .b = 255, .a = 255 };
    /// Dark card background matching `Theme.dark.code_block.bg` for opaque `z=1` overlays.
    pub const card_dark: Rgba = .{ .r = 28, .g = 32, .b = 42, .a = 255 };
    /// Subtle left accent bar color on math cards.
    pub const bar_accent: Rgba = .{ .r = 96, .g = 172, .b = 248, .a = 255 };
};

/// Errors returned by `Canvas` / PNG encoding.
pub const PngEncodeError = Allocator.Error || error{InvalidDimensions};

/// Anti-aliased RGBA8 pixel canvas.
pub const Canvas = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    /// Allocates a `width x height` RGBA8 canvas filled with `bg`.
    pub fn init(gpa: Allocator, width: u32, height: u32, bg: Rgba) PngEncodeError!Canvas {
        if (width == 0 or height == 0 or width > 4096 or height > 2048) return error.InvalidDimensions;
        const total = @as(usize, width) * @as(usize, height) * 4;
        const pixels = try gpa.alloc(u8, total);
        var i: usize = 0;
        while (i < total) : (i += 4) {
            pixels[i] = bg.r;
            pixels[i + 1] = bg.g;
            pixels[i + 2] = bg.b;
            pixels[i + 3] = bg.a;
        }
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    /// Releases pixel storage.
    pub fn deinit(self: *Canvas, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.pixels = &.{};
        self.width = 0;
        self.height = 0;
    }

    /// Alpha-blends `col` scaled by `coverage` (`0.0..1.0`) onto `(px, py)`.
    pub fn blendPixel(self: *Canvas, px: i32, py: i32, col: Rgba, coverage: f32) void {
        if (px < 0 or py < 0 or px >= @as(i32, @intCast(self.width)) or py >= @as(i32, @intCast(self.height))) return;
        const sa = std.math.clamp(coverage, 0.0, 1.0) * (@as(f32, @floatFromInt(col.a)) / 255.0);
        if (sa <= 0.002) return;

        const idx = (@as(usize, @intCast(py)) * @as(usize, self.width) + @as(usize, @intCast(px))) * 4;
        const da = @as(f32, @floatFromInt(self.pixels[idx + 3])) / 255.0;
        const out_a = sa + da * (1.0 - sa);
        if (out_a <= 0.0001) return;

        const dr = @as(f32, @floatFromInt(self.pixels[idx]));
        const dg = @as(f32, @floatFromInt(self.pixels[idx + 1]));
        const db = @as(f32, @floatFromInt(self.pixels[idx + 2]));
        const sr = @as(f32, @floatFromInt(col.r));
        const sg = @as(f32, @floatFromInt(col.g));
        const sb = @as(f32, @floatFromInt(col.b));

        const inv = 1.0 - sa;
        self.pixels[idx] = toU8((sr * sa + dr * da * inv) / out_a);
        self.pixels[idx + 1] = toU8((sg * sa + dg * da * inv) / out_a);
        self.pixels[idx + 2] = toU8((sb * sa + db * da * inv) / out_a);
        self.pixels[idx + 3] = toU8(out_a * 255.0);
    }

    /// Fills an axis-aligned rectangle with `col`.
    pub fn fillRect(self: *Canvas, x: f32, y: f32, w: f32, h: f32, col: Rgba) void {
        if (w <= 0 or h <= 0) return;
        const x0: i32 = @intFromFloat(@floor(x));
        const y0: i32 = @intFromFloat(@floor(y));
        const x1: i32 = @intFromFloat(@ceil(x + w));
        const y1: i32 = @intFromFloat(@ceil(y + h));
        var py = y0;
        while (py < y1) : (py += 1) {
            const cy = @min(@as(f32, @floatFromInt(py + 1)), y + h) - @max(@as(f32, @floatFromInt(py)), y);
            if (cy <= 0) continue;
            var px = x0;
            while (px < x1) : (px += 1) {
                const cx = @min(@as(f32, @floatFromInt(px + 1)), x + w) - @max(@as(f32, @floatFromInt(px)), x);
                if (cx > 0) self.blendPixel(px, py, col, cx * cy);
            }
        }
    }

    /// Draws an SDF anti-aliased capsule (line segment with rounded caps) of half-width `radius`.
    pub fn drawCapsule(self: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, radius: f32, col: Rgba) void {
        const pad = radius + 1.25;
        const min_x: i32 = @intFromFloat(@floor(@min(x0, x1) - pad));
        const max_x: i32 = @intFromFloat(@ceil(@max(x0, x1) + pad));
        const min_y: i32 = @intFromFloat(@floor(@min(y0, y1) - pad));
        const max_y: i32 = @intFromFloat(@ceil(@max(y0, y1) + pad));

        const vx = x1 - x0;
        const vy = y1 - y0;
        const len2 = vx * vx + vy * vy;

        var py = min_y;
        while (py <= max_y) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            var px = min_x;
            while (px <= max_x) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                var t: f32 = 0.0;
                if (len2 > 1e-6) {
                    t = std.math.clamp(((fx - x0) * vx + (fy - y0) * vy) / len2, 0.0, 1.0);
                }
                const dx = fx - (x0 + vx * t);
                const dy = fy - (y0 + vy * t);
                const dist = @sqrt(dx * dx + dy * dy);
                const cov = std.math.clamp(radius + 0.65 - dist, 0.0, 1.0);
                if (cov > 0.0) self.blendPixel(px, py, col, cov);
            }
        }
    }

    /// Draws an anti-aliased quadratic Bézier curve `(x0,y0) -> (cx,cy) -> (x1,y1)`.
    pub fn drawQuadBezier(
        self: *Canvas,
        x0: f32,
        y0: f32,
        cx: f32,
        cy: f32,
        x1: f32,
        y1: f32,
        radius: f32,
        col: Rgba,
    ) void {
        const steps: usize = 8;
        var px = x0;
        var py = y0;
        for (1..steps + 1) |s| {
            const t = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
            const u = 1.0 - t;
            const nx = u * u * x0 + 2.0 * u * t * cx + t * t * x1;
            const ny = u * u * y0 + 2.0 * u * t * cy + t * t * y1;
            self.drawCapsule(px, py, nx, ny, radius, col);
            px = nx;
            py = ny;
        }
    }

    /// Draws a crisp pixel-aligned horizontal bar (fraction bar, overbar, vinculum).
    pub fn drawHBar(self: *Canvas, x0: f32, y: f32, x1: f32, thickness: f32, col: Rgba) void {
        self.fillRect(x0, y - thickness * 0.5, x1 - x0, thickness, col);
    }

    /// Draws a smooth curved integral sign `∫` spanning height `h` starting at `(x, y)`.
    pub fn drawTallIntegral(self: *Canvas, x: f32, y: f32, h: f32, col: Rgba) void {
        const r = std.math.clamp(h * 0.032, 0.9, 1.8);
        const w = @max(10.0, h * 0.34);
        const mid_x = x + w * 0.52;
        self.drawQuadBezier(x + w * 0.95, y + h * 0.06, x + w * 0.62, y, mid_x, y + h * 0.24, r, col);
        self.drawCapsule(mid_x, y + h * 0.24, mid_x - w * 0.04, y + h * 0.76, r * 1.05, col);
        self.drawQuadBezier(mid_x - w * 0.04, y + h * 0.76, x + w * 0.38, y + h, x + w * 0.05, y + h * 0.94, r, col);
    }

    /// Draws a geometric display summation `∑` or product `∏` symbol.
    pub fn drawBigOperator(self: *Canvas, kind: enum { sum, prod }, x: f32, y: f32, w: f32, h: f32, col: Rgba) void {
        const r = std.math.clamp(h * 0.042, 0.9, 1.7);
        switch (kind) {
            .sum => {
                self.drawCapsule(x + w, y + r, x + r, y + r, r, col);
                self.drawCapsule(x + r, y + r, x + w * 0.56, y + h * 0.5, r, col);
                self.drawCapsule(x + w * 0.56, y + h * 0.5, x + r, y + h - r, r, col);
                self.drawCapsule(x + r, y + h - r, x + w, y + h - r, r, col);
            },
            .prod => {
                self.drawHBar(x, y + r, x + w, r * 2.1, col);
                self.drawCapsule(x + w * 0.24, y + r, x + w * 0.24, y + h - r, r, col);
                self.drawCapsule(x + w * 0.76, y + r, x + w * 0.76, y + h - r, r, col);
            },
        }
    }

    /// Draws a diagonal square-root radical + top overbar wrapping `(inner_w, inner_h)`.
    pub fn drawRadical(self: *Canvas, x: f32, y: f32, radical_w: f32, inner_w: f32, inner_h: f32, col: Rgba) void {
        const r = std.math.clamp(inner_h * 0.04, 0.85, 1.5);
        const top_y = y + r + 1.0;
        const bot_y = y + inner_h - r;
        const tick_y = y + inner_h * 0.60;
        self.drawCapsule(x + 1.0, tick_y, x + radical_w * 0.26, tick_y - inner_h * 0.08, r, col);
        self.drawCapsule(x + radical_w * 0.26, tick_y - inner_h * 0.08, x + radical_w * 0.56, bot_y, r * 1.15, col);
        self.drawCapsule(x + radical_w * 0.56, bot_y, x + radical_w, top_y, r, col);
        self.drawHBar(x + radical_w, top_y, x + radical_w + inner_w + 3.0, r * 1.7, col);
    }

    /// Draws a stretchable delimiter `(`, `)`, `[`, `]`, `{`, `}`, or `|` spanning height `h`.
    pub fn drawStretchDelim(self: *Canvas, delim: u8, x: f32, y: f32, w: f32, h: f32, col: Rgba) void {
        const r = std.math.clamp(h * 0.028, 0.85, 1.6);
        switch (delim) {
            '(' => self.drawQuadBezier(x + w * 0.85, y + r, x + w * 0.08, y + h * 0.5, x + w * 0.85, y + h - r, r, col),
            ')' => self.drawQuadBezier(x + w * 0.15, y + r, x + w * 0.92, y + h * 0.5, x + w * 0.15, y + h - r, r, col),
            '[' => {
                self.drawCapsule(x + w * 0.85, y + r, x + w * 0.25, y + r, r, col);
                self.drawCapsule(x + w * 0.25, y + r, x + w * 0.25, y + h - r, r, col);
                self.drawCapsule(x + w * 0.25, y + h - r, x + w * 0.85, y + h - r, r, col);
            },
            ']' => {
                self.drawCapsule(x + w * 0.15, y + r, x + w * 0.75, y + r, r, col);
                self.drawCapsule(x + w * 0.75, y + r, x + w * 0.75, y + h - r, r, col);
                self.drawCapsule(x + w * 0.75, y + h - r, x + w * 0.15, y + h - r, r, col);
            },
            '{' => {
                const mx = x + w * 0.55;
                const my = y + h * 0.5;
                self.drawQuadBezier(x + w * 0.9, y + r, mx, y + r, mx, y + h * 0.25, r, col);
                self.drawQuadBezier(mx, y + h * 0.25, mx, my, x + w * 0.12, my, r, col);
                self.drawQuadBezier(x + w * 0.12, my, mx, my, mx, y + h * 0.75, r, col);
                self.drawQuadBezier(mx, y + h * 0.75, mx, y + h - r, x + w * 0.9, y + h - r, r, col);
            },
            '}' => {
                const mx = x + w * 0.45;
                const my = y + h * 0.5;
                self.drawQuadBezier(x + w * 0.1, y + r, mx, y + r, mx, y + h * 0.25, r, col);
                self.drawQuadBezier(mx, y + h * 0.25, mx, my, x + w * 0.88, my, r, col);
                self.drawQuadBezier(x + w * 0.88, my, mx, my, mx, y + h * 0.75, r, col);
                self.drawQuadBezier(mx, y + h * 0.75, mx, y + h - r, x + w * 0.1, y + h - r, r, col);
            },
            '|' => self.drawCapsule(x + w * 0.5, y + r, x + w * 0.5, y + h - r, r, col),
            else => {},
        }
    }

    /// Draws one Unicode codepoint using the embedded vector math stroke font and returns advance width.
    pub fn drawGlyph(self: *Canvas, cp: u21, x: f32, y: f32, size: f32, italic: bool, col: Rgba) f32 {
        const spec = lookupGlyph(cp);
        const adv = spec.advance * size;
        if (spec.ops.len == 0) return adv;

        const r = std.math.clamp(size * 0.048, 0.72, 1.55);
        const sx = size / 12.0;
        const sy = size / 12.0;
        const slant: f32 = if (italic) 0.16 else 0.0;

        var i: usize = 0;
        while (i < spec.ops.len) {
            switch (spec.ops[i]) {
                'L' => {
                    if (i + 4 >= spec.ops.len) break;
                    const p0 = xf(x, y, spec.ops[i + 1], spec.ops[i + 2], sx, sy, slant);
                    const p1 = xf(x, y, spec.ops[i + 3], spec.ops[i + 4], sx, sy, slant);
                    self.drawCapsule(p0.x, p0.y, p1.x, p1.y, r, col);
                    i += 5;
                },
                'Q' => {
                    if (i + 6 >= spec.ops.len) break;
                    const p0 = xf(x, y, spec.ops[i + 1], spec.ops[i + 2], sx, sy, slant);
                    const pc = xf(x, y, spec.ops[i + 3], spec.ops[i + 4], sx, sy, slant);
                    const p1 = xf(x, y, spec.ops[i + 5], spec.ops[i + 6], sx, sy, slant);
                    self.drawQuadBezier(p0.x, p0.y, pc.x, pc.y, p1.x, p1.y, r, col);
                    i += 7;
                },
                'D' => {
                    if (i + 2 >= spec.ops.len) break;
                    const p = xf(x, y, spec.ops[i + 1], spec.ops[i + 2], sx, sy, slant);
                    self.drawCapsule(p.x, p.y, p.x, p.y, r * 1.25, col);
                    i += 3;
                },
                else => i += 1,
            }
        }
        return adv;
    }

    /// Encodes the RGBA8 canvas into an RFC-2083 compliant PNG byte slice (caller owns memory).
    pub fn encodePngRgba(self: *const Canvas, gpa: Allocator) PngEncodeError![]u8 {
        if (self.width == 0 or self.height == 0) return error.InvalidDimensions;
        const row_bytes: usize = @as(usize, self.width) * 4;
        const raw_len: usize = @as(usize, self.height) * (1 + row_bytes);
        const raw = try gpa.alloc(u8, raw_len);
        defer gpa.free(raw);

        for (0..self.height) |row| {
            const dst = raw[row * (1 + row_bytes) ..][0 .. 1 + row_bytes];
            dst[0] = 0; // PNG filter type 0 (None)
            @memcpy(dst[1..], self.pixels[row * row_bytes ..][0..row_bytes]);
        }

        const max_block: usize = 65535;
        const n_blocks: usize = @max(1, (raw.len + max_block - 1) / max_block);
        const zlib_len: usize = 2 + raw.len + n_blocks * 5 + 4;
        const zlib = try gpa.alloc(u8, zlib_len);
        defer gpa.free(zlib);

        var zp: usize = 0;
        zlib[zp] = 0x78;
        zlib[zp + 1] = 0x01;
        zp += 2;

        var off: usize = 0;
        while (off < raw.len) {
            const blen: u16 = @intCast(@min(max_block, raw.len - off));
            const is_final: u8 = if (off + blen >= raw.len) 1 else 0;
            zlib[zp] = is_final;
            zp += 1;
            std.mem.writeInt(u16, zlib[zp..][0..2], blen, .little);
            zp += 2;
            std.mem.writeInt(u16, zlib[zp..][0..2], ~blen, .little);
            zp += 2;
            @memcpy(zlib[zp..][0..blen], raw[off..][0..blen]);
            zp += blen;
            off += blen;
        }
        std.mem.writeInt(u32, zlib[zp..][0..4], std.hash.Adler32.hash(raw), .big);
        zp += 4;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], self.width, .big);
        std.mem.writeInt(u32, ihdr[4..8], self.height, .big);
        ihdr[8] = 8; // 8-bit channel depth
        ihdr[9] = 6; // RGBA
        ihdr[10] = 0;
        ihdr[11] = 0;
        ihdr[12] = 0;
        try appendPngChunk(gpa, &out, "IHDR", &ihdr);
        try appendPngChunk(gpa, &out, "IDAT", zlib[0..zp]);
        try appendPngChunk(gpa, &out, "IEND", &.{});
        return out.toOwnedSlice(gpa);
    }
};

/// Returns the advance width in pixels of `cp` at font height `size`.
pub fn glyphAdvance(cp: u21, size: f32) f32 {
    return lookupGlyph(cp).advance * size;
}

/// Measures the horizontal advance width of a UTF-8 string at font height `size`.
pub fn measureText(text: []const u8, size: f32) f32 {
    var total: f32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(text.len, i + len);
        const cp = decodeCp(text[i..end]);
        total += glyphAdvance(cp, size);
        i = end;
    }
    return total;
}

/// Draws a UTF-8 string onto `canvas` starting at `(x, y)` and returns total advance width.
pub fn drawText(canvas: *Canvas, text: []const u8, x: f32, y: f32, size: f32, italic: bool, col: Rgba) f32 {
    var cx = x;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(text.len, i + len);
        const cp = decodeCp(text[i..end]);
        cx += canvas.drawGlyph(cp, cx, y, size, italic, col);
        i = end;
    }
    return cx - x;
}

// ---- Internal stroke font table --------------------------------------------

const GlyphSpec = struct {
    advance: f32,
    ops: []const u8,
};

fn decodeCp(bytes: []const u8) u21 {
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch '?',
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch '?',
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch '?',
        else => '?',
    };
}

fn xf(ox: f32, oy: f32, gx: u8, gy: u8, sx: f32, sy: f32, slant: f32) struct { x: f32, y: f32 } {
    const fx = @as(f32, @floatFromInt(gx));
    const fy = @as(f32, @floatFromInt(gy));
    return .{
        .x = ox + (fx + (10.0 - fy) * slant) * sx,
        .y = oy + fy * sy,
    };
}

fn toU8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0.0, 255.0));
}

fn appendPngChunk(gpa: Allocator, out: *std.ArrayList(u8), ctype: *const [4]u8, body: []const u8) Allocator.Error!void {
    var len_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_b, @intCast(body.len), .big);
    try out.appendSlice(gpa, &len_b);
    try out.appendSlice(gpa, ctype);
    try out.appendSlice(gpa, body);
    var crc = std.hash.Crc32.init();
    crc.update(ctype);
    crc.update(body);
    var crc_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_b, crc.final(), .big);
    try out.appendSlice(gpa, &crc_b);
}

fn g(adv: f32, ops: []const u8) GlyphSpec {
    return .{ .advance = adv, .ops = ops };
}

fn lookupGlyph(cp: u21) GlyphSpec {
    return switch (cp) {
        ' ' => g(0.32, &.{}),
        // Digits 0-9
        '0' => g(0.58, &.{ 'Q', 4, 1, 1, 5, 4, 10, 'Q', 4, 10, 7, 5, 4, 1 }),
        '1' => g(0.52, &.{ 'L', 2, 3, 4, 1, 'L', 4, 1, 4, 10, 'L', 2, 10, 6, 10 }),
        '2' => g(0.58, &.{ 'Q', 1, 3, 4, 0, 6, 3, 'L', 6, 3, 1, 10, 'L', 1, 10, 7, 10 }),
        '3' => g(0.56, &.{ 'Q', 1, 2, 6, 0, 6, 4, 'Q', 6, 4, 4, 5, 3, 5, 'Q', 3, 5, 7, 6, 6, 9, 'Q', 6, 9, 3, 11, 1, 9 }),
        '4' => g(0.58, &.{ 'L', 5, 10, 5, 1, 'L', 5, 1, 1, 7, 'L', 1, 7, 7, 7 }),
        '5' => g(0.58, &.{ 'L', 6, 1, 1, 1, 'L', 1, 1, 1, 5, 'Q', 1, 5, 7, 4, 6, 8, 'Q', 6, 8, 3, 11, 1, 9 }),
        '6' => g(0.58, &.{ 'Q', 6, 1, 1, 2, 1, 7, 'Q', 1, 7, 1, 10, 4, 10, 'Q', 4, 10, 7, 9, 6, 6, 'Q', 6, 6, 3, 4, 1, 7 }),
        '7' => g(0.56, &.{ 'L', 1, 1, 7, 1, 'L', 7, 1, 3, 10 }),
        '8' => g(0.58, &.{ 'Q', 4, 1, 1, 3, 4, 5, 'Q', 4, 5, 7, 3, 4, 1, 'Q', 4, 5, 1, 8, 4, 10, 'Q', 4, 10, 7, 8, 4, 5 }),
        '9' => g(0.58, &.{ 'Q', 6, 4, 3, 6, 1, 4, 'Q', 1, 4, 2, 1, 5, 1, 'Q', 5, 1, 7, 4, 6, 8, 'Q', 6, 8, 4, 11, 2, 10 }),
        // Uppercase A-Z
        'A' => g(0.68, &.{ 'L', 1, 10, 4, 1, 'L', 4, 1, 7, 10, 'L', 2, 7, 6, 7 }),
        'B' => g(0.64, &.{ 'L', 1, 1, 1, 10, 'Q', 1, 1, 7, 1, 6, 4, 'Q', 6, 4, 4, 5, 1, 5, 'Q', 1, 5, 8, 6, 6, 9, 'Q', 6, 9, 4, 10, 1, 10 }),
        'C' => g(0.64, &.{ 'Q', 7, 2, 2, 0, 1, 5, 'Q', 1, 5, 2, 11, 7, 9 }),
        'D' => g(0.66, &.{ 'L', 1, 1, 1, 10, 'Q', 1, 1, 8, 2, 7, 6, 'Q', 7, 6, 6, 10, 1, 10 }),
        'E' => g(0.60, &.{ 'L', 6, 1, 1, 1, 'L', 1, 1, 1, 10, 'L', 1, 5, 5, 5, 'L', 1, 10, 6, 10 }),
        'F' => g(0.58, &.{ 'L', 6, 1, 1, 1, 'L', 1, 1, 1, 10, 'L', 1, 5, 5, 5 }),
        'G' => g(0.68, &.{ 'Q', 7, 2, 2, 0, 1, 5, 'Q', 1, 5, 2, 11, 7, 9, 'L', 7, 9, 7, 6, 'L', 4, 6, 7, 6 }),
        'H' => g(0.66, &.{ 'L', 1, 1, 1, 10, 'L', 7, 1, 7, 10, 'L', 1, 5, 7, 5 }),
        'I' => g(0.40, &.{ 'L', 2, 1, 5, 1, 'L', 3, 1, 3, 10, 'L', 2, 10, 5, 10 }),
        'J' => g(0.54, &.{ 'L', 5, 1, 5, 8, 'Q', 5, 8, 4, 11, 1, 9 }),
        'K' => g(0.66, &.{ 'L', 1, 1, 1, 10, 'L', 7, 1, 1, 6, 'L', 3, 5, 7, 10 }),
        'L' => g(0.58, &.{ 'L', 1, 1, 1, 10, 'L', 1, 10, 6, 10 }),
        'M' => g(0.76, &.{ 'L', 1, 10, 1, 1, 'L', 1, 1, 4, 6, 'L', 4, 6, 8, 1, 'L', 8, 1, 8, 10 }),
        'N' => g(0.68, &.{ 'L', 1, 10, 1, 1, 'L', 1, 1, 7, 10, 'L', 7, 10, 7, 1 }),
        'O' => g(0.68, &.{ 'Q', 4, 1, 0, 5, 4, 10, 'Q', 4, 10, 8, 5, 4, 1 }),
        'P' => g(0.62, &.{ 'L', 1, 1, 1, 10, 'Q', 1, 1, 8, 1, 6, 5, 'Q', 6, 5, 4, 6, 1, 6 }),
        'Q' => g(0.70, &.{ 'Q', 4, 1, 0, 5, 4, 10, 'Q', 4, 10, 8, 5, 4, 1, 'L', 5, 8, 8, 11 }),
        'R' => g(0.64, &.{ 'L', 1, 1, 1, 10, 'Q', 1, 1, 8, 1, 6, 5, 'Q', 6, 5, 4, 6, 1, 6, 'L', 4, 6, 7, 10 }),
        'S' => g(0.60, &.{ 'Q', 6, 2, 2, 0, 1, 3, 'Q', 1, 3, 2, 5, 5, 6, 'Q', 5, 6, 8, 8, 5, 10, 'Q', 5, 10, 2, 10, 1, 9 }),
        'T' => g(0.62, &.{ 'L', 1, 1, 7, 1, 'L', 4, 1, 4, 10 }),
        'U' => g(0.66, &.{ 'L', 1, 1, 1, 7, 'Q', 1, 7, 4, 11, 7, 7, 'L', 7, 7, 7, 1 }),
        'V' => g(0.66, &.{ 'L', 1, 1, 4, 10, 'L', 4, 10, 7, 1 }),
        'W' => g(0.80, &.{ 'L', 1, 1, 2, 10, 'L', 2, 10, 4, 5, 'L', 4, 5, 6, 10, 'L', 6, 10, 8, 1 }),
        'X' => g(0.66, &.{ 'L', 1, 1, 7, 10, 'L', 7, 1, 1, 10 }),
        'Y' => g(0.64, &.{ 'L', 1, 1, 4, 5, 'L', 7, 1, 4, 5, 'L', 4, 5, 4, 10 }),
        'Z' => g(0.62, &.{ 'L', 1, 1, 7, 1, 'L', 7, 1, 1, 10, 'L', 1, 10, 7, 10 }),
        // Lowercase a-z
        'a' => g(0.56, &.{ 'Q', 2, 4, 6, 3, 6, 6, 'L', 6, 6, 6, 10, 'Q', 6, 6, 1, 6, 1, 8, 'Q', 1, 8, 2, 11, 6, 9 }),
        'b' => g(0.58, &.{ 'L', 1, 1, 1, 10, 'Q', 1, 5, 7, 3, 6, 7, 'Q', 6, 7, 5, 11, 1, 9 }),
        'c' => g(0.52, &.{ 'Q', 6, 5, 2, 3, 1, 7, 'Q', 1, 7, 2, 11, 6, 9 }),
        'd' => g(0.58, &.{ 'L', 6, 1, 6, 10, 'Q', 6, 5, 1, 4, 1, 7, 'Q', 1, 7, 2, 11, 6, 9 }),
        'e' => g(0.54, &.{ 'L', 1, 7, 6, 7, 'Q', 6, 7, 5, 3, 2, 4, 'Q', 2, 4, 0, 8, 3, 10, 'L', 3, 10, 6, 9 }),
        'f' => g(0.42, &.{ 'Q', 5, 1, 3, 0, 3, 3, 'L', 3, 3, 3, 10, 'L', 1, 5, 5, 5 }),
        'g' => g(0.56, &.{ 'Q', 6, 5, 1, 3, 1, 7, 'Q', 1, 7, 2, 10, 6, 8, 'L', 6, 4, 6, 10, 'Q', 6, 10, 5, 13, 1, 12 }),
        'h' => g(0.58, &.{ 'L', 1, 1, 1, 10, 'Q', 1, 6, 5, 3, 6, 6, 'L', 6, 6, 6, 10 }),
        'i' => g(0.32, &.{ 'D', 2, 2, 'L', 2, 4, 2, 10 }),
        'j' => g(0.36, &.{ 'D', 3, 2, 'L', 3, 4, 3, 10, 'Q', 3, 10, 3, 13, 1, 12 }),
        'k' => g(0.54, &.{ 'L', 1, 1, 1, 10, 'L', 6, 4, 1, 7, 'L', 3, 6, 6, 10 }),
        'l' => g(0.32, &.{ 'L', 2, 1, 2, 10 }),
        'm' => g(0.76, &.{ 'L', 1, 4, 1, 10, 'Q', 1, 5, 3, 3, 4, 6, 'L', 4, 6, 4, 10, 'Q', 4, 5, 7, 3, 8, 6, 'L', 8, 6, 8, 10 }),
        'n' => g(0.58, &.{ 'L', 1, 4, 1, 10, 'Q', 1, 6, 5, 3, 6, 6, 'L', 6, 6, 6, 10 }),
        'o' => g(0.56, &.{ 'Q', 4, 4, 0, 7, 4, 10, 'Q', 4, 10, 7, 7, 4, 4 }),
        'p' => g(0.58, &.{ 'L', 1, 4, 1, 12, 'Q', 1, 5, 7, 3, 6, 7, 'Q', 6, 7, 5, 11, 1, 9 }),
        'q' => g(0.58, &.{ 'L', 6, 4, 6, 12, 'Q', 6, 5, 1, 3, 1, 7, 'Q', 1, 7, 2, 11, 6, 9 }),
        'r' => g(0.42, &.{ 'L', 1, 4, 1, 10, 'Q', 1, 6, 3, 4, 5, 4 }),
        's' => g(0.52, &.{ 'Q', 5, 5, 2, 3, 1, 5, 'Q', 1, 5, 2, 7, 4, 7, 'Q', 4, 7, 7, 9, 4, 10, 'Q', 4, 10, 2, 10, 1, 9 }),
        't' => g(0.42, &.{ 'L', 3, 2, 3, 9, 'Q', 3, 9, 4, 10, 5, 10, 'L', 1, 4, 5, 4 }),
        'u' => g(0.58, &.{ 'L', 1, 4, 1, 8, 'Q', 1, 8, 3, 11, 6, 8, 'L', 6, 4, 6, 10 }),
        'v' => g(0.54, &.{ 'L', 1, 4, 3, 10, 'L', 3, 10, 6, 4 }),
        'w' => g(0.74, &.{ 'L', 1, 4, 2, 10, 'L', 2, 10, 4, 6, 'L', 4, 6, 6, 10, 'L', 6, 10, 8, 4 }),
        'x' => g(0.54, &.{ 'L', 1, 4, 6, 10, 'L', 6, 4, 1, 10 }),
        'y' => g(0.54, &.{ 'L', 1, 4, 4, 9, 'L', 6, 4, 2, 12 }),
        'z' => g(0.52, &.{ 'L', 1, 4, 6, 4, 'L', 6, 4, 1, 10, 'L', 1, 10, 6, 10 }),
        // Punctuation & ASCII math operators
        '+' => g(0.62, &.{ 'L', 1, 6, 7, 6, 'L', 4, 3, 4, 9 }),
        '-', 0x2212 => g(0.60, &.{ 'L', 1, 6, 7, 6 }),
        '=' => g(0.64, &.{ 'L', 1, 5, 7, 5, 'L', 1, 8, 7, 8 }),
        '/' => g(0.52, &.{ 'L', 6, 1, 1, 11 }),
        '(' => g(0.42, &.{ 'Q', 4, 1, 1, 6, 4, 11 }),
        ')' => g(0.42, &.{ 'Q', 1, 1, 4, 6, 1, 11 }),
        '[' => g(0.42, &.{ 'L', 4, 1, 2, 1, 'L', 2, 1, 2, 11, 'L', 2, 11, 4, 11 }),
        ']' => g(0.42, &.{ 'L', 1, 1, 3, 1, 'L', 3, 1, 3, 11, 'L', 3, 11, 1, 11 }),
        '{' => g(0.48, &.{ 'Q', 4, 1, 2, 2, 2, 5, 'L', 2, 5, 1, 6, 'L', 1, 6, 2, 7, 'Q', 2, 7, 2, 10, 4, 11 }),
        '}' => g(0.48, &.{ 'Q', 1, 1, 3, 2, 3, 5, 'L', 3, 5, 4, 6, 'L', 4, 6, 3, 7, 'Q', 3, 7, 3, 10, 1, 11 }),
        '|', 0x2502 => g(0.34, &.{ 'L', 2, 1, 2, 11 }),
        ',' => g(0.32, &.{ 'D', 2, 9, 'L', 2, 9, 1, 12 }),
        '.' => g(0.30, &.{ 'D', 2, 10 }),
        ':' => g(0.32, &.{ 'D', 2, 5, 'D', 2, 10 }),
        ';' => g(0.32, &.{ 'D', 2, 5, 'D', 2, 9, 'L', 2, 9, 1, 12 }),
        '!' => g(0.34, &.{ 'L', 2, 1, 2, 7, 'D', 2, 10 }),
        '<' => g(0.62, &.{ 'L', 6, 3, 1, 6, 'L', 1, 6, 6, 9 }),
        '>' => g(0.62, &.{ 'L', 1, 3, 6, 6, 'L', 6, 6, 1, 9 }),
        '*' => g(0.54, &.{ 'L', 4, 2, 4, 7, 'L', 2, 3, 6, 6, 'L', 6, 3, 2, 6 }),
        // Greek & core Unicode math symbols
        0x03B1 => g(0.62, &.{ 'Q', 6, 5, 3, 11, 1, 8, 'Q', 1, 8, 2, 3, 5, 6, 'L', 5, 6, 7, 10 }), // α
        0x03B2 => g(0.58, &.{ 'L', 1, 12, 2, 2, 'Q', 2, 2, 6, 0, 5, 4, 'Q', 5, 4, 4, 5, 2, 5, 'Q', 2, 5, 7, 6, 5, 9, 'Q', 5, 9, 3, 11, 1, 9 }), // β
        0x03B3 => g(0.54, &.{ 'L', 1, 4, 4, 9, 'L', 6, 4, 3, 12 }), // γ
        0x03B4 => g(0.56, &.{ 'Q', 5, 1, 1, 1, 3, 4, 'Q', 3, 4, 7, 7, 4, 10, 'Q', 4, 10, 0, 8, 3, 4 }), // δ
        0x03B5, 0x03F5 => g(0.52, &.{ 'Q', 6, 4, 1, 4, 2, 7, 'Q', 2, 7, 1, 10, 6, 10, 'L', 2, 7, 5, 7 }), // ε
        0x03B8 => g(0.58, &.{ 'Q', 4, 1, 0, 5, 4, 10, 'Q', 4, 10, 7, 5, 4, 1, 'L', 1, 6, 6, 6 }), // θ
        0x03BB => g(0.58, &.{ 'L', 2, 1, 6, 10, 'L', 4, 5, 1, 10 }), // λ
        0x03BC => g(0.60, &.{ 'L', 1, 4, 1, 12, 'Q', 1, 8, 3, 11, 6, 8, 'L', 6, 4, 6, 10 }), // μ
        0x03C0 => g(0.62, &.{ 'L', 1, 4, 7, 4, 'L', 2, 4, 2, 10, 'L', 5, 4, 5, 10 }), // π
        0x03C3 => g(0.60, &.{ 'L', 4, 4, 7, 4, 'Q', 4, 4, 0, 7, 3, 10, 'Q', 3, 10, 7, 8, 4, 4 }), // σ
        0x03C4 => g(0.54, &.{ 'L', 1, 4, 6, 4, 'L', 3, 4, 3, 10 }), // τ
        0x03C6, 0x03D5 => g(0.62, &.{ 'Q', 4, 4, 0, 7, 4, 10, 'Q', 4, 10, 7, 7, 4, 4, 'L', 4, 2, 3, 12 }), // φ
        0x03C8 => g(0.64, &.{ 'L', 4, 2, 4, 12, 'Q', 1, 4, 2, 10, 4, 9, 'Q', 4, 9, 6, 10, 7, 4 }), // ψ
        0x03C9 => g(0.68, &.{ 'Q', 1, 4, 1, 11, 4, 9, 'L', 4, 6, 4, 9, 'Q', 4, 9, 7, 11, 7, 4 }), // ω
        0x0394 => g(0.68, &.{ 'L', 4, 1, 1, 10, 'L', 1, 10, 7, 10, 'L', 7, 10, 4, 1 }), // Δ
        0x03A3, 0x2211 => g(0.66, &.{ 'L', 7, 1, 1, 1, 'L', 1, 1, 5, 5, 'L', 5, 5, 1, 10, 'L', 1, 10, 7, 10 }), // Σ
        0x03A0, 0x220F => g(0.68, &.{ 'L', 1, 1, 7, 1, 'L', 2, 1, 2, 10, 'L', 6, 1, 6, 10 }), // Π
        0x03A9 => g(0.70, &.{ 'L', 1, 10, 3, 10, 'Q', 3, 10, 0, 4, 4, 1, 'Q', 4, 1, 8, 4, 5, 10, 'L', 5, 10, 7, 10 }), // Ω
        0x221E => g(0.76, &.{ 'Q', 4, 6, 1, 3, 1, 6, 'Q', 1, 6, 1, 9, 4, 6, 'Q', 4, 6, 8, 3, 8, 6, 'Q', 8, 6, 8, 9, 4, 6 }), // ∞
        0x2202 => g(0.58, &.{ 'Q', 2, 2, 6, 0, 6, 6, 'Q', 6, 6, 4, 11, 1, 9, 'Q', 1, 9, 1, 5, 6, 6 }), // ∂
        0x2207 => g(0.68, &.{ 'L', 1, 1, 7, 1, 'L', 7, 1, 4, 10, 'L', 4, 10, 1, 1 }), // ∇
        0x221A => g(0.62, &.{ 'L', 1, 6, 3, 10, 'L', 3, 10, 6, 1, 'L', 6, 1, 8, 1 }), // √
        0x222B => g(0.50, &.{ 'Q', 5, 1, 3, 0, 3, 4, 'L', 3, 4, 3, 8, 'Q', 3, 8, 3, 12, 1, 11 }), // ∫
        0x2264 => g(0.62, &.{ 'L', 6, 2, 1, 5, 'L', 1, 5, 6, 8, 'L', 1, 10, 6, 10 }), // ≤
        0x2265 => g(0.62, &.{ 'L', 1, 2, 6, 5, 'L', 6, 5, 1, 8, 'L', 1, 10, 6, 10 }), // ≥
        0x2260 => g(0.64, &.{ 'L', 1, 5, 7, 5, 'L', 1, 8, 7, 8, 'L', 6, 2, 2, 10 }), // ≠
        0x2248 => g(0.66, &.{ 'Q', 1, 5, 2, 3, 4, 5, 'Q', 4, 5, 6, 7, 7, 5, 'Q', 1, 8, 2, 6, 4, 8, 'Q', 4, 8, 6, 10, 7, 8 }), // ≈
        0x2208 => g(0.62, &.{ 'Q', 6, 3, 1, 3, 1, 6, 'Q', 1, 6, 1, 9, 6, 9, 'L', 1, 6, 6, 6 }), // ∈
        0x2192 => g(0.74, &.{ 'L', 1, 6, 8, 6, 'L', 6, 4, 8, 6, 'L', 6, 8, 8, 6 }), // →
        0x2190 => g(0.74, &.{ 'L', 1, 6, 8, 6, 'L', 3, 4, 1, 6, 'L', 3, 8, 1, 6 }), // ←
        0x2194 => g(0.80, &.{ 'L', 1, 6, 8, 6, 'L', 3, 4, 1, 6, 'L', 3, 8, 1, 6, 'L', 6, 4, 8, 6, 'L', 6, 8, 8, 6 }), // ↔
        0x2191 => g(0.52, &.{ 'L', 4, 1, 4, 10, 'L', 2, 3, 4, 1, 'L', 6, 3, 4, 1 }), // ↑
        0x2193 => g(0.52, &.{ 'L', 4, 1, 4, 10, 'L', 2, 8, 4, 10, 'L', 6, 8, 4, 10 }), // ↓
        0x21A6 => g(0.78, &.{ 'L', 1, 4, 1, 8, 'L', 1, 6, 8, 6, 'L', 6, 4, 8, 6, 'L', 6, 8, 8, 6 }), // ↦
        0x21D2 => g(0.76, &.{ 'L', 1, 5, 7, 5, 'L', 1, 7, 7, 7, 'L', 5, 3, 8, 6, 'L', 5, 9, 8, 6 }), // ⇒
        0x21D0 => g(0.76, &.{ 'L', 2, 5, 8, 5, 'L', 2, 7, 8, 7, 'L', 4, 3, 1, 6, 'L', 4, 9, 1, 6 }), // ⇐
        0x21D4 => g(0.82, &.{ 'L', 2, 5, 7, 5, 'L', 2, 7, 7, 7, 'L', 4, 3, 1, 6, 'L', 4, 9, 1, 6, 'L', 5, 3, 8, 6, 'L', 5, 9, 8, 6 }), // ⇔
        0x27F6 => g(0.92, &.{ 'L', 1, 6, 10, 6, 'L', 8, 4, 10, 6, 'L', 8, 8, 10, 6 }), // ⟶
        0x27F5 => g(0.92, &.{ 'L', 1, 6, 10, 6, 'L', 3, 4, 1, 6, 'L', 3, 8, 1, 6 }), // ⟵
        0x27F7 => g(0.96, &.{ 'L', 1, 6, 10, 6, 'L', 3, 4, 1, 6, 'L', 3, 8, 1, 6, 'L', 8, 4, 10, 6, 'L', 8, 8, 10, 6 }), // ⟷
        0x27FC => g(0.94, &.{ 'L', 1, 4, 1, 8, 'L', 1, 6, 10, 6, 'L', 8, 4, 10, 6, 'L', 8, 8, 10, 6 }), // ⟼
        0x27F9 => g(0.94, &.{ 'L', 1, 5, 9, 5, 'L', 1, 7, 9, 7, 'L', 7, 3, 10, 6, 'L', 7, 9, 10, 6 }), // ⟹
        0x27F8 => g(0.94, &.{ 'L', 2, 5, 10, 5, 'L', 2, 7, 10, 7, 'L', 4, 3, 1, 6, 'L', 4, 9, 1, 6 }), // ⟸
        0x27FA => g(0.98, &.{ 'L', 2, 5, 9, 5, 'L', 2, 7, 9, 7, 'L', 4, 3, 1, 6, 'L', 4, 9, 1, 6, 'L', 7, 3, 10, 6, 'L', 7, 9, 10, 6 }), // ⟺
        0x2200 => g(0.68, &.{ 'L', 1, 1, 4, 10, 'L', 4, 10, 7, 1, 'L', 2, 4, 6, 4 }), // ∀
        0x2203 => g(0.60, &.{ 'L', 1, 1, 6, 1, 'L', 6, 1, 6, 10, 'L', 1, 5, 6, 5, 'L', 1, 10, 6, 10 }), // ∃
        0x2209 => g(0.62, &.{ 'Q', 6, 3, 1, 3, 1, 6, 'Q', 1, 6, 1, 9, 6, 9, 'L', 1, 6, 6, 6, 'L', 6, 2, 1, 10 }), // ∉
        0x2282 => g(0.62, &.{ 'Q', 6, 3, 1, 3, 1, 6, 'Q', 1, 6, 1, 9, 6, 9 }), // ⊂
        0x2286 => g(0.62, &.{ 'Q', 6, 2, 1, 2, 1, 5, 'Q', 1, 5, 1, 8, 6, 8, 'L', 1, 10, 6, 10 }), // ⊆
        0x2283 => g(0.62, &.{ 'Q', 1, 3, 6, 3, 6, 6, 'Q', 6, 6, 6, 9, 1, 9 }), // ⊃
        0x2287 => g(0.62, &.{ 'Q', 1, 2, 6, 2, 6, 5, 'Q', 6, 5, 6, 8, 1, 8, 'L', 1, 10, 6, 10 }), // ⊇
        0x222A => g(0.62, &.{ 'L', 1, 3, 1, 7, 'Q', 1, 7, 4, 11, 7, 7, 'L', 7, 7, 7, 3 }), // ∪
        0x2229 => g(0.62, &.{ 'L', 1, 10, 1, 6, 'Q', 1, 6, 4, 2, 7, 6, 'L', 7, 6, 7, 10 }), // ∩
        0x2205 => g(0.64, &.{ 'Q', 4, 2, 1, 6, 4, 9, 'Q', 4, 9, 7, 6, 4, 2, 'L', 7, 1, 1, 10 }), // ∅
        0x2227 => g(0.60, &.{ 'L', 1, 9, 4, 3, 'L', 4, 3, 7, 9 }), // ∧
        0x2228 => g(0.60, &.{ 'L', 1, 3, 4, 9, 'L', 4, 9, 7, 3 }), // ∨
        0x00AC => g(0.60, &.{ 'L', 1, 5, 6, 5, 'L', 6, 5, 6, 9 }), // ¬
        0x2261 => g(0.64, &.{ 'L', 1, 4, 7, 4, 'L', 1, 6, 7, 6, 'L', 1, 9, 7, 9 }), // ≡
        0x22A5 => g(0.62, &.{ 'L', 4, 2, 4, 10, 'L', 1, 10, 7, 10 }), // ⊥
        0x2225 => g(0.46, &.{ 'L', 2, 1, 2, 10, 'L', 5, 1, 5, 10 }), // ∥
        0x2026 => g(0.66, &.{ 'D', 1, 10, 'D', 4, 10, 'D', 7, 10 }), // …
        0x22EF => g(0.66, &.{ 'D', 1, 6, 'D', 4, 6, 'D', 7, 6 }), // ⋯
        0x00F7 => g(0.62, &.{ 'L', 1, 6, 7, 6, 'D', 4, 3, 'D', 4, 9 }), // ÷
        0x2213 => g(0.62, &.{ 'L', 1, 3, 7, 3, 'L', 1, 7, 7, 7, 'L', 4, 5, 4, 10 }), // ∓
        0x00B1 => g(0.62, &.{ 'L', 1, 5, 7, 5, 'L', 4, 2, 4, 8, 'L', 1, 10, 7, 10 }), // ±
        0x00D7 => g(0.60, &.{ 'L', 1, 3, 6, 9, 'L', 6, 3, 1, 9 }), // ×
        0x00B7 => g(0.36, &.{ 'D', 2, 6 }), // ·
        0x211D => g(0.68, &.{ 'L', 1, 1, 1, 10, 'L', 2, 1, 2, 10, 'Q', 2, 1, 8, 1, 6, 5, 'Q', 6, 5, 4, 6, 2, 6, 'L', 4, 6, 7, 10 }), // ℝ
        0x2115 => g(0.70, &.{ 'L', 1, 10, 1, 1, 'L', 1, 1, 6, 10, 'L', 2, 1, 7, 10, 'L', 7, 10, 7, 1 }), // ℕ
        0x2124 => g(0.66, &.{ 'L', 1, 1, 7, 1, 'L', 6, 1, 1, 10, 'L', 7, 1, 2, 10, 'L', 1, 10, 7, 10 }), // ℤ
        0x2102 => g(0.66, &.{ 'Q', 7, 2, 2, 0, 1, 5, 'Q', 1, 5, 2, 11, 7, 9, 'L', 2, 2, 2, 9 }), // ℂ
        else => g(0.52, &.{ 'L', 1, 2, 5, 2, 'L', 5, 2, 5, 9, 'L', 5, 9, 1, 9, 'L', 1, 9, 1, 2 }),
    };
}

// ---- Unit tests ------------------------------------------------------------

test "Canvas rasterizes anti-aliased math glyphs and encodes valid RGBA PNG" {
    const gpa = std.testing.allocator;
    var canvas = try Canvas.init(gpa, 128, 48, Rgba.card_dark);
    defer canvas.deinit(gpa);

    _ = drawText(&canvas, "E = mc² + α", 8, 10, 22.0, true, Rgba.ink_light);
    canvas.drawTallIntegral(96, 4, 40, Rgba.accent_cyan);

    // Ensure anti-aliased ink pixels were actually drawn on top of card_dark.
    var non_bg: usize = 0;
    var i: usize = 0;
    while (i < canvas.pixels.len) : (i += 4) {
        if (canvas.pixels[i] != Rgba.card_dark.r or canvas.pixels[i + 1] != Rgba.card_dark.g) {
            non_bg += 1;
        }
    }
    try std.testing.expect(non_bg > 50);

    const png = try canvas.encodePngRgba(gpa);
    defer gpa.free(png);
    const info = try graphics.parsePngInfo(png);
    try std.testing.expectEqual(@as(u32, 128), info.width);
    try std.testing.expectEqual(@as(u32, 48), info.height);
}
