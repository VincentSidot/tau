//! Reads the sounds of `tau chat`, at 24 kHz. The first byte says how one is written:
//! 1, one side, 16 bits a sample (the short ones: their hard edges do not survive a coding);
//! 2, two sides, IMA ADPCM, a byte for a pair, the left one in the low half.
//! Written by `tools/bake_sounds.mjs`, which reads the tables below.

const std = @import("std");

/// Samples a second, on each side.
pub const rate = 24_000;

const steps = [_]i32{ 7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767 };
const turns = [_]i32{ -1, -1, -1, -1, 2, 4, 6, 8 };

const Side = struct {
    value: i32 = 0,
    index: i32 = 0,

    fn next(self: *Side, nibble: u4) i16 {
        const step = steps[@intCast(self.index)];
        var d = step >> 3;
        if (nibble & 4 != 0) d += step;
        if (nibble & 2 != 0) d += step >> 1;
        if (nibble & 1 != 0) d += step >> 2;
        self.value = std.math.clamp(self.value + if (nibble & 8 != 0) -d else d, -32768, 32767);
        self.index = std.math.clamp(self.index + turns[nibble & 7], 0, @as(i32, steps.len - 1));
        return @intCast(self.value);
    }
};

/// Reads one sound from its start to its end, a pair of samples at a time.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 1,
    sides: [2]Side = .{ .{}, .{} },

    /// Starts at the beginning of `bytes`.
    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    /// Left and right, or `null` at the end.
    pub fn next(self: *Reader) ?[2]i16 {
        const rest = self.bytes[@min(self.at, self.bytes.len)..];
        if (rest.len == 0) return null;
        if (self.bytes[0] == 2) {
            self.at += 1;
            return .{ self.sides[0].next(@truncate(rest[0])), self.sides[1].next(@truncate(rest[0] >> 4)) };
        }
        if (rest.len < 2) return null;
        self.at += 2;
        const v = std.mem.readInt(i16, rest[0..2], .little);
        return .{ v, v };
    }
};

/// How long a sound is, in milliseconds.
pub fn lengthMs(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    return (bytes.len - 1) / @as(usize, if (bytes[0] == 2) 1 else 2) * 1000 / rate;
}

test "one side or two, up to the last sample" {
    var one: Reader = .init(&.{ 1, 0x01, 0x02, 0xff, 0xff, 0x00 });
    try std.testing.expectEqual([2]i16{ 0x201, 0x201 }, one.next().?);
    try std.testing.expectEqual([2]i16{ -1, -1 }, one.next().?);
    try std.testing.expectEqual(null, one.next());
    var two: Reader = .init(&.{ 2, 0xf7, 0x00 });
    try std.testing.expectEqual([2]i16{ 11, -11 }, two.next().?);
    try std.testing.expect(two.next() != null);
    try std.testing.expectEqual(null, two.next());
    var none: Reader = .init(&.{});
    try std.testing.expectEqual(null, none.next());
    try std.testing.expectEqual(1, lengthMs(&(.{2} ++ @as([24]u8, @splat(0)))));
}
