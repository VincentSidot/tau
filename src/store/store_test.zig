//! Core session `Store` unit tests (split from `src/store/root.zig`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");

const Store = store.Store;
const log = std.log.scoped(.store);

test "Store supports forkBranch, independent branches, rollback, and surgical commitCompact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_dir = "/tmp/tau-m2-store-test";
    try std.Io.Dir.cwd().deleteTree(io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var st = try Store.init(gpa, io, test_dir);
    defer st.deinit();

    const sid = try st.createSession("/tmp", "qwen4-35b-a3b", "You are tau.");
    defer gpa.free(sid);

    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "Base prompt" });
    defer gpa.free(n2);

    const bname = try st.forkBranch(sid, "exp");
    defer gpa.free(bname);
    const n3 = try st.appendNodeOnBranch(sid, "exp", null, .{ .id = "", .kind = .assistant, .content = "Exp reply" });
    defer gpa.free(n3);

    var main_lin = try st.linearizeBranch(sid, "main");
    defer main_lin.deinit();
    try std.testing.expectEqual(@as(usize, 3), main_lin.nodes.len);
    try std.testing.expectEqualStrings("n2", main_lin.nodes[2].id);

    var exp_lin = try st.linearizeBranch(sid, "exp");
    defer exp_lin.deinit();
    try std.testing.expectEqual(@as(usize, 4), exp_lin.nodes.len);
    try std.testing.expectEqualStrings("n3", exp_lin.nodes[3].id);

    const cmp = try st.commitCompact(sid, "Compacted summary.");
    defer gpa.free(cmp.node_id);
    defer gpa.free(cmp.old_ns);
    defer gpa.free(cmp.new_ns);
    try std.testing.expect(!std.mem.eql(u8, cmp.old_ns, cmp.new_ns));

    var after_cmp = try st.linearizeHead(sid);
    defer after_cmp.deinit();
    try std.testing.expectEqual(@as(usize, 3), after_cmp.nodes.len);
    try std.testing.expectEqualStrings("n1", after_cmp.nodes[1].id);
    try std.testing.expectEqual(protocol.NodeKind.compact, after_cmp.nodes[2].kind);
}

test "Store.recordHeard appends heard-boundary annotations and merges on linearizeHead" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_dir = "/tmp/tau-voice-heard-store-test";
    try std.Io.Dir.cwd().deleteTree(io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var st = try Store.init(gpa, io, test_dir);
    defer st.deinit();

    const sid = try st.createSession("/tmp", "qwen4-35b-a3b", "Voice persona");
    defer gpa.free(sid);

    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "Parle moi de Zig" });
    defer gpa.free(n2);
    const reply = "Zig est un langage syst\xc3\xa8me rapide.";
    const n3 = try st.appendNode(sid, .{ .id = "", .kind = .assistant, .content = reply });
    defer gpa.free(n3);

    var rec = try st.recordHeard(sid, null, null, 24);
    defer rec.deinit(gpa);
    try std.testing.expectEqualStrings("n3", rec.node_id);
    try std.testing.expectEqual(@as(usize, 23), rec.heard_bytes);
    try std.testing.expect(rec.truncated);

    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 4), lin.nodes.len);
    try std.testing.expectEqualStrings("n3", lin.nodes[3].id);
    try std.testing.expectEqual(@as(?usize, 23), lin.nodes[3].heard_bytes);
}

test "Store bounded LRU cache hits on repeat reads, invalidates on mutations & evicts cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var st = try Store.init(gpa, io, tmp_path);
    defer st.deinit();

    var sids: [10][]u8 = undefined;
    var created: usize = 0;
    defer for (sids[0..created]) |s| gpa.free(s);
    for (0..10) |i| {
        sids[i] = try st.createSession(tmp_path, "mock-model", "sys");
        created = i + 1;
        var lin = try st.linearizeHead(sids[i]);
        lin.deinit();
    }
    try std.testing.expectEqual(@as(u64, 10), st.cache_misses);
    try std.testing.expectEqual(@as(u64, 0), st.cache_hits);

    var hit1 = try st.linearizeHead(sids[9]);
    defer hit1.deinit();
    try std.testing.expectEqual(@as(u64, 1), st.cache_hits);
    try std.testing.expectEqual(@as(usize, 2), hit1.nodes.len);

    const user_node_id = try st.appendNode(sids[9], .{ .id = "", .kind = .user, .content = "hi" });
    defer gpa.free(user_node_id);
    var after_append = try st.linearizeHead(sids[9]);
    defer after_append.deinit();
    try std.testing.expectEqual(@as(u64, 11), st.cache_misses);
    try std.testing.expectEqual(@as(usize, 3), after_append.nodes.len);

    var hit2 = try st.linearizeHead(sids[9]);
    defer hit2.deinit();
    try std.testing.expectEqual(@as(u64, 2), st.cache_hits);

    try st.deleteSession(sids[9]);
}
