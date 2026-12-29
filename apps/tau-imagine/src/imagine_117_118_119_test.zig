//! Deterministic unit tests for:
//! - `#117`: per-request reset of `audit_rounds`, `stale_reject_streak`, `last_issue_hash`,
//!   `stop_reason`, and tool-error streak on `beginRequest`, while preserving counts on same-request rebuild.
//! - `#118`: transparent layer writer isolation (no underlying scene / checklist), alpha check
//!   warning on opaque `rgba: true` output, `compose_layers` full-canvas opaque guard (allowing
//!   clear layers and small opaque layers), and matching session picture size by default.
//! - `#119`: per-turn kept-source directive, plain remark in `edit_image` when starting from an
//!   older source than the kept picture, and `set_plan` recording `starting_source`.

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const dstore = @import("director_store.zig");
const pwriter = @import("prompt_writer.zig");
const studio = @import("studio.zig");
const v1 = @import("tools_v1.zig");
const v2 = @import("tools_v2.zig");
const vdir = @import("tools_director.zig");
const mock_mod = @import("tools_v1_mock.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

fn makeSolidRgbPng(gpa: Allocator, w: u32, h: u32, r: u8, g: u8, b: u8) ![]u8 {
    const px = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(px);
    for (0..@as(usize, w) * h) |i| px[i * 3 ..][0..3].* = .{ r, g, b };
    return protocol.png.encodeRgb(gpa, .{ .width = w, .height = h, .pixels = px });
}

fn makeRgbaPng(gpa: Allocator, w: u32, h: u32, clear_rows: u32, fg_alpha: u8) ![]u8 {
    var head: [13]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], w, .big);
    std.mem.writeInt(u32, head[4..8], h, .big);
    head[8] = 8; // 8-bit
    head[9] = 6; // RGBA
    head[10] = 0;
    head[11] = 0;
    head[12] = 0;

    var wr = try protocol.png.Writer.init(gpa, &head);
    defer wr.deinit(gpa);

    const row = try gpa.alloc(u8, 1 + @as(usize, w) * 4);
    defer gpa.free(row);
    row[0] = 0; // filter None
    for (0..h) |y| {
        const a: u8 = if (y < clear_rows) 0 else fg_alpha;
        for (0..w) |x| {
            row[1 + x * 4 + 0] = 0;
            row[1 + x * 4 + 1] = 240;
            row[1 + x * 4 + 2] = 120;
            row[1 + x * 4 + 3] = a;
        }
        try wr.writeRow(row);
    }
    return wr.finish();
}

fn makeCaps(gpa: Allocator) !dc.CapabilitiesInfo {
    return dc.parseCapabilities(gpa,
        \\{"llm":{"model":"nemochonk","vision":true},"vision":{"vqa_score":false},
        \\"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_denoise":true,"default_steps":6,
        \\"presets":{"1:1":{"draft":[1024,1024,4],"full":[2048,2048,8]}}}
        \\]}}
    );
}

fn b64Alloc(gpa: Allocator, raw: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

test "#117: beginRequest resets audit rounds, stop-rule streak, stop_reason and error streak; same-request rebuild keeps them" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const png_stub = try makeSolidRgbPng(gpa, 16, 16, 20, 40, 80);
    defer gpa.free(png_stub);
    const png_b64 = try b64Alloc(gpa, png_stub);
    defer gpa.free(png_b64);

    // 5 scripted auditor replies across 3 requests:
    // Req 1: accepted (c1 pass)
    // Req 2: reject c3 (round 1/2 -> NOT stopped), then reject c3 again (round 2/2 -> STOP RULE TRIGGERED)
    // Req 3: reject c3 (round 1/2 -> NOT stopped despite Req 2 ending on c3!), then reject c2 (round 2/2 -> ROUND LIMIT REACHED)
    const audit_queue = [_][]const u8{
        "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"night city ok\"}],\"summary\":\"ok\",\"recommended_op\":\"accept\"}",
        "{\"accepted\":false,\"verdicts\":[{\"id\":\"c3\",\"pass\":false,\"note\":\"billboards too small\"}],\"summary\":\"fix\",\"recommended_op\":\"edit\"}",
        "{\"accepted\":false,\"verdicts\":[{\"id\":\"c3\",\"pass\":false,\"note\":\"still small\"}],\"summary\":\"fix\",\"recommended_op\":\"edit\"}",
        "{\"accepted\":false,\"verdicts\":[{\"id\":\"c3\",\"pass\":false,\"note\":\"hud missing\"}],\"summary\":\"fix\",\"recommended_op\":\"edit\"}",
        "{\"accepted\":false,\"verdicts\":[{\"id\":\"c2\",\"pass\":false,\"note\":\"color off\"}],\"summary\":\"fix\",\"recommended_op\":\"edit\"}",
    };

    var mb: mock_mod.MockBackend = .{
        .gpa = gpa,
        .png_b64 = png_b64,
        .complete_queue = &audit_queue,
    };
    defer mb.deinit();
    try mb.backend().putArtifact(gpa, "s-117", "base.png", png_stub);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    // Request 1: user sets rounds=2, audit accepts, finish_imagine marks iter 1 final.
    {
        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-117",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);
        try dstore.applyTurnLimits(gpa, mb.backend(), "s-117", &ctx.tracker, .{ .drafts = 1, .check = true, .rounds = 2 }, "night city");

        var e1 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"night city\",\"seed\":1}");
        defer e1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e1.exit_code);

        var a1 = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"night city\",\"mode\":\"edit\"}");
        defer a1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a1.exit_code);
        try testing.expectEqual(@as(u32, 1), ctx.tracker.audit_rounds);

        var fin1 = try vdir.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"1\",\"summary\":\"night city\"}");
        defer fin1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), fin1.exit_code);
    }

    // Request 2: rebuild from disk + beginRequest() -> fresh 2 rounds, clean stop-rule & error streak.
    {
        var ctx2: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-117",
            .taste_dir = tmp_abs,
        };
        defer ctx2.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mb.backend(), "s-117", &ctx2.tracker);
        // Before beginRequest (same-request rebuild), prior audit count is preserved:
        try testing.expectEqual(@as(u32, 1), ctx2.tracker.audit_rounds);
        // Simulate a lingering tool-error streak before starting the new request:
        _ = ctx2.tracker.recordToolError(0x42, "vram");
        _ = ctx2.tracker.recordToolError(0x42, "vram");
        try testing.expect(ctx2.tracker.isErrorLoopBlocked(0x42));

        ctx2.tracker.beginRequest();
        try testing.expectEqual(@as(u32, 0), ctx2.tracker.audit_rounds);
        try testing.expectEqual(@as(u32, 0), ctx2.tracker.stale_reject_streak);
        try testing.expectEqual(@as(u64, 0), ctx2.tracker.last_issue_hash);
        try testing.expect(ctx2.tracker.stop_reason == null);
        try testing.expect(!ctx2.tracker.isErrorLoopBlocked(0x42));

        var e2 = try v1.execute(gpa, &ctx2, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"neon billboards\",\"seed\":2}");
        defer e2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e2.exit_code);

        // First refusal in Req 2 (on c3): round 1/2 -> MUST NOT hit round limit or stop rule!
        var a2_1 = try vdir.execute(gpa, &ctx2, "audit_image", "{\"source\":\"2\",\"request\":\"neon billboards\",\"mode\":\"edit\"}");
        defer a2_1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a2_1.exit_code);
        try testing.expect(std.mem.find(u8, a2_1.output, "ROUND LIMIT REACHED") == null);
        try testing.expect(std.mem.find(u8, a2_1.output, "STOP RULE TRIGGERED") == null);
        try testing.expectEqual(@as(u32, 1), ctx2.tracker.audit_rounds);

        // Second refusal within Req 2 on the SAME failed ID (c3): MUST trigger stop rule!
        var e2b = try v1.execute(gpa, &ctx2, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"bigger neon billboards\",\"seed\":3}");
        defer e2b.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e2b.exit_code);

        var a2_2 = try vdir.execute(gpa, &ctx2, "audit_image", "{\"source\":\"3\",\"request\":\"neon billboards\",\"mode\":\"edit\"}");
        defer a2_2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a2_2.exit_code);
        try testing.expect(std.mem.find(u8, a2_2.output, "STOP RULE TRIGGERED") != null);
    }

    // Request 3: rebuild from disk + beginRequest() -> refusal on c3 MUST NOT inherit Req 2's c3 streak or round count!
    {
        var ctx3: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-117",
            .taste_dir = tmp_abs,
        };
        defer ctx3.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mb.backend(), "s-117", &ctx3.tracker);
        ctx3.tracker.beginRequest();

        var e3 = try v1.execute(gpa, &ctx3, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"flight hud\",\"seed\":4}");
        defer e3.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e3.exit_code);

        var a3_1 = try vdir.execute(gpa, &ctx3, "audit_image", "{\"source\":\"4\",\"request\":\"flight hud\",\"mode\":\"edit\"}");
        defer a3_1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a3_1.exit_code);
        try testing.expect(std.mem.find(u8, a3_1.output, "STOP RULE TRIGGERED") == null);
        try testing.expect(std.mem.find(u8, a3_1.output, "ROUND LIMIT REACHED") == null);
        try testing.expectEqual(@as(u32, 1), ctx3.tracker.audit_rounds);

        // Second refusal in Req 3 on a different ID (c2) hits round limit 2/2 (confirming 2 rounds were available):
        var e3b = try v1.execute(gpa, &ctx3, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"flight hud v2\",\"seed\":5}");
        defer e3b.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e3b.exit_code);

        var a3_2 = try vdir.execute(gpa, &ctx3, "audit_image", "{\"source\":\"5\",\"request\":\"flight hud\",\"mode\":\"edit\"}");
        defer a3_2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a3_2.exit_code);
        try testing.expect(std.mem.find(u8, a3_2.output, "ROUND LIMIT REACHED (stop_reason=round_limit, 2/2)") != null);
    }
}

test "#118: transparent writer omits underlying-scene checklist, alpha check flags opaque rgba, compose_layers guards full-canvas opaque, and layer matches picture size" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    // 1. Prompt writer with `transparent = true`: omits plan checklist about the underlying picture,
    //    instructs layer-only description, and still enforces verbatim quotes from the layer's own brief.
    {
        const writer_queue = [_][]const u8{
            "{\"prompt\":\"Glowing cyan vector flight HUD reticle with crisp heading tape and text \\\"ALT 1200\\\" floating on an empty transparent background.\"}",
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_queue = &writer_queue,
        };
        defer mb.deinit();

        var cache: pwriter.PromptCache = .{};
        defer cache.deinit(gpa);

        const plan_checklist = [_]dstore.ChecklistItem{
            .{ .id = "c1", .text = "Preserve the dark cyberpunk city skyline, neon billboards, and night sky unchanged." },
            .{ .id = "c2", .text = "Overlay a crisp green flight HUD showing \"ALT 1200\"." },
        };
        var written = try pwriter.writePrompt(gpa, io, mb.backend(), &caps, null, &cache, .{
            .session_id = "s-118-pw",
            .brief = "Minimal cyan flight HUD reticle with \"ALT 1200\" readout, isolated graphics only",
            .model_id = "qwen-image-2.1-turbo",
            .transparent = true,
            .checklist = &plan_checklist,
        });
        defer written.deinit(gpa);

        const sent_prompt = mb.last_complete_prompt.?;
        try testing.expect(std.mem.find(u8, sent_prompt, "city skyline") == null);
        try testing.expect(std.mem.find(u8, sent_prompt, "neon billboards") == null);
        try testing.expect(std.mem.find(u8, sent_prompt, "Checklist:") == null);
        try testing.expect(std.mem.find(u8, sent_prompt, "NEVER mention, describe, or reference any underlying picture") != null);
        try testing.expect(std.mem.find(u8, written.prompt, "ALT 1200") != null);
    }

    // 2. Alpha check after `generate_image(rgba=true)` + default size matches existing 1024x1024 session picture
    //    (instead of blowing up to Qwen's 2048x2048 full preset) + `compose_layers` guard.
    {
        const bg_png = try makeSolidRgbPng(gpa, 16, 16, 15, 25, 45);
        defer gpa.free(bg_png);
        const opaque_layer = try makeRgbaPng(gpa, 16, 16, 0, 220); // 0% clear, min_alpha=220
        defer gpa.free(opaque_layer);
        const clear_layer = try makeRgbaPng(gpa, 16, 16, 14, 255); // 14/16 = 87% clear
        defer gpa.free(clear_layer);
        const small_opaque = try makeRgbaPng(gpa, 8, 8, 0, 255); // 0% clear, covers only 25% of 16x16 canvas
        defer gpa.free(small_opaque);

        const opaque_b64 = try b64Alloc(gpa, opaque_layer);
        defer gpa.free(opaque_b64);
        const clear_b64 = try b64Alloc(gpa, clear_layer);
        defer gpa.free(clear_b64);
        const resp_opaque = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":1024,\"height\":1024,\"seed\":10,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":10}}]}}", .{opaque_b64});
        defer gpa.free(resp_opaque);
        const resp_clear = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":1024,\"height\":1024,\"seed\":11,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":11}}]}}", .{clear_b64});
        defer gpa.free(resp_clear);

        const img_queue = [_]?[]const u8{ resp_opaque, resp_clear };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .image_raw_queue = &img_queue,
        };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-118", "iters/iter_01.png", bg_png);
        try mb.backend().putArtifact(gpa, "s-118", "refs/ref_r01.png", small_opaque);

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-118",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);
        // Existing kept 1024x1024 picture in the session (simulating a finished Request 1):
        try ctx.tracker.recordFull(gpa, .{
            .n = 1,
            .prompt = "night city",
            .seed = 1,
            .width = 1024,
            .height = 1024,
            .is_final = true,
        });
        ctx.tracker.beginRequest();

        // Draw transparent layer without explicit pixel dims (even with aspect="1:1", tier="full"):
        // MUST default to 1024x1024 (matching kept picture) and flag opaque result!
        var g_opaque = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"cyan hud\",\"model\":\"qwen-image-2.1-turbo\",\"rgba\":true,\"aspect\":\"1:1\",\"tier\":\"full\",\"seed\":10}");
        defer g_opaque.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), g_opaque.exit_code);
        try testing.expect(std.mem.find(u8, mb.last_image_body.?, "\"width\":1024,\"height\":1024") != null);
        try testing.expect(std.mem.find(u8, g_opaque.output, "the layer is opaque, 0% clear") != null);

        // Second draw returns a genuine transparent RGBA layer -> NO opaque warning!
        var g_clear = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"cyan hud minimal\",\"model\":\"qwen-image-2.1-turbo\",\"rgba\":true,\"seed\":11}");
        defer g_clear.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), g_clear.exit_code);
        try testing.expect(std.mem.find(u8, g_clear.output, "the layer is opaque") == null);

        // compose_layers with full-size opaque layer (iter 2) -> REFUSED!
        var c_refused = try v2.execute(gpa, &ctx, "compose_layers", "{\"background\":\"1\",\"layers\":[{\"source\":\"2\",\"x\":0,\"y\":0,\"scale\":1.0}]}");
        defer c_refused.deinit(gpa);
        try testing.expectEqual(@as(i32, 2), c_refused.exit_code);
        try testing.expect(std.mem.find(u8, c_refused.output, "refused to compose layer") != null);
        try testing.expect(std.mem.find(u8, c_refused.output, "opaque") != null);

        // compose_layers with clear RGBA layer (iter 3) -> ACCEPTED!
        var c_clear = try v2.execute(gpa, &ctx, "compose_layers", "{\"background\":\"1\",\"layers\":[{\"source\":\"3\",\"x\":0,\"y\":0,\"scale\":1.0}]}");
        defer c_clear.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), c_clear.exit_code);

        // compose_layers with small opaque corner photo (ref_r01, 8x8 on 16x16 = 25% coverage) -> ACCEPTED!
        var c_small = try v2.execute(gpa, &ctx, "compose_layers", "{\"background\":\"1\",\"layers\":[{\"source\":\"ref_r01\",\"x\":500,\"y\":500,\"scale\":1.0}]}");
        defer c_small.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), c_small.exit_code);
    }
}

test "#119: second request names kept source in turn note, edit_image remarks older source, and set_plan records starting_source" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const png_stub = try makeSolidRgbPng(gpa, 16, 16, 50, 60, 70);
    defer gpa.free(png_stub);
    const png_b64 = try b64Alloc(gpa, png_stub);
    defer gpa.free(png_b64);

    var mb: mock_mod.MockBackend = .{
        .gpa = gpa,
        .png_b64 = png_b64,
    };
    defer mb.deinit();
    try mb.backend().putArtifact(gpa, "s-119", "base.png", png_stub);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    // 1. Request 1: no prior kept picture -> no starting-source directive, and edit from "0" carries NO remark.
    {
        var ctx1: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-119",
            .taste_dir = tmp_abs,
        };
        defer ctx1.deinit(gpa);
        ctx1.tracker.beginRequest();

        try testing.expect((try dstore.formatStartingSourceDirective(gpa, &ctx1.tracker, true)) == null);

        var e1 = try v1.execute(gpa, &ctx1, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"cyberpunk night\",\"seed\":1}");
        defer e1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e1.exit_code);
        try testing.expect(std.mem.find(u8, e1.output, "not from the picture kept") == null);

        var fin1 = try vdir.execute(gpa, &ctx1, "finish_imagine", "{\"source\":\"1\",\"summary\":\"night city\"}");
        defer fin1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), fin1.exit_code);
    }

    // 2. Request 2: after finish_imagine on source 1 -> turn note names source 1, set_plan persists starting_source="1",
    //    edit from "0" succeeds with the plain remark, and edit from "1" has NO remark.
    {
        var ctx2: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-119",
            .taste_dir = tmp_abs,
        };
        defer ctx2.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mb.backend(), "s-119", &ctx2.tracker);
        ctx2.tracker.beginRequest();

        const start_dir = (try dstore.formatStartingSourceDirective(gpa, &ctx2.tracker, true)).?;
        defer gpa.free(start_dir);
        try testing.expect(std.mem.find(u8, start_dir, "source 1") != null);
        try testing.expect(std.mem.find(u8, start_dir, "Source 0 is the original photo") != null);

        // Verify Studio turn preparation embeds the starting-source directive in `note`:
        const turn_json = try studio.prepareTurnBodyFull(
            gpa,
            "{\"content\":\"add neon billboards\"}",
            ctx2.tracker.user_limits,
            ctx2.tracker.imagePrefs(),
            &caps,
            null,
            start_dir,
        );
        defer gpa.free(turn_json);
        try testing.expect(std.mem.find(u8, turn_json, "Starting picture for this request: source 1") != null);

        // set_plan records starting_source ("1" by default from prior_kept_source) in plan.json:
        var sp = try vdir.execute(gpa, &ctx2, "set_plan",
            \\{"request":"add neon billboards","checklist":[{"id":"c1","text":"big neon billboards"}]}
        );
        defer sp.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), sp.exit_code);
        try testing.expect(std.mem.find(u8, sp.output, "starting_source=1") != null);
        try testing.expectEqual(@as(?u32, 1), ctx2.tracker.plan_starting_source);

        var loaded_plan = (try dstore.loadPlan(gpa, mb.backend(), "s-119")).?;
        defer loaded_plan.deinit();
        try testing.expectEqualStrings("1", loaded_plan.record.starting_source.?);

        // Editing from "0" is NOT refused, and plainly warns the director:
        var e_from_0 = try v1.execute(gpa, &ctx2, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"neon billboards on base\",\"seed\":2}");
        defer e_from_0.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e_from_0.exit_code);
        try testing.expect(std.mem.find(u8, e_from_0.output, "this edit started from the original photo, not from the picture kept in the previous request (source 1)") != null);

        // Editing from "1" (the kept picture) carries NO remark:
        var e_from_1 = try v1.execute(gpa, &ctx2, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"neon billboards on night city\",\"seed\":3}");
        defer e_from_1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e_from_1.exit_code);
        try testing.expect(std.mem.find(u8, e_from_1.output, "not from the picture kept") == null);

        // Explicit starting_source in set_plan survives disk rebuild and anchors inspectRequestEditChain / requestAnchorForIter:
        var sp2 = try vdir.execute(gpa, &ctx2, "set_plan",
            \\{"request":"branch from 3","starting_source":"3","checklist":[{"id":"c1","text":"tweaked neon"}]}
        );
        defer sp2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), sp2.exit_code);

        var e_from_3 = try v1.execute(gpa, &ctx2, "edit_image", "{\"sources\":[\"3\"],\"prompt\":\"tweaked neon\",\"seed\":4}");
        defer e_from_3.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e_from_3.exit_code);

        var rebuilt: v1.DirectorTracker = .{};
        defer rebuilt.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mb.backend(), "s-119", &rebuilt);
        try testing.expectEqual(@as(?u32, 3), rebuilt.plan_starting_source);
        try testing.expectEqual(@as(u32, 3), rebuilt.requestAnchorForIter(4));
        try testing.expectEqual(@as(?u32, 3), rebuilt.inspectRequestEditChain(4).anchor_iter);
    }
}
