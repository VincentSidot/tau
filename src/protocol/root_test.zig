//! Unit tests split out from `src/protocol/root.zig` to keep every file under 1000 lines.

const std = @import("std");
const protocol = @import("root.zig");

test "parseHostPort handles host:port and http URLs" {
    const a = try protocol.parseHostPort("127.0.0.1:7420");
    try std.testing.expectEqualStrings("127.0.0.1", a.host);
    try std.testing.expectEqual(@as(u16, 7420), a.port);

    const b = try protocol.parseHostPort("http://localhost:8081/v1");
    try std.testing.expectEqualStrings("localhost", b.host);
    try std.testing.expectEqual(@as(u16, 8081), b.port);

    try std.testing.expectError(error.InvalidAddress, protocol.parseHostPort("localhost"));
    try std.testing.expectError(error.InvalidPort, protocol.parseHostPort("localhost:0"));
}

test "SessionNode and TurnEvent round-trip through JSON" {
    const gpa = std.testing.allocator;
    const calls = [_]protocol.ToolCall{.{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"build.zig\"}" }};
    const imgs = [_][]const u8{"data:image/png;base64,AAAA"};
    const node: protocol.SessionNode = .{
        .id = "n3",
        .parent = "n2",
        .ts = 1765620007,
        .kind = .user,
        .content = "look",
        .note = "hidden model note",
        .images = &imgs,
        .tool_calls = &calls,
    };
    const encoded = try std.json.Stringify.valueAlloc(gpa, node, .{ .emit_null_optional_fields = false });
    defer gpa.free(encoded);

    const parsed = try std.json.parseFromSlice(protocol.SessionNode, gpa, encoded, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("n3", parsed.value.id);
    try std.testing.expectEqualStrings("hidden model note", parsed.value.note.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.images.len);
    try std.testing.expectEqualStrings("data:image/png;base64,AAAA", parsed.value.images[0]);
}

test "urlEncode and urlDecode round-trip paths with spaces and symbols" {
    const gpa = std.testing.allocator;
    const orig = "/tmp/my project & test/a+b=1";
    const enc = try protocol.urlEncode(gpa, orig);
    defer gpa.free(enc);
    try std.testing.expect(std.mem.findScalar(u8, enc, ' ') == null);
    try std.testing.expect(std.mem.findScalar(u8, enc, '&') == null);
    const dec = try protocol.urlDecode(gpa, enc);
    defer gpa.free(dec);
    try std.testing.expectEqualStrings(orig, dec);
}

test "appendJsonString escapes RFC 8259 special and control characters" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try protocol.appendJsonString(gpa, &out, "a\"b\\c\nd\re\tf\x08g\x0ch\x01i");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\re\\tf\\bg\\fh\\u0001i\"", out.items);
}
