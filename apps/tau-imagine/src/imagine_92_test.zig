//! End-to-end tests for `#92`: image LoRA `steps` and `guidance` ranges
//! combined, validated, clamped, applied to drafts/retouches/final, chosen by user,
//! restored when LoRA is removed mid-thread, and recorded in `plan.json` & sidecars.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const iprefs = @import("image_prefs.zig");
const lr = @import("lora_ranges.zig");
const dstore = @import("director_store.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");
const plan_helpers = @import("tools_director_plan.zig");

const caps_fixture: []const u8 =
    \\{
    \\  "image": {
    \\    "enabled": true,
    \\    "loras_configured": true,
    \\    "default_model": "qwen-image-2.1",
    \\    "models": [
    \\      {
    \\        "id": "qwen-image-2.1",
    \\        "family": "Qwen-Image-2.1",
    \\        "prompt_format": "natural_text",
    \\        "supports_rgba": true,
    \\        "supports_lora": true,
    \\        "default_steps": 20,
    \\        "steps": {"min": 1, "max": 50, "default": 20},
    \\        "guidance": {"min": 0.0, "max": 12.0, "default": 4.0}
    \\      }
    \\    ],
    \\    "loras": [
    \\      {
    \\        "id": "qwen21/turbo",
    \\        "title": "Turbo 4-8",
    \\        "models": ["qwen-image-2.1"],
    \\        "offered": true,
    \\        "steps": {"min": 4, "max": 8, "usual": 4},
    \\        "guidance": {"min": 0, "max": 1, "usual": 0}
    \\      },
    \\      {
    \\        "id": "qwen21/mid_steps",
    \\        "title": "Mid 6-12",
    \\        "models": ["qwen-image-2.1"],
    \\        "offered": true,
    \\        "steps": {"min": 6, "max": 12},
    \\        "guidance": {"min": 0.5, "max": 2.5, "usual": 1.0}
    \\      },
    \\      {
    \\        "id": "qwen21/detail_slow",
    \\        "title": "Detail Slow",
    \\        "models": ["qwen-image-2.1"],
    \\        "offered": true,
    \\        "steps": {"min": 20, "max": 30, "usual": 24},
    \\        "guidance": {"min": 3.0, "max": 6.0, "usual": 4.0}
    \\      },
    \\      {
    \\        "id": "qwen21/plain_style",
    \\        "title": "Plain Style",
    \\        "models": ["qwen-image-2.1"],
    \\        "offered": true
    \\      }
    \\    ]
    \\  }
    \\}
;

fn makeTinyPngB64(gpa: std.mem.Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 140);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
    _ = std.base64.standard.Encoder.encode(enc, png_bytes);
    return enc;
}

test "#92: combine 1 LoRA, 2 overlapping, 2 conflicting (400 conflict JSON), 1 unconstrained beside 1 constrained" {
    const gpa = std.testing.allocator;
    var caps = try dc.parseCapabilities(gpa, caps_fixture);
    defer caps.deinit(gpa);

    // 1. One LoRA with a range.
    const one = [_]iprefs.LoraRef{.{ .id = "qwen21/turbo" }};
    var c1 = try lr.combineLoraRanges(gpa, &caps, &one);
    defer c1.deinit(gpa);
    try std.testing.expect(c1 == .ok);
    try std.testing.expectEqual(@as(u32, 4), c1.ok.steps.?.min);
    try std.testing.expectEqual(@as(u32, 8), c1.ok.steps.?.max);
    try std.testing.expectEqual(@as(?u32, 4), c1.ok.steps.?.usual);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), c1.ok.guidance.?.min, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), c1.ok.guidance.?.max, 1e-4);

    // 2. Two overlapping LoRAs: [4..8] ∩ [6..12] = [6..8]; guidance [0..1] ∩ [0.5..2.5] = [0.5..1].
    const ov = [_]iprefs.LoraRef{ .{ .id = "qwen21/turbo" }, .{ .id = "qwen21/mid_steps" } };
    var c2 = try lr.combineLoraRanges(gpa, &caps, &ov);
    defer c2.deinit(gpa);
    try std.testing.expect(c2 == .ok);
    try std.testing.expectEqual(@as(u32, 6), c2.ok.steps.?.min);
    try std.testing.expectEqual(@as(u32, 8), c2.ok.steps.?.max);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), c2.ok.guidance.?.min, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), c2.ok.guidance.?.max, 1e-4);

    // 3. Two conflicting LoRAs: [4..8] ∩ [20..30] = empty -> 400 with conflict JSON + both names & ranges!
    const bad = [_]iprefs.LoraRef{ .{ .id = "qwen21/turbo" }, .{ .id = "qwen21/detail_slow" } };
    var fail = (try iprefs.validateImagePrefsDetailed(gpa, &caps, .{ .loras = &bad })).?;
    defer fail.deinit(gpa);
    try std.testing.expectEqualStrings("steps", fail.conflict_on.?);
    try std.testing.expectEqualStrings("qwen21/turbo", fail.conflict_loras.?[0]);
    try std.testing.expectEqualStrings("qwen21/detail_slow", fail.conflict_loras.?[1]);
    try std.testing.expect(std.mem.find(u8, fail.message, "Turbo 4-8") != null);
    try std.testing.expect(std.mem.find(u8, fail.message, "Detail Slow") != null);
    try std.testing.expect(std.mem.find(u8, fail.message, "4..8") != null);
    try std.testing.expect(std.mem.find(u8, fail.message, "20..30") != null);
    const err_json = try fail.toErrorJsonAlloc(gpa);
    defer gpa.free(err_json);
    try std.testing.expect(std.mem.find(u8, err_json, "\"conflict\":{\"on\":\"steps\",\"loras\":[\"qwen21/turbo\",\"qwen21/detail_slow\"]}") != null);

    // 4. One LoRA without needs beside one with needs -> unconstrained constrains nothing!
    const mixed = [_]iprefs.LoraRef{ .{ .id = "qwen21/plain_style" }, .{ .id = "qwen21/turbo" } };
    var c4 = try lr.combineLoraRanges(gpa, &caps, &mixed);
    defer c4.deinit(gpa);
    try std.testing.expect(c4 == .ok);
    try std.testing.expectEqual(@as(u32, 4), c4.ok.steps.?.min);
    try std.testing.expectEqual(@as(u32, 8), c4.ok.steps.?.max);

    // 5. User `image.steps` / `image.guidance` validation against active LoRA range.
    const ok_user = try iprefs.validateImagePrefsDetailed(gpa, &caps, .{ .loras = &one, .steps = 6, .guidance = 0.5 });
    try std.testing.expect(ok_user == null);

    var bad_u_steps = (try iprefs.validateImagePrefsDetailed(gpa, &caps, .{ .loras = &one, .steps = 20 })).?;
    defer bad_u_steps.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, bad_u_steps.message, "4..8") != null);

    var bad_u_guid = (try iprefs.validateImagePrefsDetailed(gpa, &caps, .{ .loras = &one, .guidance = 5.0 })).?;
    defer bad_u_guid.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, bad_u_guid.message, "0..1") != null);

    // 6. Director directive: emits ONE short range line ONLY when a range is active!
    const dir_with = try iprefs.formatImageDirective(gpa, .{ .loras = &one }, &caps);
    defer gpa.free(dir_with);
    try std.testing.expect(std.mem.find(u8, dir_with, "[LORA RANGE: steps=4..8 (usual 4) guidance=0..1 (usual 0)]") != null);

    const plain_only = [_]iprefs.LoraRef{.{ .id = "qwen21/plain_style" }};
    const dir_without = try iprefs.formatImageDirective(gpa, .{ .loras = &plain_only }, &caps);
    defer gpa.free(dir_without);
    try std.testing.expect(std.mem.find(u8, dir_without, "LORA RANGE") == null);
}

test "#92: director asks 20 steps with 4..8 LoRA -> draws 8 and says so; quality/retouch/final; removing LoRA restores model steps; plan & sidecar carry steps+guidance" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);
    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa, caps_fixture);
    defer caps.deinit(gpa);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-92", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // 1. Activate turbo LoRA (steps 4..8 usual 4, guidance 0..1 usual 0).
    const turbo = [_]iprefs.LoraRef{.{ .id = "qwen21/turbo" }};
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-92", &ctx.tracker, .{ .loras = &turbo }, "cat portrait", &caps);

    // Plan (`image_plan`) immediately carries resolved steps=4, guidance=0, reason="lora"!
    var plan1 = (try dstore.loadPlan(gpa, mock.backend(), "s-92")).?;
    defer plan1.deinit();
    try std.testing.expectEqual(@as(?u32, 4), plan1.record.steps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), plan1.record.guidance.?, 1e-4);
    try std.testing.expectEqualStrings("lora", plan1.record.steps_reason.?);

    // 2. Director asks for 20 steps -> 8 are drawn, and tool output explicitly says so!
    var r_clamp = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"fluffy cat\",\"steps\":20}");
    defer r_clamp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_clamp.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":8") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"guidance\":0") != null);
    try std.testing.expect(std.mem.find(u8, r_clamp.output, "steps adjusted from 20 to 8") != null);

    // Sidecar `iters/iter_01.json` carries steps=8 and guidance=0!
    const v1_raw = try mock.backend().getArtifact(gpa, "s-92", "iters/iter_01.json");
    defer gpa.free(v1_raw);
    const v1_p = try std.json.parseFromSlice(dstore.VersionRecord, gpa, v1_raw, .{ .ignore_unknown_fields = true });
    defer v1_p.deinit();
    try std.testing.expectEqual(@as(?u32, 8), v1_p.value.steps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), v1_p.value.guidance.?, 1e-4);

    // 3. Nothing asked by director -> draws usual (4 steps, 0 guidance)!
    var r_usual = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"sunny cat\"}");
    defer r_usual.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_usual.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":4") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"guidance\":0") != null);

    // 4. `quality="quality"` keeps its meaning within the LoRA range -> 8 steps!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-92", &ctx.tracker, .{ .loras = &turbo, .quality = "quality" }, "cat", &caps);
    var r_qual = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"detailed cat\"}");
    defer r_qual.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":8") != null);

    // 5. Retouch (`refine_image`) and final promotion ALSO apply the LoRA range!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-92", &ctx.tracker, .{ .loras = &turbo }, "cat", &caps);
    var r_ref = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":4") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"guidance\":0") != null);

    const src1 = try mock.backend().getArtifact(gpa, "s-92", "iters/iter_01.png");
    defer gpa.free(src1);
    const prom = try plan_helpers.promoteDraftToTargetSize(gpa, &ctx, "1", src1, null, "qwen-image-2.1", "1:1", 1328, 1328, "accepted", null);
    try std.testing.expect(prom == .promoted);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":4") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"guidance\":0") != null);

    // 6. Remove LoRA mid-thread (`loras: null`) -> model's normal steps (20) & guidance (4) come back!
    var clear_val = try std.json.parseFromSlice(std.json.Value, gpa, "{\"loras\":null}", .{});
    defer clear_val.deinit();
    var merged_clear = try iprefs.mergeImagePrefsFromJson(gpa, ctx.tracker.imagePrefs(), clear_val.value);
    defer merged_clear.deinit();
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-92", &ctx.tracker, merged_clear.prefs, "no lora", &caps);

    var r_back = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"cat without lora\"}");
    defer r_back.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_back.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":20") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"guidance\":4") != null);

    var plan2 = (try dstore.loadPlan(gpa, mock.backend(), "s-92")).?;
    defer plan2.deinit();
    try std.testing.expectEqual(@as(?u32, 20), plan2.record.steps);
    try std.testing.expectEqualStrings("model", plan2.record.steps_reason.?);
}
