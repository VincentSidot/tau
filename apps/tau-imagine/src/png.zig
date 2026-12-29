//! Minimal pure-Zig 8-bit RGB/RGBA PNG codec + crop/zoom & side-by-side A/B
//! compositor for `tau imagine` (`inspect_region` and `compare_images`, `tau#12`).
//! Zero external dependencies; cross-compiles cleanly on Linux & macOS.

const std = @import("std");
const protocol = @import("protocol");
const Allocator = std.mem.Allocator;

/// Decoded 8-bit RGB image buffer (`[height * width * 3]`).
pub const RgbImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    /// Releases pixel buffer.
    pub fn deinit(self: *RgbImage, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }
};

/// Errors returned by PNG decoding or image operations.
pub const Error = error{
    InvalidPng,
    UnsupportedFormat,
    InvalidDimensions,
    OutOfMemory,
};

const png_sig = protocol.png_meta.signature;

/// Reads `(width, height)` directly from a PNG's IHDR header without decompressing pixels (`#74`).
pub fn readPngDimensions(data: []const u8) ?struct { width: u32, height: u32 } {
    if (data.len < 24 or !protocol.png_meta.hasSignature(data)) return null;
    if (!std.mem.eql(u8, data[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    if (w == 0 or h == 0 or w > 16384 or h > 16384) return null;
    return .{ .width = w, .height = h };
}

/// Resizes `src` to `(out_w, out_h)` using bilinear sampling (`#101`).
pub fn resizeRgb(gpa: Allocator, src: RgbImage, out_w: u32, out_h: u32) Error!RgbImage {
    if (out_w == 0 or out_h == 0 or out_w > 8192 or out_h > 8192) return error.InvalidDimensions;
    const pixels = try gpa.alloc(u8, @as(usize, out_w) * out_h * 3);
    errdefer gpa.free(pixels);
    blitScaled(pixels, out_w, 0, out_w, out_h, src);
    return .{ .width = out_w, .height = out_h, .pixels = pixels };
}

/// Resizes `src` to the nearest dimensions that are multiples of 16 (minimum 16x16, `#74.2`).
pub fn resizeToMultiple16(gpa: Allocator, src: RgbImage) Error!RgbImage {
    const out_w: u32 = @max(@as(u32, 16), ((src.width + 8) / 16) * 16);
    const out_h: u32 = @max(@as(u32, 16), ((src.height + 8) / 16) * 16);
    return resizeRgb(gpa, src, out_w, out_h);
}

/// Decodes an 8-bit RGB or RGBA (or grayscale) PNG into an `RgbImage`.
pub fn decodePngRgb(gpa: Allocator, data: []const u8) Error!RgbImage {
    if (data.len < 33 or !protocol.png_meta.hasSignature(data)) return error.InvalidPng;

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    while (pos + 12 <= data.len) {
        const chunk_len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const ctype = data[pos + 4 ..][0..4];
        const body_start = pos + 8;
        if (body_start + chunk_len + 4 > data.len) return error.InvalidPng;
        const body = data[body_start..][0..chunk_len];
        pos = body_start + chunk_len + 4;

        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (chunk_len < 13) return error.InvalidPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            bit_depth = body[8];
            color_type = body[9];
            if (body[12] != 0) return error.UnsupportedFormat; // interlaced unsupported
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
    }

    if (width == 0 or height == 0 or width > 8192 or height > 8192) return error.InvalidDimensions;
    if (bit_depth != 8) return error.UnsupportedFormat;
    const channels: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        6 => 4,
        else => return error.UnsupportedFormat,
    };

    const row_bytes: usize = @as(usize, width) * channels;
    const expected_raw: usize = @as(usize, height) * (1 + row_bytes);
    if (expected_raw > 128 << 20) return error.InvalidDimensions;

    var in_reader = std.Io.Reader.fixed(idat.items);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, window);
    const raw = decomp.reader.allocRemaining(gpa, .limited(expected_raw + 64)) catch return error.InvalidPng;
    defer gpa.free(raw);
    if (raw.len < expected_raw) return error.InvalidPng;

    const prev = try gpa.alloc(u8, row_bytes);
    defer gpa.free(prev);
    @memset(prev, 0);
    const cur = try gpa.alloc(u8, row_bytes);
    defer gpa.free(cur);

    const out = try gpa.alloc(u8, @as(usize, width) * height * 3);
    errdefer gpa.free(out);

    for (0..height) |y| {
        const src = raw[y * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        const filter = src[0];
        const scan = src[1..];
        for (0..row_bytes) |i| {
            const a: u8 = if (i >= channels) cur[i - channels] else 0;
            const b: u8 = prev[i];
            const c: u8 = if (i >= channels) prev[i - channels] else 0;
            cur[i] = switch (filter) {
                0 => scan[i],
                1 => scan[i] +% a,
                2 => scan[i] +% b,
                3 => scan[i] +% @as(u8, @intCast((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => scan[i] +% paeth(a, b, c),
                else => return error.InvalidPng,
            };
        }
        @memcpy(prev, cur);

        const dst_row = out[y * @as(usize, width) * 3 ..];
        for (0..width) |x| {
            switch (channels) {
                1 => {
                    const g = cur[x];
                    dst_row[x * 3 + 0] = g;
                    dst_row[x * 3 + 1] = g;
                    dst_row[x * 3 + 2] = g;
                },
                3 => {
                    dst_row[x * 3 + 0] = cur[x * 3 + 0];
                    dst_row[x * 3 + 1] = cur[x * 3 + 1];
                    dst_row[x * 3 + 2] = cur[x * 3 + 2];
                },
                4 => {
                    dst_row[x * 3 + 0] = cur[x * 4 + 0];
                    dst_row[x * 3 + 1] = cur[x * 4 + 1];
                    dst_row[x * 3 + 2] = cur[x * 4 + 2];
                },
                else => unreachable,
            }
        }
    }
    return .{ .width = width, .height = height, .pixels = out };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Encodes an 8-bit RGB image into RFC-2083 compliant PNG bytes (stored-block zlib).
pub fn encodePngRgb(gpa: Allocator, img: RgbImage) Error![]u8 {
    if (img.width == 0 or img.height == 0) return error.InvalidDimensions;
    const row_bytes: usize = @as(usize, img.width) * 3;
    const raw_len: usize = @as(usize, img.height) * (1 + row_bytes);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    for (0..img.height) |y| {
        const dst = raw[y * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        dst[0] = 0;
        @memcpy(dst[1..], img.pixels[y * row_bytes ..][0..row_bytes]);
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
    try out.appendSlice(gpa, &png_sig);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8] = 8;
    ihdr[9] = 2; // RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendChunk(gpa, &out, "IHDR", &ihdr);
    try appendChunk(gpa, &out, "IDAT", zlib[0..zp]);
    try appendChunk(gpa, &out, "IEND", &.{});
    return try out.toOwnedSlice(gpa);
}

fn appendChunk(gpa: Allocator, out: *std.ArrayList(u8), ctype: *const [4]u8, body: []const u8) Allocator.Error!void {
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

/// Crops `[y_min, x_min, y_max, x_max]` on the `0..1000` grid and resizes via bilinear
/// sampling so the longest side is at least `min_long_side` (up to `max_long_side`).
pub fn cropAndZoom(
    gpa: Allocator,
    src: RgbImage,
    bbox: [4]u32,
    min_long_side: u32,
    max_long_side: u32,
) Error!RgbImage {
    const y0: u32 = @min(src.height -| 1, @as(u32, @intCast((@as(u64, bbox[0]) * src.height) / 1000)));
    const x0: u32 = @min(src.width -| 1, @as(u32, @intCast((@as(u64, bbox[1]) * src.width) / 1000)));
    const y1: u32 = @max(y0 + 1, @min(src.height, @as(u32, @intCast((@as(u64, bbox[2]) * src.height + 999) / 1000))));
    const x1: u32 = @max(x0 + 1, @min(src.width, @as(u32, @intCast((@as(u64, bbox[3]) * src.width + 999) / 1000))));
    const cw = x1 - x0;
    const ch = y1 - y0;

    const long_side = @max(cw, ch);
    var target_w = cw;
    var target_h = ch;
    if (long_side < min_long_side) {
        const scale = @as(f64, @floatFromInt(min_long_side)) / @as(f64, @floatFromInt(long_side));
        target_w = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(cw)) * scale))));
        target_h = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(ch)) * scale))));
    }
    if (@max(target_w, target_h) > max_long_side) {
        const scale = @as(f64, @floatFromInt(max_long_side)) / @as(f64, @floatFromInt(@max(target_w, target_h)));
        target_w = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(target_w)) * scale))));
        target_h = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(target_h)) * scale))));
    }

    const pixels = try gpa.alloc(u8, @as(usize, target_w) * target_h * 3);
    errdefer gpa.free(pixels);
    for (0..target_h) |dy| {
        const sy_f = @as(f64, @floatFromInt(y0)) + (@as(f64, @floatFromInt(dy)) + 0.5) * @as(f64, @floatFromInt(ch)) / @as(f64, @floatFromInt(target_h)) - 0.5;
        const sy = @as(u32, @intFromFloat(std.math.clamp(@round(sy_f), @as(f64, @floatFromInt(y0)), @as(f64, @floatFromInt(y1 - 1)))));
        for (0..target_w) |dx| {
            const sx_f = @as(f64, @floatFromInt(x0)) + (@as(f64, @floatFromInt(dx)) + 0.5) * @as(f64, @floatFromInt(cw)) / @as(f64, @floatFromInt(target_w)) - 0.5;
            const sx = @as(u32, @intFromFloat(std.math.clamp(@round(sx_f), @as(f64, @floatFromInt(x0)), @as(f64, @floatFromInt(x1 - 1)))));
            const sp = (@as(usize, sy) * src.width + sx) * 3;
            const dp = (dy * target_w + dx) * 3;
            pixels[dp + 0] = src.pixels[sp + 0];
            pixels[dp + 1] = src.pixels[sp + 1];
            pixels[dp + 2] = src.pixels[sp + 2];
        }
    }
    return .{ .width = target_w, .height = target_h, .pixels = pixels };
}

/// Composites two images side-by-side (A on the left, B on the right) separated by a 4 px divider.
pub fn composeSideBySide(gpa: Allocator, a: RgbImage, b: RgbImage, max_height: u32) Error!RgbImage {
    const h = @min(max_height, @max(a.height, b.height));
    const aw = @max(1, @as(u32, @intCast((@as(u64, a.width) * h + a.height / 2) / a.height)));
    const bw = @max(1, @as(u32, @intCast((@as(u64, b.width) * h + b.height / 2) / b.height)));
    const gap: u32 = 4;
    const total_w = aw + gap + bw;

    const pixels = try gpa.alloc(u8, @as(usize, total_w) * h * 3);
    errdefer gpa.free(pixels);
    @memset(pixels, 32);

    blitScaled(pixels, total_w, 0, aw, h, a);
    blitScaled(pixels, total_w, aw + gap, bw, h, b);
    return .{ .width = total_w, .height = h, .pixels = pixels };
}

fn blitScaled(dst: []u8, dst_w: u32, x_off: u32, out_w: u32, out_h: u32, src: RgbImage) void {
    for (0..out_h) |dy| {
        const sy: u32 = @min(src.height - 1, @as(u32, @intCast((@as(u64, dy) * src.height) / out_h)));
        for (0..out_w) |dx| {
            const sx: u32 = @min(src.width - 1, @as(u32, @intCast((@as(u64, dx) * src.width) / out_w)));
            const sp = (@as(usize, sy) * src.width + sx) * 3;
            const dp = (dy * dst_w + x_off + dx) * 3;
            dst[dp + 0] = src.pixels[sp + 0];
            dst[dp + 1] = src.pixels[sp + 1];
            dst[dp + 2] = src.pixels[sp + 2];
        }
    }
}

/// Decoded 8-bit RGBA image buffer (`[height * width * 4]`) for non-destructive RGBA layer compositing (`tau#16`).
pub const RgbaImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    /// Releases pixel buffer.
    pub fn deinit(self: *RgbaImage, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }
};

/// Decodes an 8-bit RGB, RGBA, or grayscale PNG into an `RgbaImage` (preserving alpha when present).
pub fn decodePngRgba(gpa: Allocator, data: []const u8) Error!RgbaImage {
    if (data.len < 33 or !protocol.png_meta.hasSignature(data)) return error.InvalidPng;

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    while (pos + 12 <= data.len) {
        const chunk_len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const ctype = data[pos + 4 ..][0..4];
        const body_start = pos + 8;
        if (body_start + chunk_len + 4 > data.len) return error.InvalidPng;
        const body = data[body_start..][0..chunk_len];
        pos = body_start + chunk_len + 4;

        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (chunk_len < 13) return error.InvalidPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            bit_depth = body[8];
            color_type = body[9];
            if (body[12] != 0) return error.UnsupportedFormat;
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
    }

    if (width == 0 or height == 0 or width > 8192 or height > 8192) return error.InvalidDimensions;
    if (bit_depth != 8) return error.UnsupportedFormat;
    const channels: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        6 => 4,
        else => return error.UnsupportedFormat,
    };

    const row_bytes: usize = @as(usize, width) * channels;
    const expected_raw: usize = @as(usize, height) * (1 + row_bytes);
    if (expected_raw > 128 << 20) return error.InvalidDimensions;

    var in_reader = std.Io.Reader.fixed(idat.items);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, window);
    const raw = decomp.reader.allocRemaining(gpa, .limited(expected_raw + 64)) catch return error.InvalidPng;
    defer gpa.free(raw);
    if (raw.len < expected_raw) return error.InvalidPng;

    const prev = try gpa.alloc(u8, row_bytes);
    defer gpa.free(prev);
    @memset(prev, 0);
    const cur = try gpa.alloc(u8, row_bytes);
    defer gpa.free(cur);

    const out = try gpa.alloc(u8, @as(usize, width) * height * 4);
    errdefer gpa.free(out);

    for (0..height) |y| {
        const src = raw[y * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        const filter = src[0];
        const scan = src[1..];
        for (0..row_bytes) |i| {
            const a: u8 = if (i >= channels) cur[i - channels] else 0;
            const b: u8 = prev[i];
            const c: u8 = if (i >= channels) prev[i - channels] else 0;
            cur[i] = switch (filter) {
                0 => scan[i],
                1 => scan[i] +% a,
                2 => scan[i] +% b,
                3 => scan[i] +% @as(u8, @intCast((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => scan[i] +% paeth(a, b, c),
                else => return error.InvalidPng,
            };
        }
        @memcpy(prev, cur);

        const dst_row = out[y * @as(usize, width) * 4 ..];
        for (0..width) |x| {
            switch (channels) {
                1 => {
                    const g = cur[x];
                    dst_row[x * 4 + 0] = g;
                    dst_row[x * 4 + 1] = g;
                    dst_row[x * 4 + 2] = g;
                    dst_row[x * 4 + 3] = 255;
                },
                3 => {
                    dst_row[x * 4 + 0] = cur[x * 3 + 0];
                    dst_row[x * 4 + 1] = cur[x * 3 + 1];
                    dst_row[x * 4 + 2] = cur[x * 3 + 2];
                    dst_row[x * 4 + 3] = 255;
                },
                4 => {
                    dst_row[x * 4 + 0] = cur[x * 4 + 0];
                    dst_row[x * 4 + 1] = cur[x * 4 + 1];
                    dst_row[x * 4 + 2] = cur[x * 4 + 2];
                    dst_row[x * 4 + 3] = cur[x * 4 + 3];
                },
                else => unreachable,
            }
        }
    }
    return .{ .width = width, .height = height, .pixels = out };
}

/// Alpha-over composites an `RgbaImage` foreground onto `dst` (`RgbImage`) at normalized
/// `0..1000` top-left position `(x_norm, y_norm)` scaled by `scale` (`0.05..2.0`, `tau#16`).
pub fn compositeRgbaOver(dst: *RgbImage, fg: RgbaImage, x_norm: u32, y_norm: u32, scale: f32) void {
    const s = std.math.clamp(scale, 0.05, 2.0);
    const out_w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(fg.width)) * s))));
    const out_h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(fg.height)) * s))));
    const x0: u32 = @as(u32, @intCast((@as(u64, @min(x_norm, 1000)) * dst.width) / 1000));
    const y0: u32 = @as(u32, @intCast((@as(u64, @min(y_norm, 1000)) * dst.height) / 1000));

    for (0..out_h) |dy| {
        const ty = y0 + @as(u32, @intCast(dy));
        if (ty >= dst.height) break;
        const sy: u32 = @min(fg.height - 1, @as(u32, @intCast((@as(u64, dy) * fg.height) / out_h)));
        for (0..out_w) |dx| {
            const tx = x0 + @as(u32, @intCast(dx));
            if (tx >= dst.width) break;
            const sx: u32 = @min(fg.width - 1, @as(u32, @intCast((@as(u64, dx) * fg.width) / out_w)));
            const sp = (@as(usize, sy) * fg.width + sx) * 4;
            const alpha: u32 = fg.pixels[sp + 3];
            if (alpha == 0) continue;
            const dp = (@as(usize, ty) * dst.width + tx) * 3;
            const inv: u32 = 255 - alpha;
            for (0..3) |c| {
                const blended = (alpha * fg.pixels[sp + c] + inv * dst.pixels[dp + c] + 127) / 255;
                dst.pixels[dp + c] = @intCast(blended);
            }
        }
    }
}

test "PNG encode/decode round-trip, cropAndZoom, and composeSideBySide" {
    const gpa = std.testing.allocator;
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    for (0..16) |i| {
        pix[i * 3 + 0] = @intCast(i * 15);
        pix[i * 3 + 1] = 80;
        pix[i * 3 + 2] = 200;
    }
    const encoded = try encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(encoded);

    var dec = try decodePngRgb(gpa, encoded);
    defer dec.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 4), dec.width);
    try std.testing.expectEqual(@as(u32, 4), dec.height);
    try std.testing.expectEqualSlices(u8, pix, dec.pixels);

    var zoomed = try cropAndZoom(gpa, dec, .{ 0, 0, 500, 500 }, 16, 64);
    defer zoomed.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 16), zoomed.width);
    try std.testing.expectEqual(@as(u32, 16), zoomed.height);

    var side = try composeSideBySide(gpa, dec, dec, 16);
    defer side.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 12), side.width);
    try std.testing.expectEqual(@as(u32, 4), side.height);
}
