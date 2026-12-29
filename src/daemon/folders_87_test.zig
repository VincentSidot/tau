//! End-to-end tests for working folder validation, canonicalization, mid-session
//! `PATCH /sessions/:id {"cwd"}` (sandbox, permissions, one-shot note, 409 busy,
//! voice WS continuation), `GET /folders`, `PUT /folders/default`, mode `cwd`,
//! share-link refusal, and private-session exclusion (`#87`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

const Allocator = std.mem.Allocator;

fn jsonBody(raw_http: []const u8) []const u8 {
    if (std.mem.find(u8, raw_http, "\r\n\r\n")) |idx| return raw_http[idx + 4 ..];
    return raw_http;
}

fn createDir(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
}

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// Capturing mock LLM that records every serialized LLM prompt body AND executes scripted tool calls.
const CaptureLlm = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    replies: []const llm.MockReply,
    idx: usize = 0,
    captured_bodies: std.ArrayList([]u8) = .empty,

    fn deinit(self: *CaptureLlm) void {
        for (self.captured_bodies.items) |b| self.gpa.free(b);
        self.captured_bodies.deinit(self.gpa);
    }

    fn client(self: *CaptureLlm) llm.Client {
        return .{ .ctx = self, .completeStreamFn = completeStream };
    }

    fn completeStream(
        ctx: *anyopaque,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *CaptureLlm = @ptrCast(@alignCast(ctx));
        var enc_buf: std.ArrayList(u8) = .empty;
        errdefer enc_buf.deinit(self.gpa);
        llm.encodeChatRequestBody(self.gpa, &enc_buf, req) catch return error.OutOfMemory;
        const encoded = enc_buf.toOwnedSlice(self.gpa) catch return error.OutOfMemory;
        self.mu.lockUncancelable(self.io);
        self.captured_bodies.append(self.gpa, encoded) catch {
            self.gpa.free(encoded);
            self.mu.unlock(self.io);
            return error.OutOfMemory;
        };
        const r = if (self.idx < self.replies.len) blk: {
            const out = self.replies[self.idx];
            self.idx += 1;
            break :blk out;
        } else llm.MockReply{ .content = "ok" };
        self.mu.unlock(self.io);

        if (sink) |s| {
            if (r.content.len > 0) s.onContentFn(s.ctx, r.content);
        }
        const tcs = try gpa.alloc(llm.CompletionResult.OwnedToolCall, r.tool_calls.len);
        var filled: usize = 0;
        errdefer {
            for (tcs[0..filled]) |tc| {
                gpa.free(tc.id);
                gpa.free(tc.name);
                gpa.free(tc.arguments);
            }
            gpa.free(tcs);
        }
        for (r.tool_calls) |tc| {
            tcs[filled] = .{
                .id = try gpa.dupe(u8, tc.id),
                .name = try gpa.dupe(u8, tc.name),
                .arguments = try gpa.dupe(u8, tc.arguments),
            };
            filled += 1;
        }
        return .{
            .content = try gpa.dupe(u8, r.content),
            .reasoning = try gpa.dupe(u8, r.reasoning),
            .tool_calls = tcs,
            .prompt_tokens = 10,
            .completion_tokens = 5,
        };
    }
};

test "#87: cwd validation (missing, file, relative, ~/x, escaping symlink, unreadable), default folder, mode cwd, GET /folders & share 403" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const fake_home = try gpa.print("{s}/home", .{tmp_abs});
    defer gpa.free(fake_home);
    const home_x = try gpa.print("{s}/home/x", .{tmp_abs});
    defer gpa.free(home_x);
    const dir_def = try gpa.print("{s}/default_proj", .{tmp_abs});
    defer gpa.free(dir_def);
    const dir_mode = try gpa.print("{s}/mode_proj", .{tmp_abs});
    defer gpa.free(dir_mode);
    const dir_outside = try gpa.print("{s}/outside", .{tmp_abs});
    defer gpa.free(dir_outside);
    const dir_browse = try gpa.print("{s}/browse", .{tmp_abs});
    defer gpa.free(dir_browse);
    const dir_priv = try gpa.print("{s}/priv_only", .{tmp_abs});
    defer gpa.free(dir_priv);
    const dir_unreadable = try gpa.print("{s}/no_read", .{tmp_abs});
    defer gpa.free(dir_unreadable);
    const regular_file = try gpa.print("{s}/not_a_dir.txt", .{tmp_abs});
    defer gpa.free(regular_file);
    const cfg_dir = try gpa.print("{s}/cfg", .{tmp_abs});
    defer gpa.free(cfg_dir);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);

    try createDir(io, home_x);
    try createDir(io, dir_def);
    try createDir(io, dir_mode);
    try createDir(io, dir_outside);
    try createDir(io, dir_priv);
    try createDir(io, dir_unreadable);
    try writeFile(io, regular_file, "hello");

    // Populate browse folder: normal subfolders, git repo, hidden folder, file, escaping symlink, nested search targets, and skipped dirs.
    const br_alpha = try gpa.print("{s}/alpha", .{dir_browse});
    defer gpa.free(br_alpha);
    const br_alpha_git = try gpa.print("{s}/.git", .{br_alpha});
    defer gpa.free(br_alpha_git);
    const br_beta = try gpa.print("{s}/beta", .{dir_browse});
    defer gpa.free(br_beta);
    const br_beta_nested = try gpa.print("{s}/nested_target", .{br_beta});
    defer gpa.free(br_beta_nested);
    const br_hidden = try gpa.print("{s}/.secret", .{dir_browse});
    defer gpa.free(br_hidden);
    const br_nm = try gpa.print("{s}/node_modules/nested_target_skip", .{dir_browse});
    defer gpa.free(br_nm);
    const br_git_inner = try gpa.print("{s}/alpha/.git/nested_target_git", .{dir_browse});
    defer gpa.free(br_git_inner);
    const br_file = try gpa.print("{s}/readme.md", .{dir_browse});
    defer gpa.free(br_file);
    try createDir(io, br_alpha_git);
    try createDir(io, br_beta_nested);
    try createDir(io, br_hidden);
    try createDir(io, br_nm);
    try createDir(io, br_git_inner);
    try writeFile(io, br_file, "file");

    // Create symlink inside `dir_browse` pointing OUTSIDE (`dir_outside`), plus one pointing INSIDE (`br_alpha`).
    {
        var bdir = try std.Io.Dir.cwd().openDir(io, dir_browse, .{});
        defer bdir.close(io);
        try bdir.symLink(io, dir_outside, "escape_link", .{ .is_directory = true });
        try bdir.symLink(io, br_alpha, "inside_link", .{ .is_directory = true });
    }

    // Make `dir_unreadable` chmod 000 (restore 0o755 in defer so tmpDir cleanup succeeds!).
    const unreadable_z = try gpa.dupeSentinel(u8, dir_unreadable, 0);
    defer {
        _ = std.posix.system.fchmodat(std.posix.AT.FDCWD, unreadable_z.ptr, 0o755);
        gpa.free(unreadable_z);
    }
    _ = std.posix.system.fchmodat(std.posix.AT.FDCWD, unreadable_z.ptr, 0o000);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .home_dir = fake_home,
    });
    defer d.deinit();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Nonexistent folder -> 400 and no session created.
    const bad_missing = try gpa.print("{{\"cwd\":\"{s}/does_not_exist\"}}", .{tmp_abs});
    defer gpa.free(bad_missing);
    const r_miss = try test_http.postJson(gpa, io, ua, "/sessions", bad_missing);
    defer gpa.free(r_miss);
    try std.testing.expect(std.mem.find(u8, r_miss, "400 Bad Request") != null);

    // 2. Regular file -> 400.
    const bad_file = try gpa.print("{{\"cwd\":\"{s}\"}}", .{regular_file});
    defer gpa.free(bad_file);
    const r_file = try test_http.postJson(gpa, io, ua, "/sessions", bad_file);
    defer gpa.free(r_file);
    try std.testing.expect(std.mem.find(u8, r_file, "400 Bad Request") != null);

    // 3. Unreadable folder -> 400 (skip assertion only if running as root uid 0).
    if (std.posix.system.geteuid() != 0) {
        const bad_perm = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir_unreadable});
        defer gpa.free(bad_perm);
        const r_perm = try test_http.postJson(gpa, io, ua, "/sessions", bad_perm);
        defer gpa.free(r_perm);
        try std.testing.expect(std.mem.find(u8, r_perm, "400 Bad Request") != null);
    }

    // Verify 0 sessions created so far!
    {
        var list = try d.engine.store.listSessions();
        defer list.deinit();
        try std.testing.expectEqual(@as(usize, 0), list.items.len);
    }

    // 4. Relative path `.` -> accepted and stored canonical absolute!
    const r_rel = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\"}");
    defer gpa.free(r_rel);
    try std.testing.expect(std.mem.find(u8, r_rel, "201 Created") != null);
    const s_rel = try std.json.parseFromSlice(protocol.SessionSummary, gpa, jsonBody(r_rel), .{ .ignore_unknown_fields = true });
    defer s_rel.deinit();
    try std.testing.expect(std.mem.startsWith(u8, s_rel.value.cwd, "/"));
    try std.testing.expect(!std.mem.eql(u8, s_rel.value.cwd, "."));

    // 5. `~/x` -> expanded against `home_dir` and stored canonical absolute!
    const r_tilde = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"~/x\"}");
    defer gpa.free(r_tilde);
    try std.testing.expect(std.mem.find(u8, r_tilde, "201 Created") != null);
    const s_tilde = try std.json.parseFromSlice(protocol.SessionSummary, gpa, jsonBody(r_tilde), .{ .ignore_unknown_fields = true });
    defer s_tilde.deinit();
    try std.testing.expectEqualStrings(home_x, s_tilde.value.cwd);

    // 6. Without `cwd`: falls back to `$HOME`, then `PUT /folders/default`, then mode `cwd`, then `null` back to `$HOME`.
    const r_home_fb = try test_http.postJson(gpa, io, ua, "/sessions", "{}");
    defer gpa.free(r_home_fb);
    const s_home_fb = try std.json.parseFromSlice(protocol.SessionSummary, gpa, jsonBody(r_home_fb), .{ .ignore_unknown_fields = true });
    defer s_home_fb.deinit();
    try std.testing.expectEqualStrings(fake_home, s_home_fb.value.cwd);

    const put_def_body = try gpa.print("{{\"path\":\"{s}\"}}", .{dir_def});
    defer gpa.free(put_def_body);
    const r_put_def = try test_http.request(gpa, io, ua, "PUT", "/folders/default", "application/json", put_def_body);
    defer gpa.free(r_put_def);
    try std.testing.expect(std.mem.find(u8, r_put_def, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_put_def, dir_def) != null);

    const r_def_fb = try test_http.postJson(gpa, io, ua, "/sessions", "{}");
    defer gpa.free(r_def_fb);
    const s_def_fb = try std.json.parseFromSlice(protocol.SessionSummary, gpa, jsonBody(r_def_fb), .{ .ignore_unknown_fields = true });
    defer s_def_fb.deinit();
    try std.testing.expectEqualStrings(dir_def, s_def_fb.value.cwd);

    // Mode with its own `cwd` overrides default folder when `POST /sessions` omits `cwd`.
    const mode_body = try gpa.print("{{\"description\":\"m\",\"system_prompt\":\"sys\",\"cwd\":\"{s}\"}}", .{dir_mode});
    defer gpa.free(mode_body);
    const r_put_mode = try test_http.request(gpa, io, ua, "PUT", "/modes/custom-dir", "application/json", mode_body);
    defer gpa.free(r_put_mode);
    try std.testing.expect(std.mem.find(u8, r_put_mode, "200 OK") != null);

    const r_mode_fb = try test_http.postJson(gpa, io, ua, "/sessions", "{\"mode\":\"custom-dir\"}");
    defer gpa.free(r_mode_fb);
    const s_mode_fb = try std.json.parseFromSlice(protocol.SessionSummary, gpa, jsonBody(r_mode_fb), .{ .ignore_unknown_fields = true });
    defer s_mode_fb.deinit();
    try std.testing.expectEqualStrings(dir_mode, s_mode_fb.value.cwd);

    // Reset default back to home with `null`.
    const r_reset_def = try test_http.request(gpa, io, ua, "PUT", "/folders/default", "application/json", "{\"path\":null}");
    defer gpa.free(r_reset_def);
    try std.testing.expect(std.mem.find(u8, r_reset_def, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_reset_def, fake_home) != null);

    // 7. Private session folder must NEVER appear in `GET /folders` recent list!
    const priv_body = try gpa.print("{{\"cwd\":\"{s}\",\"private\":true}}", .{dir_priv});
    defer gpa.free(priv_body);
    const r_priv = try test_http.postJson(gpa, io, ua, "/sessions", priv_body);
    defer gpa.free(r_priv);
    try std.testing.expect(std.mem.find(u8, r_priv, "201 Created") != null);

    // Recent folders check + after session delete + after folder delete!
    const r_folders_1 = try test_http.get(gpa, io, ua, "/folders");
    defer gpa.free(r_folders_1);
    try std.testing.expect(std.mem.find(u8, r_folders_1, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_folders_1, home_x) != null);
    try std.testing.expect(std.mem.find(u8, r_folders_1, dir_def) != null);
    try std.testing.expect(std.mem.find(u8, r_folders_1, dir_priv) == null); // private excluded!

    // Delete the session pointing to `dir_def` -> `dir_def` disappears from recent!
    const del_path = try gpa.print("/sessions/{s}", .{s_def_fb.value.id});
    defer gpa.free(del_path);
    const r_del = try test_http.request(gpa, io, ua, "DELETE", del_path, "application/json", "");
    defer gpa.free(r_del);
    try std.testing.expect(std.mem.find(u8, r_del, "200 OK") != null);

    // Delete folder `home_x` on disk -> `home_x` disappears from recent even while its session exists!
    try std.Io.Dir.cwd().deleteTree(io, home_x);
    const r_folders_2 = try test_http.get(gpa, io, ua, "/folders");
    defer gpa.free(r_folders_2);
    try std.testing.expect(std.mem.find(u8, r_folders_2, dir_def) == null);
    try std.testing.expect(std.mem.find(u8, r_folders_2, home_x) == null);

    // 8. Browse `GET /folders?path=<dir_browse>`: folders only, sorted, no files, no hidden, no escaping symlink, `git:true` on alpha!
    const br_url = try gpa.print("/folders?path={s}", .{dir_browse});
    defer gpa.free(br_url);
    const r_br = try test_http.get(gpa, io, ua, br_url);
    defer gpa.free(r_br);
    try std.testing.expect(std.mem.find(u8, r_br, "200 OK") != null);
    const br_body = jsonBody(r_br);
    try std.testing.expect(std.mem.find(u8, br_body, "\"name\":\"alpha\",\"git\":true") != null);
    try std.testing.expect(std.mem.find(u8, br_body, "\"name\":\"beta\",\"git\":false") != null);
    try std.testing.expect(std.mem.find(u8, br_body, "readme.md") == null);
    try std.testing.expect(std.mem.find(u8, br_body, ".secret") == null);
    // `#95`: symlinks to openable folders are listed wherever they lead, with `"link":"<real path>"`.
    try std.testing.expect(std.mem.find(u8, br_body, "escape_link") != null);
    try std.testing.expect(std.mem.find(u8, br_body, "inside_link") != null);

    // With `hidden=1`, `.secret` appears.
    const br_hid_url = try gpa.print("/folders?path={s}&hidden=1", .{dir_browse});
    defer gpa.free(br_hid_url);
    const r_br_hid = try test_http.get(gpa, io, ua, br_hid_url);
    defer gpa.free(r_br_hid);
    try std.testing.expect(std.mem.find(u8, jsonBody(r_br_hid), ".secret") != null);

    // With `&q=NESTED_TARGET`: finds `beta/nested_target` case-insensitively and NEVER enters `node_modules` or `.git`!
    const br_q_url = try gpa.print("/folders?path={s}&q=NESTED_TARGET", .{dir_browse});
    defer gpa.free(br_q_url);
    const r_br_q = try test_http.get(gpa, io, ua, br_q_url);
    defer gpa.free(r_br_q);
    const q_body = jsonBody(r_br_q);
    try std.testing.expect(std.mem.find(u8, q_body, "nested_target") != null);
    try std.testing.expect(std.mem.find(u8, q_body, "nested_target_skip") == null);
    try std.testing.expect(std.mem.find(u8, q_body, "nested_target_git") == null);

    // 9. Share link is refused (403) on `GET /folders` and `PUT /folders/default`!
    const r_sh_get = try test_http.get(gpa, io, ua, "/folders?token=tau_share_deadbeef");
    defer gpa.free(r_sh_get);
    try std.testing.expect(std.mem.find(u8, r_sh_get, "403 Forbidden") != null);
    const r_sh_put = try test_http.request(gpa, io, ua, "PUT", "/folders/default?token=tau_share_deadbeef", "application/json", "{\"path\":null}");
    defer gpa.free(r_sh_put);
    try std.testing.expect(std.mem.find(u8, r_sh_put, "403 Forbidden") != null);
}

test "#87: PATCH cwd between turns moves bash/read/edit & sandbox, resets permissions, injects one-shot note, returns 409 when busy, and works on voice WS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const dir_a = try gpa.print("{s}/dir_a", .{tmp_abs});
    defer gpa.free(dir_a);
    const dir_b = try gpa.print("{s}/dir_b", .{tmp_abs});
    defer gpa.free(dir_b);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);

    try createDir(io, dir_a);
    try createDir(io, dir_b);
    const file_a = try gpa.print("{s}/a.txt", .{dir_a});
    defer gpa.free(file_a);
    const file_b = try gpa.print("{s}/b.txt", .{dir_b});
    defer gpa.free(file_b);
    try writeFile(io, file_a, "alpha_content\n");
    try writeFile(io, file_b, "beta_old\n");

    // Put distinct project permissions in `dir_b/.tau/permissions.zon` (`guard = "strict"`).
    const dir_b_tau = try gpa.print("{s}/.tau", .{dir_b});
    defer gpa.free(dir_b_tau);
    try createDir(io, dir_b_tau);
    const dir_b_perms = try gpa.print("{s}/permissions.zon", .{dir_b_tau});
    defer gpa.free(dir_b_perms);
    try writeFile(io, dir_b_perms, ".{ .guard = .strict }\n");

    // Script LLM replies:
    // Turn 1 (dir_a): simple answer.
    // Turn 2 (dir_b after PATCH): call bash `pwd`, read `b.txt`, edit `b.txt`, AND attempt edit on `file_a` (must be denied by sandbox!).
    // Turn 3 (dir_b): simple answer (must NOT get cwd notice again!).
    // Turn 4 (voice turn via startDetachedVoiceTurnRun after PATCH): call bash `pwd` in dir_b!
    const edit_a_args = try std.json.Stringify.valueAlloc(gpa, .{
        .path = file_a,
        .old_text = "alpha_content",
        .new_text = "pwned",
    }, .{});
    defer gpa.free(edit_a_args);

    const t2_calls = [_]protocol.ToolCall{
        .{ .id = "c_pwd", .name = "bash", .arguments = "{\"cmd\":\"pwd\"}" },
        .{ .id = "c_read_b", .name = "read", .arguments = "{\"path\":\"b.txt\"}" },
        .{ .id = "c_edit_b", .name = "edit", .arguments = "{\"path\":\"b.txt\",\"old_text\":\"beta_old\",\"new_text\":\"beta_new\"}" },
        .{ .id = "c_edit_a", .name = "edit", .arguments = edit_a_args },
    };
    const t4_calls = [_]protocol.ToolCall{
        .{ .id = "c_voice_pwd", .name = "bash", .arguments = "{\"cmd\":\"pwd\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .content = "turn1_done" },
        .{ .content = "", .tool_calls = &t2_calls },
        .{ .content = "turn2_done" },
        .{ .content = "turn3_done" },
        .{ .content = "", .tool_calls = &t4_calls },
        .{ .content = "voice_done" },
    };
    var cap: CaptureLlm = .{ .gpa = gpa, .io = io, .replies = &replies };
    defer cap.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .home_dir = dir_a,
        .llm_override = cap.client(),
    });
    defer d.deinit();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // Create session in `dir_a`.
    const c_body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir_a});
    defer gpa.free(c_body);
    const r_cr = try test_http.postJson(gpa, io, ua, "/sessions", c_body);
    defer gpa.free(r_cr);
    const s_cr = try std.json.parseFromSlice(protocol.SessionSummary, gpa, jsonBody(r_cr), .{ .ignore_unknown_fields = true });
    defer s_cr.deinit();
    const sid = s_cr.value.id;

    // Grant a session-scoped permission (`net`) in `dir_a` and run Turn 1.
    const perm_path = try gpa.print("/sessions/{s}/permissions", .{sid});
    defer gpa.free(perm_path);
    const r_grant = try test_http.postJson(gpa, io, ua, perm_path, "{\"grant\":\"net\"}");
    defer gpa.free(r_grant);
    try std.testing.expect(std.mem.find(u8, r_grant, "net") != null);

    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    const r_t1 = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"hello in A\",\"approvals\":\"deny\"}");
    defer gpa.free(r_t1);
    try std.testing.expect(std.mem.find(u8, r_t1, "turn1_done") != null);

    // Simulate active run on `sid` -> `PATCH {"cwd": dir_b}` MUST return 409 and change nothing!
    const patch_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(patch_path);
    const patch_b_body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir_b});
    defer gpa.free(patch_b_body);
    {
        const busy_run = try d.runs.beginRun(sid, .turn, "busy", true, false);
        defer busy_run.release();
        const r_409 = try test_http.request(gpa, io, ua, "PATCH", patch_path, "application/json", patch_b_body);
        defer gpa.free(r_409);
        try std.testing.expect(std.mem.find(u8, r_409, "409 Conflict") != null);
        d.runs.completeRun(busy_run, .done);
        var refs_chk = try d.engine.store.loadRefs(sid);
        defer refs_chk.deinit();
        try std.testing.expectEqualStrings(dir_a, refs_chk.refs.cwd);
    }

    // Now idle: `PATCH /sessions/:id {"cwd": dir_b}` succeeds!
    const r_patch = try test_http.request(gpa, io, ua, "PATCH", patch_path, "application/json", patch_b_body);
    defer gpa.free(r_patch);
    try std.testing.expect(std.mem.find(u8, r_patch, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_patch, dir_b) != null);

    // Permissions check: former-folder grant (`net`) is GONE, and `dir_b/.tau/permissions.zon` (`strict`) is active!
    const r_perms_b = try test_http.get(gpa, io, ua, perm_path);
    defer gpa.free(r_perms_b);
    try std.testing.expect(std.mem.find(u8, r_perms_b, "\"guard\":\"strict\"") != null);
    try std.testing.expect(std.mem.find(u8, r_perms_b, "session: net") == null);

    // Turn 2 runs in `dir_b`: `bash`, `read`, `edit` operate in `dir_b`; edit in `dir_a` is REFUSED by sandbox!
    const r_t2 = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"work in B\",\"approvals\":\"deny\"}");
    defer gpa.free(r_t2);
    try std.testing.expect(std.mem.find(u8, r_t2, "turn2_done") != null);

    // Verify `b.txt` was edited and `a.txt` was NOT modified!
    const b_after = try std.Io.Dir.cwd().readFileAlloc(io, file_b, gpa, .limited(1024));
    defer gpa.free(b_after);
    try std.testing.expectEqualStrings("beta_new\n", b_after);
    const a_after = try std.Io.Dir.cwd().readFileAlloc(io, file_a, gpa, .limited(1024));
    defer gpa.free(a_after);
    try std.testing.expectEqualStrings("alpha_content\n", a_after);

    // Inspect stored nodes: tool outputs verify `pwd == dir_b`, `read b.txt` succeeded, `edit a.txt` denied,
    // and the one-shot note lives in `.note` (NOT `.content`)!
    {
        var lin = try d.engine.store.linearizeHead(sid);
        defer lin.deinit();
        var saw_pwd_b = false;
        var saw_read_b = false;
        var saw_edit_a_denied = false;
        var saw_t2_note = false;
        for (lin.nodes) |n| {
            if (n.kind == .user and n.content != null and std.mem.eql(u8, n.content.?, "work in B")) {
                try std.testing.expect(std.mem.find(u8, n.content.?, dir_b) == null);
                try std.testing.expect(n.note != null);
                try std.testing.expect(std.mem.find(u8, n.note.?, dir_b) != null);
                saw_t2_note = true;
            }
            if (n.kind == .tool and n.call_id != null) {
                if (std.mem.eql(u8, n.call_id.?, "c_pwd")) {
                    try std.testing.expect(std.mem.find(u8, n.content orelse "", dir_b) != null);
                    saw_pwd_b = true;
                } else if (std.mem.eql(u8, n.call_id.?, "c_read_b")) {
                    try std.testing.expect(std.mem.find(u8, n.content orelse "", "beta_old") != null);
                    saw_read_b = true;
                } else if (std.mem.eql(u8, n.call_id.?, "c_edit_a")) {
                    try std.testing.expect((n.exit_code orelse 0) != 0);
                    saw_edit_a_denied = true;
                }
            }
        }
        try std.testing.expect(saw_t2_note);
        try std.testing.expect(saw_pwd_b);
        try std.testing.expect(saw_read_b);
        try std.testing.expect(saw_edit_a_denied);
    }

    // Turn 3: the cwd-change note MUST NOT repeat (sent strictly once!).
    const r_t3 = try test_http.postJson(gpa, io, ua, turn_path, "{\"content\":\"third turn\",\"approvals\":\"deny\"}");
    defer gpa.free(r_t3);
    try std.testing.expect(std.mem.find(u8, r_t3, "turn3_done") != null);
    {
        var lin = try d.engine.store.linearizeHead(sid);
        defer lin.deinit();
        for (lin.nodes) |n| {
            if (n.kind == .user and n.content != null and std.mem.eql(u8, n.content.?, "third turn")) {
                try std.testing.expect(n.note == null);
            }
        }
    }
    // Check captured LLM request for Turn 2 had `[NOTE FOR MODEL]` with `dir_b`, and Turn 3 did NOT repeat it!
    var saw_llm_note = false;
    for (cap.captured_bodies.items) |body| {
        if (std.mem.find(u8, body, "work in B") != null) {
            try std.testing.expect(std.mem.find(u8, body, "[NOTE FOR MODEL") != null);
            try std.testing.expect(std.mem.find(u8, body, dir_b) != null);
            // Count occurrences of "The working folder is now" — must be strictly 1 even in Turn 3!
            var count: usize = 0;
            var pos: usize = 0;
            while (std.mem.findPos(u8, body, pos, "The working folder is now")) |hit| {
                count += 1;
                pos = hit + 1;
            }
            try std.testing.expectEqual(@as(usize, 1), count);
            saw_llm_note = true;
        }
    }
    try std.testing.expect(saw_llm_note);

    // Fork inherits `dir_b`.
    const fork_path = try gpa.print("/sessions/{s}/fork", .{sid});
    defer gpa.free(fork_path);
    const r_fork = try test_http.postJson(gpa, io, ua, fork_path, "{\"name\":\"exp\"}");
    defer gpa.free(r_fork);
    try std.testing.expect(std.mem.find(u8, r_fork, "200 OK") != null or std.mem.find(u8, r_fork, "201 Created") != null);
    {
        var refs_f = try d.engine.store.loadRefs(sid);
        defer refs_f.deinit();
        try std.testing.expectEqualStrings(dir_b, refs_f.refs.cwd);
    }

    // Voice turn via `startDetachedVoiceTurnRun` runs in `dir_b` after the `PATCH`!
    const dummy_tap = struct {
        fn emit(_: *anyopaque, _: protocol.TurnEvent) void {
            // No-op tap sink for in-process voice turn verification.
        }
        fn done(_: *anyopaque) void {
            // No-op completion hook for in-process voice turn verification.
        }
    };
    var dummy_byte: u8 = 0;
    const vrun = try @import("turn_routes.zig").startDetachedVoiceTurnRun(
        &d,
        sid,
        .{ .content = "where am I?", .approvals = "deny" },
        .{ .ctx = &dummy_byte, .emitFn = dummy_tap.emit },
        &dummy_byte,
        dummy_tap.done,
    );
    defer vrun.release();
    vrun.joinThreadIfNeeded();
    {
        var lin = try d.engine.store.linearizeHead(sid);
        defer lin.deinit();
        var saw_voice_pwd = false;
        for (lin.nodes) |n| {
            if (n.kind == .tool and n.call_id != null and std.mem.eql(u8, n.call_id.?, "c_voice_pwd")) {
                try std.testing.expect(std.mem.find(u8, n.content orelse "", dir_b) != null);
                saw_voice_pwd = true;
            }
        }
        try std.testing.expect(saw_voice_pwd);
    }
}
