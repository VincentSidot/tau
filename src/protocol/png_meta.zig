//! Minimal zero-allocation PNG signature and `IHDR` dimension parser shared
//! across `src/tui/` (`graphics`, `clipboard`) and `apps/tau-imagine/`.

const std = @import("std");

/// Standard 8-byte RFC 2083 PNG file signature.
pub const signature: [8]u8 = .{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

/// Pixel dimensions read from a PNG `IHDR` chunk.
pub const PngInfo = struct {
    width: u32,
    height: u32,
};

/// Errors returned when inspecting PNG header metadata.
pub const PngError = error{
    InvalidPng,
};

/// Returns `true` when `bytes` begins with the 8-byte PNG signature.
pub fn hasSignature(bytes: []const u8) bool {
    return bytes.len >= signature.len and std.mem.eql(u8, bytes[0..signature.len], &signature);
}

/// Parses `(width, height)` directly from a PNG's 24-byte signature + `IHDR` chunk
/// without decoding pixel data or allocating memory.
pub fn parsePngInfo(bytes: []const u8) PngError!PngInfo {
    if (bytes.len < 24) return error.InvalidPng;
    if (!hasSignature(bytes)) return error.InvalidPng;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;
    const w = std.mem.readInt(u32, bytes[16..20], .big);
    const h = std.mem.readInt(u32, bytes[20..24], .big);
    if (w == 0 or h == 0) return error.InvalidPng;
    return .{ .width = w, .height = h };
}

// ---- Unit tests ------------------------------------------------------------

test "parsePngInfo reads IHDR dimensions and rejects malformed headers" {
    const hdr = [_]u8{
        0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
        0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x04, 0x00, // width = 1024
        0x00, 0x00, 0x03, 0x00, // height = 768
    };
    try std.testing.expect(hasSignature(&hdr));
    const info = try parsePngInfo(&hdr);
    try std.testing.expectEqual(@as(u32, 1024), info.width);
    try std.testing.expectEqual(@as(u32, 768), info.height);
    try std.testing.expectError(error.InvalidPng, parsePngInfo("not a png"));
    try std.testing.expectError(error.InvalidPng, parsePngInfo(hdr[0..23]));
}
