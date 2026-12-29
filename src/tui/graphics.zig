//! Kitty Graphics Protocol (`APC G`), PNG `IHDR` metadata reader, bounded LRU
//! image cache, aspect-ratio cell sizing, smooth scroll cropping, and Unicode
//! half-block (`▀`) TrueColor fallback for non-Kitty terminals.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("style.zig");

const Allocator = std.mem.Allocator;

/// Pixel dimensions read from an image header (re-exported from `protocol.png_meta`).
pub const PngInfo = protocol.png_meta.PngInfo;

/// Errors returned when inspecting PNG header metadata (re-exported from `protocol.png_meta`).
pub const PngError = protocol.png_meta.PngError;

/// Parses `(width, height)` directly from a PNG's 24-byte signature + `IHDR` chunk
/// without decoding pixel data or allocating memory (re-exported from `protocol.png_meta`).
pub const parsePngInfo = protocol.png_meta.parsePngInfo;

/// Terminal cell pixel geometry reported by `IOCGWINSZ` (`xpixel/cols`, `ypixel/rows`).
pub const CellMetrics = struct {
    cell_px_w: u16 = 8,
    cell_px_h: u16 = 16,

    /// Derives cell pixel metrics from `winsize` fields, falling back to `8x16`
    /// when the terminal does not report pixel dimensions.
    pub fn fromWinsize(cols: u16, rows: u16, xpixel: u16, ypixel: u16) CellMetrics {
        if (cols == 0 or rows == 0 or xpixel < cols or ypixel < rows) {
            return .{};
        }
        return .{
            .cell_px_w = @max(@as(u16, 1), xpixel / cols),
            .cell_px_h = @max(@as(u16, 1), ypixel / rows),
        };
    }
};

/// Kitty graphics wire pixel format (`f=`).
pub const ImageFormat = enum(u8) {
    rgb = 24,
    rgba = 32,
    png = 100,
};

/// How an image fits inside its allocated cell rectangle.
pub const FitMode = enum {
    /// Scale to fit inside bounds while preserving exact pixel aspect ratio.
    contain,
    /// Like `contain`, but never upscale beyond 1:1 native pixel size.
    scale_down,
    /// Stretch to fill the entire cell rectangle.
    fill,
};

/// Source pixel crop rectangle (`w == 0 or h == 0` means uncropped full image).
pub const CropRect = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,

    /// Equality comparison.
    pub fn eql(self: CropRect, other: CropRect) bool {
        return self.x == other.x and self.y == other.y and self.w == other.w and self.h == other.h;
    }

    /// Returns `true` when an explicit sub-rectangle crop is active.
    pub fn isCropped(self: CropRect) bool {
        return self.w > 0 and self.h > 0;
    }
};

/// Active Kitty image placement recorded during frame rendering and diffed by `Screen`.
pub const Placement = struct {
    placement_id: u32,
    image_id: u32,
    col: u16,
    row: u16,
    cols: u16,
    rows: u16,
    crop: CropRect = .{},
    z_index: i32 = 0,
    /// Keeps the picture at its own size in pixels: a hairline stays a hairline.
    /// `cols` and `rows` then only say which cells it touches.
    native: bool = false,
    /// Shift inside the first cell, in pixels.
    dx: u8 = 0,
    dy: u8 = 0,

    /// Equality comparison used by `Screen` placement diffing.
    pub fn eql(self: Placement, other: Placement) bool {
        return self.placement_id == other.placement_id and
            self.image_id == other.image_id and
            self.col == other.col and
            self.row == other.row and
            self.cols == other.cols and
            self.rows == other.rows and
            self.z_index == other.z_index and
            self.native == other.native and
            self.dx == other.dx and
            self.dy == other.dy and
            self.crop.eql(other.crop);
    }
};

/// Result of clipping an image rectangle against a viewport (with pixel crop for smooth scrolling).
pub const ClippedPlacement = struct {
    col: u16,
    row: u16,
    cols: u16,
    rows: u16,
    crop: CropRect,
};

/// Computes exact `(cols, rows)` preserving pixel aspect ratio for an image of
/// `(px_w, px_h)` inside `(max_cols, max_rows)` given `metrics` and `fit`.
pub fn computeAspectCells(
    px_w: u32,
    px_h: u32,
    max_cols: u16,
    max_rows: u16,
    metrics: CellMetrics,
    fit: FitMode,
) struct { cols: u16, rows: u16 } {
    if (px_w == 0 or px_h == 0 or max_cols == 0 or max_rows == 0) {
        return .{ .cols = 0, .rows = 0 };
    }
    if (fit == .fill) return .{ .cols = max_cols, .rows = max_rows };

    const cw: f64 = @floatFromInt(@max(metrics.cell_px_w, 1));
    const ch: f64 = @floatFromInt(@max(metrics.cell_px_h, 1));
    const iw: f64 = @floatFromInt(px_w);
    const ih: f64 = @floatFromInt(px_h);

    const max_px_w: f64 = @as(f64, @floatFromInt(max_cols)) * cw;
    const max_px_h: f64 = @as(f64, @floatFromInt(max_rows)) * ch;

    var scale = @min(max_px_w / iw, max_px_h / ih);
    if (fit == .contain) {
        // Cells are taller than wide: with whole rows first, the columns follow closely. Rounding
        // both up stretched a small picture by an eighth.
        var rows: u16 = std.math.clamp(@as(u16, @intFromFloat(@round(ih * scale / ch))), 1, max_rows);
        while (true) : (rows -= 1) {
            const cols = @round(@as(f64, @floatFromInt(rows)) * ch * iw / ih / cw);
            if (cols <= @as(f64, @floatFromInt(max_cols)) or rows == 1) return .{ .cols = @intFromFloat(std.math.clamp(cols, 1, @as(f64, @floatFromInt(max_cols)))), .rows = rows };
        }
    }
    if (fit == .scale_down and scale > 1.0) scale = 1.0;

    const out_cols_f = @ceil((iw * scale) / cw);
    const out_rows_f = @ceil((ih * scale) / ch);

    const out_cols: u16 = @min(max_cols, @max(@as(u16, 1), @as(u16, @intFromFloat(out_cols_f))));
    const out_rows: u16 = @min(max_rows, @max(@as(u16, 1), @as(u16, @intFromFloat(out_rows_f))));
    return .{ .cols = out_cols, .rows = out_rows };
}

/// Clips a logically positioned image rectangle `(full_col, full_row, full_cols, full_rows)`
/// against a viewport `(clip_x, clip_y, clip_w, clip_h)`, computing the exact source pixel
/// `CropRect` so images scroll smoothly line-by-line across viewport boundaries.
pub fn clipPlacementToViewport(
    full_col: i32,
    full_row: i32,
    full_cols: u16,
    full_rows: u16,
    px_w: u32,
    px_h: u32,
    clip_x: u16,
    clip_y: u16,
    clip_w: u16,
    clip_h: u16,
) ?ClippedPlacement {
    if (full_cols == 0 or full_rows == 0 or clip_w == 0 or clip_h == 0) return null;

    const x0 = @max(full_col, @as(i32, clip_x));
    const y0 = @max(full_row, @as(i32, clip_y));
    const x1 = @min(full_col + @as(i32, full_cols), @as(i32, clip_x) + @as(i32, clip_w));
    const y1 = @min(full_row + @as(i32, full_rows), @as(i32, clip_y) + @as(i32, clip_h));
    if (x1 <= x0 or y1 <= y0) return null;

    const vis_cols: u16 = @intCast(x1 - x0);
    const vis_rows: u16 = @intCast(y1 - y0);

    var crop: CropRect = .{};
    const is_clipped = (x0 != full_col) or (y0 != full_row) or (vis_cols != full_cols) or (vis_rows != full_rows);
    if (is_clipped and px_w > 0 and px_h > 0) {
        const off_c: u64 = @intCast(x0 - full_col);
        const off_r: u64 = @intCast(y0 - full_row);
        const cx: u32 = @intCast((off_c * px_w) / full_cols);
        const cy: u32 = @intCast((off_r * px_h) / full_rows);
        const cw: u32 = @max(@as(u32, 1), @as(u32, @intCast((@as(u64, vis_cols) * px_w) / full_cols)));
        const ch: u32 = @max(@as(u32, 1), @as(u32, @intCast((@as(u64, vis_rows) * px_h) / full_rows)));
        crop = .{
            .x = @min(cx, px_w - 1),
            .y = @min(cy, px_h - 1),
            .w = @min(cw, px_w - @min(cx, px_w - 1)),
            .h = @min(ch, px_h - @min(cy, px_h - 1)),
        };
    }

    return .{
        .col = @intCast(x0),
        .row = @intCast(y0),
        .cols = vis_cols,
        .rows = vis_rows,
        .crop = crop,
    };
}

/// Appends a Kitty Graphics capability probe (`a=q` 1x1 pixel) followed by a `DA1`
/// sentinel (`\x1b[c`) so non-Kitty terminals still reply immediately.
pub fn appendProbeQuery(gpa: Allocator, out: *std.ArrayList(u8), query_id: u32) Allocator.Error!void {
    try out.print(gpa, "\x1b_Gi={d},s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c", .{query_id});
}

/// Uploads image bytes via Kitty Graphics direct chunked transmission (`a=t,t=d,q=2`).
/// Uses 4096-byte base64 chunks (3072 raw bytes per chunk) with zero intermediate allocations.
pub fn appendTransmitDirect(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    image_id: u32,
    format: ImageFormat,
    px_w: u32,
    px_h: u32,
    payload: []const u8,
) Allocator.Error!void {
    const raw_chunk_max: usize = 3072; // 3072 raw bytes -> exactly 4096 base64 chars
    var b64_buf: [4096]u8 = undefined;
    var offset: usize = 0;
    var first = true;

    while (first or offset < payload.len) {
        const end = @min(payload.len, offset + raw_chunk_max);
        const slice = payload[offset..end];
        const more: u8 = if (end < payload.len) 1 else 0;
        const encoded = std.base64.standard.Encoder.encode(&b64_buf, slice);

        if (first) {
            if (format == .png) {
                try out.print(gpa, "\x1b_Ga=t,f=100,t=d,i={d},q=2,m={d};", .{ image_id, more });
            } else {
                try out.print(gpa, "\x1b_Ga=t,f={d},t=d,i={d},s={d},v={d},q=2,m={d};", .{
                    @backingInt(format), image_id, px_w, px_h, more,
                });
            }
            first = false;
        } else {
            try out.print(gpa, "\x1b_Gm={d};", .{more});
        }
        try out.appendSlice(gpa, encoded);
        try out.appendSlice(gpa, "\x1b\\");
        offset = end;
        if (more == 0) break;
    }
}

/// Uploads a local image file by path (`a=t,t=f,q=2`) without copying image bytes over stdout.
pub fn appendTransmitFile(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    image_id: u32,
    format: ImageFormat,
    px_w: u32,
    px_h: u32,
    abs_path: []const u8,
) Allocator.Error!void {
    const enc_len = std.base64.standard.Encoder.calcSize(abs_path.len);
    if (format == .png) {
        try out.print(gpa, "\x1b_Ga=t,f=100,t=f,i={d},q=2;", .{image_id});
    } else {
        try out.print(gpa, "\x1b_Ga=t,f={d},t=f,i={d},s={d},v={d},q=2;", .{
            @backingInt(format), image_id, px_w, px_h,
        });
    }
    const start = out.items.len;
    try out.resize(gpa, start + enc_len);
    _ = std.base64.standard.Encoder.encode(out.items[start .. start + enc_len], abs_path);
    try out.appendSlice(gpa, "\x1b\\");
}

/// Emits cursor positioning + Kitty placement (`a=p,C=1,q=2`) for `p`.
pub fn appendPlace(gpa: Allocator, out: *std.ArrayList(u8), p: Placement) Allocator.Error!void {
    try out.print(gpa, "\x1b[{d};{d}H\x1b_Ga=p,i={d},p={d}", .{
        @as(u32, p.row) + 1,
        @as(u32, p.col) + 1,
        p.image_id,
        p.placement_id,
    });
    if (!p.native) try out.print(gpa, ",c={d},r={d}", .{ p.cols, p.rows });
    try out.appendSlice(gpa, ",C=1,q=2");
    if (p.dx > 0) try out.print(gpa, ",X={d}", .{p.dx});
    if (p.dy > 0) try out.print(gpa, ",Y={d}", .{p.dy});
    if (p.crop.isCropped()) {
        try out.print(gpa, ",x={d},y={d},w={d},h={d}", .{ p.crop.x, p.crop.y, p.crop.w, p.crop.h });
    }
    if (p.z_index != 0) {
        try out.print(gpa, ",z={d}", .{p.z_index});
    }
    try out.appendSlice(gpa, "\x1b\\");
}

/// Deletes a single placement while keeping the uploaded image cached in terminal memory.
pub fn appendDeletePlacement(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    image_id: u32,
    placement_id: u32,
) Allocator.Error!void {
    try out.print(gpa, "\x1b_Ga=d,d=i,i={d},p={d},q=2\x1b\\", .{ image_id, placement_id });
}

/// Deletes an uploaded image and all its placements (`d=I` frees terminal memory).
pub fn appendDeleteImage(gpa: Allocator, out: *std.ArrayList(u8), image_id: u32) Allocator.Error!void {
    try out.print(gpa, "\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{image_id});
}

/// Deletes all Kitty graphics placements and frees terminal image memory (`d=A`).
pub fn appendDeleteAll(gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.appendSlice(gpa, "\x1b_Ga=d,d=A,q=2\x1b\\");
}

/// Bounded zero-allocation LRU cache mapping content hashes to uploaded Kitty `image_id`s.
pub fn ImageCache(comptime max_entries: usize) type {
    return struct {
        entries: [max_entries]Entry = @splat(.{}),
        next_id: u32 = 1,
        clock: u64 = 0,

        const Self = @This();

        /// One cached terminal image entry.
        pub const Entry = struct {
            occupied: bool = false,
            hash: u64 = 0,
            image_id: u32 = 0,
            px_w: u32 = 0,
            px_h: u32 = 0,
            format: ImageFormat = .png,
            last_used: u64 = 0,
        };

        /// Result of looking up or registering an image in the cache.
        pub const LookupResult = struct {
            image_id: u32,
            /// `true` when the caller must transmit the image payload to the terminal.
            needs_upload: bool,
            /// Non-null when an LRU entry was evicted and should be deleted via `appendDeleteImage`.
            evicted_id: ?u32 = null,
        };

        /// Looks up an image by `content_hash`, allocating a fresh `image_id` (and
        /// evicting the LRU entry if full) on miss.
        pub fn acquire(
            self: *Self,
            content_hash: u64,
            format: ImageFormat,
            px_w: u32,
            px_h: u32,
        ) LookupResult {
            self.clock += 1;

            var empty_slot: ?usize = null;
            var lru_slot: usize = 0;
            var lru_tick: u64 = std.math.maxInt(u64);

            for (&self.entries, 0..) |*e, idx| {
                if (e.occupied) {
                    if (e.hash == content_hash and e.format == format and e.px_w == px_w and e.px_h == px_h) {
                        e.last_used = self.clock;
                        return .{ .image_id = e.image_id, .needs_upload = false };
                    }
                    if (e.last_used < lru_tick) {
                        lru_tick = e.last_used;
                        lru_slot = idx;
                    }
                } else if (empty_slot == null) {
                    empty_slot = idx;
                }
            }

            const slot = empty_slot orelse lru_slot;
            const evicted: ?u32 = if (self.entries[slot].occupied) self.entries[slot].image_id else null;
            const new_id = self.next_id;
            self.next_id +%= 1;
            if (self.next_id == 0) self.next_id = 1;

            self.entries[slot] = .{
                .occupied = true,
                .hash = content_hash,
                .image_id = new_id,
                .px_w = px_w,
                .px_h = px_h,
                .format = format,
                .last_used = self.clock,
            };
            return .{ .image_id = new_id, .needs_upload = true, .evicted_id = evicted };
        }

        /// Clears all cached entries (e.g. after terminal reset or `appendDeleteAll`).
        pub fn clear(self: *Self) void {
            self.entries = @splat(.{});
        }
    };
}

/// Quarters of a cell: the bits of the index are top left, top right, bottom left, bottom right.
const quarters = [16]u21{ ' ', '▘', '▝', '▀', '▖', '▌', '▞', '▛', '▗', '▚', '▐', '▜', '▄', '▙', '▟', '█' };

/// The character and the two colors closest to four pixels.
pub fn quarterCell(px: [4][3]u8) struct { glyph: u21, fg: style.Color, bg: style.Color } {
    // The two that differ the most, then the side each of the others is on.
    var a: usize = 0;
    var b: usize = 0;
    var far: u32 = 0;
    for (0..4) |i| for (i + 1..4) |j| {
        const d = distance(px[i], px[j]);
        if (d > far) {
            far = d;
            a = i;
            b = j;
        }
    };
    var mask: u4 = 0;
    var sum: [2][3]u32 = @splat(@splat(0));
    var n: [2]u32 = @splat(0);
    for (px, 0..) |p, i| {
        const on = far > 0 and distance(p, px[a]) <= distance(p, px[b]);
        if (on) mask |= @as(u4, 1) << @intCast(i);
        n[@intFromBool(on)] += 1;
        for (&sum[@intFromBool(on)], p) |*s, v| s.* += v;
    }
    var mean: [2]style.Color = @splat(.default);
    for (&mean, sum, n) |*m, s, k| {
        if (k > 0) m.* = .rgb(@intCast(s[0] / k), @intCast(s[1] / k), @intCast(s[2] / k));
    }
    return .{ .glyph = quarters[mask], .fg = mean[1], .bg = mean[0] };
}

fn distance(a: [3]u8, b: [3]u8) u32 {
    var d: u32 = 0;
    for (a, b) |x, y| {
        const v: u32 = @abs(@as(i32, x) - y);
        d += v * v;
    }
    return d;
}

// ---- Unit tests ------------------------------------------------------------

test "quarterCell keeps the shape and the two colors of four pixels" {
    const red = [3]u8{ 200, 0, 0 };
    const blue = [3]u8{ 0, 0, 200 };
    const left = quarterCell(.{ red, blue, red, blue });
    try std.testing.expectEqual('▌', left.glyph);
    try std.testing.expect(left.fg.eql(.rgb(200, 0, 0)) and left.bg.eql(.rgb(0, 0, 200)));
    const flat = quarterCell(.{ blue, blue, blue, blue });
    try std.testing.expectEqual(' ', flat.glyph);
    try std.testing.expect(flat.bg.eql(.rgb(0, 0, 200)));
}

test "parsePngInfo reads IHDR dimensions and rejects malformed headers" {
    var hdr = [_]u8{
        0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
        0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x04, 0x00, // width = 1024
        0x00, 0x00, 0x03, 0x00, // height = 768
    };
    const info = try parsePngInfo(&hdr);
    try std.testing.expectEqual(@as(u32, 1024), info.width);
    try std.testing.expectEqual(@as(u32, 768), info.height);
    try std.testing.expectError(error.InvalidPng, parsePngInfo("not a png"));
}

test "computeAspectCells preserves pixel aspect ratio across cell geometry" {
    // Square 256x256 image on 8x16 cells -> needs twice as many cols as rows.
    const sz = computeAspectCells(256, 256, 40, 10, .{ .cell_px_w = 8, .cell_px_h = 16 }, .contain);
    try std.testing.expectEqual(@as(u16, 20), sz.cols);
    try std.testing.expectEqual(@as(u16, 10), sz.rows);
}

test "clipPlacementToViewport computes smooth scroll pixel crop" {
    // 10-row image (100px tall) scrolled 3 rows above top of viewport (clip_y = 0, clip_h = 10).
    const clipped = clipPlacementToViewport(2, -3, 20, 10, 200, 100, 0, 0, 80, 10).?;
    try std.testing.expectEqual(@as(u16, 2), clipped.col);
    try std.testing.expectEqual(@as(u16, 0), clipped.row);
    try std.testing.expectEqual(@as(u16, 20), clipped.cols);
    try std.testing.expectEqual(@as(u16, 7), clipped.rows);
    try std.testing.expectEqual(@as(u32, 0), clipped.crop.x);
    try std.testing.expectEqual(@as(u32, 30), clipped.crop.y);
    try std.testing.expectEqual(@as(u32, 200), clipped.crop.w);
    try std.testing.expectEqual(@as(u32, 70), clipped.crop.h);

    // Completely scrolled out of view -> null.
    try std.testing.expect(clipPlacementToViewport(0, -10, 20, 10, 200, 100, 0, 0, 80, 10) == null);
}

test "Kitty transmit chunking, placement, and LRU eviction" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    // Payload > 3072 bytes must split into m=1 then m=0 chunks.
    const big: [4000]u8 = @splat('A');
    try appendTransmitDirect(gpa, &out, 7, .png, 100, 100, &big);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b_Ga=t,f=100,t=d,i=7,q=2,m=1;") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b_Gm=0;") != null);

    out.clearRetainingCapacity();
    try appendPlace(gpa, &out, .{
        .placement_id = 2,
        .image_id = 7,
        .col = 4,
        .row = 2,
        .cols = 20,
        .rows = 8,
        .crop = .{ .x = 0, .y = 10, .w = 100, .h = 90 },
    });
    try std.testing.expectEqualStrings(
        "\x1b[3;5H\x1b_Ga=p,i=7,p=2,c=20,r=8,C=1,q=2,x=0,y=10,w=100,h=90\x1b\\",
        out.items,
    );

    var cache: ImageCache(2) = .{};
    const r1 = cache.acquire(111, .png, 10, 10);
    try std.testing.expect(r1.needs_upload and r1.evicted_id == null);
    const r1_hit = cache.acquire(111, .png, 10, 10);
    try std.testing.expect(!r1_hit.needs_upload and r1_hit.image_id == r1.image_id);
    const r2 = cache.acquire(222, .png, 10, 10);
    try std.testing.expect(r2.needs_upload and r2.evicted_id == null);
    _ = cache.acquire(111, .png, 10, 10); // refresh 111 so 222 is LRU
    const r3 = cache.acquire(333, .png, 10, 10);
    try std.testing.expectEqual(@as(?u32, r2.image_id), r3.evicted_id);
}
