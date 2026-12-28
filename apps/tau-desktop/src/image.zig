//! Image utilities for `tau-desktop`: Wayland SHM pixel conversion (`ARGB8888`,
//! `XRGB8888`, `ABGR8888`, `XBGR8888` + `y_invert`), SIMD RGBA/RGB frame diffing,
//! bilinear downscaling, normalized `[0, 1000]` lossless zoom cropping, and
//! pure-Zig zlib-compressed PNG encoding.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Pixel format codes matching Wayland `wl_shm_format` / DRM FourCC.
pub const ShmFormat = enum(u32) {
    argb8888 = 0, // WL_SHM_FORMAT_ARGB8888 (little-endian memory bytes: B, G, R, A)
    xrgb8888 = 1, // WL_SHM_FORMAT_XRGB8888 (little-endian memory bytes: B, G, R, X)
    abgr8888 = 0x34324241, // 'AB24' (little-endian memory bytes: R, G, B, A)
    xbgr8888 = 0x34324258, // 'XB24' (little-endian memory bytes: R, G, B, X)
    _,
};

/// Errors returned during image conversion, scaling, cropping, or PNG encoding.
pub const ImageError = error{
    OutOfMemory,
    InvalidDimensions,
    UnsupportedFormat,
    EncodeFailed,
};

/// Owned 24-bit RGB image (`width * height * 3` packed bytes, row-major).
pub const RgbFrame = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    /// Releases the owned pixel buffer.
    pub fn deinit(self: *RgbFrame, gpa: Allocator) void {
        gpa.free(self.pixels);
    }
};

/// Converts a Wayland SHM buffer (4 bytes/pixel) into a tightly packed `RgbFrame`.
pub fn shmToRgb(
    gpa: Allocator,
    raw: []const u8,
    width: u32,
    height: u32,
    stride: u32,
    format: u32,
    y_invert: bool,
) ImageError!RgbFrame {
    if (width == 0 or height == 0) return error.InvalidDimensions;
    const min_row: usize = @as(usize, width) * 4;
    if (stride < min_row) return error.InvalidDimensions;
    const needed: usize = @as(usize, height - 1) * stride + min_row;
    if (raw.len < needed) return error.InvalidDimensions;

    const is_bgr = switch (@as(ShmFormat, @fromBackingInt(@intCast(format)))) {
        .argb8888, .xrgb8888 => true,
        .abgr8888, .xbgr8888 => false,
        _ => return error.UnsupportedFormat,
    };

    const out = try gpa.alloc(u8, @as(usize, width) * @as(usize, height) * 3);
    errdefer gpa.free(out);

    const w: usize = width;
    const h: usize = height;
    const st: usize = stride;
    for (0..h) |y| {
        const src_y = if (y_invert) (h - 1 - y) else y;
        const src_row = raw[src_y * st ..][0 .. w * 4];
        const dst_row = out[y * w * 3 ..][0 .. w * 3];
        if (is_bgr) {
            for (0..w) |x| {
                dst_row[x * 3 + 0] = src_row[x * 4 + 2];
                dst_row[x * 3 + 1] = src_row[x * 4 + 1];
                dst_row[x * 3 + 2] = src_row[x * 4 + 0];
            }
        } else {
            for (0..w) |x| {
                dst_row[x * 3 + 0] = src_row[x * 4 + 0];
                dst_row[x * 3 + 1] = src_row[x * 4 + 1];
                dst_row[x * 3 + 2] = src_row[x * 4 + 2];
            }
        }
    }
    return .{ .width = width, .height = height, .pixels = out };
}

/// Computes the percentage (`0.0..100.0`) of changed bytes between two same-sized
/// RGB frames using 16-byte SIMD vectors with a per-channel noise threshold of 4.
/// Returns `100.0` if dimensions differ.
pub fn diffPercentSimd(prev: RgbFrame, curr: RgbFrame) f32 {
    if (prev.width != curr.width or prev.height != curr.height) return 100.0;
    const len = @min(prev.pixels.len, curr.pixels.len);
    if (len == 0) return 0.0;

    const Vec = @Vector(16, u8);
    const thresh: Vec = @splat(4);
    var changed: usize = 0;
    var i: usize = 0;
    while (i + 16 <= len) : (i += 16) {
        const a: Vec = prev.pixels[i..][0..16].*;
        const b: Vec = curr.pixels[i..][0..16].*;
        const hi = @max(a, b);
        const lo = @min(a, b);
        const diff = hi - lo;
        const mask = diff > thresh;
        const bits: u16 = @bitCast(mask);
        changed += @popCount(bits);
    }
    while (i < len) : (i += 1) {
        const a = prev.pixels[i];
        const b = curr.pixels[i];
        const d = if (a > b) a - b else b - a;
        if (d > 4) changed += 1;
    }
    return @as(f32, @floatFromInt(changed)) * 100.0 / @as(f32, @floatFromInt(len));
}

/// Downscales `src` proportionally via bilinear sampling if `src.width > max_width`.
/// Always returns an owned `RgbFrame` (copies when no scaling is needed).
pub fn downscaleRgb(gpa: Allocator, src: RgbFrame, max_width: u32) ImageError!RgbFrame {
    if (src.width == 0 or src.height == 0) return error.InvalidDimensions;
    if (max_width == 0 or src.width <= max_width) {
        return .{
            .width = src.width,
            .height = src.height,
            .pixels = try gpa.dupe(u8, src.pixels),
        };
    }
    const target_w: u32 = max_width;
    const target_h: u32 = @max(1, @as(u32, @intCast((@as(u64, src.height) * target_w + src.width / 2) / src.width)));
    return resizeBilinear(gpa, src, 0, 0, src.width, src.height, target_w, target_h);
}

/// Crops a normalized `[0, 1000]` bounding box `[x_min, y_min, x_max, y_max]` from
/// `src` and scales it cleanly so its longest side is within `[min_side, max_side]`.
pub fn cropZoomNormalized(
    gpa: Allocator,
    src: RgbFrame,
    x_min: u32,
    y_min: u32,
    x_max: u32,
    y_max: u32,
    min_side: u32,
    max_side: u32,
) ImageError!RgbFrame {
    if (src.width == 0 or src.height == 0) return error.InvalidDimensions;
    const nx0 = @min(x_min, 999);
    const ny0 = @min(y_min, 999);
    const nx1 = @max(nx0 + 1, @min(x_max, 1000));
    const ny1 = @max(ny0 + 1, @min(y_max, 1000));

    const x0: u32 = @min(src.width - 1, @as(u32, @intCast((@as(u64, nx0) * src.width) / 1000)));
    const y0: u32 = @min(src.height - 1, @as(u32, @intCast((@as(u64, ny0) * src.height) / 1000)));
    const x1: u32 = @max(x0 + 1, @min(src.width, @as(u32, @intCast((@as(u64, nx1) * src.width + 999) / 1000))));
    const y1: u32 = @max(y0 + 1, @min(src.height, @as(u32, @intCast((@as(u64, ny1) * src.height + 999) / 1000))));

    const cw = x1 - x0;
    const ch = y1 - y0;
    var tw = cw;
    var th = ch;
    const long_side = @max(cw, ch);
    if (min_side > 0 and long_side < min_side) {
        const s = @as(f64, @floatFromInt(min_side)) / @as(f64, @floatFromInt(long_side));
        tw = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(cw)) * s))));
        th = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(ch)) * s))));
    }
    if (max_side > 0 and @max(tw, th) > max_side) {
        const s = @as(f64, @floatFromInt(max_side)) / @as(f64, @floatFromInt(@max(tw, th)));
        tw = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(tw)) * s))));
        th = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(th)) * s))));
    }
    return resizeBilinear(gpa, src, x0, y0, cw, ch, tw, th);
}

fn resizeBilinear(
    gpa: Allocator,
    src: RgbFrame,
    rx: u32,
    ry: u32,
    rw: u32,
    rh: u32,
    tw: u32,
    th: u32,
) ImageError!RgbFrame {
    const dst = try gpa.alloc(u8, @as(usize, tw) * @as(usize, th) * 3);
    errdefer gpa.free(dst);

    const sw: usize = src.width;
    const scale_x: f64 = @as(f64, @floatFromInt(rw)) / @as(f64, @floatFromInt(tw));
    const scale_y: f64 = @as(f64, @floatFromInt(rh)) / @as(f64, @floatFromInt(th));

    for (0..th) |dy| {
        const fy = (@as(f64, @floatFromInt(dy)) + 0.5) * scale_y - 0.5 + @as(f64, @floatFromInt(ry));
        const clamped_y = @max(@as(f64, @floatFromInt(ry)), @min(@as(f64, @floatFromInt(ry + rh - 1)), fy));
        const sy0: usize = @intFromFloat(@floor(clamped_y));
        const sy1: usize = @min(@as(usize, ry + rh - 1), sy0 + 1);
        const wy: f64 = clamped_y - @as(f64, @floatFromInt(sy0));

        for (0..tw) |dx| {
            const fx = (@as(f64, @floatFromInt(dx)) + 0.5) * scale_x - 0.5 + @as(f64, @floatFromInt(rx));
            const clamped_x = @max(@as(f64, @floatFromInt(rx)), @min(@as(f64, @floatFromInt(rx + rw - 1)), fx));
            const sx0: usize = @intFromFloat(@floor(clamped_x));
            const sx1: usize = @min(@as(usize, rx + rw - 1), sx0 + 1);
            const wx: f64 = clamped_x - @as(f64, @floatFromInt(sx0));

            const p00 = (sy0 * sw + sx0) * 3;
            const p10 = (sy0 * sw + sx1) * 3;
            const p01 = (sy1 * sw + sx0) * 3;
            const p11 = (sy1 * sw + sx1) * 3;
            const out_off = (dy * @as(usize, tw) + dx) * 3;

            for (0..3) |c| {
                const top = @as(f64, @floatFromInt(src.pixels[p00 + c])) * (1.0 - wx) +
                    @as(f64, @floatFromInt(src.pixels[p10 + c])) * wx;
                const bot = @as(f64, @floatFromInt(src.pixels[p01 + c])) * (1.0 - wx) +
                    @as(f64, @floatFromInt(src.pixels[p11 + c])) * wx;
                const v = @round(top * (1.0 - wy) + bot * wy);
                dst[out_off + c] = @intFromFloat(@max(0.0, @min(255.0, v)));
            }
        }
    }
    return .{ .width = tw, .height = th, .pixels = dst };
}

const png_sig = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

/// Encodes `img` into a fast zlib-compressed RGB PNG (filter Sub + `flate` level 1).
/// Caller owns the returned bytes.
pub fn encodePngRgb(gpa: Allocator, img: RgbFrame) ImageError![]u8 {
    if (img.width == 0 or img.height == 0) return error.InvalidDimensions;
    const row_bytes: usize = @as(usize, img.width) * 3;
    const raw_len: usize = @as(usize, img.height) * (1 + row_bytes);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);

    // Apply PNG Sub filter (type 1): improves compression 2-4x on desktop UIs for tiny CPU cost.
    for (0..img.height) |y| {
        const src_row = img.pixels[y * row_bytes ..][0..row_bytes];
        const dst_row = raw[y * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        dst_row[0] = 1; // Sub filter
        for (0..row_bytes) |i| {
            const left: u8 = if (i >= 3) src_row[i - 3] else 0;
            dst_row[1 + i] = src_row[i] -% left;
        }
    }

    var z_alloc: std.Io.Writer.Allocating = .init(gpa);
    defer z_alloc.deinit();
    try z_alloc.ensureTotalCapacity(@max(4096, raw_len / 4));

    const win_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(win_buf);

    var comp = std.compress.flate.Compress.init(&z_alloc.writer, win_buf, .zlib, .level_1) catch return error.EncodeFailed;
    comp.writer.writeAll(raw) catch return error.EncodeFailed;
    comp.finish() catch return error.EncodeFailed;

    const idat = z_alloc.written();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &png_sig);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8] = 8; // 8-bit depth
    ihdr[9] = 2; // RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendChunk(gpa, &out, "IHDR", &ihdr);
    try appendChunk(gpa, &out, "IDAT", idat);
    try appendChunk(gpa, &out, "IEND", &.{});
    return out.toOwnedSlice(gpa);
}

/// Encodes raw PNG bytes into a `data:image/png;base64,...` URI (caller frees).
pub fn encodePngDataUri(gpa: Allocator, png_bytes: []const u8) Allocator.Error![]u8 {
    const prefix = "data:image/png;base64,";
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const out = try gpa.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], png_bytes);
    return out;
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

test "shmToRgb handles XRGB8888, y_invert, SIMD diff, zoom crop, and compressed PNG" {
    const gpa = std.testing.allocator;
    // 4x2 BGRA buffer: top row pure red (B=0,G=0,R=255), bottom row pure blue (B=255,G=0,R=0)
    var raw: [4 * 2 * 4]u8 = undefined;
    for (0..4) |x| {
        raw[x * 4 + 0] = 0;
        raw[x * 4 + 1] = 0;
        raw[x * 4 + 2] = 255;
        raw[x * 4 + 3] = 255;
        raw[(4 + x) * 4 + 0] = 255;
        raw[(4 + x) * 4 + 1] = 0;
        raw[(4 + x) * 4 + 2] = 0;
        raw[(4 + x) * 4 + 3] = 255;
    }

    var f1 = try shmToRgb(gpa, &raw, 4, 2, 16, @backingInt(ShmFormat.xrgb8888), false);
    defer f1.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 255), f1.pixels[0]); // R
    try std.testing.expectEqual(@as(u8, 0), f1.pixels[2]); // B

    var f2 = try shmToRgb(gpa, &raw, 4, 2, 16, @backingInt(ShmFormat.xrgb8888), true);
    defer f2.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), f2.pixels[0]); // inverted: bottom blue row is now row 0
    try std.testing.expectEqual(@as(u8, 255), f2.pixels[2]);

    try std.testing.expectEqual(@as(f32, 0.0), diffPercentSimd(f1, f1));
    try std.testing.expect(diffPercentSimd(f1, f2) > 50.0);

    var zoomed = try cropZoomNormalized(gpa, f1, 0, 0, 500, 500, 8, 16);
    defer zoomed.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 8), zoomed.width);
    try std.testing.expectEqual(@as(u8, 255), zoomed.pixels[0]);

    const png = try encodePngRgb(gpa, zoomed);
    defer gpa.free(png);
    try std.testing.expect(std.mem.startsWith(u8, png, &png_sig));
    try std.testing.expectEqualStrings("IHDR", png[12..16]);
}
