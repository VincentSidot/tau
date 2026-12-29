//! Deterministic unit tests for `#112`:
//! - Unified Ideogram 4.6 draw & edit guides share one schema definition; edit guide includes
//!   full JSON format + concise edit rules; user guide overrides win while schema & lint apply.
//! - `json_bbox` prompt writer sends `json_schema` `response_format` and `max_tokens = 4096`.
//! - Cut/truncated reply, badly closed JSON, or wrong shape triggers 1 retry with ALL faults,
//!   never caches invalid output, returns a clear error if retry also fails, and caches valid
//!   normalized JSON on retry success.
//! - `lintAndNormalize` collects ALL faults in one pass (4+ distinct faults reported together),
//!   and director refusal of a bad direct `prompt` includes a short valid Ideogram JSON example.
//! - Previous Ideogram JSON is passed when editing an Ideogram iteration, and omitted for a photo.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const guides = @import("guides.zig");
const ideo_lint = @import("ideogram_lint.zig");
const pwriter = @import("prompt_writer.zig");
const v1 = @import("tools_v1.zig");

fn makeTinyPngAndB64(gpa: std.mem.Allocator) !struct { png: []u8, b64: []u8 } {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 100);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    errdefer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const b64 = try gpa.alloc(u8, enc_len);
    _ = std.base64.standard.Encoder.encode(b64, png_bytes);
    return .{ .png = png_bytes, .b64 = b64 };
}

fn makeIdeogramCaps(gpa: std.mem.Allocator) !dc.CapabilitiesInfo {
    return dc.parseCapabilities(gpa,
        \\{"llm":{"vision":true},"image":{"enabled":true,"default_model":"ideogram-4.6","models":[
        \\  {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","default_steps":12}
        \\]}}
    );
}

const valid_ideo_wrapper: []const u8 =
    \\{"prompt":{"high_level_description":"Cyberpunk rainy city street","style_description":{"aesthetics":"cinematic","lighting":"wet neon","photo":"35mm photo","medium":"photograph","color_palette":["#0b132b","#ff2a85"]},"compositional_deconstruction":{"background":"rainy street with original buildings intact","elements":[{"type":"obj","bbox":[100,100,850,900],"desc":"existing buildings covered in cyan neon signs","color_palette":["#0b132b","#00e5ff"]}]}},"aspect":"1:1"}
;

test "imagine #112: ideogram_lint reports 4 distinct faults in one pass and writer schema/example are valid" {
    const gpa = std.testing.allocator;

    // 1. writer_response_format_json parses as valid JSON with json_schema.
    var parsed_rf = try std.json.parseFromSlice(std.json.Value, gpa, ideo_lint.writer_response_format_json, .{});
    defer parsed_rf.deinit();
    try std.testing.expectEqualStrings("json_schema", parsed_rf.value.object.get("type").?.string);

    // 2. short_valid_example itself passes strict lint!
    var ex_res = try ideo_lint.lintAndNormalizeStrict(gpa, ideo_lint.short_valid_example);
    defer ex_res.deinit(gpa);
    try std.testing.expect(ex_res.valid);

    // 3. A single JSON with 4 distinct faults reports ALL 4 in one pass!
    const multi_fault =
        \\{"aspect_ratio":"1:1","style_description":"not an object","compositional_deconstruction":{"elements":[{"description":"bad key","bbox":[900,100,200,500]}]}}
    ;
    var r_mf = try ideo_lint.lintAndNormalize(gpa, multi_fault);
    defer r_mf.deinit(gpa);
    try std.testing.expect(!r_mf.valid);
    try std.testing.expect(std.mem.find(u8, r_mf.message, "aspect_ratio") != null);
    try std.testing.expect(std.mem.find(u8, r_mf.message, "'style_description' must be an object") != null);
    try std.testing.expect(std.mem.find(u8, r_mf.message, "unknown key 'description'") != null);
    try std.testing.expect(std.mem.find(u8, r_mf.message, "missing 'type'") != null);
    try std.testing.expect(std.mem.find(u8, r_mf.message, "y0 < y1") != null);
}

test "imagine #112: cut reply, badly closed JSON, and wrong shape trigger 1 all-faults retry, never cache bad output, and error clearly on double failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var caps = try makeIdeogramCaps(gpa);
    defer caps.deinit(gpa);

    // Case A: Cut/truncated reply on attempt 1 -> retry succeeds -> cached and normalized!
    {
        const replies = [_][]const u8{
            "{\"prompt\":{\"high_level_description\":\"truncated mid-string",
            valid_ideo_wrapper,
        };
        var mock: v1.MockBackend = .{ .gpa = gpa, .complete_queue = &replies };
        defer mock.deinit();
        var cache: pwriter.PromptCache = .{};
        defer cache.deinit(gpa);

        var w = try pwriter.writePrompt(gpa, io, mock.backend(), &caps, null, &cache, .{
            .brief = "make the city more cyberpunk",
            .model_id = "ideogram-4.6",
            .is_edit = true,
        });
        defer w.deinit(gpa);

        try std.testing.expect(w.failure_reason == null);
        try std.testing.expectEqual(@as(u32, 2), mock.complete_calls);
        try std.testing.expectEqual(@as(?u32, 4096), mock.last_complete_max_tokens);
        try std.testing.expect(mock.last_complete_response_format != null);
        try std.testing.expect(std.mem.find(u8, mock.last_complete_response_format.?, "\"json_schema\"") != null);
        try std.testing.expect(std.mem.find(u8, mock.last_complete_prompt.?, "RETRY REQUIRED") != null);
        try std.testing.expect(std.mem.find(u8, w.prompt, "\"#0B132B\"") != null);
        try std.testing.expectEqual(@as(usize, 1), cache.entries.items.len);

        // Second identical call hits cache (0 new calls).
        var w_hit = try pwriter.writePrompt(gpa, io, mock.backend(), &caps, null, &cache, .{
            .brief = "make the city more cyberpunk",
            .model_id = "ideogram-4.6",
            .is_edit = true,
        });
        defer w_hit.deinit(gpa);
        try std.testing.expect(w_hit.used_cache);
        try std.testing.expectEqual(@as(u32, 2), mock.complete_calls);
    }

    // Case B: Badly closed JSON on attempt 1 AND wrong shape on attempt 2 -> 1 retry, NOTHING cached, explicit failure_reason!
    {
        const replies = [_][]const u8{
            "{\"prompt\":{\"high_level_description\":\"unclosed\"}",
            "{\"prompt\":{\"aspect_ratio\":\"1:1\",\"style_description\":\"bad\",\"compositional_deconstruction\":{\"elements\":[{\"description\":\"x\"}]}}}",
        };
        var mock: v1.MockBackend = .{ .gpa = gpa, .complete_queue = &replies };
        defer mock.deinit();
        var cache: pwriter.PromptCache = .{};
        defer cache.deinit(gpa);

        var w = try pwriter.writePrompt(gpa, io, mock.backend(), &caps, null, &cache, .{
            .brief = "make the city more cyberpunk",
            .model_id = "ideogram-4.6",
            .is_edit = true,
        });
        defer w.deinit(gpa);

        try std.testing.expectEqual(@as(u32, 2), mock.complete_calls);
        try std.testing.expect(w.failure_reason != null);
        try std.testing.expectEqual(@as(usize, 0), w.prompt.len);
        try std.testing.expectEqual(@as(usize, 0), cache.entries.items.len);
        try std.testing.expect(std.mem.find(u8, w.failure_reason.?, "aspect_ratio") != null);
        try std.testing.expect(std.mem.find(u8, w.failure_reason.?, "'style_description' must be an object") != null);
    }

    // Case C: Wrong shape with multiple faults on attempt 1 -> retry prompt lists ALL faults -> retry succeeds!
    {
        const replies = [_][]const u8{
            "{\"prompt\":{\"aspect_ratio\":\"16:9\",\"style_description\":\"oops\",\"compositional_deconstruction\":{\"elements\":[{\"element\":\"tower\",\"bbox\":[800,100,200,500]}]}}}",
            valid_ideo_wrapper,
        };
        var mock: v1.MockBackend = .{ .gpa = gpa, .complete_queue = &replies };
        defer mock.deinit();
        var cache: pwriter.PromptCache = .{};
        defer cache.deinit(gpa);

        var w = try pwriter.writePrompt(gpa, io, mock.backend(), &caps, null, &cache, .{
            .brief = "cyberpunk tower",
            .model_id = "ideogram-4.6",
        });
        defer w.deinit(gpa);

        try std.testing.expect(w.failure_reason == null);
        try std.testing.expectEqual(@as(u32, 2), mock.complete_calls);
        const retry_prompt = mock.last_complete_prompt.?;
        try std.testing.expect(std.mem.find(u8, retry_prompt, "aspect_ratio") != null);
        try std.testing.expect(std.mem.find(u8, retry_prompt, "'style_description' must be an object") != null);
        try std.testing.expect(std.mem.find(u8, retry_prompt, "unknown key 'element'") != null);
        try std.testing.expect(std.mem.find(u8, retry_prompt, "missing 'type'") != null);
    }
}

test "imagine #112: edit guide has full schema, photo vs prior JSON handling, user override wins with schema/lint, and director refusal has example" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const img = try makeTinyPngAndB64(gpa);
    defer gpa.free(img.png);
    defer gpa.free(img.b64);

    var caps = try makeIdeogramCaps(gpa);
    defer caps.deinit(gpa);

    // 1. Built-in edit guide includes full JSON schema (compositional_deconstruction, elements, background, style_description, obj/text) + edit rules.
    var g_edit = try guides.resolveGuideForModel(gpa, io, null, &caps, "ideogram-4.6", true);
    defer g_edit.deinit();
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "compositional_deconstruction") != null);
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "\"elements\"") != null);
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "\"background\"") != null);
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "style_description") != null);
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "at most 8 elements") != null);

    // 2. User override in custom guides_dir wins as system prompt, while json_schema, 4096 tokens, and lint STILL apply!
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);
    try guides.putUserGuide(gpa, io, gdir, "ideogram-4.6.edit",
        \\---
        \\family: Ideogram-4.6
        \\version: 9.9.9
        \\checked: 2026-12-29
        \\---
        \\CUSTOM USER IDEOGRAM EDIT GUIDE
    );

    const replies_ovr = [_][]const u8{
        "{\"prompt\":\"plain prose should be rejected even with custom guide\"}",
        valid_ideo_wrapper,
    };
    var mock_ovr: v1.MockBackend = .{ .gpa = gpa, .png_b64 = img.b64, .complete_queue = &replies_ovr };
    defer mock_ovr.deinit();
    try mock_ovr.backend().putArtifact(gpa, "s-ovr", "base.png", img.png);

    var ctx_ovr: v1.ToolContext = .{
        .io = io,
        .session_id = "s-ovr",
        .taste_dir = "/tmp",
        .guides_dir = gdir,
        .caps = &caps,
        .backend = mock_ovr.backend(),
    };
    defer ctx_ovr.deinit(gpa);

    var r_photo_edit = try v1.execute(gpa, &ctx_ovr, "edit_image",
        \\{"sources":["0"],"model":"ideogram-4.6","brief":"make the city more cyberpunk"}
    );
    defer r_photo_edit.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_photo_edit.exit_code);
    try std.testing.expectEqual(@as(u32, 2), mock_ovr.complete_calls);
    try std.testing.expectEqualStrings("CUSTOM USER IDEOGRAM EDIT GUIDE", mock_ovr.last_complete_system.?);
    try std.testing.expectEqual(@as(?u32, 4096), mock_ovr.last_complete_max_tokens);
    try std.testing.expect(mock_ovr.last_complete_response_format != null);
    // Source "0" is a photo (no prior JSON) -> writer told to inspect attached photo, no prior JSON block.
    try std.testing.expect(std.mem.find(u8, mock_ovr.last_complete_prompt.?, "no previous Ideogram JSON") != null);
    try std.testing.expect(std.mem.find(u8, mock_ovr.last_complete_prompt.?, "Previous Ideogram JSON") == null);

    // 3. Editing an iteration drawn by Ideogram (iter 1) passes its previous Ideogram JSON to the writer!
    mock_ovr.complete_reply = valid_ideo_wrapper;
    var r_iter_edit = try v1.execute(gpa, &ctx_ovr, "edit_image",
        \\{"sources":["1"],"model":"ideogram-4.6","brief":"add light rain"}
    );
    defer r_iter_edit.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_iter_edit.exit_code);
    try std.testing.expect(std.mem.find(u8, mock_ovr.last_complete_prompt.?, "Previous Ideogram JSON of the source image") != null);
    try std.testing.expect(std.mem.find(u8, mock_ovr.last_complete_prompt.?, "Cyberpunk rainy city street") != null);

    // 4. When writer fails twice inside edit_image, tool returns clear error with 0 GPU image calls (never sends raw brief!).
    const bad_both = [_][]const u8{ "{broken", "{still broken" };
    var mock_fail: v1.MockBackend = .{ .gpa = gpa, .png_b64 = img.b64, .complete_queue = &bad_both };
    defer mock_fail.deinit();
    try mock_fail.backend().putArtifact(gpa, "s-fail", "base.png", img.png);
    var ctx_fail: v1.ToolContext = .{
        .io = io,
        .session_id = "s-fail",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock_fail.backend(),
    };
    defer ctx_fail.deinit(gpa);
    var r_fail = try v1.execute(gpa, &ctx_fail, "edit_image",
        \\{"sources":["0"],"model":"ideogram-4.6","brief":"make it cyberpunk"}
    );
    defer r_fail.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_fail.exit_code);
    try std.testing.expectEqual(@as(u32, 0), mock_fail.image_calls);
    try std.testing.expect(std.mem.find(u8, r_fail.output, "prompt writer could not produce a valid") != null);

    // 5. Director refusal of a malformed direct `prompt` reports all faults AND ends with a short valid example!
    var r_dir_bad = try v1.execute(gpa, &ctx_fail, "generate_image",
        \\{"model":"ideogram-4.6","prompt":"{\"aspect_ratio\":\"1:1\",\"style_description\":\"bad\",\"compositional_deconstruction\":{\"elements\":[{\"description\":\"x\"}]}}"}
    );
    defer r_dir_bad.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_dir_bad.exit_code);
    try std.testing.expectEqual(@as(u32, 0), mock_fail.image_calls);
    try std.testing.expect(std.mem.find(u8, r_dir_bad.output, "aspect_ratio") != null);
    try std.testing.expect(std.mem.find(u8, r_dir_bad.output, "Valid example: ") != null);
    try std.testing.expect(std.mem.find(u8, r_dir_bad.output, "compositional_deconstruction") != null);
}
