//! 8-bit PNG codec shared by the drawing tools (`apps/tau-imagine`) and by the terminal, which
//! shrinks a picture before it shows it.

const std = @import("std");
const png_meta = @import("png_meta.zig");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// Pixels of a picture, three bytes each.
pub const RgbImage = Pixels(3);
/// Pixels of a picture, four bytes each: the last one is how solid it is.
pub const RgbaImage = Pixels(4);

fn Pixels(comptime channels: u8) type {
    return struct {
        width: u32,
        height: u32,
        pixels: []u8,

        /// Bytes per pixel.
        pub const depth = channels;

        /// Releases the pixels.
        pub fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.pixels);
            self.* = undefined;
        }
    };
}

/// Errors returned by the codec and by what is built on it.
pub const Error = error{
    InvalidPng,
    UnsupportedFormat,
    InvalidDimensions,
    OutOfMemory,
};

/// Reads a grayscale, RGB or RGBA picture, without its transparency.
pub fn decodeRgb(gpa: Allocator, data: []const u8) Error!RgbImage {
    return decode(RgbImage, gpa, data);
}

/// Reads a grayscale, RGB or RGBA picture, with its transparency when it has some.
pub fn decodeRgba(gpa: Allocator, data: []const u8) Error!RgbaImage {
    return decode(RgbaImage, gpa, data);
}

fn decode(Out: type, gpa: Allocator, data: []const u8) Error!Out {
    if (data.len < 33 or !png_meta.hasSignature(data)) return error.InvalidPng;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    var pos: usize = png_meta.signature.len;
    while (pos + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const kind = data[pos + 4 ..][0..4];
        if (pos + 12 + len > data.len) return error.InvalidPng;
        const body = data[pos + 8 ..][0..len];
        pos += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len < 13) return error.InvalidPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            bit_depth = body[8];
            color_type = body[9];
            if (body[12] != 0) return error.UnsupportedFormat; // interlaced
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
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
    const row_bytes = @as(usize, width) * channels;
    const raw_len = @as(usize, height) * (1 + row_bytes);
    if (raw_len > 128 << 20) return error.InvalidDimensions;

    var in = std.Io.Reader.fixed(idat.items);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var inflate = flate.Decompress.init(&in, .zlib, window);
    const raw = inflate.reader.allocRemaining(gpa, .limited(raw_len + 64)) catch return error.InvalidPng;
    defer gpa.free(raw);
    if (raw.len < raw_len) return error.InvalidPng;

    const none = try gpa.alloc(u8, row_bytes);
    defer gpa.free(none);
    @memset(none, 0);
    const out = try gpa.alloc(u8, @as(usize, width) * height * Out.depth);
    errdefer gpa.free(out);
    var above: []const u8 = none;
    for (0..height) |y| {
        const line = raw[y * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        const cur = line[1..];
        // Undone in place: the line above is already in the clear.
        for (cur, 0..) |*v, i| {
            const a: u8 = if (i >= channels) cur[i - channels] else 0;
            const b = above[i];
            const c: u8 = if (i >= channels) above[i - channels] else 0;
            v.* +%= switch (line[0]) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @intCast((@as(u16, a) + b) >> 1),
                4 => paeth(a, b, c),
                else => return error.InvalidPng,
            };
        }
        above = cur;
        for (0..width) |x| {
            const from = cur[x * channels ..][0..channels];
            const to = out[(y * width + x) * Out.depth ..][0..Out.depth];
            if (channels == 1) @memset(to[0..3], from[0]) else @memcpy(to[0..3], from[0..3]);
            if (Out.depth == 4) to[3] = if (channels == 4) from[3] else 255;
        }
    }
    return .{ .width = width, .height = height, .pixels = out };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    return if (pb <= pc) b else c;
}

/// Writes a picture as PNG (caller frees).
pub fn encodeRgb(gpa: Allocator, img: RgbImage) Error![]u8 {
    if (img.width == 0 or img.height == 0) return error.InvalidDimensions;
    const row_bytes = @as(usize, img.width) * 3;
    const row = try gpa.alloc(u8, 1 + row_bytes);
    defer gpa.free(row);
    // Each byte is kept as its distance to the one on its left, which packs better.
    row[0] = 1;
    var head: [13]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], img.width, .big);
    std.mem.writeInt(u32, head[4..8], img.height, .big);
    head[8..13].* = .{ 8, 2, 0, 0, 0 };

    var file: Writer = try .init(gpa, &head);
    defer file.deinit(gpa);
    for (0..img.height) |y| {
        const from = img.pixels[y * row_bytes ..][0..row_bytes];
        for (row[1..], from, 0..) |*to, v, i| to.* = v -% (if (i >= 3) from[i - 3] else 0);
        file.writeRow(row) catch return error.OutOfMemory;
    }
    return file.finish() catch error.OutOfMemory;
}

/// Writes a PNG file line by line.
pub const Writer = struct {
    gpa: Allocator,
    out: std.Io.Writer.Allocating,
    body: *std.Io.Writer.Allocating,
    z: *flate.Compress,
    window: []u8,

    /// Errors of a write that only fails for want of memory.
    pub const WriteError = Allocator.Error || std.Io.Writer.Error;

    /// Starts a file with the bytes of its `IHDR` chunk.
    pub fn init(gpa: Allocator, head: *const [13]u8) Allocator.Error!Writer {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        out.writer.writeAll(&png_meta.signature) catch return error.OutOfMemory;
        chunk(&out.writer, "IHDR", head) catch return error.OutOfMemory;
        const body = try gpa.create(std.Io.Writer.Allocating);
        errdefer gpa.destroy(body);
        body.* = try .initCapacity(gpa, 4096);
        errdefer body.deinit();
        // The compressor holds more than 200 kB: not something for a worker's stack.
        const z = try gpa.create(flate.Compress);
        errdefer gpa.destroy(z);
        const window = try gpa.alloc(u8, flate.max_window_len);
        errdefer gpa.free(window);
        z.* = flate.Compress.init(&body.writer, window, .zlib, .level_4) catch return error.OutOfMemory;
        return .{ .gpa = gpa, .out = out, .body = body, .z = z, .window = window };
    }

    /// Releases what `finish` did not hand over.
    pub fn deinit(self: *Writer, gpa: Allocator) void {
        self.out.deinit();
        self.body.deinit();
        gpa.destroy(self.body);
        gpa.destroy(self.z);
        gpa.free(self.window);
    }

    /// Adds a chunk between the head and the pixels (a palette, its transparency).
    pub fn writeChunk(self: *Writer, kind: *const [4]u8, bytes: []const u8) WriteError!void {
        try chunk(&self.out.writer, kind, bytes);
    }

    /// Adds one line: its filter byte, then its pixels.
    pub fn writeRow(self: *Writer, row: []const u8) WriteError!void {
        try self.z.writer.writeAll(row);
    }

    /// Ends the file (caller frees it).
    pub fn finish(self: *Writer) WriteError![]u8 {
        try self.z.finish();
        try chunk(&self.out.writer, "IDAT", self.body.written());
        try chunk(&self.out.writer, "IEND", "");
        return self.out.toOwnedSlice();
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

/// A copy with its longest side at most `side`: each pixel is the mean of those it covers.
pub fn shrink(gpa: Allocator, src: RgbImage, side: u32) Allocator.Error!RgbImage {
    const long = @max(src.width, src.height);
    if (long <= side) return .{ .width = src.width, .height = src.height, .pixels = try gpa.dupe(u8, src.pixels) };
    const w: u32 = @intCast(@max(1, @as(u64, src.width) * side / long));
    const h: u32 = @intCast(@max(1, @as(u64, src.height) * side / long));
    const out = try gpa.alloc(u8, @as(usize, w) * h * 3);
    for (0..h) |y| {
        const y0 = y * src.height / h;
        const y1 = @max(y0 + 1, (y + 1) * src.height / h);
        for (0..w) |x| {
            const x0 = x * src.width / w;
            const x1 = @max(x0 + 1, (x + 1) * src.width / w);
            var sum: [3]u64 = @splat(0);
            for (y0..y1) |sy| for (x0..x1) |sx| {
                const px = src.pixels[(sy * src.width + sx) * 3 ..][0..3];
                for (&sum, px) |*s, v| s.* += v;
            };
            for (out[(y * w + x) * 3 ..][0..3], sum) |*to, s| to.* = @intCast(s / ((y1 - y0) * (x1 - x0)));
        }
    }
    return .{ .width = w, .height = h, .pixels = out };
}

test "a picture survives the round trip, and shrinks to the mean of its pixels" {
    const gpa = std.testing.allocator;
    var px: [8 * 4 * 3]u8 = undefined;
    for (0..8 * 4) |i| px[i * 3 ..][0..3].* = if (i % 2 == 0) .{ 200, 10, 0 } else .{ 100, 30, 0 };
    const src: RgbImage = .{ .width = 8, .height = 4, .pixels = &px };
    const file = try encodeRgb(gpa, src);
    defer gpa.free(file);
    var back = try decodeRgb(gpa, file);
    defer back.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &px, back.pixels);
    var clear = try decodeRgba(gpa, file);
    defer clear.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 200, 10, 0, 255 }, clear.pixels[0..4]);

    var small = try shrink(gpa, back, 4);
    defer small.deinit(gpa);
    try std.testing.expectEqual(2, small.height);
    try std.testing.expectEqualSlices(u8, &.{ 150, 20, 0 }, small.pixels[0..3]);
    try std.testing.expectError(error.InvalidPng, decodeRgb(gpa, file[0..40]));
}
