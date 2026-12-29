//! Crop/zoom, layers and side-by-side A/B compositor over the shared PNG codec
//! (`protocol.png`) for `tau imagine` (`inspect_region` and `compare_images`, `tau#12`).
//! Zero external dependencies; cross-compiles cleanly on Linux & macOS.

const std = @import("std");
const protocol = @import("protocol");
const Allocator = std.mem.Allocator;

/// Decoded 8-bit RGB image buffer (`[height * width * 3]`).
pub const RgbImage = protocol.png.RgbImage;
/// Decoded 8-bit RGBA image buffer (`[height * width * 4]`).
pub const RgbaImage = protocol.png.RgbaImage;
/// Errors returned by PNG decoding or image operations.
pub const Error = protocol.png.Error;
/// Decodes an 8-bit RGB, RGBA or grayscale PNG into an `RgbImage`.
pub const decodePngRgb = protocol.png.decodeRgb;
/// Decodes an 8-bit RGB, RGBA or grayscale PNG into an `RgbaImage`.
pub const decodePngRgba = protocol.png.decodeRgba;
/// Encodes an `RgbImage` as PNG (caller frees).
pub const encodePngRgb = protocol.png.encodeRgb;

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

/// Summary of an RGBA image's alpha channel (`#118`).
pub const AlphaStats = struct {
    total_pixels: usize,
    /// Pixels with alpha <= 16 (essentially transparent).
    clear_pixels: usize,
    /// Pixels with alpha >= 240 (essentially opaque).
    opaque_pixels: usize,
    min_alpha: u8,

    /// Percentage (0..100) of essentially transparent pixels (`alpha <= 16`).
    pub fn clearPercent(self: AlphaStats) u32 {
        if (self.total_pixels == 0) return 0;
        return @intCast((self.clear_pixels * 100) / self.total_pixels);
    }

    /// Percentage (0..100) of essentially opaque pixels (`alpha >= 240`).
    pub fn opaquePercent(self: AlphaStats) u32 {
        if (self.total_pixels == 0) return 0;
        return @intCast((self.opaque_pixels * 100) / self.total_pixels);
    }

    /// True when fewer than 5% of pixels are transparent (layer is effectively opaque).
    pub fn isEffectivelyOpaque(self: AlphaStats) bool {
        return self.total_pixels > 0 and self.clear_pixels * 100 < self.total_pixels * 5;
    }
};

/// Measures alpha-channel transparency statistics on a decoded `RgbaImage` (`#118`).
pub fn measureAlpha(img: RgbaImage) AlphaStats {
    const total: usize = @as(usize, img.width) * @as(usize, img.height);
    if (total == 0 or img.pixels.len < total * 4) {
        return .{ .total_pixels = 0, .clear_pixels = 0, .opaque_pixels = 0, .min_alpha = 255 };
    }
    var clear_px: usize = 0;
    var opaque_px: usize = 0;
    var min_a: u8 = 255;
    for (0..total) |i| {
        const a = img.pixels[i * 4 + 3];
        if (a < min_a) min_a = a;
        if (a <= 16) clear_px += 1;
        if (a >= 240) opaque_px += 1;
    }
    return .{
        .total_pixels = total,
        .clear_pixels = clear_px,
        .opaque_pixels = opaque_px,
        .min_alpha = min_a,
    };
}

/// Decodes `png_bytes` as RGBA and measures its alpha channel (`#118`). Returns `null` on decode error.
pub fn measurePngAlpha(gpa: Allocator, png_bytes: []const u8) Allocator.Error!?AlphaStats {
    var img = decodePngRgba(gpa, png_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer img.deinit(gpa);
    return measureAlpha(img);
}

/// Returns the percentage (0..100) of `dst` area covered by placing `fg` at normalized
/// `(x_norm, y_norm)` scaled by `scale` (`#118`).
pub fn layerCoveragePercent(dst_w: u32, dst_h: u32, fg_w: u32, fg_h: u32, x_norm: u32, y_norm: u32, scale: f32) u32 {
    if (dst_w == 0 or dst_h == 0 or fg_w == 0 or fg_h == 0) return 0;
    const s = std.math.clamp(scale, 0.05, 2.0);
    const out_w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(fg_w)) * s))));
    const out_h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(fg_h)) * s))));
    const x0: u32 = @as(u32, @intCast((@as(u64, @min(x_norm, 1000)) * dst_w) / 1000));
    const y0: u32 = @as(u32, @intCast((@as(u64, @min(y_norm, 1000)) * dst_h) / 1000));
    const vis_w: u64 = if (x0 >= dst_w) 0 else @min(@as(u64, out_w), @as(u64, dst_w - x0));
    const vis_h: u64 = if (y0 >= dst_h) 0 else @min(@as(u64, out_h), @as(u64, dst_h - y0));
    const canvas_area: u64 = @as(u64, dst_w) * @as(u64, dst_h);
    return @intCast((vis_w * vis_h * 100) / canvas_area);
}

/// Overflow metrics when placing an RGBA layer onto a background canvas (`#120`).
pub const LayerOverflow = struct {
    /// Percentage (0..100) of the scaled layer's area that falls outside the canvas.
    outside_percent: u32,
    /// Scale factor that fits the entire layer inside the canvas from `(x_norm, y_norm)`.
    fit_scale: f32,
};

/// Computes how much of `fg` placed at `(x_norm, y_norm)` scaled by `scale` falls outside `dst` (`#120`).
pub fn measureLayerOverflow(
    dst_w: u32,
    dst_h: u32,
    fg_w: u32,
    fg_h: u32,
    x_norm: u32,
    y_norm: u32,
    scale: f32,
) LayerOverflow {
    if (dst_w == 0 or dst_h == 0 or fg_w == 0 or fg_h == 0) {
        return .{ .outside_percent = 0, .fit_scale = 1.0 };
    }
    const s = std.math.clamp(scale, 0.05, 2.0);
    const out_w: u64 = @max(1, @as(u64, @intFromFloat(@round(@as(f32, @floatFromInt(fg_w)) * s))));
    const out_h: u64 = @max(1, @as(u64, @intFromFloat(@round(@as(f32, @floatFromInt(fg_h)) * s))));
    const x0: u64 = (@as(u64, @min(x_norm, 1000)) * dst_w) / 1000;
    const y0: u64 = (@as(u64, @min(y_norm, 1000)) * dst_h) / 1000;
    const avail_w: u64 = if (x0 >= dst_w) 0 else @as(u64, dst_w) - x0;
    const avail_h: u64 = if (y0 >= dst_h) 0 else @as(u64, dst_h) - y0;
    const vis_w: u64 = @min(out_w, avail_w);
    const vis_h: u64 = @min(out_h, avail_h);
    const total_area: u64 = out_w * out_h;
    const vis_area: u64 = vis_w * vis_h;
    const out_area: u64 = total_area -| vis_area;
    const outside_pct: u32 = if (total_area == 0) 0 else @intCast((out_area * 100 + total_area / 2) / total_area);
    const fit_w: f32 = @as(f32, @floatFromInt(avail_w)) / @as(f32, @floatFromInt(fg_w));
    const fit_h: f32 = @as(f32, @floatFromInt(avail_h)) / @as(f32, @floatFromInt(fg_h));
    const fit_s: f32 = std.math.clamp(@min(fit_w, fit_h), 0.05, 2.0);
    return .{ .outside_percent = outside_pct, .fit_scale = fit_s };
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

/// Copies pixels from `src` into `edited` everywhere strictly outside the 0..1000
/// `[y0, x0, y1, x1]` region, guaranteeing untouched pixels remain identical to the source (`#113`).
pub fn preserveOutsideRegion(src: RgbImage, edited: *RgbImage, region: [4]u32) void {
    if (src.width != edited.width or src.height != edited.height) return;
    const w = src.width;
    const h = src.height;
    if (w == 0 or h == 0) return;

    const y0: u32 = @min(h -| 1, @as(u32, @intCast((@as(u64, @min(region[0], 1000)) * h) / 1000)));
    const x0: u32 = @min(w -| 1, @as(u32, @intCast((@as(u64, @min(region[1], 1000)) * w) / 1000)));
    const y1: u32 = @max(y0 + 1, @min(h, @as(u32, @intCast((@as(u64, @min(region[2], 1000)) * h + 999) / 1000))));
    const x1: u32 = @max(x0 + 1, @min(w, @as(u32, @intCast((@as(u64, @min(region[3], 1000)) * w + 999) / 1000))));

    const row_bytes = @as(usize, w) * 3;
    for (0..y0) |y| {
        const off = y * row_bytes;
        @memcpy(edited.pixels[off .. off + row_bytes], src.pixels[off .. off + row_bytes]);
    }
    for (y0..y1) |y| {
        const off = y * row_bytes;
        if (x0 > 0) {
            const left_bytes = @as(usize, x0) * 3;
            @memcpy(edited.pixels[off .. off + left_bytes], src.pixels[off .. off + left_bytes]);
        }
        if (x1 < w) {
            const right_off = off + @as(usize, x1) * 3;
            const right_bytes = @as(usize, w - x1) * 3;
            @memcpy(edited.pixels[right_off .. right_off + right_bytes], src.pixels[right_off .. right_off + right_bytes]);
        }
    }
    for (y1..h) |y| {
        const off = y * row_bytes;
        @memcpy(edited.pixels[off .. off + row_bytes], src.pixels[off .. off + row_bytes]);
    }
}

/// Decodes `src_png` and `edited_png` as 8-bit RGB, restores all pixels outside `region`
/// from `src_png`, and re-encodes as PNG (`#113`). Returns `null` when either PNG cannot be
/// decoded or their dimensions differ.
pub fn preserveOutsideRegionPng(
    gpa: Allocator,
    src_png: []const u8,
    edited_png: []const u8,
    region: [4]u32,
) Allocator.Error!?[]u8 {
    var src = decodePngRgb(gpa, src_png) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer src.deinit(gpa);
    var edited = decodePngRgb(gpa, edited_png) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer edited.deinit(gpa);
    if (src.width != edited.width or src.height != edited.height) return null;

    preserveOutsideRegion(src, &edited, region);
    const out = encodePngRgb(gpa, edited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return out;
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
