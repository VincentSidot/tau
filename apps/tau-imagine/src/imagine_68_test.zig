//! Comprehensive unit tests for ticket `#68` (`rounds: null` unlimited retouches,
//! no silent clamping of limits, scaled `max_steps`, 400 on unreadable/out-of-range
//! `limits`, `no_progress` / `round_limit` / `step_limit` / `cancelled` stop reasons,
//! restart persistence, and CLI `--rounds none`) plus relocated `#54` store tests.

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const director = @import("tools_director.zig");
const studio = @import("studio.zig");
const main_mod = @import("main.zig");

fn makeTinyPng(gpa: std.mem.Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 110);
    return art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
}

test "director_store #54: rebuild matches live tracker, stop rule on IDs, malformed audit, leave defect & legacy session" {
    const gpa = std.testing.allocator;

    const a1_raw =
        \\{"accepted":false,"verdicts":[{"id":"c1","pass":true,"note":"ok","bbox":null},{"id":"c2","pass":false,"note":"text misspelled","bbox":[10,20,100,400]}],"summary":"bad text","recommended_op":"edit"}
    ;
    const a2_raw =
        \\{"accepted":false,"verdicts":[{"id":"c2","pass":false,"note":"completely different wording about typography","bbox":[12,22,102,405]},{"id":"c1","pass":true,"note":"looks fine","bbox":null}],"summary":"still wrong letters","recommended_op":"region"}
    ;
    var aud1 = try dstore.parseAuditResponse(gpa, 1, a1_raw, &.{});
    defer aud1.deinit();
    var aud2 = try dstore.parseAuditResponse(gpa, 2, a2_raw, &.{});
    defer aud2.deinit();
    try std.testing.expect(!aud1.record.accepted);
    try std.testing.expect(!aud2.record.accepted);

    const h1 = try dstore.failedIdSetHash(gpa, aud1.record.failed_ids);
    const h2 = try dstore.failedIdSetHash(gpa, aud2.record.failed_ids);
    try std.testing.expectEqual(h1, h2);

    var live: v1.DirectorTracker = .{};
    defer live.deinit(gpa);
    live.limits = .{ .drafts = 4, .check = true, .rounds = 2 };
    try live.record(gpa, 1, "poster prompt", 42, 1024, 1024, null);
    try live.record(gpa, 2, "fix title", 43, 1024, 1024, 1);
    try std.testing.expect(!live.recordAuditHash(1, aud1.record.accepted, h1));
    try std.testing.expect(live.recordAuditHash(2, aud2.record.accepted, h2));

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    try dstore.savePlan(gpa, mock.backend(), "s-1", .{
        .request = "coffee poster",
        .checklist = &.{
            .{ .id = "c1", .text = "steaming cup" },
            .{ .id = "c2", .text = "title says CAFE" },
        },
        .limits = live.limits,
    });
    try mock.backend().putArtifact(gpa, "s-1", "iters/iter_01.png", "PNG1");
    try mock.backend().putArtifact(gpa, "s-1", "iters/iter_02.png", "PNG2");
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-1", .{
        .n = 1,
        .op = "generate",
        .parents = &.{},
        .prompt = "poster prompt",
        .model = "ideogram-4.6",
        .w = 1024,
        .h = 1024,
        .seed = 42,
        .depth = 0,
    });
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-1", .{
        .n = 2,
        .op = "region",
        .parents = &.{"1"},
        .prompt = "fix title",
        .model = "qwen-image-2.1-turbo",
        .w = 1024,
        .h = 1024,
        .seed = 43,
        .region = .{ 10, 20, 100, 400 },
        .depth = 1,
    });
    try dstore.saveAuditRecord(gpa, mock.backend(), "s-1", aud1.record);
    try dstore.saveAuditRecord(gpa, mock.backend(), "s-1", aud2.record);

    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-1", &rebuilt);

    try std.testing.expectEqual(live.limits.drafts, rebuilt.limits.drafts);
    try std.testing.expectEqual(live.limits.rounds, rebuilt.limits.rounds);
    try std.testing.expectEqual(live.iters.items.len, rebuilt.iters.items.len);
    try std.testing.expectEqual(live.iters.items[1].edit_depth, rebuilt.iters.items[1].edit_depth);
    try std.testing.expectEqual(live.findDuplicate("poster prompt", 42, 1024, 1024), rebuilt.findDuplicate("poster prompt", 42, 1024, 1024));
    try std.testing.expectEqual(live.stale_reject_streak, rebuilt.stale_reject_streak);
    try std.testing.expectEqual(live.last_issue_hash, rebuilt.last_issue_hash);

    try dstore.addLeftDefect(gpa, mock.backend(), "s-1", "c2");
    var left = try dstore.loadLeftDefects(gpa, mock.backend(), "s-1");
    defer left.deinit();
    try std.testing.expect(left.contains("c2"));
    var aud_left = try dstore.parseAuditResponse(gpa, 2, a2_raw, left.ids);
    defer aud_left.deinit();
    try std.testing.expect(aud_left.record.accepted);
    try std.testing.expectEqual(@as(usize, 0), aud_left.record.failed_ids.len);

    try std.testing.expectError(error.MalformedAudit, dstore.parseAuditResponse(gpa, 1, "not json at all", &.{}));
    try std.testing.expectError(error.MalformedAudit, dstore.parseAuditResponse(gpa, 1, "{\"summary\":\"missing fields\"}", &.{}));

    var legacy_mock: v1.MockBackend = .{ .gpa = gpa };
    defer legacy_mock.deinit();
    try legacy_mock.backend().putArtifact(gpa, "s-old", "iters/iter_01.png", "PNG");
    var legacy_tr: v1.DirectorTracker = .{};
    defer legacy_tr.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, legacy_mock.backend(), "s-old", &legacy_tr);
    try std.testing.expectEqual(@as(usize, 1), legacy_tr.iters.items.len);
}

test "#68.1+#68.2+#68.3: rounds null persists as JSON null across restart, clears max_steps, states unlimited directive, keeps user_limits apart" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var caps: dc.CapabilitiesInfo = .{ .vision = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-inf", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var lim_json = try std.json.parseFromSlice(std.json.Value, gpa, "{\"drafts\":4,\"check\":true,\"rounds\":null}", .{});
    defer lim_json.deinit();
    const err_opt = try studio.applyTurnLimitsFromJson(gpa, mock.backend(), "s-inf", &ctx.tracker, lim_json.value, "draw a lighthouse");
    try std.testing.expect(err_opt == null);
    try std.testing.expectEqual(@as(?u32, null), ctx.tracker.user_limits.rounds);
    try std.testing.expectEqual(@as(u32, 4), ctx.tracker.user_limits.drafts);

    // Raw plan.json MUST contain `"rounds":null` verbatim (never omitted, never a large sentinel).
    const raw_plan = try mock.backend().getArtifact(gpa, "s-inf", "plan.json");
    defer gpa.free(raw_plan);
    try std.testing.expect(std.mem.find(u8, raw_plan, "\"rounds\":null") != null);

    // Forwarded turn body omits `max_steps` (even if client sent max_steps:16) and tells model unlimited clearly.
    const fwd = try studio.prepareTurnBody(gpa, "{\"content\":\"draw a lighthouse\",\"max_steps\":16}", ctx.tracker.user_limits);
    defer gpa.free(fwd);
    try std.testing.expect(std.mem.find(u8, fwd, "\"max_steps\"") == null);
    try std.testing.expect(std.mem.find(u8, fwd, "rounds=unlimited") != null);
    try std.testing.expect(std.mem.find(u8, fwd, "retouch until the audit accepts") != null);

    // Model `set_plan` may ask for fewer rounds (2) for the current picture without shrinking `user_limits` (`null`).
    var r_plan = try director.execute(gpa, &ctx, "set_plan",
        \\{"request":"draw a lighthouse","checklist":[{"id":"c1","text":"tall stone tower"}],"rounds":2}
    );
    defer r_plan.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_plan.exit_code);
    try std.testing.expectEqual(@as(?u32, 2), ctx.tracker.limits.rounds);
    try std.testing.expectEqual(@as(?u32, null), ctx.tracker.user_limits.rounds);

    // Simulate restart: rebuild tracker from persisted `plan.json` -> exact values read back!
    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-inf", &rebuilt);
    try std.testing.expectEqual(@as(?u32, null), rebuilt.user_limits.rounds);
    try std.testing.expectEqual(@as(?u32, 2), rebuilt.limits.rounds);
    try std.testing.expectEqual(@as(u32, 4), rebuilt.user_limits.drafts);
}

test "#68.4: rounds null with repeated same defects stops with no_progress and records it on final version" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_bytes = try makeTinyPng(gpa);
    defer gpa.free(png_bytes);

    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .complete_reply = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c2\",\"pass\":false,\"note\":\"wrong lettering\",\"bbox\":[10,10,200,300]}],\"summary\":\"bad text\",\"recommended_op\":\"region\"}",
    };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-np", "iters/iter_01.png", png_bytes);
    try mock.backend().putArtifact(gpa, "s-np", "iters/iter_02.png", png_bytes);
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-np", .{ .n = 1, .op = "generate", .prompt = "sign", .model = "ideogram-4.6", .seed = 1 });
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-np", .{ .n = 2, .op = "edit", .prompt = "fix sign", .model = "ideogram-4.6", .seed = 2 });

    var caps: dc.CapabilitiesInfo = .{ .vision = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-np", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);
    try dstore.applyTurnLimits(gpa, mock.backend(), "s-np", &ctx.tracker, .{ .drafts = 3, .check = true, .rounds = null }, "sign");

    // 1st reject on c2: no round limit, no stale streak yet.
    var r1 = try director.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"sign\"}");
    defer r1.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, r1.output, "ROUND LIMIT") == null);
    try std.testing.expect(std.mem.find(u8, r1.output, "no_progress") == null);
    try std.testing.expect(ctx.tracker.stop_reason == null);

    // 2nd consecutive reject with identical failed checklist ID (c2): stops with `no_progress`!
    var r2 = try director.execute(gpa, &ctx, "audit_image", "{\"source\":\"2\",\"request\":\"sign\"}");
    defer r2.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, r2.output, "stop_reason=no_progress") != null);
    try std.testing.expectEqualStrings("no_progress", ctx.tracker.stop_reason.?);

    // `finish_imagine` records `stop_reason: "no_progress"` in `iters/iter_02.json` and output.
    var rf = try director.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"2\",\"summary\":\"best attempt\"}");
    defer rf.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, rf.output, "stop_reason: no_progress") != null);

    const v2_raw = try mock.backend().getArtifact(gpa, "s-np", "iters/iter_02.json");
    defer gpa.free(v2_raw);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"status\":\"final\"") != null);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"stop_reason\":\"no_progress\"") != null);

    // Restart preserves `rounds == null` and `stop_reason == "no_progress"`.
    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-np", &rebuilt);
    try std.testing.expectEqual(@as(?u32, null), rebuilt.user_limits.rounds);
    try std.testing.expectEqualStrings("no_progress", rebuilt.stop_reason.?);
}

test "#68.5: rounds=12 is NOT cut to 8, scales max_steps past 16, allows 12 rounds, and rounds=0 stops on 1st reject" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_bytes = try makeTinyPng(gpa);
    defer gpa.free(png_bytes);

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var caps: dc.CapabilitiesInfo = .{ .vision = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-12", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var lim12 = try std.json.parseFromSlice(std.json.Value, gpa, "{\"drafts\":3,\"check\":true,\"rounds\":12}", .{});
    defer lim12.deinit();
    try std.testing.expect((try studio.applyTurnLimitsFromJson(gpa, mock.backend(), "s-12", &ctx.tracker, lim12.value, "poster")) == null);
    try std.testing.expectEqual(@as(?u32, 12), ctx.tracker.user_limits.rounds);

    // Read back after restart: still 12 (never clamped to 8!).
    var rebuilt12: v1.DirectorTracker = .{};
    defer rebuilt12.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-12", &rebuilt12);
    try std.testing.expectEqual(@as(?u32, 12), rebuilt12.user_limits.rounds);

    // Step budget scales with 12 rounds (44 steps, NOT cut at 16 even if caller sent max_steps:16).
    const fwd12 = try studio.prepareTurnBody(gpa, "{\"content\":\"poster\",\"max_steps\":16}", ctx.tracker.user_limits);
    defer gpa.free(fwd12);
    try std.testing.expect(std.mem.find(u8, fwd12, "\"max_steps\":44") != null);
    try std.testing.expect(std.mem.find(u8, fwd12, "rounds<=12") != null);

    // Alternate failed IDs (`c1` vs `c2`) so progress continues across rounds 1..11 without hitting round_limit,
    // and hits `round_limit` cleanly on round 12!
    const fail_c1 = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c1\",\"pass\":false,\"note\":\"fix c1\",\"bbox\":null}],\"summary\":\"c1\",\"recommended_op\":\"edit\"}";
    const fail_c2 = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c2\",\"pass\":false,\"note\":\"fix c2\",\"bbox\":null}],\"summary\":\"c2\",\"recommended_op\":\"edit\"}";

    var round: u32 = 1;
    while (round <= 12) : (round += 1) {
        const rel = try gpa.print("iters/iter_{d:0>2}.png", .{round});
        defer gpa.free(rel);
        try mock.backend().putArtifact(gpa, "s-12", rel, png_bytes);
        mock.complete_reply = if (round % 2 == 1) fail_c1 else fail_c2;

        const arg = try gpa.print("{{\"source\":\"{d}\",\"request\":\"poster\"}}", .{round});
        defer gpa.free(arg);
        var res = try director.execute(gpa, &ctx, "audit_image", arg);
        defer res.deinit(gpa);
        if (round < 12) {
            try std.testing.expect(std.mem.find(u8, res.output, "ROUND LIMIT") == null);
        } else {
            try std.testing.expect(std.mem.find(u8, res.output, "ROUND LIMIT REACHED (stop_reason=round_limit, 12/12)") != null);
            try std.testing.expectEqualStrings("round_limit", ctx.tracker.stop_reason.?);
        }
    }

    // `rounds: 0` stops on first rejection with `round_limit`.
    var lim0 = try std.json.parseFromSlice(std.json.Value, gpa, "{\"rounds\":0}", .{});
    defer lim0.deinit();
    var ctx0: v1.ToolContext = .{ .io = io, .session_id = "s-0", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx0.deinit(gpa);
    try mock.backend().putArtifact(gpa, "s-0", "iters/iter_01.png", png_bytes);
    try std.testing.expect((try studio.applyTurnLimitsFromJson(gpa, mock.backend(), "s-0", &ctx0.tracker, lim0.value, "cat")) == null);
    try std.testing.expectEqual(@as(?u32, 0), ctx0.tracker.user_limits.rounds);
    var r0 = try director.execute(gpa, &ctx0, "audit_image", "{\"source\":\"1\",\"request\":\"cat\"}");
    defer r0.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, r0.output, "stop_reason=round_limit") != null);
}

test "#68.5+note: rounds=51, drafts=9, unknown keys, and unreadable limits return 400 error (never silent drop)" {
    const gpa = std.testing.allocator;
    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var tr: v1.DirectorTracker = .{};
    defer tr.deinit(gpa);

    const bad_cases = [_]struct { json: []const u8, expect_substr: []const u8 }{
        .{ .json = "{\"rounds\":51}", .expect_substr = "0..50" },
        .{ .json = "{\"rounds\":-1}", .expect_substr = "0..50" },
        .{ .json = "{\"drafts\":9}", .expect_substr = "1..8" },
        .{ .json = "{\"drafts\":0}", .expect_substr = "1..8" },
        .{ .json = "{\"drafts\":2,\"check\":false,\"rounds\":\"forever\"}", .expect_substr = "limits.rounds" },
        .{ .json = "{\"check\":\"yes\"}", .expect_substr = "limits.check" },
        .{ .json = "{\"drafts\":2,\"bogus\":1}", .expect_substr = "unknown field" },
        .{ .json = "\"not-an-object\"", .expect_substr = "expected JSON object" },
    };

    for (bad_cases) |bc| {
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, bc.json, .{});
        defer parsed.deinit();
        const err_opt = try studio.applyTurnLimitsFromJson(gpa, mock.backend(), "s-bad", &tr, parsed.value, "req");
        try std.testing.expect(err_opt != null);
        defer gpa.free(err_opt.?);
        try std.testing.expect(std.mem.find(u8, err_opt.?, bc.expect_substr) != null);
    }

    // Tracker defaults remain untouched after rejected requests (no silent partial drop).
    try std.testing.expectEqual(@as(u32, 3), tr.user_limits.drafts);
    try std.testing.expect(tr.user_limits.check);
    try std.testing.expectEqual(@as(?u32, 3), tr.user_limits.rounds);

    // Omitting `rounds` keeps default `3` while applying `drafts` and `check`.
    var partial = try std.json.parseFromSlice(std.json.Value, gpa, "{\"drafts\":5,\"check\":false}", .{});
    defer partial.deinit();
    try std.testing.expect((try studio.applyTurnLimitsFromJson(gpa, mock.backend(), "s-part", &tr, partial.value, "req")) == null);
    try std.testing.expectEqual(@as(u32, 5), tr.user_limits.drafts);
    try std.testing.expect(!tr.user_limits.check);
    try std.testing.expectEqual(@as(?u32, 3), tr.user_limits.rounds);
}

test "#68.4: TurnRelay emits image_kept with step_limit and cancelled stop reasons" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var caps: dc.CapabilitiesInfo = .{};
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-rel", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    const Capture = struct {
        gpa: std.mem.Allocator,
        lines: std.ArrayList([]u8) = .empty,
        fn deinit(self: *@This()) void {
            for (self.lines.items) |l| self.gpa.free(l);
            self.lines.deinit(self.gpa);
        }
        fn writeLine(raw: *anyopaque, line: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const dup = self.gpa.dupe(u8, line) catch return false;
            self.lines.append(self.gpa, dup) catch {
                self.gpa.free(dup);
                return false;
            };
            return true;
        }
        fn noopSubmit(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: protocol.ToolResultRequest) bool {
            return true;
        }
    };

    // 1. step_limit emitted before turn_done when max_steps_reached=true.
    var cap1: Capture = .{ .gpa = gpa };
    defer cap1.deinit();
    var r1: studio.TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &ctx,
        .sid = "s-rel",
        .write_ctx = &cap1,
        .writeSseFn = Capture.writeLine,
        .submit_ctx = &cap1,
        .submitToolResultFn = Capture.noopSubmit,
    };
    studio.TurnRelay.onLine(&r1, "{\"type\":\"turn_done\",\"steps\":16,\"max_steps_reached\":true}");
    try std.testing.expectEqual(@as(usize, 2), cap1.lines.items.len);
    try std.testing.expect(std.mem.find(u8, cap1.lines.items[0], "\"type\":\"image_kept\"") != null);
    try std.testing.expect(std.mem.find(u8, cap1.lines.items[0], "\"reason\":\"step_limit\"") != null);
    try std.testing.expectEqualStrings("step_limit", r1.last_stop_reason.?);

    // 2. cancelled emitted before error when user presses Stop.
    var cap2: Capture = .{ .gpa = gpa };
    defer cap2.deinit();
    var r2: studio.TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &ctx,
        .sid = "s-rel",
        .write_ctx = &cap2,
        .writeSseFn = Capture.writeLine,
        .submit_ctx = &cap2,
        .submitToolResultFn = Capture.noopSubmit,
    };
    studio.TurnRelay.onLine(&r2, "{\"type\":\"error\",\"message\":\"turn cancelled\",\"reason\":\"cancelled\"}");
    try std.testing.expectEqual(@as(usize, 2), cap2.lines.items.len);
    try std.testing.expect(std.mem.find(u8, cap2.lines.items[0], "\"type\":\"image_kept\"") != null);
    try std.testing.expect(std.mem.find(u8, cap2.lines.items[0], "\"reason\":\"cancelled\"") != null);
    try std.testing.expectEqualStrings("cancelled", r2.last_stop_reason.?);
}

test "#68.1+#68.5: CLI parseArgs supports --rounds none, 0, 12 and rejects out-of-range 51 / drafts 9" {
    const c_none = try main_mod.parseArgs(&.{ "--rounds", "none", "a lighthouse" });
    try std.testing.expect(c_none.run.rounds_set);
    try std.testing.expectEqual(@as(?u32, null), c_none.run.rounds);
    try std.testing.expectEqual(@as(?u32, null), c_none.run.max_steps);
    try std.testing.expectEqual(@as(?u32, null), dstore.stepBudgetForLimits(.{ .rounds = c_none.run.rounds }));

    const c_12 = try main_mod.parseArgs(&.{ "--rounds", "12", "--drafts", "8", "a poster" });
    try std.testing.expect(c_12.run.rounds_set);
    try std.testing.expectEqual(@as(?u32, 12), c_12.run.rounds);
    try std.testing.expectEqual(@as(?u32, 8), c_12.run.drafts);
    try std.testing.expectEqual(@as(?u32, 44), dstore.stepBudgetForLimits(.{ .rounds = c_12.run.rounds }));

    const c_0 = try main_mod.parseArgs(&.{ "--rounds", "0", "a mug" });
    try std.testing.expect(c_0.run.rounds_set);
    try std.testing.expectEqual(@as(?u32, 0), c_0.run.rounds);

    try std.testing.expectError(error.OutOfRange, main_mod.parseArgs(&.{ "--rounds", "51", "a mug" }));
    try std.testing.expectError(error.OutOfRange, main_mod.parseArgs(&.{ "--drafts", "9", "a mug" }));
    try std.testing.expectError(error.OutOfRange, main_mod.parseArgs(&.{ "--drafts", "0", "a mug" }));
}
