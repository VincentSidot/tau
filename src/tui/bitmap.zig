//! A small drawing of at most three flat colors on nothing, and its PNG (two bits a pixel,
//! deflated): what the terminal gets for the mark, the big titles and the brackets.

const std = @import("std");
const protocol = @import("protocol");
const buffer = @import("buffer.zig");

const Allocator = std.mem.Allocator;

/// Errors returned by `Bitmap.pngAlloc`.
pub const PngError = Allocator.Error || std.Io.Writer.Error;

/// Pixels holding `0` (nothing) or an ink from `1` to `3`.
pub const Bitmap = struct {
    w: u32,
    h: u32,
    px: []u8,

    /// Creates a drawing of `w` by `h` pixels, all set to `v`.
    pub fn init(gpa: Allocator, w: u32, h: u32, v: u8) Allocator.Error!Bitmap {
        const px = try gpa.alloc(u8, @as(usize, w) * h);
        @memset(px, v);
        return .{ .w = w, .h = h, .px = px };
    }

    /// Releases the pixels.
    pub fn deinit(self: *Bitmap, gpa: Allocator) void {
        gpa.free(self.px);
    }

    /// Paints a square of `s` pixels. A higher ink wins over a lower one.
    pub fn dot(self: *Bitmap, x: i32, y: i32, ink: u8, s: u32) void {
        for (0..s) |j| {
            for (0..s) |i| {
                const a = x + @as(i32, @intCast(i));
                const b = y + @as(i32, @intCast(j));
                if (a < 0 or b < 0 or a >= self.w or b >= self.h) continue;
                const p = &self.px[@as(usize, @intCast(b)) * self.w + @as(usize, @intCast(a))];
                p.* = @max(p.*, ink);
            }
        }
    }

    /// Paints a straight stroke, `s` pixels thick.
    pub fn line(self: *Bitmap, x0: f32, y0: f32, x1: f32, y1: f32, ink: u8, s: u32) void {
        const n = @max(1.0, @ceil(@max(@abs(x1 - x0), @abs(y1 - y0))));
        var i: f32 = 0;
        while (i <= n) : (i += 1) {
            self.dot(round(x0 + (x1 - x0) * i / n), round(y0 + (y1 - y0) * i / n), ink, s);
        }
    }

    /// Encodes the drawing with `inks[0]` as ink 1 and so on (caller owns the bytes).
    pub fn pngAlloc(self: *const Bitmap, gpa: Allocator, inks: []const [3]u8) PngError![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeAll(&protocol.png_meta.signature);

        var head: [13]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], self.w, .big);
        std.mem.writeInt(u32, head[4..8], self.h, .big);
        head[8..13].* = .{ 2, 3, 0, 0, 0 }; // two bits, palette
        try chunk(w, "IHDR", &head);

        var palette: [12]u8 = @splat(0);
        for (inks[0..@min(inks.len, 3)], 1..) |c, i| palette[i * 3 ..][0..3].* = c;
        try chunk(w, "PLTE", &palette);
        try chunk(w, "tRNS", &.{0});

        var body: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
        defer body.deinit();
        const flate = std.compress.flate;
        // The compressor holds more than 200 kB: not something for a worker's stack.
        const z = try gpa.create(flate.Compress);
        defer gpa.destroy(z);
        const window = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(window);
        z.* = try .init(&body.writer, window, .zlib, .level_4);
        const row = try gpa.alloc(u8, 1 + (self.w + 3) / 4);
        defer gpa.free(row);
        for (0..self.h) |y| {
            @memset(row, 0);
            for (self.px[y * self.w ..][0..self.w], 0..) |v, x| {
                row[1 + x / 4] |= (v & 3) << @intCast(6 - 2 * (x % 4));
            }
            try z.writer.writeAll(row);
        }
        try z.finish();
        try chunk(w, "IDAT", body.written());
        try chunk(w, "IEND", "");
        return out.toOwnedSlice();
    }
};

/// The drawings the terminal already holds. One is made once, sent once, then only shown
/// again: the least recently used one leaves when the cache is full.
pub const PictureCache = struct {
    entries: [capacity]Entry = @splat(.{}),
    clock: u64 = 0,

    const capacity = 24;
    /// First id used with the terminal, away from those of photographs and formulas.
    const first_id: u32 = 700;

    const Entry = struct { key: u64 = 0, used: u64 = 0, png: []u8 = &.{} };

    /// Releases every drawing kept in memory.
    pub fn deinit(self: *PictureCache, gpa: Allocator) void {
        for (self.entries) |e| gpa.free(e.png);
        self.* = .{};
    }

    /// Id of the drawing made for `key`, when there is one. After a full repaint it is sent again.
    pub fn find(self: *PictureCache, screen: *buffer.Screen, key: u64) Allocator.Error!?u32 {
        for (&self.entries, 0..) |*e, i| {
            if (e.png.len == 0 or e.key != key) continue;
            self.clock += 1;
            e.used = self.clock;
            const id = first_id + @as(u32, @intCast(i));
            if (screen.force_full_redraw) try screen.queueImageUploadDirect(id, .png, 0, 0, e.png);
            return id;
        }
        return null;
    }

    /// Sends a new drawing and returns its id.
    pub fn put(
        self: *PictureCache,
        gpa: Allocator,
        screen: *buffer.Screen,
        key: u64,
        drawing: *const Bitmap,
        inks: []const [3]u8,
    ) PngError!u32 {
        const png = try drawing.pngAlloc(gpa, inks);
        errdefer gpa.free(png);
        var oldest: usize = 0;
        for (self.entries, 0..) |e, i| {
            if (e.used < self.entries[oldest].used) oldest = i;
        }
        const id = first_id + @as(u32, @intCast(oldest));
        const e = &self.entries[oldest];
        if (e.png.len > 0) try screen.queueImageDelete(id);
        try screen.queueImageUploadDirect(id, .png, 0, 0, png);
        gpa.free(e.png);
        self.clock += 1;
        e.* = .{ .key = key, .used = self.clock, .png = png };
        return id;
    }
};

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, body: []const u8) std.Io.Writer.Error!void {
    try w.writeInt(u32, @intCast(body.len), .big);
    try w.writeAll(kind);
    try w.writeAll(body);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(body);
    try w.writeInt(u32, crc.final(), .big);
}

fn round(v: f32) i32 {
    return @intFromFloat(@floor(v + 0.5));
}

test "Bitmap encodes a small palette PNG" {
    const gpa = std.testing.allocator;
    var b = try Bitmap.init(gpa, 200, 40, 0);
    defer b.deinit(gpa);
    b.line(0, 0, 199, 39, 1, 1);
    b.dot(-3, 5, 2, 8);
    try std.testing.expectEqual(@as(u8, 2), b.px[5 * 200]);
    const png = try b.pngAlloc(gpa, &.{ .{ 1, 2, 3 }, .{ 4, 5, 6 } });
    defer gpa.free(png);
    const info = try protocol.png_meta.parsePngInfo(png);
    try std.testing.expectEqual(@as(u32, 200), info.width);
    try std.testing.expect(png.len < 900);
}
