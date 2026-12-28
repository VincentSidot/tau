//! Unit tests for `tools_director.zig` (split out to stay within the 1000-line file budget).

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const director = @import("tools_director.zig");

test "tools_director audit_image uses VQAScore + ephemeral complete and finish_imagine writes final.png" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 120);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-dir", "iters/iter_01.png", png_bytes);

    var caps: dc.CapabilitiesInfo = .{ .vision = true, .vision_vqa_score = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-dir", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var r_aud = try director.execute(gpa, &ctx, "audit_image",
        \\{"source":"1","request":"a red mug","checklist":["red mug visible"]}
    );
    defer r_aud.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_aud.exit_code);
    try std.testing.expect(std.mem.find(u8, r_aud.output, "accepted") != null);

    var r_fin = try director.execute(gpa, &ctx, "finish_imagine",
        \\{"source":"1","summary":"clean red mug"}
    );
    defer r_fin.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fin.exit_code);
    const final_bytes = try mock.backend().getArtifact(gpa, "s-dir", "final.png");
    defer gpa.free(final_bytes);
    try std.testing.expectEqualSlices(u8, png_bytes, final_bytes);
}

test "tools_director #57.3: pairwise audit_image saves both files, marks loser dropped & winner kept, counts 1 round, rebuilds identically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 140);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);

    // Pairwise reply: B (iter 2) wins cleanly; only A (iter 1) fails c2.
    const pw_reply =
        \\{"winner":"B","reason":"B spells CAFE correctly while A misspells it","a":{"accepted":false,"verdicts":[{"id":"c1","pass":true,"note":"cup ok","bbox":null},{"id":"c2","pass":false,"note":"misspelled title","bbox":[10,20,100,400]}],"summary":"A has bad text","recommended_op":"edit"},"b":{"accepted":true,"verdicts":[{"id":"c1","pass":true,"note":"cup ok","bbox":null},{"id":"c2","pass":true,"note":"sharp CAFE text","bbox":null}],"summary":"B passes all","recommended_op":"accept"}}
    ;

    var mock: v1.MockBackend = .{ .gpa = gpa, .complete_reply = pw_reply };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-pw", "iters/iter_01.png", png_bytes);
    try mock.backend().putArtifact(gpa, "s-pw", "iters/iter_02.png", png_bytes);
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-pw", .{
        .n = 1,
        .op = "generate",
        .prompt = "cafe poster",
        .model = "ideogram-4.6",
        .seed = 10,
    });
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-pw", .{
        .n = 2,
        .op = "generate",
        .prompt = "cafe poster",
        .model = "ideogram-4.6",
        .seed = 11,
    });

    var caps: dc.CapabilitiesInfo = .{ .vision = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-pw", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-pw", &ctx.tracker);

    var r_pw = try director.execute(gpa, &ctx, "audit_image",
        \\{"source":"1","compare_with":"2","request":"cafe poster","checklist":["steaming cup","title says CAFE"]}
    );
    defer r_pw.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_pw.exit_code);

    // 1. Check tool response: top-level is source (iter 1) + compared_with=2, winner=2, reason, other (iter 2).
    const resp_parsed = try std.json.parseFromSlice(dstore.PairwiseToolResponse, gpa, r_pw.output, .{ .ignore_unknown_fields = true });
    defer resp_parsed.deinit();
    try std.testing.expectEqual(@as(u32, 1), resp_parsed.value.n);
    try std.testing.expect(!resp_parsed.value.accepted);
    try std.testing.expectEqual(@as(u32, 2), resp_parsed.value.compared_with);
    try std.testing.expectEqual(@as(u32, 2), resp_parsed.value.winner);
    try std.testing.expect(std.mem.find(u8, resp_parsed.value.reason, "CAFE") != null);
    try std.testing.expectEqual(@as(u32, 2), resp_parsed.value.other.n);
    try std.testing.expect(resp_parsed.value.other.accepted);
    try std.testing.expectEqual(@as(usize, 1), resp_parsed.value.failed_ids.len);
    try std.testing.expectEqualStrings("c2", resp_parsed.value.failed_ids[0]);
    try std.testing.expectEqual(@as(usize, 0), resp_parsed.value.other.failed_ids.len);

    // 2. Check both persisted audit files (`audits/iter_01.json` and `audits/iter_02.json`).
    const aud1_raw = try mock.backend().getArtifact(gpa, "s-pw", "audits/iter_01.json");
    defer gpa.free(aud1_raw);
    const aud2_raw = try mock.backend().getArtifact(gpa, "s-pw", "audits/iter_02.json");
    defer gpa.free(aud2_raw);
    try std.testing.expect(std.mem.find(u8, aud1_raw, "\"compared_with\":2") != null);
    try std.testing.expect(std.mem.find(u8, aud1_raw, "\"winner\":2") != null);
    try std.testing.expect(std.mem.find(u8, aud2_raw, "\"compared_with\":1") != null);
    try std.testing.expect(std.mem.find(u8, aud2_raw, "\"winner\":2") != null);

    // 3. Loser (iter 1) is `"dropped"`; accepted winner (iter 2) is `"kept"`.
    const v1_raw = try mock.backend().getArtifact(gpa, "s-pw", "iters/iter_01.json");
    defer gpa.free(v1_raw);
    const v2_raw = try mock.backend().getArtifact(gpa, "s-pw", "iters/iter_02.json");
    defer gpa.free(v2_raw);
    try std.testing.expect(std.mem.find(u8, v1_raw, "\"status\":\"dropped\"") != null);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"status\":\"kept\"") != null);

    // 4. One comparison counts as ONE round (not two) and rebuild after restart equals live tracker!
    try std.testing.expectEqual(@as(u32, 1), ctx.tracker.audit_rounds);
    try std.testing.expectEqual(@as(u32, 0), ctx.tracker.stale_reject_streak);

    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-pw", &rebuilt);
    try std.testing.expectEqual(ctx.tracker.audit_rounds, rebuilt.audit_rounds);
    try std.testing.expectEqual(ctx.tracker.stale_reject_streak, rebuilt.stale_reject_streak);
    try std.testing.expectEqual(ctx.tracker.last_issue_hash, rebuilt.last_issue_hash);
}

test "tools_director #57.4: user limits are a ceiling over set_plan, check=false calls nobody, second turn updates limits, rounds=0 stops on 1st reject" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const studio_mod = @import("studio.zig");

    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 90);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);

    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .complete_reply = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c1\",\"pass\":false,\"note\":\"missing hat\",\"bbox\":null}],\"summary\":\"no hat\",\"recommended_op\":\"edit\"}",
    };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-lim", "iters/iter_01.png", png_bytes);

    var caps: dc.CapabilitiesInfo = .{ .vision = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-lim", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // Turn 1: user specifies `{drafts: 2, check: false, rounds: 0}` BEFORE the first tool runs.
    try dstore.applyTurnLimits(gpa, mock.backend(), "s-lim", &ctx.tracker, .{ .drafts = 2, .check = false, .rounds = 0 }, "draw a cat");

    // Verify turn body informs model of limits from the start (without touching position-0 prompt).
    const fwd = try studio_mod.prepareTurnBody(gpa, "{\"content\":\"draw a cat\"}", ctx.tracker.user_limits);
    defer gpa.free(fwd);
    try std.testing.expect(std.mem.find(u8, fwd, "drafts<=2") != null);
    try std.testing.expect(std.mem.find(u8, fwd, "check=false") != null);
    try std.testing.expect(std.mem.find(u8, fwd, "rounds<=0") != null);

    // Model tries to override with `{drafts: 8, check: true, rounds: 5}` -> clamped to `{2, false, 0}`!
    var r_plan = try director.execute(gpa, &ctx, "set_plan",
        \\{"request":"draw a cat","checklist":[{"id":"c1","text":"cat wears hat"}],"drafts":8,"check":true,"rounds":5}
    );
    defer r_plan.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_plan.exit_code);
    try std.testing.expectEqual(@as(u32, 2), ctx.tracker.limits.drafts);
    try std.testing.expect(!ctx.tracker.limits.check);
    try std.testing.expectEqual(@as(?u32, 0), ctx.tracker.limits.rounds);

    var p1 = (try dstore.loadPlan(gpa, mock.backend(), "s-lim")).?;
    defer p1.deinit();
    try std.testing.expectEqual(@as(u32, 2), p1.record.limits.drafts);
    try std.testing.expect(!p1.record.limits.check);
    try std.testing.expectEqual(@as(?u32, 0), p1.record.limits.rounds);

    // With check=false, audit_image calls NOBODY (complete_calls stays 0)!
    var r_skip = try director.execute(gpa, &ctx, "audit_image",
        \\{"source":"1","request":"draw a cat"}
    );
    defer r_skip.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), mock.complete_calls);
    try std.testing.expect(std.mem.find(u8, r_skip.output, "check=false") != null);

    // Turn 2: user passes new limits `{drafts: 4, check: true, rounds: 0}` -> replaces plan.json before any tool runs!
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-lim", &ctx.tracker);
    try dstore.applyTurnLimits(gpa, mock.backend(), "s-lim", &ctx.tracker, .{ .drafts = 4, .check = true, .rounds = 0 }, "check it");
    var p2 = (try dstore.loadPlan(gpa, mock.backend(), "s-lim")).?;
    defer p2.deinit();
    try std.testing.expectEqual(@as(u32, 4), p2.record.limits.drafts);
    try std.testing.expect(p2.record.limits.check);
    try std.testing.expectEqual(@as(?u32, 0), p2.record.limits.rounds);

    // First rejected audit with `rounds: 0` immediately triggers ROUND LIMIT REACHED!
    var r_r0 = try director.execute(gpa, &ctx, "audit_image",
        \\{"source":"1","request":"draw a cat"}
    );
    defer r_r0.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), mock.complete_calls);
    try std.testing.expect(std.mem.find(u8, r_r0.output, "ROUND LIMIT REACHED") != null);
}
