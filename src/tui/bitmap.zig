//! A small drawing of at most three flat colors on nothing, and its PNG (two bits a pixel,
//! deflated): what the terminal gets for the mark, the big titles and the brackets.

const std = @import("std");
const protocol = @import("protocol");
const buffer = @import("buffer.zig");

const Allocator = std.mem.Allocator;

/// Errors returned by `Bitmap.pngAlloc`.
pub const PngError = protocol.png.Writer.WriteError;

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
        var head: [13]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], self.w, .big);
        std.mem.writeInt(u32, head[4..8], self.h, .big);
        head[8..13].* = .{ 2, 3, 0, 0, 0 }; // two bits, palette
        var file: protocol.png.Writer = try .init(gpa, &head);
        defer file.deinit(gpa);
        var palette: [12]u8 = @splat(0);
        for (inks[0..@min(inks.len, 3)], 1..) |c, i| palette[i * 3 ..][0..3].* = c;
        try file.writeChunk("PLTE", &palette);
        try file.writeChunk("tRNS", &.{0});

        const row = try gpa.alloc(u8, 1 + (self.w + 3) / 4);
        defer gpa.free(row);
        for (0..self.h) |y| {
            @memset(row, 0);
            for (self.px[y * self.w ..][0..self.w], 0..) |v, x| {
                row[1 + x / 4] |= (v & 3) << @intCast(6 - 2 * (x % 4));
            }
            try file.writeRow(row);
        }
        return file.finish();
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

    const Entry = struct {
        key: u64 = 0,
        used: u64 = 0,
        png: []u8 = &.{},
        /// When the terminal got it, see `buffer.Screen.era`.
        era: u32 = 0,
    };

    /// Releases every drawing kept in memory.
    pub fn deinit(self: *PictureCache, gpa: Allocator) void {
        for (self.entries) |e| gpa.free(e.png);
        self.* = .{};
    }

    /// Id of the drawing made for `key`, when there is one. It is sent again when the terminal lost it.
    pub fn find(self: *PictureCache, screen: *buffer.Screen, key: u64) Allocator.Error!?u32 {
        for (&self.entries, 0..) |*e, i| {
            if (e.png.len == 0 or e.key != key) continue;
            self.clock += 1;
            e.used = self.clock;
            const id = first_id + @as(u32, @intCast(i));
            if (e.era != screen.era()) {
                try screen.queueImageUploadDirect(id, .png, 0, 0, e.png);
                e.era = screen.era();
            }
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
        e.* = .{ .key = key, .used = self.clock, .png = png, .era = screen.era() };
        return id;
    }
};

test "a drawing the terminal lost while it was not shown is sent again" {
    const gpa = std.testing.allocator;
    var pictures: PictureCache = .{};
    defer pictures.deinit(gpa);
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.kitty_graphics = true;
    try screen.resize(20, 4);
    var b = try Bitmap.init(gpa, 8, 8, 1);
    defer b.deinit(gpa);
    screen.beginFrame();
    _ = try pictures.put(gpa, &screen, 1, &b, &.{.{ 1, 2, 3 }});
    _ = try screen.diffToSlice();
    // Cleared while nobody asks for it: the frame that shows it next must bring it.
    try screen.resize(30, 4);
    screen.beginFrame();
    _ = try screen.diffToSlice();
    for ([_]bool{ true, false }) |sent| {
        screen.beginFrame();
        _ = try pictures.find(&screen, 1);
        try std.testing.expectEqual(sent, std.mem.find(u8, try screen.diffToSlice(), "a=t") != null);
    }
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
