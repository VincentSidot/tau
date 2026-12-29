//! End-to-end daemon tests for `#95` (folder symlinks anywhere + safe search)
//! and `#96` (whole-thread `force` title + one-time post-turn-3 auto-title refresh).

const std = @import("std");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const meta_routes = @import("meta_routes.zig");
const test_http = @import("test_http.zig");

const Allocator = std.mem.Allocator;

fn createDir(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
}

fn dirIsEmpty(io: std.Io, path: []const u8) !bool {
    var d = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    return (try it.next(io)) == null;
}

test "#95: GET /folders lists and searches symlinks to sibling, parent, outside, mutual loops, hides broken/file/hidden, checks git & search deadline" {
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

    const root_dir = try gpa.print("{s}/home/work", .{tmp_abs});
    defer gpa.free(root_dir);
    const parent_dir = try gpa.print("{s}/home", .{tmp_abs});
    defer gpa.free(parent_dir);
    const sibling_git = try gpa.print("{s}/home/sibling_repo", .{tmp_abs});
    defer gpa.free(sibling_git);
    const sibling_git_dot = try gpa.print("{s}/home/sibling_repo/.git", .{tmp_abs});
    defer gpa.free(sibling_git_dot);
    const outside_disk = try gpa.print("{s}/other_disk/media_store", .{tmp_abs});
    defer gpa.free(outside_disk);
    const outside_deep = try gpa.print("{s}/other_disk/media_store/deep_outside_only", .{tmp_abs});
    defer gpa.free(outside_deep);
    const loop_a = try gpa.print("{s}/home/work/loop_a", .{tmp_abs});
    defer gpa.free(loop_a);
    const loop_b = try gpa.print("{s}/home/work/loop_b", .{tmp_abs});
    defer gpa.free(loop_b);
    const plain_file = try gpa.print("{s}/home/some_file.txt", .{tmp_abs});
    defer gpa.free(plain_file);

    try createDir(io, root_dir);
    try createDir(io, sibling_git_dot);
    try createDir(io, outside_deep);
    try createDir(io, loop_a);
    try createDir(io, loop_b);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = plain_file, .data = "hi" });

    {
        var rdir = try std.Io.Dir.cwd().openDir(io, root_dir, .{});
        defer rdir.close(io);
        try rdir.symLink(io, sibling_git, "link_sibling", .{ .is_directory = true });
        try rdir.symLink(io, parent_dir, "link_parent", .{ .is_directory = true });
        try rdir.symLink(io, outside_disk, "link_disk", .{ .is_directory = true });
        try rdir.symLink(io, outside_disk, ".hidden_link", .{ .is_directory = true });
        try rdir.symLink(io, plain_file, "link_to_file", .{ .is_directory = false });
        try rdir.symLink(io, "/nonexistent/tau-broken-target-95", "link_broken", .{ .is_directory = true });
    }
    {
        var la = try std.Io.Dir.cwd().openDir(io, loop_a, .{});
        defer la.close(io);
        try la.symLink(io, loop_b, "to_b_link", .{ .is_directory = true });
        var lb = try std.Io.Dir.cwd().openDir(io, loop_b, .{});
        defer lb.close(io);
        try lb.symLink(io, loop_a, "to_a_link", .{ .is_directory = true });
    }

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .home_dir = parent_dir,
    });
    defer d.deinit();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Direct listing: sibling (git:true), parent, outside disk ALL listed with `"link":"<real>"`; file/broken/hidden excluded!
    const list_url = try gpa.print("/folders?path={s}", .{root_dir});
    defer gpa.free(list_url);
    const r_list = try test_http.get(gpa, io, ua, list_url);
    defer gpa.free(r_list);
    const b_list = test_http.bodyOf(r_list).?;

    var p_list = try std.json.parseFromSlice(std.json.Value, gpa, b_list, .{});
    defer p_list.deinit();
    var saw_sibling = false;
    var saw_parent = false;
    var saw_disk = false;
    for (p_list.value.object.get("folders").?.array.items) |it| {
        const o = it.object;
        const name = o.get("name").?.string;
        if (std.mem.eql(u8, name, "link_sibling")) {
            saw_sibling = true;
            try std.testing.expect(o.get("git").?.bool);
            try std.testing.expectEqualStrings(sibling_git, o.get("link").?.string);
        } else if (std.mem.eql(u8, name, "link_parent")) {
            saw_parent = true;
            try std.testing.expectEqualStrings(parent_dir, o.get("link").?.string);
        } else if (std.mem.eql(u8, name, "link_disk")) {
            saw_disk = true;
            try std.testing.expectEqualStrings(outside_disk, o.get("link").?.string);
        } else if (std.mem.eql(u8, name, "loop_a")) {
            try std.testing.expect(o.get("link") == null);
        }
        try std.testing.expect(!std.mem.eql(u8, name, "link_to_file"));
        try std.testing.expect(!std.mem.eql(u8, name, "link_broken"));
        try std.testing.expect(!std.mem.eql(u8, name, ".hidden_link"));
    }
    try std.testing.expect(saw_sibling and saw_parent and saw_disk);

    // 2. hidden=1 shows `.hidden_link` with its `"link"`!
    const hid_url = try gpa.print("/folders?path={s}&hidden=1", .{root_dir});
    defer gpa.free(hid_url);
    const r_hid = try test_http.get(gpa, io, ua, hid_url);
    defer gpa.free(r_hid);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_hid).?, "\".hidden_link\"") != null);

    // 3. Opening a link returns real path for `path` and `parent`.
    const open_url = try gpa.print("/folders?path={s}/link_disk", .{root_dir});
    defer gpa.free(open_url);
    const r_open = try test_http.get(gpa, io, ua, open_url);
    defer gpa.free(r_open);
    var p_open = try std.json.parseFromSlice(std.json.Value, gpa, test_http.bodyOf(r_open).?, .{});
    defer p_open.deinit();
    try std.testing.expectEqualStrings(outside_disk, p_open.value.object.get("path").?.string);
    try std.testing.expectEqualStrings(std.Io.Dir.path.dirname(outside_disk).?, p_open.value.object.get("parent").?.string);

    // 4. Search `?q=link`: finds sibling, parent, disk, AND mutual loop links by name, NEVER descends outside or loops!
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    const q1_url = try gpa.print("/folders?path={s}&q=link", .{root_dir});
    defer gpa.free(q1_url);
    const r_q1 = try test_http.get(gpa, io, ua, q1_url);
    defer gpa.free(r_q1);
    const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < 2000);
    const b_q1 = test_http.bodyOf(r_q1).?;
    try std.testing.expect(std.mem.find(u8, b_q1, "\"name\":\"link_sibling\"") != null);
    try std.testing.expect(std.mem.find(u8, b_q1, "\"name\":\"link_parent\"") != null);
    try std.testing.expect(std.mem.find(u8, b_q1, "\"name\":\"link_disk\"") != null);
    try std.testing.expect(std.mem.find(u8, b_q1, "\"name\":\"to_b_link\"") != null);
    try std.testing.expect(std.mem.find(u8, b_q1, "\"name\":\"to_a_link\"") != null);
    try std.testing.expect(std.mem.find(u8, b_q1, "link_to_file") == null);
    try std.testing.expect(std.mem.find(u8, b_q1, "link_broken") == null);

    // Search MUST NOT descend into outside link (`deep_outside_only` stays unfound)!
    const q2_url = try gpa.print("/folders?path={s}&q=deep_outside_only", .{root_dir});
    defer gpa.free(q2_url);
    const r_q2 = try test_http.get(gpa, io, ua, q2_url);
    defer gpa.free(r_q2);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_q2).?, "deep_outside_only") == null);
}

test "#96: auto-title refreshes once after 3rd human turn (ignoring task reports & notes), never after 6th, force reads whole thread, manual respected, private RAM-only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const TitleLlm = struct {
        gpa: Allocator,
        io: std.Io,
        mu: std.Io.Mutex = .init,
        title_prompts: std.ArrayList([]u8) = .empty,
        title_replies: []const []const u8,
        title_idx: usize = 0,

        fn deinit(self: *@This()) void {
            for (self.title_prompts.items) |p| self.gpa.free(p);
            self.title_prompts.deinit(self.gpa);
        }

        fn titleCallCount(self: *@This()) usize {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            return self.title_prompts.items.len;
        }

        fn client(self: *@This()) llm.Client {
            return .{ .ctx = self, .completeStreamFn = completeStream };
        }

        fn completeStream(
            raw: *anyopaque,
            a: Allocator,
            req: llm.ChatRequest,
            sink: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const is_title = req.nodes.len >= 2 and
                req.nodes[0].kind == .system and
                std.mem.find(u8, req.nodes[0].content orelse "", "3-6 word title") != null;
            var reply: []const u8 = "OK, understood.";
            if (is_title) {
                self.mu.lockUncancelable(self.io);
                if (self.gpa.dupe(u8, req.nodes[1].content orelse "")) |dup| {
                    self.title_prompts.append(self.gpa, dup) catch self.gpa.free(dup);
                } else |_| {
                    // Ignore test OOM.
                }
                if (self.title_idx < self.title_replies.len) {
                    reply = self.title_replies[self.title_idx];
                    self.title_idx += 1;
                } else {
                    reply = "Fallback Title";
                }
                self.mu.unlock(self.io);
            }
            if (sink) |s| s.onContentFn(s.ctx, reply);
            return .{
                .content = try a.dupe(u8, reply),
                .reasoning = try a.dupe(u8, ""),
                .tool_calls = try a.alloc(llm.CompletionResult.OwnedToolCall, 0),
                .prompt_tokens = 10,
                .completion_tokens = 5,
            };
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    const replies = [_][]const u8{
        "Initial Greeting",
        "Zig HTTP Chunked Parser",
        "GPU Shader Optimization",
        "Forced Over Manual",
        "Private Topic Title",
    };
    var mock_llm: TitleLlm = .{ .gpa = gpa, .io = io, .title_replies = &replies };
    defer mock_llm.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .llm_override = mock_llm.client(),
        .auto_title = true,
    });
    defer d.deinit();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Thread starts with "hello" -> initial auto-title after turn 1!
    const sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(sid);
    const turns_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turns_path);
    const title_path = try gpa.print("/sessions/{s}/title", .{sid});
    defer gpa.free(title_path);
    const sess_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(sess_path);

    const r1 = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"hello\",\"note\":\"SECRET_INTERNAL_NOTE\"}");
    defer gpa.free(r1);
    var w_ms: usize = 0;
    while (mock_llm.titleCallCount() < 1 and w_ms < 1000) : (w_ms += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), mock_llm.titleCallCount());
    {
        w_ms = 0;
        while (w_ms < 1000) : (w_ms += 5) {
            var refs = try d.engine.store.loadRefs(sid);
            const has_t = refs.refs.title != null;
            refs.deinit();
            if (has_t) break;
            io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        var refs = try d.engine.store.loadRefs(sid);
        defer refs.deinit();
        try std.testing.expectEqualStrings("Initial Greeting", refs.refs.title.?);
    }

    // 2. Agent report (`source: "task"`) + human turn 2 -> only 2 human turns, NO second look yet!
    const rt = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"AGENT_TASK_NOISE_96\",\"source\":\"task\",\"task_id\":\"t-1\"}");
    defer gpa.free(rt);
    const r2 = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"let us write a Zig HTTP parser\"}");
    defer gpa.free(r2);
    io.sleep(.fromMilliseconds(40), .awake) catch |err| std.log.scoped(.daemon).debug("sleep: {t}", .{err});
    try std.testing.expectEqual(@as(usize, 1), mock_llm.titleCallCount());

    // 3. Human turn 3 -> automatic second look fires ONCE! Sees first + recent exchanges + present title, NEVER task report or note!
    const r3 = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"focus on zero-copy chunked decoding\"}");
    defer gpa.free(r3);
    w_ms = 0;
    while (mock_llm.titleCallCount() < 2 and w_ms < 1000) : (w_ms += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 2), mock_llm.titleCallCount());
    {
        w_ms = 0;
        while (w_ms < 1000) : (w_ms += 5) {
            var refs = try d.engine.store.loadRefs(sid);
            const done = refs.refs.title != null and std.mem.eql(u8, refs.refs.title.?, "Zig HTTP Chunked Parser");
            refs.deinit();
            if (done) break;
            io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        var refs = try d.engine.store.loadRefs(sid);
        defer refs.deinit();
        try std.testing.expectEqualStrings("Zig HTTP Chunked Parser", refs.refs.title.?);
        try std.testing.expectEqualStrings("auto", refs.refs.title_source.?);
    }
    const p_second = mock_llm.title_prompts.items[1];
    try std.testing.expect(std.mem.find(u8, p_second, "hello") != null);
    try std.testing.expect(std.mem.find(u8, p_second, "chunked decoding") != null);
    try std.testing.expect(std.mem.find(u8, p_second, "Initial Greeting") != null);
    try std.testing.expect(std.mem.find(u8, p_second, "AGENT_TASK_NOISE_96") == null);
    try std.testing.expect(std.mem.find(u8, p_second, "SECRET_INTERNAL_NOTE") == null);

    // 4. Turns 4, 5, 6 -> NEVER auto-retitled again!
    const r4 = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"now switch to Vulkan shaders\"}");
    defer gpa.free(r4);
    const r5 = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"optimize subgroup reductions\"}");
    defer gpa.free(r5);
    const r6 = try test_http.postJson(gpa, io, ua, turns_path, "{\"content\":\"measure GPU occupancy\"}");
    defer gpa.free(r6);
    try std.testing.expectEqual(@as(usize, 2), mock_llm.titleCallCount());

    // 5. `POST /sessions/:id/title {"force":true}` reads the last exchanges + current title and renames!
    const r_force = try test_http.postJson(gpa, io, ua, title_path, "{\"force\":true}");
    defer gpa.free(r_force);
    try std.testing.expectEqual(@as(usize, 3), mock_llm.titleCallCount());
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_force).?, "GPU Shader Optimization") != null);
    const p_force = mock_llm.title_prompts.items[2];
    try std.testing.expect(std.mem.find(u8, p_force, "GPU occupancy") != null);
    try std.testing.expect(std.mem.find(u8, p_force, "Zig HTTP Chunked Parser") != null);

    // 6. Manual title is left alone on auto-title, EXCEPT with `force: true`!
    const r_patch = try test_http.request(gpa, io, ua, "PATCH", sess_path, "application/json", "{\"title\":\"Hand Named\"}");
    defer gpa.free(r_patch);
    try std.testing.expect(!meta_routes.generateAndSaveAutoTitle(&d, sid, false));
    try std.testing.expectEqual(@as(usize, 3), mock_llm.titleCallCount());

    const r_force_man = try test_http.postJson(gpa, io, ua, title_path, "{\"force\":true}");
    defer gpa.free(r_force_man);
    try std.testing.expectEqual(@as(usize, 4), mock_llm.titleCallCount());
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_force_man).?, "Forced Over Manual") != null);

    // 7. Private thread: auto-title & force leave ZERO files in a fresh private-only sessions dir!
    const priv_dir = try gpa.print("{s}/priv_sessions", .{tmp_abs});
    defer gpa.free(priv_dir);
    const priv_sock = try gpa.print("{s}/priv.sock", .{tmp_abs});
    defer gpa.free(priv_sock);
    var dp = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = priv_sock },
        .sessions_dir = priv_dir,
        .llm_override = mock_llm.client(),
        .auto_title = true,
    });
    defer dp.deinit();
    const psid = try dp.engine.store.createSessionOpts(tmp_abs, "mock", "sys", &.{}, true);
    defer gpa.free(psid);
    const n1 = try dp.engine.store.appendNode(psid, .{ .id = "", .kind = .user, .content = "private topic" });
    gpa.free(n1);
    const n2 = try dp.engine.store.appendNode(psid, .{ .id = "", .kind = .assistant, .content = "private answer" });
    gpa.free(n2);
    try std.testing.expect(meta_routes.generateAndSaveAutoTitle(&dp, psid, false));
    try std.testing.expect(try dirIsEmpty(io, priv_dir));
}
