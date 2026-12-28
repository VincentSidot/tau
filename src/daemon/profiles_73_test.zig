//! Dedicated unit tests for ticket `#73` (per-model default profiles, precedence,
//! model-switch fallback, delete default reset, tri-state null vs absent in POST/PATCH,
//! and shortest round-trip `f32` JSON serialization).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

test "daemon #73: all 8 points with two models (default CRUD, precedence, swap fallback, delete reset, tri-state, f32 shortest)" {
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
    const cfg_dir = try gpa.print("{s}/cfg", .{tmp_abs});
    defer gpa.free(cfg_dir);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .default_model = "model-a",
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..18) |_| _ = self.d.serveOne();
        }
    };
    const th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var joined = false;
    defer if (!joined) th.join();

    // 1. Create profiles on model-a (`careful`, `fast`) and model-b (`steady`).
    // Point 8: temperature=0.3, top_p=0.95, min_p=0.05 MUST serialize cleanly (never 0.30000001192092896!).
    const r_pa1 = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a/careful", "application/json", "{\"description\":\"Careful\",\"temperature\":0.3,\"top_p\":0.95,\"min_p\":0.05}");
    defer gpa.free(r_pa1);
    const r_pa2 = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a/fast", "application/json", "{\"description\":\"Fast\",\"temperature\":0.7}");
    defer gpa.free(r_pa2);
    const r_pb1 = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-b/steady", "application/json", "{\"description\":\"Steady\",\"temperature\":0.4}");
    defer gpa.free(r_pb1);

    // 2. PUT /profiles/model-a with unknown profile -> 400 naming it!
    const r_bad_def = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a", "application/json", "{\"default\":\"ghost_profile\"}");
    defer gpa.free(r_bad_def);

    // 3. Set defaults on model-a (`careful`) and model-b (`steady`), then GET /profiles/model-a.
    const r_def_a = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a", "application/json", "{\"default\":\"careful\"}");
    defer gpa.free(r_def_a);
    const r_def_b = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-b", "application/json", "{\"default\":\"steady\"}");
    defer gpa.free(r_def_b);
    const r_list_a = try test_http.get(gpa, io, ua, "/profiles/model-a");
    defer gpa.free(r_list_a);

    // 4. Create a mode naming profile `fast` (Point 4: mode profile wins over model default).
    const r_mode = try test_http.request(gpa, io, ua, "PUT", "/modes/quick", "application/json", "{\"description\":\"Quick\",\"model\":\"model-a\",\"profile\":\"fast\"}");
    defer gpa.free(r_mode);

    // 5. Point 3 + Done When: TUI & studio sessions created without `profile` BOTH get `careful`!
    const r_s_tui = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\",\"model\":\"model-a\"}");
    defer gpa.free(r_s_tui);
    const r_s_studio = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\",\"model\":\"model-a\"}");
    defer gpa.free(r_s_studio);

    // 6. Point 3 + 7: `"profile":null` in POST /sessions means NONE on purpose (does NOT take `careful`).
    const r_s_null = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\",\"model\":\"model-a\",\"profile\":null}");
    defer gpa.free(r_s_null);

    // 7. Point 3: explicit `"profile":"fast"` wins over model default `careful`.
    const r_s_explicit = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\",\"model\":\"model-a\",\"profile\":\"fast\"}");
    defer gpa.free(r_s_explicit);

    // 8. Point 4: mode `quick` (names `fast`) wins over model default `careful`.
    const r_s_mode = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\",\"mode\":\"quick\"}");
    defer gpa.free(r_s_mode);

    // Extract s_tui ID for PATCH + model-swap tests.
    const s_tui_id = blk: {
        const b = test_http.bodyOf(r_s_tui).?;
        var p = try std.json.parseFromSlice(protocol.SessionSummary, gpa, b, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        break :blk try gpa.dupe(u8, p.value.id);
    };
    defer gpa.free(s_tui_id);
    const s_studio_id = blk: {
        const b = test_http.bodyOf(r_s_studio).?;
        var p = try std.json.parseFromSlice(protocol.SessionSummary, gpa, b, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        break :blk try gpa.dupe(u8, p.value.id);
    };
    defer gpa.free(s_studio_id);

    // 9. Point 7: PATCH without `profile` keeps `careful`; PATCH with `{"profile":null}` clears it!
    const patch_path_tui = try gpa.print("/sessions/{s}", .{s_tui_id});
    defer gpa.free(patch_path_tui);
    const r_patch_keep = try test_http.request(gpa, io, ua, "PATCH", patch_path_tui, "application/json", "{\"title\":\"Keep profile\"}");
    defer gpa.free(r_patch_keep);
    const r_patch_clear = try test_http.request(gpa, io, ua, "PATCH", patch_path_tui, "application/json", "{\"profile\":null}");
    defer gpa.free(r_patch_clear);

    // 10. Point 5: swapping `s_studio` from `model-a` (profile `careful`, absent on model-b) to `model-b`
    //     replaces `careful` with `model-b`'s default `steady`!
    const swap_body = try gpa.print("{{\"model\":\"model-b\",\"session_id\":\"{s}\"}}", .{s_studio_id});
    defer gpa.free(swap_body);
    const r_swap = try test_http.postJson(gpa, io, ua, "/models/load", swap_body);
    defer gpa.free(r_swap);

    // 11. Point 6: deleting default profile `careful` on `model-a` resets default back to `null`!
    const r_del_def = try test_http.request(gpa, io, ua, "DELETE", "/profiles/model-a/careful", null, null);
    defer gpa.free(r_del_def);
    const r_list_after_del = try test_http.get(gpa, io, ua, "/profiles/model-a");
    defer gpa.free(r_list_after_del);

    th.join();
    joined = true;

    // Verify Point 8: exact shortest decimal `f32` serialization (NO 0.30000001192092896!).
    const pa1_body = test_http.bodyOf(r_pa1).?;
    try std.testing.expect(std.mem.find(u8, pa1_body, "\"temperature\":0.3") != null);
    try std.testing.expect(std.mem.find(u8, pa1_body, "\"top_p\":0.95") != null);
    try std.testing.expect(std.mem.find(u8, pa1_body, "\"min_p\":0.05") != null);
    try std.testing.expect(std.mem.find(u8, pa1_body, "0.3000000") == null);

    // Verify Point 1 & 2: unknown profile -> 400 naming it; GET /profiles/model-a includes `"default":"careful"`.
    try std.testing.expect(std.mem.find(u8, r_bad_def, "400 Bad Request") != null);
    try std.testing.expect(std.mem.find(u8, r_bad_def, "ghost_profile") != null);
    try std.testing.expect(std.mem.find(u8, r_def_a, "\"default\":\"careful\"") != null);
    try std.testing.expect(std.mem.find(u8, r_def_b, "\"default\":\"steady\"") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_list_a).?, "\"default\":\"careful\"") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_list_a).?, "_default") == null);
    try std.testing.expect(std.mem.find(u8, r_mode, "200 OK") != null);

    // Verify Point 3 & 4: session profile resolution.
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_s_tui).?, "\"profile\":\"careful\"") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_s_studio).?, "\"profile\":\"careful\"") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_s_null).?, "\"profile\":") == null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_s_explicit).?, "\"profile\":\"fast\"") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_s_mode).?, "\"profile\":\"fast\"") != null);

    // Verify Point 7: PATCH keep vs clear.
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_patch_keep).?, "\"profile\":\"careful\"") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_patch_clear).?, "\"profile\":") == null);

    // Verify Point 5: model swap replaced missing `careful` with `model-b`'s default `steady`!
    try std.testing.expect(std.mem.find(u8, r_swap, "200 OK") != null);
    var studio_refs = try d.engine.store.loadRefs(s_studio_id);
    defer studio_refs.deinit();
    try std.testing.expectEqualStrings("model-b", studio_refs.refs.model);
    try std.testing.expectEqualStrings("steady", studio_refs.refs.profile.?);

    // Verify Point 6: deleting default profile reset default to `null`!
    try std.testing.expect(std.mem.find(u8, r_del_def, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, test_http.bodyOf(r_list_after_del).?, "\"default\":null") != null);
}
