//! Deterministic unit tests for:
//! - `#120`: transparent layer size locked against prompt-writer aspect override (square &
//!   non-square), tool note always matches real drawn size, and `compose_layers` overflow note
//!   with fitting scale when a layer extends past the background.
//! - `#121`: 4096-token audit budget, `finish_reason` truncation check, strict active-checklist
//!   completeness (cut/incomplete audit never accepted, missing IDs listed in `unjudged_ids`,
//!   retried once ONLY for missing IDs, left defects excluded, incomplete audits not counted
//!   as refusals for the stop rule — single and pairwise).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const dstore = @import("director_store.zig");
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
    head[8] = 8;
    head[9] = 6;
    head[10] = 0;
    head[11] = 0;
    head[12] = 0;

    var wr = try protocol.png.Writer.init(gpa, &head);
    defer wr.deinit(gpa);

    const row = try gpa.alloc(u8, 1 + @as(usize, w) * 4);
    defer gpa.free(row);
    row[0] = 0;
    for (0..h) |y| {
        const a: u8 = if (y < clear_rows) 0 else fg_alpha;
        for (0..w) |x| {
            row[1 + x * 4 + 0] = 20;
            row[1 + x * 4 + 1] = 230;
            row[1 + x * 4 + 2] = 180;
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
        \\"presets":{"1:1":{"draft":[1024,1024,4],"full":[2048,2048,8]},"16:9":{"draft":[1280,720,4],"full":[2560,1440,8]}}}
        \\]}}
    );
}

fn b64Alloc(gpa: Allocator, raw: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

test "#120: rgba=true with brief keeps session picture size despite writer aspect (square & non-square), note matches real size, and compose_layers reports overflow" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    const clear_16 = try makeRgbaPng(gpa, 16, 16, 14, 255);
    defer gpa.free(clear_16);
    const clear_b64 = try b64Alloc(gpa, clear_16);
    defer gpa.free(clear_b64);

    // 1. 1024x1024 session + brief + writer returning `"aspect":"1:1"` -> MUST send 1024x1024 (NOT 2048x2048)!
    {
        const writer_queue = [_][]const u8{
            "{\"prompt\":\"Minimal cyan flight HUD reticle floating on an empty transparent canvas.\",\"aspect\":\"1:1\"}",
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .png_b64 = clear_b64,
            .complete_queue = &writer_queue,
        };
        defer mb.deinit();

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-120-sq",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);
        try ctx.tracker.recordFull(gpa, .{
            .n = 1,
            .prompt = "night city",
            .seed = 1,
            .width = 1024,
            .height = 1024,
            .is_final = true,
        });
        ctx.tracker.beginRequest();

        var g = try v1.execute(gpa, &ctx, "generate_image", "{\"brief\":\"flight HUD overlay\",\"model\":\"qwen-image-2.1-turbo\",\"rgba\":true,\"tier\":\"full\",\"seed\":5}");
        defer g.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), g.exit_code);
        try testing.expect(std.mem.find(u8, mb.last_image_body.?, "\"width\":1024,\"height\":1024") != null);
        try testing.expect(std.mem.find(u8, g.output, "1024x1024") != null);
        try testing.expect(std.mem.find(u8, g.output, "matched session picture size 1024x1024") != null);
    }

    // 2. Non-square 1280x720 session + brief + writer returning `"aspect":"1:1"` -> MUST send 1280x720!
    //    Also verify when backend returns a different drawn size (e.g. 960x544), the note updates to match!
    {
        const writer_queue = [_][]const u8{
            "{\"prompt\":\"Minimal cyan flight HUD reticle floating on an empty transparent canvas.\",\"aspect\":\"1:1\"}",
            "{\"prompt\":\"Second cyan flight HUD reticle floating on an empty transparent canvas.\",\"aspect\":\"16:9\"}",
        };
        const resp_ok = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":1280,\"height\":720,\"seed\":6,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":6}}]}}", .{clear_b64});
        defer gpa.free(resp_ok);
        const resp_changed = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":960,\"height\":544,\"seed\":7,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":7}}]}}", .{clear_b64});
        defer gpa.free(resp_changed);
        const img_queue = [_]?[]const u8{ resp_ok, resp_changed };

        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_queue = &writer_queue,
            .image_raw_queue = &img_queue,
        };
        defer mb.deinit();

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-120-rect",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);
        try ctx.tracker.recordFull(gpa, .{
            .n = 1,
            .prompt = "widescreen city",
            .seed = 1,
            .width = 1280,
            .height = 720,
            .is_final = true,
        });
        ctx.tracker.beginRequest();

        var g1 = try v1.execute(gpa, &ctx, "generate_image", "{\"brief\":\"flight HUD overlay\",\"model\":\"qwen-image-2.1-turbo\",\"rgba\":true,\"seed\":6}");
        defer g1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), g1.exit_code);
        try testing.expect(std.mem.find(u8, mb.last_image_body.?, "\"width\":1280,\"height\":720") != null);
        try testing.expect(std.mem.find(u8, g1.output, "matched session picture size 1280x720") != null);

        var g2 = try v1.execute(gpa, &ctx, "generate_image", "{\"brief\":\"flight HUD v2\",\"model\":\"qwen-image-2.1-turbo\",\"rgba\":true,\"seed\":7}");
        defer g2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), g2.exit_code);
        try testing.expect(std.mem.find(u8, g2.output, "960x544") != null);
        try testing.expect(std.mem.find(u8, g2.output, "targeted 1280x720, drawn at 960x544") != null);
    }

    // 3. `compose_layers`: layer twice as large (32x32 onto 16x16 at scale 1.0) -> allowed, with overflow remark & scale 0.5;
    //    layer that fits (16x16 at scale 1.0, or 32x32 at scale 0.5) -> NO overflow remark!
    {
        const bg_16 = try makeSolidRgbPng(gpa, 16, 16, 10, 20, 40);
        defer gpa.free(bg_16);
        const clear_32 = try makeRgbaPng(gpa, 32, 32, 28, 255);
        defer gpa.free(clear_32);

        var mb: mock_mod.MockBackend = .{ .gpa = gpa };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-120-comp", "iters/iter_01.png", bg_16);
        try mb.backend().putArtifact(gpa, "s-120-comp", "iters/iter_02.png", clear_32);
        try mb.backend().putArtifact(gpa, "s-120-comp", "iters/iter_03.png", clear_16);

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-120-comp",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var c_over = try v2.execute(gpa, &ctx, "compose_layers", "{\"background\":\"1\",\"layers\":[{\"source\":\"2\",\"x\":0,\"y\":0,\"scale\":1.0}]}");
        defer c_over.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), c_over.exit_code);
        try testing.expect(std.mem.find(u8, c_over.output, "layer 2 is 32x32, 75% falls outside the 16x16 background; scale 0.5 fits") != null);

        var c_fit_scaled = try v2.execute(gpa, &ctx, "compose_layers", "{\"background\":\"1\",\"layers\":[{\"source\":\"2\",\"x\":0,\"y\":0,\"scale\":0.5}]}");
        defer c_fit_scaled.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), c_fit_scaled.exit_code);
        try testing.expect(std.mem.find(u8, c_fit_scaled.output, "falls outside") == null);

        var c_fit_exact = try v2.execute(gpa, &ctx, "compose_layers", "{\"background\":\"1\",\"layers\":[{\"source\":\"3\",\"x\":0,\"y\":0,\"scale\":1.0}]}");
        defer c_fit_exact.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), c_fit_exact.exit_code);
        try testing.expect(std.mem.find(u8, c_fit_exact.output, "falls outside") == null);
    }
}

test "#121: cut audit after c1 of 4 is not accepted, retries only missing items, excludes left defects, and does not count for stop rule" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    const img_png = try makeSolidRgbPng(gpa, 16, 16, 30, 50, 70);
    defer gpa.free(img_png);

    const four_items = [_]dstore.ChecklistItem{
        .{ .id = "c1", .text = "Night city remains visible" },
        .{ .id = "c2", .text = "HUD reticle centered" },
        .{ .id = "c3", .text = "Speed readout legible" },
        .{ .id = "c4", .text = "No dark opaque panel" },
    };

    // 1. Cut after c1 out of 4, retry also cut -> NOT accepted, names c2, c3, c4, NOT kept, NOT counted in stop rule, max_tokens=4096.
    {
        const replies = [_]mock_mod.MockCompleteReply{
            .{
                .content = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"city ok\",\"bbox\":null},{\"id\":\"c2\",\"pass\":",
                .completion_tokens = 4096,
                .finish_reason = "length",
            },
            .{
                .content = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c2\",\"pass\":",
                .completion_tokens = 4096,
                .finish_reason = "length",
            },
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_meta_queue = &replies,
        };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-121-cut", "iters/iter_01.png", img_png);
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-121-cut", .{ .n = 1, .status = "candidate" });
        try dstore.savePlan(gpa, mb.backend(), "s-121-cut", .{
            .request = "flight hud",
            .checklist = &four_items,
            .limits = .{ .drafts = 1, .check = true, .rounds = 2 },
            .user_limits = .{ .drafts = 1, .check = true, .rounds = 2 },
        });

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-121-cut",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var res = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"flight hud\"}");
        defer res.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), res.exit_code);
        try testing.expectEqual(@as(u32, 2), mb.complete_calls);
        try testing.expectEqual(@as(?u32, 4096), mb.last_complete_max_tokens);
        // Retry prompt asked ONLY for missing c2..c4 (NOT c1):
        try testing.expect(std.mem.find(u8, mb.last_complete_prompt.?, "- [c1]") == null);
        try testing.expect(std.mem.find(u8, mb.last_complete_prompt.?, "- [c2]") != null);
        try testing.expect(std.mem.find(u8, mb.last_complete_prompt.?, "- [c3]") != null);
        try testing.expect(std.mem.find(u8, mb.last_complete_prompt.?, "- [c4]") != null);

        // Output is NOT accepted, lists c2, c3, c4 as unjudged (neither passed nor failed), and says so plainly:
        try testing.expect(std.mem.find(u8, res.output, "\"accepted\":false") != null);
        try testing.expect(std.mem.find(u8, res.output, "\"failed_ids\":[]") != null);
        try testing.expect(std.mem.find(u8, res.output, "\"unjudged_ids\":[\"c2\",\"c3\",\"c4\"]") != null);
        try testing.expect(std.mem.find(u8, res.output, "c2, c3, c4 were not judged") != null);

        // Version MUST NOT be marked kept, and stop rule / audit rounds MUST NOT advance:
        var ver = (try dstore.loadVersionRecord(gpa, mb.backend(), "s-121-cut", 1)).?;
        defer ver.deinit();
        try testing.expectEqualStrings("candidate", ver.record.status);
        try testing.expectEqual(@as(u32, 0), ctx.tracker.audit_rounds);
        try testing.expectEqual(@as(u32, 0), ctx.tracker.stale_reject_streak);
    }

    // 2. Cut after c1, then retry completes c2..c4 (all pass) -> merged & accepted!
    {
        const replies = [_]mock_mod.MockCompleteReply{
            .{
                .content = "{\"accepted\":false,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c2\"",
                .completion_tokens = 4096,
                .finish_reason = "length",
            },
            .{
                .content = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c2\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c3\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c4\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"all pass\",\"recommended_op\":\"accept\"}",
                .completion_tokens = 120,
                .finish_reason = "stop",
            },
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_meta_queue = &replies,
        };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-121-merge", "iters/iter_01.png", img_png);
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-121-merge", .{ .n = 1, .status = "candidate" });
        try dstore.savePlan(gpa, mb.backend(), "s-121-merge", .{ .request = "flight hud", .checklist = &four_items });

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-121-merge",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var res = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"flight hud\"}");
        defer res.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), res.exit_code);
        try testing.expectEqual(@as(u32, 2), mb.complete_calls);
        try testing.expect(std.mem.find(u8, res.output, "\"accepted\":true") != null);
        try testing.expect(std.mem.find(u8, res.output, "unjudged_ids") == null);
        var ver = (try dstore.loadVersionRecord(gpa, mb.backend(), "s-121-merge", 1)).?;
        defer ver.deinit();
        try testing.expectEqualStrings("kept", ver.record.status);
    }

    // 3. Complete answer with 4 passes -> accepted in 1 call; AND left defect c4 is never required or asked for.
    {
        const replies = [_]mock_mod.MockCompleteReply{
            .{
                .content = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c2\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c3\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c4\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"all 4 ok\",\"recommended_op\":\"accept\"}",
                .completion_tokens = 150,
                .finish_reason = "stop",
            },
            .{
                .content = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c2\",\"pass\":true,\"note\":\"ok\",\"bbox\":null},{\"id\":\"c3\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"3 active ok\",\"recommended_op\":\"accept\"}",
                .completion_tokens = 110,
                .finish_reason = "stop",
            },
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_meta_queue = &replies,
        };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-121-ok", "iters/iter_01.png", img_png);
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-121-ok", .{ .n = 1, .status = "candidate" });
        try dstore.savePlan(gpa, mb.backend(), "s-121-ok", .{ .request = "flight hud", .checklist = &four_items });

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-121-ok",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var r_all = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"flight hud\"}");
        defer r_all.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), mb.complete_calls);
        try testing.expect(std.mem.find(u8, r_all.output, "\"accepted\":true") != null);

        // User chooses to leave c4 -> auditing with only c1..c3 accepts in 1 call and never asks for c4!
        try dstore.addLeftDefect(gpa, mb.backend(), "s-121-ok", "c4");
        var r_left = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"flight hud\"}");
        defer r_left.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), mb.complete_calls);
        try testing.expect(std.mem.find(u8, mb.last_complete_prompt.?, "- [c4]") == null);
        try testing.expect(std.mem.find(u8, r_left.output, "\"accepted\":true") != null);
        try testing.expect(std.mem.find(u8, r_left.output, "unjudged_ids") == null);
    }

    // 4. Pairwise comparison cut after c1 -> retries for missing c2..c4; when still cut, not accepted, names c2, c3, c4, does not drop loser or advance stop rule.
    {
        const replies = [_]mock_mod.MockCompleteReply{
            .{
                .content = "{\"winner\":\"A\",\"reason\":\"partial\",\"a\":{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"ok\",\"recommended_op\":\"accept\"},\"b\":{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":",
                .completion_tokens = 4096,
                .finish_reason = "length",
            },
            .{
                .content = "{\"winner\":\"A\",\"reason\":\"still cut\",\"a\":{\"verdicts\":[{\"id\":\"c2\"",
                .completion_tokens = 4096,
                .finish_reason = "length",
            },
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_meta_queue = &replies,
        };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-121-pw", "iters/iter_01.png", img_png);
        try mb.backend().putArtifact(gpa, "s-121-pw", "iters/iter_02.png", img_png);
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-121-pw", .{ .n = 1, .status = "candidate" });
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-121-pw", .{ .n = 2, .status = "candidate" });
        try dstore.savePlan(gpa, mb.backend(), "s-121-pw", .{ .request = "flight hud", .checklist = &four_items });

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-121-pw",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var r_pw = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"compare_with\":\"2\",\"request\":\"flight hud\"}");
        defer r_pw.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), r_pw.exit_code);
        try testing.expectEqual(@as(u32, 2), mb.complete_calls);
        try testing.expect(std.mem.find(u8, r_pw.output, "\"accepted\":false") != null);
        try testing.expect(std.mem.find(u8, r_pw.output, "c2, c3, c4") != null);
        try testing.expect(std.mem.find(u8, r_pw.output, "were not judged") != null);
        try testing.expectEqual(@as(u32, 0), ctx.tracker.audit_rounds);
        // Neither candidate was kept or dropped on an incomplete pairwise audit:
        var v1_rec = (try dstore.loadVersionRecord(gpa, mb.backend(), "s-121-pw", 1)).?;
        defer v1_rec.deinit();
        var v2_rec = (try dstore.loadVersionRecord(gpa, mb.backend(), "s-121-pw", 2)).?;
        defer v2_rec.deinit();
        try testing.expectEqualStrings("candidate", v1_rec.record.status);
        try testing.expectEqualStrings("candidate", v2_rec.record.status);
    }
}
