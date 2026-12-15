//! QA robustness tests for `store` & `protocol` (`#9`): UTF-8 boundary and
//! JSON-escape fuzzing + exhaustive `OutOfMemory` checks on `Store` operations.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

fn fuzzProtocolHelpers(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    // Clamp boundary must always stay within bounds and never split a multi-byte lead.
    const bound: usize = if (input.len > 0) @as(usize, input[0]) else 0;
    const clamped = protocol.clampUtf8Boundary(input, bound);
    try testing.expect(clamped <= input.len);
    try testing.expect(clamped <= bound);

    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(testing.allocator);
    try protocol.appendJsonString(testing.allocator, &escaped, input);

    if (protocol.urlDecode(testing.allocator, input)) |dec| {
        testing.allocator.free(dec);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    }
    _ = protocol.parseHostPort(input) catch return;
}

test "fuzz protocol jsonEscape and clampUtf8Boundary" {
    try testing.fuzz({}, fuzzProtocolHelpers, .{
        .corpus = &.{
            "",
            "hello \"world\" \\ \n\r\t\x00\x1f",
            "héllo 🌍 café",
            "\xff\xfe\xf0\x9f",
        },
    });
}

fn checkJsonEscapeOom(gpa: Allocator) Allocator.Error!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try protocol.appendJsonString(gpa, &out, "quote \" slash \\ newline \n ctrl \x07 utf8 é");
}

test "protocol jsonEscape handles every OOM without leaking" {
    try testing.checkAllAllocationFailures(testing.allocator, checkJsonEscapeOom, .{});
}

fn checkStoreLifecycleOom(gpa: Allocator, dir_path: []const u8) (store.Error || error{TestUnexpectedResult})!void {
    const io = testing.io;
    var st = try store.Store.init(gpa, io, dir_path);
    defer st.deinit();

    const sid = try st.createSession("/tmp", "mock-model", "system prompt");
    defer gpa.free(sid);

    const nid = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "hello oom" });
    defer gpa.free(nid);

    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    try testing.expect(lin.nodes.len >= 2);

    try st.deleteSession(sid);
}

test "Store create/append/linearize handles every OOM without leaking" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try testing.checkAllAllocationFailures(testing.allocator, checkStoreLifecycleOom, .{tmp_path});
}
