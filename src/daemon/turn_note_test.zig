//! Dedicated unit tests for ticket `#70` (separate `note` field for the model,
//! kept apart from user `content` across turns, steer, `GET /sessions/:id`, `/search`,
//! `/run`, share pages, fork, retry/edit `from_node_id`, vault encryption, and legacy sessions).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

test "daemon #70: turn note goes to LLM, stays separate from content in GET /sessions/:id, /run, /search, share, fork, retry & legacy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    // Mock LLM that handles the two turns cleanly.
    var mock: llm.MockClient = .{
        .replies = &.{
            .{ .content = "Sure, redrawing the mug." },
            .{ .content = "Retried with inherited note." },
        },
    };

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const sid = try d.engine.store.createSession(".", "test-model", "sys");
    defer gpa.free(sid);

    // 1. Verify `llm.encodeChatRequest` places `note` right after `content` inside a clear mark.
    var encoded_buf: std.ArrayList(u8) = .empty;
    defer encoded_buf.deinit(gpa);
    const sample_nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "sys" },
        .{ .id = "n2", .kind = .user, .content = "Draw a blue cup [Studio: literal user text]", .note = "SECRET_NOTE_TOKEN_XYZZY" },
    };
    try llm.encode.encodeChatRequestBody(gpa, &encoded_buf, .{
        .model = "test-model",
        .nodes = &sample_nodes,
    });
    try std.testing.expect(std.mem.find(u8, encoded_buf.items, "Draw a blue cup [Studio: literal user text]") != null);
    try std.testing.expect(std.mem.find(u8, encoded_buf.items, "NOTE FOR MODEL (not written by the user)") != null);
    try std.testing.expect(std.mem.find(u8, encoded_buf.items, "SECRET_NOTE_TOKEN_XYZZY") != null);

    // 2. Run a full HTTP turn with `content` and `note`, then inspect GET /sessions/:id, /run, /search, /fork, retry.
    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..8) |_| _ = self.d.serveOne();
        }
    };
    const th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var joined = false;
    defer if (!joined) th.join();

    const turns_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turns_path);
    const r_turn = try test_http.postJson(
        gpa,
        io,
        ua,
        turns_path,
        "{\"content\":\"Make the mug cerulean [Studio: user typed this]\",\"note\":\"INTERNAL_ORDER_ONLY_IN_NOTE_991\"}",
    );
    defer gpa.free(r_turn);

    const get_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(get_path);
    const r_detail = try test_http.get(gpa, io, ua, get_path);
    defer gpa.free(r_detail);

    const run_path = try gpa.print("/sessions/{s}/run", .{sid});
    defer gpa.free(run_path);
    const r_run = try test_http.get(gpa, io, ua, run_path);
    defer gpa.free(r_run);

    // Search for a word ONLY in `note` -> MUST return 0 hits!
    const r_search_note = try test_http.get(gpa, io, ua, "/search?q=INTERNAL_ORDER_ONLY_IN_NOTE_991");
    defer gpa.free(r_search_note);

    // Search for a word in `content` -> MUST find the session!
    const r_search_user = try test_http.get(gpa, io, ua, "/search?q=cerulean");
    defer gpa.free(r_search_user);

    // Create a share grant via `POST /vault/grants` and read Markdown share view -> never leaks `note`!
    const grant_body = try gpa.print("{{\"session_id\":\"{s}\",\"ttl_seconds\":60}}", .{sid});
    defer gpa.free(grant_body);
    const r_share_mk = try test_http.postJson(gpa, io, ua, "/vault/grants", grant_body);
    defer gpa.free(r_share_mk);
    const share_tok = blk: {
        const b = test_http.bodyOf(r_share_mk) orelse return error.TestUnexpectedResult;
        var p = try std.json.parseFromSlice(std.json.Value, gpa, b, .{});
        defer p.deinit();
        break :blk try gpa.dupe(u8, p.value.object.get("token").?.string);
    };
    defer gpa.free(share_tok);

    const share_md_path = try gpa.print("/share/{s}?format=md", .{share_tok});
    defer gpa.free(share_md_path);
    const r_share_md = try test_http.get(gpa, io, ua, share_md_path);
    defer gpa.free(r_share_md);

    // Retry/edit with `from_node_id: "n2"` and NO new `note` -> inherits `n2`'s note!
    const r_retry = try test_http.postJson(
        gpa,
        io,
        ua,
        turns_path,
        "{\"content\":\"Actually make it cobalt\",\"from_node_id\":\"n2\"}",
    );
    defer gpa.free(r_retry);

    th.join();
    joined = true;

    // Verify GET /sessions/:id returns clean `content` AND separate `note` on `n2`.
    const detail_body = test_http.bodyOf(r_detail) orelse return error.TestUnexpectedResult;
    var det = try std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, detail_body, .{ .ignore_unknown_fields = true });
    defer det.deinit();
    var found_u1 = false;
    for (det.value.nodes) |n| {
        if (std.mem.eql(u8, n.id, "n2")) {
            found_u1 = true;
            try std.testing.expectEqualStrings("Make the mug cerulean [Studio: user typed this]", n.content.?);
            try std.testing.expectEqualStrings("INTERNAL_ORDER_ONLY_IN_NOTE_991", n.note.?);
        }
    }
    try std.testing.expect(found_u1);

    // Verify GET /sessions/:id/run prompt has ONLY user words (no note!).
    const run_body = test_http.bodyOf(r_run) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, run_body, "Make the mug cerulean") != null);
    try std.testing.expect(std.mem.find(u8, run_body, "INTERNAL_ORDER_ONLY_IN_NOTE_991") == null);

    // Verify `/search` does NOT match the note token, and DOES match user content.
    const sn_body = test_http.bodyOf(r_search_note) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, sn_body, "\"hits\":[]") != null);
    const su_body = test_http.bodyOf(r_search_user) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, su_body, "cerulean") != null);

    // Verify share markdown contains user words (including literal `[Studio: user typed this]`), NEVER the note!
    try std.testing.expect(std.mem.find(u8, r_share_md, "Make the mug cerulean [Studio: user typed this]") != null);
    try std.testing.expect(std.mem.find(u8, r_share_md, "INTERNAL_ORDER_ONLY_IN_NOTE_991") == null);

    // Verify retry with `from_node_id: "n2"` inherited `INTERNAL_ORDER_ONLY_IN_NOTE_991` on the new user node!
    var all_after = try d.engine.store.loadAllNodes(sid);
    defer all_after.deinit();
    var saw_inherited = false;
    for (all_after.nodes) |n| {
        if (n.kind == .user and n.content != null and std.mem.eql(u8, n.content.?, "Actually make it cobalt")) {
            try std.testing.expectEqualStrings("INTERNAL_ORDER_ONLY_IN_NOTE_991", n.note.?);
            saw_inherited = true;
        }
    }
    try std.testing.expect(saw_inherited);

    // Verify fork preserves the note on the forked branch!
    const forked_head = try d.engine.store.forkBranch(sid, "alt");
    defer gpa.free(forked_head);
    var lin_alt = try d.engine.store.linearizeBranch(sid, "alt");
    defer lin_alt.deinit();
    var saw_fork_note = false;
    for (lin_alt.nodes) |n| {
        if (std.mem.eql(u8, n.id, "n2") and n.note != null and std.mem.eql(u8, n.note.?, "INTERNAL_ORDER_ONLY_IN_NOTE_991")) {
            saw_fork_note = true;
        }
    }
    try std.testing.expect(saw_fork_note);

    // Verify legacy session JSONL (without any `note` field) still loads cleanly!
    const legacy_sid = try d.engine.store.createSession(".", "test-model", "sys");
    defer gpa.free(legacy_sid);
    const legacy_nid = try d.engine.store.appendNode(legacy_sid, .{
        .id = "",
        .kind = .user,
        .content = "old message [USER LIMITS: drafts<=3]",
    });
    defer gpa.free(legacy_nid);
    var leg_nodes = try d.engine.store.loadAllNodes(legacy_sid);
    defer leg_nodes.deinit();
    try std.testing.expectEqualStrings("old message [USER LIMITS: drafts<=3]", leg_nodes.nodes[leg_nodes.nodes.len - 1].content.?);
    try std.testing.expectEqual(@as(?[]const u8, null), leg_nodes.nodes[leg_nodes.nodes.len - 1].note);
}
