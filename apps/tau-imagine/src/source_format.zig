//! Pure-Zig source image dimension reader (PNG, JPEG + EXIF orientation, WebP + EXIF)
//! and proportion-preserving edit/refine/promotion size calculator (`#97`).

const std = @import("std");
const dc = @import("daemon_client.zig");

/// Visible pixel dimensions of an image (after applying any EXIF 90/270 rotation).
pub const ImageDims = struct {
    width: u32,
    height: u32,
};

/// Result of resolving target `(width, height)` for an edit/refine/promotion while keeping
/// a source image's real visible proportions (`#97`, `#101`).
pub const EditSizeResult = struct {
    width: u32,
    height: u32,
    /// Unclamped desired size before bringing down to `max_pixels_now_edit` / `max_pixels_now` (`#101`).
    asked_width: u32 = 0,
    asked_height: u32 = 0,
    /// `true` when the requested or source size exceeded the live ceiling and was brought down (`#101`).
    brought_down: bool = false,
    ratio_clamped: bool = false,
    aspect_buf: [32]u8 = @splat(0),
    aspect_len: usize = 0,

    /// Human-readable aspect label (e.g. `"16:9"`, `"3:1"`, `"4:3"`, or reduced `"W:H"`).
    pub fn aspectLabel(self: *const EditSizeResult) []const u8 {
        return self.aspect_buf[0..self.aspect_len];
    }
};

/// Returns the effective pixel ceiling for a model:
/// - For edits (`is_edit == true`): `min(max_pixels, max_pixels_now_edit)` when available,
///   else `min(max_pixels, max_pixels_now)`, else `max_pixels` (`#101`).
/// - For new pictures (`is_edit == false`): `min(max_pixels, max_pixels_now)` when available,
///   else `max_pixels`.
pub fn effectiveMaxPixels(c: dc.SizeConstraints, is_edit: bool) u64 {
    if (is_edit) {
        const live = c.max_pixels_now_edit orelse c.max_pixels_now;
        return if (live) |n| @min(c.max_pixels, n) else c.max_pixels;
    }
    return if (c.max_pixels_now) |n| @min(c.max_pixels, n) else c.max_pixels;
}

/// Computes the largest multiple-of-`multiple` size keeping `(ref_w, ref_h)` proportions
/// at or below `max_px` (and within `min_side..max_side` and `max_ratio`, `#101`).
pub fn fitSizeToPixelBudget(c: dc.SizeConstraints, ref_w: u32, ref_h: u32, max_px: u64) ?ImageDims {
    if (ref_w == 0 or ref_h == 0 or max_px == 0) return null;
    const mult = @max(c.multiple, 1);
    const min_px = @as(u64, c.min_side) * @as(u64, c.min_side);
    if (max_px < min_px) return null;

    const raw_ratio: f64 = @as(f64, @floatFromInt(ref_w)) / @as(f64, @floatFromInt(ref_h));
    const eff_ratio = std.math.clamp(raw_ratio, 1.0 / c.max_ratio, c.max_ratio);
    const target_px: f64 = @floatFromInt(max_px);
    return pickBestMultiplePair(c, mult, eff_ratio, target_px, max_px);
}

/// Result of clamping an explicit `(w, h)` to the model's live edit/new ceiling (`#101`).
pub const ClampedSize = struct {
    width: u32,
    height: u32,
    clamped: bool = false,
};

/// Brings `(w, h)` down with the same proportions when `w * h` exceeds the model's live
/// ceiling (`max_pixels_now_edit` for edits, `max_pixels_now` for new pictures, `#101`).
pub fn clampSizeToLiveCeiling(
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    w: u32,
    h: u32,
    is_edit: bool,
) ClampedSize {
    const model_opt = caps.findModel(model_id);
    const c: dc.SizeConstraints = if (model_opt) |m| m.constraints else .{};
    const cap_px = effectiveMaxPixels(c, is_edit);
    if (@as(u64, w) * @as(u64, h) <= cap_px) {
        return .{ .width = w, .height = h, .clamped = false };
    }
    if (fitSizeToPixelBudget(c, w, h, cap_px)) |fit| {
        return .{
            .width = fit.width,
            .height = fit.height,
            .clamped = fit.width != w or fit.height != h,
        };
    }
    return .{ .width = w, .height = h, .clamped = false };
}

/// Formats the director turn-context line describing source 0's real dimensions and the
/// largest edit size that currently fits in memory (`#101`):
/// `"source 0: 3840x2160; largest edit now: 2384x1344"`.
pub fn formatSourceContextLineAlloc(
    gpa: std.mem.Allocator,
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    src_w: u32,
    src_h: u32,
) std.mem.Allocator.Error![]u8 {
    const largest = resolveEditSize(caps, model_id, src_w, src_h, null, null, null, false);
    return gpa.print("source 0: {d}x{d}; largest edit now: {d}x{d}", .{
        src_w, src_h, largest.width, largest.height,
    });
}

/// Reads real visible `(width, height)` from raw PNG, JPEG (including EXIF orientation),
/// or WebP (VP8 / VP8L / VP8X + optional EXIF orientation) bytes.
pub fn readImageDimensions(bytes: []const u8) ?ImageDims {
    if (readPngDims(bytes)) |d| return d;
    if (readJpegDims(bytes)) |d| return d;
    if (readWebpDims(bytes)) |d| return d;
    return null;
}

fn readPngDims(bytes: []const u8) ?ImageDims {
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], &sig)) return null;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, bytes[16..20], .big);
    const h = std.mem.readInt(u32, bytes[20..24], .big);
    if (w == 0 or h == 0) return null;
    return .{ .width = w, .height = h };
}

fn readJpegDims(bytes: []const u8) ?ImageDims {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return null;
    var pos: usize = 2;
    var w: u32 = 0;
    var h: u32 = 0;
    var orientation: u16 = 1;

    while (pos + 1 < bytes.len) {
        if (bytes[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) break;
        const marker = bytes[pos];
        pos += 1;

        if (marker == 0xD9 or marker == 0xDA) break; // EOI / SOS
        if (marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8)) continue;

        if (pos + 2 > bytes.len) break;
        const seg_len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (seg_len < 2 or pos + seg_len > bytes.len) break;
        const payload = bytes[pos + 2 .. pos + seg_len];

        if (marker == 0xE1 and payload.len >= 14 and std.mem.eql(u8, payload[0..6], "Exif\x00\x00")) {
            if (parseTiffOrientation(payload[6..])) |ori| orientation = ori;
        } else if (isJpegSofMarker(marker) and payload.len >= 5 and w == 0) {
            h = std.mem.readInt(u16, payload[1..3], .big);
            w = std.mem.readInt(u16, payload[3..5], .big);
        }
        pos += seg_len;
    }

    if (w == 0 or h == 0) return null;
    if (orientation >= 5 and orientation <= 8) return .{ .width = h, .height = w };
    return .{ .width = w, .height = h };
}

fn isJpegSofMarker(m: u8) bool {
    return switch (m) {
        0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF => true,
        else => false,
    };
}

fn readWebpDims(bytes: []const u8) ?ImageDims {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WEBP")) return null;
    var pos: usize = 12;
    var w: u32 = 0;
    var h: u32 = 0;
    var orientation: u16 = 1;

    while (pos + 8 <= bytes.len) {
        const fourcc = bytes[pos .. pos + 4];
        const clen = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const pstart = pos + 8;
        if (pstart + clen > bytes.len) break;
        const payload = bytes[pstart .. pstart + clen];

        if (std.mem.eql(u8, fourcc, "VP8X") and payload.len >= 10 and w == 0) {
            const wm1: u32 = @as(u32, payload[4]) | (@as(u32, payload[5]) << 8) | (@as(u32, payload[6]) << 16);
            const hm1: u32 = @as(u32, payload[7]) | (@as(u32, payload[8]) << 8) | (@as(u32, payload[9]) << 16);
            w = wm1 + 1;
            h = hm1 + 1;
        } else if (std.mem.eql(u8, fourcc, "VP8 ") and payload.len >= 10 and w == 0) {
            if (payload[3] == 0x9D and payload[4] == 0x01 and payload[5] == 0x2A) {
                w = std.mem.readInt(u16, payload[6..8], .little) & 0x3FFF;
                h = std.mem.readInt(u16, payload[8..10], .little) & 0x3FFF;
            }
        } else if (std.mem.eql(u8, fourcc, "VP8L") and payload.len >= 5 and w == 0) {
            if (payload[0] == 0x2F) {
                const bits = std.mem.readInt(u32, payload[1..5], .little);
                w = (bits & 0x3FFF) + 1;
                h = ((bits >> 14) & 0x3FFF) + 1;
            }
        } else if (std.mem.eql(u8, fourcc, "EXIF")) {
            const tiff = if (payload.len >= 6 and std.mem.eql(u8, payload[0..6], "Exif\x00\x00")) payload[6..] else payload;
            if (parseTiffOrientation(tiff)) |ori| orientation = ori;
        }
        const pad: usize = clen & 1;
        pos = pstart + clen + pad;
    }

    if (w == 0 or h == 0) return null;
    if (orientation >= 5 and orientation <= 8) return .{ .width = h, .height = w };
    return .{ .width = w, .height = h };
}

fn parseTiffOrientation(tiff: []const u8) ?u16 {
    if (tiff.len < 8) return null;
    const endian: std.lang.Endian = if (tiff[0] == 'I' and tiff[1] == 'I')
        .little
    else if (tiff[0] == 'M' and tiff[1] == 'M')
        .big
    else
        return null;
    if (std.mem.readInt(u16, tiff[2..4], endian) != 42) return null;
    const ifd0: usize = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd0 + 2 > tiff.len) return null;
    const count = std.mem.readInt(u16, tiff[ifd0..][0..2], endian);
    const max_entries = @min(@as(usize, count), 64);
    var i: usize = 0;
    while (i < max_entries) : (i += 1) {
        const off = ifd0 + 2 + i * 12;
        if (off + 12 > tiff.len) break;
        const tag = std.mem.readInt(u16, tiff[off..][0..2], endian);
        if (tag == 0x0112) {
            const val = std.mem.readInt(u16, tiff[off + 8 ..][0..2], endian);
            if (val >= 1 and val <= 8) return val;
        }
    }
    return null;
}

/// Formats a concise aspect ratio label for `(w, h)`, snapping to canonical ratios within 1.5%.
pub fn formatAspectLabel(buf: *[32]u8, w: u32, h: u32) []const u8 {
    if (w == 0 or h == 0) return "1:1";
    const r = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(h));
    const Named = struct { label: []const u8, ratio: f64 };
    const known = [_]Named{
        .{ .label = "1:1", .ratio = 1.0 },
        .{ .label = "16:9", .ratio = 16.0 / 9.0 },
        .{ .label = "9:16", .ratio = 9.0 / 16.0 },
        .{ .label = "4:3", .ratio = 4.0 / 3.0 },
        .{ .label = "3:4", .ratio = 3.0 / 4.0 },
        .{ .label = "3:2", .ratio = 3.0 / 2.0 },
        .{ .label = "2:3", .ratio = 2.0 / 3.0 },
        .{ .label = "21:9", .ratio = 21.0 / 9.0 },
        .{ .label = "3:1", .ratio = 3.0 },
        .{ .label = "1:3", .ratio = 1.0 / 3.0 },
        .{ .label = "2:1", .ratio = 2.0 },
        .{ .label = "1:2", .ratio = 0.5 },
    };
    for (known) |k| {
        if (@abs(r - k.ratio) / k.ratio <= 0.015) return k.label;
    }
    const g = std.math.gcd(w, h);
    const rw = w / @max(g, 1);
    const rh = h / @max(g, 1);
    return std.mem.print(buf, "{d}:{d}", .{ rw, rh }) catch "1:1";
}

/// Resolves `(width, height)` preserving `(src_w, src_h)` proportions under `model`'s edit limits
/// (`multiple`, `min_side`, `max_side`, `min(max_pixels, max_pixels_now_edit)` or `max_pixels_now`, `max_ratio`),
/// choosing the multiple-of-16 rounding that distorts proportions least (`#97`, `#101`).
pub fn resolveEditSize(
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    src_w: u32,
    src_h: u32,
    user_mp: ?f64,
    user_tier: ?[]const u8,
    dir_mp: ?f64,
    is_draft: bool,
) EditSizeResult {
    const model_opt = caps.findModel(model_id);
    const c: dc.SizeConstraints = if (model_opt) |m| m.constraints else .{};
    const mult = @max(c.multiple, 1);
    const eff_max_px_u64: u64 = effectiveMaxPixels(c, true);
    const eff_max_px: f64 = @floatFromInt(eff_max_px_u64);
    const src_px: f64 = @as(f64, @floatFromInt(@max(src_w, 1))) * @as(f64, @floatFromInt(@max(src_h, 1)));

    const raw_ratio: f64 = @as(f64, @floatFromInt(@max(src_w, 1))) / @as(f64, @floatFromInt(@max(src_h, 1)));
    var eff_ratio = raw_ratio;
    var ratio_clamped = false;
    if (raw_ratio > c.max_ratio) {
        eff_ratio = c.max_ratio;
        ratio_clamped = true;
    } else if (raw_ratio < 1.0 / c.max_ratio) {
        eff_ratio = 1.0 / c.max_ratio;
        ratio_clamped = true;
    }

    const tier_explicit = if (user_tier) |t| blk: {
        const clean = std.mem.trim(u8, t, " \t\r\n");
        break :blk clean.len > 0 and !std.ascii.eqlIgnoreCase(clean, "auto");
    } else false;

    const max_model_px_f: f64 = @floatFromInt(c.max_pixels);
    const wanted_px: f64 = if (user_mp) |mp|
        @min(mp * 1_000_000.0, max_model_px_f)
    else if (tier_explicit) blk: {
        const is_t_draft = std.ascii.eqlIgnoreCase(std.mem.trim(u8, user_tier.?, " \t\r\n"), "draft");
        break :blk if (is_t_draft) @min(1_000_000.0, max_model_px_f) else max_model_px_f;
    } else if (dir_mp) |dmp|
        @min(dmp * 1_000_000.0, @min(src_px, max_model_px_f))
    else if (is_draft)
        @min(1_000_000.0, @min(src_px, max_model_px_f))
    else
        @min(src_px, max_model_px_f);

    const target_px: f64 = @min(wanted_px, eff_max_px);
    const chosen = pickBestMultiplePair(c, mult, eff_ratio, target_px, eff_max_px_u64) orelse ImageDims{
        .width = c.min_side,
        .height = c.min_side,
    };

    var asked_w: u32 = chosen.width;
    var asked_h: u32 = chosen.height;
    var brought_down = false;
    if (wanted_px > eff_max_px + 1.0) {
        if (pickBestMultiplePair(c, mult, eff_ratio, wanted_px, c.max_pixels)) |unclamped| {
            if (unclamped.width != chosen.width or unclamped.height != chosen.height) {
                asked_w = unclamped.width;
                asked_h = unclamped.height;
                brought_down = true;
            }
        }
    }

    var res: EditSizeResult = .{
        .width = chosen.width,
        .height = chosen.height,
        .asked_width = asked_w,
        .asked_height = asked_h,
        .brought_down = brought_down,
        .ratio_clamped = ratio_clamped,
    };
    var tmp_lbl: [32]u8 = undefined;
    const lbl = formatAspectLabel(&tmp_lbl, chosen.width, chosen.height);
    const n = @min(lbl.len, res.aspect_buf.len);
    @memcpy(res.aspect_buf[0..n], lbl[0..n]);
    res.aspect_len = n;
    return res;
}

fn pickBestMultiplePair(
    c: dc.SizeConstraints,
    mult: u32,
    eff_ratio: f64,
    target_px: f64,
    max_px_u64: u64,
) ?ImageDims {
    var ideal_w = @sqrt(target_px * eff_ratio);
    var ideal_h = @sqrt(target_px / eff_ratio);
    const max_s: f64 = @floatFromInt(c.max_side);
    const min_s: f64 = @floatFromInt(c.min_side);
    if (ideal_w > max_s or ideal_h > max_s) {
        const scale = @min(max_s / ideal_w, max_s / ideal_h);
        ideal_w *= scale;
        ideal_h *= scale;
    }
    if (ideal_w < min_s or ideal_h < min_s) {
        const up = @max(min_s / @max(ideal_w, 1.0), min_s / @max(ideal_h, 1.0));
        const max_up = @min(max_s / @max(ideal_w, 1.0), max_s / @max(ideal_h, 1.0));
        const scale = @min(up, max_up);
        ideal_w *= scale;
        ideal_h *= scale;
    }

    const mf: f64 = @floatFromInt(mult);
    const w_lo = clampToMult(@floor(ideal_w / mf) * mf, mult, c.min_side, c.max_side);
    const w_hi = clampToMult(@ceil(ideal_w / mf) * mf, mult, c.min_side, c.max_side);
    const h_lo = clampToMult(@floor(ideal_h / mf) * mf, mult, c.min_side, c.max_side);
    const h_hi = clampToMult(@ceil(ideal_h / mf) * mf, mult, c.min_side, c.max_side);

    const w_cands = [_]u32{ w_lo, w_hi };
    const h_cands = [_]u32{ h_lo, h_hi };
    var best_w: u32 = w_lo;
    var best_h: u32 = h_lo;
    var found = false;
    var best_err: f64 = std.math.inf(f64);
    var best_area_err: f64 = std.math.inf(f64);
    const log_target = @log(eff_ratio);

    for (w_cands) |cw_raw| {
        for (h_cands) |ch_raw| {
            var cw = cw_raw;
            var ch = ch_raw;
            while (@as(u64, cw) * @as(u64, ch) > max_px_u64) {
                if (cw >= ch and cw >= c.min_side + mult) {
                    cw -= mult;
                } else if (ch >= c.min_side + mult) {
                    ch -= mult;
                } else {
                    break;
                }
            }
            if (cw == 0 or ch == 0) continue;
            if (@as(u64, cw) * @as(u64, ch) > max_px_u64) continue;
            const cr = @as(f64, @floatFromInt(cw)) / @as(f64, @floatFromInt(ch));
            const cr_sym = @max(cr, 1.0 / cr);
            if (cr_sym > c.max_ratio + 1e-6) continue;
            const err = @abs(@log(cr) - log_target);
            const area_err = @abs(@as(f64, @floatFromInt(@as(u64, cw) * @as(u64, ch))) - target_px);
            if (err + 1e-9 < best_err or (@abs(err - best_err) <= 1e-9 and area_err < best_area_err)) {
                best_err = err;
                best_area_err = area_err;
                best_w = cw;
                best_h = ch;
                found = true;
            }
        }
    }
    if (!found) return null;
    return .{ .width = best_w, .height = best_h };
}

fn clampToMult(val: f64, mult: u32, min_side: u32, max_side: u32) u32 {
    const clamped = std.math.clamp(val, @as(f64, @floatFromInt(min_side)), @as(f64, @floatFromInt(max_side)));
    const as_u32: u32 = @intFromFloat(clamped);
    const aligned = (as_u32 / mult) * mult;
    return if (aligned < min_side) ((min_side + mult - 1) / mult) * mult else aligned;
}
