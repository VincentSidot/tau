//! Deterministic unit tests for `#122.4` (stable Imagine system prompt prefix) and `#123`
//! (smaller pictures sent to the blind auditor — 768 default / 1024 for text or fine detail —
//! bare transparent layer refusal without spending an audit round, and 600-token thinking
//! budget sent with prompt writer requests).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const dstore = @import("director_store.zig");
const pwriter = @import("prompt_writer.zig");
const v1 = @import("tools_v1.zig");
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

fn makeCaps(gpa: Allocator) !dc.CapabilitiesInfo {
    return dc.parseCapabilities(gpa,
        \\{"llm":{"model":"nemochonk","vision":true},"vision":{"vqa_score":false},
        \\"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_denoise":true,"default_steps":6},
        \\{"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_denoise":false,"default_steps":12}
        \\]}}
    );
}

test "#122.4: Imagine edit and generate prompts share the exact stable prefix at position 0 and place MODE at the end" {
    const gpa = testing.allocator;

    const p_edit = try art.buildSystemPrompt(gpa, "edit", null);
    defer gpa.free(p_edit);
    const p_gen = try art.buildSystemPrompt(gpa, "generate", "ideogram-4.6");
    defer gpa.free(p_gen);

    try testing.expect(std.mem.startsWith(u8, p_edit, art.stable_system_prefix));
    try testing.expect(std.mem.startsWith(u8, p_gen, art.stable_system_prefix));
    try testing.expect(art.stable_system_prefix.len * 4 > p_gen.len * 3);

    // Variable lines appear AFTER the stable prefix (never at line 2):
    const edit_mode_pos = std.mem.find(u8, p_edit, "MODE: EDIT").?;
    const gen_mode_pos = std.mem.find(u8, p_gen, "MODE: GENERATE").?;
    try testing.expect(edit_mode_pos >= art.stable_system_prefix.len);
    try testing.expect(gen_mode_pos >= art.stable_system_prefix.len);

    // System prompt also instructs never to audit a bare transparent layer before compose_layers (`#123.2`):
    try testing.expect(std.mem.find(u8, p_edit, "Never call `audit_image` on a bare transparent layer") != null);

    // `#125`: `buildImagineWarmBody` preserves caller fields (`cwd`, `model`, `private`, `reasoning_effort`)
    // and attaches `stable_system_prefix` + all 15 `client_tools`.
    const executor = @import("executor.zig");
    const merged = try executor.buildImagineWarmBody(
        gpa,
        "{\"cwd\":\"/tmp/work\",\"model\":\"nemochonk\",\"private\":true,\"reasoning_effort\":\"low\"}",
    );
    defer gpa.free(merged);
    try testing.expect(std.mem.find(u8, merged, "\"cwd\":\"/tmp/work\"") != null);
    try testing.expect(std.mem.find(u8, merged, "\"model\":\"nemochonk\"") != null);
    try testing.expect(std.mem.find(u8, merged, "\"private\":true") != null);
    try testing.expect(std.mem.find(u8, merged, "\"reasoning_effort\":\"low\"") != null);
    try testing.expect(std.mem.find(u8, merged, "\"generate_image\"") != null);
    try testing.expect(std.mem.find(u8, merged, "You are `tau-imagine`") != null);
}

test "#123: auditor shrinks pictures to 768 default / 1024 for text or fine details, refuses bare rgba layer without spending a round, and prompt writer sends thinking_budget_tokens=600" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    // 1. Auditor image size cap: 1200x1200 artifact -> shrunk to 768x768 for general checklist,
    //    and 1024x1024 when checklist inspects text or fine details (saved artifact stays 1200x1200!).
    {
        const big_png = try makeSolidRgbPng(gpa, 1200, 1200, 40, 80, 120);
        defer gpa.free(big_png);

        const replies = [_][]const u8{
            "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"mood ok\",\"bbox\":null}],\"summary\":\"ok\",\"recommended_op\":\"accept\"}",
            "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"text ok\",\"bbox\":null}],\"summary\":\"ok\",\"recommended_op\":\"accept\"}",
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_queue = &replies,
        };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-123-sz", "iters/iter_01.png", big_png);
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-123-sz", .{ .n = 1, .w = 1200, .h = 1200, .status = "candidate" });

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-123-sz",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        // General checklist -> 768x768 sent to auditor:
        const cl_general = [_]dstore.ChecklistItem{
            .{ .id = "c1", .text = "Moody cyberpunk night lighting with wet streets" },
        };
        try dstore.savePlan(gpa, mb.backend(), "s-123-sz", .{ .request = "cyberpunk night", .checklist = &cl_general });
        var a_gen = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"cyberpunk night\"}");
        defer a_gen.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a_gen.exit_code);
        try testing.expectEqual(@as(usize, 1), mb.last_complete_images.len);
        const sent_gen_bytes = try art.decodeBase64OrDataUri(gpa, mb.last_complete_images[0]);
        defer gpa.free(sent_gen_bytes);
        const gen_dims = art.png.readPngDimensions(sent_gen_bytes).?;
        try testing.expectEqual(@as(u32, 768), gen_dims.width);
        try testing.expectEqual(@as(u32, 768), gen_dims.height);

        // Text / fine-detail checklist -> 1024x1024 sent to auditor:
        const cl_text = [_]dstore.ChecklistItem{
            .{ .id = "c1", .text = "Neon sign clearly reads \"TOKYO\" with crisp letters" },
        };
        try dstore.savePlan(gpa, mb.backend(), "s-123-sz", .{ .request = "neon sign", .checklist = &cl_text });
        var a_txt = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"neon sign\"}");
        defer a_txt.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a_txt.exit_code);
        const sent_txt_bytes = try art.decodeBase64OrDataUri(gpa, mb.last_complete_images[0]);
        defer gpa.free(sent_txt_bytes);
        const txt_dims = art.png.readPngDimensions(sent_txt_bytes).?;
        try testing.expectEqual(@as(u32, 1024), txt_dims.width);
        try testing.expectEqual(@as(u32, 1024), txt_dims.height);

        // Artifact stored on disk stays untouched at native 1200x1200:
        const stored = try mb.backend().getArtifact(gpa, "s-123-sz", "iters/iter_01.png");
        defer gpa.free(stored);
        const stored_dims = art.png.readPngDimensions(stored).?;
        try testing.expectEqual(@as(u32, 1200), stored_dims.width);
    }

    // 2. Bare transparent layer (`rgba: true`, `op: "generate"`) -> refused immediately without
    //    calling VLM and without counting an audit round; composed iteration (`op: "compose"`) IS allowed!
    {
        const stub = try makeSolidRgbPng(gpa, 16, 16, 10, 20, 30);
        defer gpa.free(stub);
        var mb: mock_mod.MockBackend = .{ .gpa = gpa };
        defer mb.deinit();
        try mb.backend().putArtifact(gpa, "s-123-layer", "iters/iter_01.png", stub);
        try mb.backend().putArtifact(gpa, "s-123-layer", "iters/iter_02.png", stub);
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-123-layer", .{
            .n = 1,
            .op = "generate",
            .rgba = true,
            .status = "candidate",
        });
        try dstore.saveVersionRecord(gpa, mb.backend(), "s-123-layer", .{
            .n = 2,
            .op = "compose",
            .rgba = null,
            .status = "candidate",
        });

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-123-layer",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var r_bare = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"flight hud\"}");
        defer r_bare.deinit(gpa);
        try testing.expectEqual(@as(i32, 2), r_bare.exit_code);
        try testing.expect(std.mem.find(u8, r_bare.output, "compose it first") != null);
        try testing.expect(std.mem.find(u8, r_bare.output, "compose_layers") != null);
        try testing.expectEqual(@as(u32, 0), mb.complete_calls);
        try testing.expectEqual(@as(u32, 0), ctx.tracker.audit_rounds);

        var r_comp = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"2\",\"request\":\"flight hud\"}");
        defer r_comp.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), r_comp.exit_code);
        try testing.expectEqual(@as(u32, 1), mb.complete_calls);
        try testing.expectEqual(@as(u32, 1), ctx.tracker.audit_rounds);
    }

    // 3. Prompt writer sends `thinking_budget_tokens = 600` for both plain-text and json_bbox models.
    {
        const writer_replies = [_][]const u8{
            "{\"prompt\":\"Minimal cyan flight HUD reticle floating on an empty transparent canvas.\"}",
            "{\"prompt\":{\"high_level_description\":\"Retro poster\",\"style_description\":{\"aesthetics\":\"bold\",\"lighting\":\"flat\",\"medium\":\"screenprint\",\"art_style\":\"poster\",\"color_palette\":[\"#0A1A3A\",\"#F5F5F0\"]},\"compositional_deconstruction\":{\"background\":\"navy\",\"elements\":[{\"type\":\"text\",\"bbox\":[100,100,250,900],\"text\":\"MARS\",\"desc\":\"bold sans\"}]}}}",
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .complete_queue = &writer_replies,
        };
        defer mb.deinit();

        var cache: pwriter.PromptCache = .{};
        defer cache.deinit(gpa);

        var w_qwen = try pwriter.writePrompt(gpa, io, mb.backend(), &caps, null, &cache, .{
            .session_id = "s-123-pw",
            .brief = "cyan flight HUD reticle",
            .model_id = "qwen-image-2.1-turbo",
            .transparent = true,
        });
        defer w_qwen.deinit(gpa);
        try testing.expectEqual(@as(?u32, pwriter.writer_thinking_budget_tokens), mb.last_complete_thinking_budget);
        try testing.expectEqual(@as(?u32, 600), mb.last_complete_thinking_budget);

        var w_ideo = try pwriter.writePrompt(gpa, io, mb.backend(), &caps, null, &cache, .{
            .session_id = "s-123-pw",
            .brief = "retro poster reading \"MARS\"",
            .model_id = "ideogram-4.6",
        });
        defer w_ideo.deinit(gpa);
        try testing.expectEqual(@as(?u32, 600), mb.last_complete_thinking_budget);
    }
}
