//! Unit tests for `VoidFS` (`/void/` aliases, manuals, scratchpad, inbox, groups, CoW fork, grep) (`#20`).

const std = @import("std");
const voidfs = @import("root.zig");

test "VoidFS handles aliases, /void root, manuals, scratch CAS edit, signed inbox/board, CoW fork, and grep" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var vfs = try voidfs.VoidFS.init(gpa, io, null);
    defer vfs.deinit();

    const n1 = try voidfs.normalizePath(gpa, "scratch/a.clj");
    defer gpa.free(n1);
    try std.testing.expectEqualStrings("/void/self/scratch/a.clj", n1);
    const n2 = try voidfs.normalizePath(gpa, "@a1/status");
    defer gpa.free(n2);
    try std.testing.expectEqualStrings("/void/agents/a1/status", n2);
    const n3 = try voidfs.normalizePath(gpa, "#g1/board");
    defer gpa.free(n3);
    try std.testing.expectEqualStrings("/void/groups/g1/board", n3);
    try std.testing.expectError(error.InvalidPath, voidfs.normalizePath(gpa, "/void/self/../../etc/passwd"));

    var w1 = try vfs.editAlloc("main", "scratch/a.clj", "", "(+ 1 2)\n(+ 3 4)");
    defer w1.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), w1.rev);

    var w2 = try vfs.editAlloc("main", "/void/self/scratch/a.clj", "(+ 3 4)", "(+ 3 40)");
    defer w2.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 2), w2.rev);

    const slice = try vfs.readAlloc("main", "scratch/a.clj", 2, 2, 0);
    defer gpa.free(slice);
    try std.testing.expectEqualStrings("(+ 3 40)", slice);

    const grep = try vfs.grepAlloc("main", "40", "/void/self/scratch", 10);
    defer gpa.free(grep);
    try std.testing.expect(std.mem.find(u8, grep, "a.clj:2:") != null);

    try vfs.forkAgentCow("main", "a1");
    try std.testing.expectError(error.ReadOnly, vfs.editAlloc("main", "@a1/status", "", "hacked"));
    var msg_w = try vfs.editAlloc("main", "@a1/inbox", "", "focus on explore.zig");
    defer msg_w.deinit(gpa);
    const a1_inbox = try vfs.readAlloc("a1", "/void/self/inbox", null, null, 0);
    defer gpa.free(a1_inbox);
    try std.testing.expect(std.mem.find(u8, a1_inbox, "[#1 from=main] focus on explore.zig") != null);

    try vfs.createGroup("g1", "main");
    try vfs.addGroupMember("g1", "a1");
    var post_w = try vfs.editAlloc("a1", "#g1/board", "", "found leak in foo.zig");
    defer post_w.deinit(gpa);
    const board = try vfs.readAlloc("main", "#g1/board", null, null, 0);
    defer gpa.free(board);
    try std.testing.expect(std.mem.find(u8, board, "from=a1") != null);

    try vfs.ensureAgent("outsider");
    try std.testing.expectError(error.AccessDenied, vfs.readAlloc("outsider", "#g1/board", null, null, 0));

    const root_txt = try vfs.readAlloc("main", "/void", null, null, 0);
    defer gpa.free(root_txt);
    try std.testing.expect(std.mem.find(u8, root_txt, "manuals: /void/manual/") != null);
    const man = try vfs.readAlloc("main", "/void/manual/agents", null, null, 0);
    defer gpa.free(man);
    try std.testing.expect(std.mem.find(u8, man, "agent/pmap") != null);
}
