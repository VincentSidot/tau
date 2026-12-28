//! Unit tests for `#63` (all 7 points using exact live Neutrino `/v1/capabilities`
//! and `/v1/images/loras` fixtures) plus core `tools_v1` & `DirectorTracker` tests.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const director = @import("tools_director.zig");

/// Verbatim live Neutrino `/v1/capabilities` `image` section captured 2026-12-28.
const live_caps_fixture: []const u8 =
    \\{
    \\  "llm": {"model": "qwen4-35b-a3b", "vision": true},
    \\  "vision": {"vqa_score": true},
    \\  "image": {
    \\    "enabled": true,
    \\    "step_events": true,
    \\    "previews": true,
    \\    "region_edit": true,
    \\    "loras_configured": true,
    \\    "default_model": "qwen-image-2.1-turbo",
    \\    "loras": ["qwen21/NSFW Qwen by TheseAlpacas V2", "qwen21/grainscape_qwen21"],
    \\    "models": [
    \\      {
    \\        "id": "qwen-image-2.1-turbo",
    \\        "family": "Qwen-Image-2.1",
    \\        "modes": ["generate", "edit"],
    \\        "prompt_format": "natural_text",
    \\        "supports_rgba": true,
    \\        "supports_denoise": true,
    \\        "supports_lora": true,
    \\        "default_steps": 8,
    \\        "sizes": {
    \\          "multiple": 16,
    \\          "min_side": 256,
    \\          "max_side": 2752,
    \\          "max_pixels": 4300800,
    \\          "max_ratio": 6.0,
    \\          "default": {"w": 2048, "h": 2048},
    \\          "presets": [
    \\            {"aspect": "1:1", "w": 2048, "h": 2048, "tier": "full"},
    \\            {"aspect": "1:1", "w": 1024, "h": 1024, "tier": "draft"},
    \\            {"aspect": "3:2", "w": 2528, "h": 1696, "tier": "full"},
    \\            {"aspect": "3:2", "w": 1264, "h": 848, "tier": "draft"},
    \\            {"aspect": "16:9", "w": 2752, "h": 1536, "tier": "full"},
    \\            {"aspect": "16:9", "w": 1376, "h": 768, "tier": "draft"}
    \\          ]
    \\        }
    \\      },
    \\      {
    \\        "id": "ideogram-4.6",
    \\        "family": "Ideogram-4.6",
    \\        "modes": ["generate", "edit"],
    \\        "prompt_format": "json_bbox",
    \\        "supports_rgba": false,
    \\        "supports_denoise": true,
    \\        "supports_lora": false,
    \\        "default_steps": 12,
    \\        "sizes": {
    \\          "multiple": 16,
    \\          "min_side": 256,
    \\          "max_side": 2048,
    \\          "max_pixels": 4194304,
    \\          "max_ratio": 6.0,
    \\          "default": {"w": 1024, "h": 1024},
    \\          "presets": [
    \\            {"aspect": "1:1", "w": 1024, "h": 1024, "tier": "full"},
    \\            {"aspect": "1:1", "w": 512, "h": 512, "tier": "draft"},
    \\            {"aspect": "3:2", "w": 1536, "h": 1024, "tier": "full"},
    \\            {"aspect": "3:2", "w": 768, "h": 512, "tier": "draft"}
    \\          ]
    \\        }
    \\      }
    \\    ]
    \\  }
    \\}
;

/// Verbatim live Neutrino `/v1/images/loras` catalogue captured 2026-12-28.
const live_loras_fixture: []const u8 =
    \\{
    \\  "loras": [
    \\    {
    \\      "id": "qwen21/NSFW Qwen by TheseAlpacas V2",
    \\      "title": "NSFW Qwen by TheseAlpacas V2",
    \\      "models": ["qwen-image-2.1-turbo"],
    \\      "trained_on": "qwen_image_2",
    \\      "rank": 16,
    \\      "triggers": ["nsfw_qwen_lora"],
    \\      "strength": {"default": 1.00, "min": 0.00, "max": 1.50},
    \\      "thumbnail": false,
    \\      "note": null
    \\    },
    \\    {
    \\      "id": "qwen21/grainscape_qwen21",
    \\      "title": "grainscape_qwen21",
    \\      "models": ["qwen-image-2.1-turbo"],
    \\      "trained_on": "qwen_image_2",
    \\      "rank": 16,
    \\      "triggers": ["grainscape_look"],
    \\      "strength": {"default": 0.85, "min": 0.00, "max": 1.50},
    \\      "thumbnail": false,
    \\      "note": null
    \\    }
    \\  ]
    \\}
;

fn makeTestPngB64(gpa: std.mem.Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 180);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const b64 = try gpa.alloc(u8, enc_len);
    _ = std.base64.standard.Encoder.encode(b64, png_bytes);
    return b64;
}

test "#63.1 & #63.2: real Neutrino sizes object, megapixels sizing, official full snap & unknown field 400" {
    const gpa = std.testing.allocator;
    var caps = try dc.parseCapabilities(gpa, live_caps_fixture);
    defer caps.deinit(gpa);
    try dc.mergeLorasCatalogue(gpa, &caps, live_loras_fixture);

    // 1:1 full on qwen-image-2.1-turbo MUST be 2048x2048 (NOT built-in 1328x1328!).
    const q_full = iprefs.resolveSize(&caps, "qwen-image-2.1-turbo", "1:1", "full").?;
    try std.testing.expectEqual(@as(u32, 2048), q_full.width);
    try std.testing.expectEqual(@as(u32, 2048), q_full.height);

    // 3:2 draft on qwen-image-2.1-turbo -> 1264x848; full -> 2528x1696.
    const q32_d = iprefs.resolveSize(&caps, "qwen-image-2.1-turbo", "3:2", "draft").?;
    try std.testing.expectEqual(@as(u32, 1264), q32_d.width);
    try std.testing.expectEqual(@as(u32, 848), q32_d.height);
    const q32_f = iprefs.resolveSize(&caps, "qwen-image-2.1-turbo", "3:2", "full").?;
    try std.testing.expectEqual(@as(u32, 2528), q32_f.width);
    try std.testing.expectEqual(@as(u32, 1696), q32_f.height);

    // 3:2 at 2.0 MP -> rounded to multiple 16, within max_side & max_pixels, exact 3:2 ratio (~1728x1152).
    const mp2 = iprefs.computeSizeForMegapixels(&caps, "qwen-image-2.1-turbo", "3:2", 2.0).?;
    try std.testing.expectEqual(@as(u32, 0), mp2.width % 16);
    try std.testing.expectEqual(@as(u32, 0), mp2.height % 16);
    try std.testing.expect(mp2.width >= 1664 and mp2.width <= 1856);
    try std.testing.expect(mp2.height >= 1104 and mp2.height <= 1248);
    try std.testing.expect(@as(u64, mp2.width) * @as(u64, mp2.height) <= 4_300_800);

    // Top of range (4.3 MP) snaps to official "full" preset (2528x1696).
    const mp_top = iprefs.computeSizeForMegapixels(&caps, "qwen-image-2.1-turbo", "3:2", 4.3).?;
    try std.testing.expectEqual(@as(u32, 2528), mp_top.width);
    try std.testing.expectEqual(@as(u32, 1696), mp_top.height);

    // Unknown field in `image` JSON rejected with clear error (`400`, never silent ignore!).
    var bad_val = try std.json.parseFromSlice(std.json.Value, gpa, "{\"megapixels\":2.0,\"bogus_key\":1}", .{});
    defer bad_val.deinit();
    const kerr = (try iprefs.validateImageJsonKeys(gpa, bad_val.value)).?;
    defer gpa.free(kerr);
    try std.testing.expect(std.mem.find(u8, kerr, "bogus_key") != null);

    // Out-of-range megapixels rejected (< 0.25 or > 4.3).
    const merr = (try iprefs.validateImagePrefs(gpa, &caps, .{ .megapixels = 9.0 })).?;
    defer gpa.free(merr);
    try std.testing.expect(std.mem.find(u8, merr, "megapixels") != null);
}

test "#63.3, #63.4 & #63.5: drafts always 1 MP, refine preserves model/LoRA/seed/rgba/megapixels & triggers recorded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTestPngB64(gpa);
    defer gpa.free(png_b64);
    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa, live_caps_fixture);
    defer caps.deinit(gpa);
    try dc.mergeLorasCatalogue(gpa, &caps, live_loras_fixture);

    // Incompatible LoRA refused at turn start with its exact name (`#63.5`).
    const loras_req = [_]iprefs.LoraRef{.{ .id = "qwen21/grainscape_qwen21", .strength = 0.85 }};
    const bad_err = (try iprefs.validateImagePrefs(gpa, &caps, .{
        .model = "ideogram-4.6",
        .loras = &loras_req,
    })).?;
    defer gpa.free(bad_err);
    try std.testing.expect(std.mem.find(u8, bad_err, "qwen21/grainscape_qwen21") != null);

    var ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-63",
        .call_id = "call-63",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer ctx.deinit(gpa);

    // User asks for 3:2 at 2.0 MP, tier=full, LoRA, fixed seed 777, transparent=true.
    try dstore.applyTurnImagePrefs(gpa, mock.backend(), "s-63", &ctx.tracker, .{
        .model = "qwen-image-2.1-turbo",
        .aspect = "3:2",
        .tier = "full",
        .megapixels = 2.0,
        .seed = 777,
        .transparent = true,
        .loras = &loras_req,
    }, "draw 3:2 2MP");

    // `#63.3`: Drafts (n=4, acceleration=draft) MUST still render at small draft size (1264x848), NOT 2 MP or 4 MP!
    var r_draft = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"mountain lake\",\"n\":4,\"acceleration\":\"draft\"}");
    defer r_draft.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_draft.exit_code);
    const draft_req = mock.last_image_body.?;
    try std.testing.expect(std.mem.find(u8, draft_req, "\"width\":1264,\"height\":848") != null);
    try std.testing.expect(std.mem.find(u8, draft_req, "\"stream\":true") != null);
    try std.testing.expect(std.mem.find(u8, draft_req, "\"preview\":\"auto\"") != null);
    try std.testing.expect(std.mem.find(u8, draft_req, "\"session_id\":\"s-63\"") != null);
    try std.testing.expect(std.mem.find(u8, draft_req, "\"call_id\":\"call-63\"") != null);
    try std.testing.expect(std.mem.find(u8, draft_req, "grainscape_look") != null);

    // `#63.4`: refine_image MUST preserve model, LoRAs, seed=777, rgba=true, 2.0 MP (~1728x1152), and triggers in iter_NN.json!
    var r_ref = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref.exit_code);
    const ref_req = mock.last_image_body.?;
    try std.testing.expect(std.mem.find(u8, ref_req, "\"model\":\"qwen-image-2.1-turbo\"") != null);
    try std.testing.expect(std.mem.find(u8, ref_req, "\"width\":1728,\"height\":1152") != null);
    try std.testing.expect(std.mem.find(u8, ref_req, "\"seed\":777") != null);
    try std.testing.expect(std.mem.find(u8, ref_req, "\"rgba\":true") != null);
    try std.testing.expect(std.mem.find(u8, ref_req, "\"id\":\"qwen21/grainscape_qwen21\"") != null);
    try std.testing.expect(std.mem.find(u8, ref_req, "grainscape_look") != null);

    const v2_raw = try mock.backend().getArtifact(gpa, "s-63", "iters/iter_02.json");
    defer gpa.free(v2_raw);
    const v2_p = try std.json.parseFromSlice(dstore.VersionRecord, gpa, v2_raw, .{ .ignore_unknown_fields = true });
    defer v2_p.deinit();
    const vr = v2_p.value;
    try std.testing.expectEqualStrings("qwen-image-2.1-turbo", vr.model);
    try std.testing.expectEqual(@as(i64, 777), vr.seed);
    try std.testing.expectEqual(@as(?bool, true), vr.rgba);
    try std.testing.expectEqual(@as(usize, 1), vr.loras.len);
    try std.testing.expectEqual(@as(usize, 1), vr.triggers.len);
    try std.testing.expectEqualStrings("grainscape_look", vr.triggers[0]);
}

test "#63.6 & #63.7: global region_edit flag + honest fallback record + user_limits never shrunk by set_plan" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTestPngB64(gpa);
    defer gpa.free(png_b64);
    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    // A) Backend WITH global `image.region_edit: true` -> sends `region` and records `op:"region"`.
    var caps_reg = try dc.parseCapabilities(gpa, live_caps_fixture);
    defer caps_reg.deinit(gpa);
    try std.testing.expect(caps_reg.supportsRegionEdit("qwen-image-2.1-turbo"));

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-reg", .taste_dir = "/tmp", .caps = &caps_reg, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var r_gen = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"a blue house\"}");
    defer r_gen.deinit(gpa);
    var r_reg = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"red door\",\"region\":[100,200,400,500]}");
    defer r_reg.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"region\":[100,200,400,500]") != null);
    const v2_raw = try mock.backend().getArtifact(gpa, "s-reg", "iters/iter_02.json");
    defer gpa.free(v2_raw);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"op\":\"region\"") != null);

    // B) Backend WITHOUT `region_edit` -> omits `region`, tells model explicitly, records `op:"edit"` (truth!).
    var caps_noreg = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"region_edit":false,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text"}]}}
    );
    defer caps_noreg.deinit(gpa);
    ctx.caps = &caps_noreg;
    var r_noreg = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"green roof\",\"region\":[0,0,200,500]}");
    defer r_noreg.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"region\"") == null);
    try std.testing.expect(std.mem.find(u8, r_noreg.output, "region edit is not supported") != null);
    const v3_raw = try mock.backend().getArtifact(gpa, "s-reg", "iters/iter_03.json");
    defer gpa.free(v3_raw);
    try std.testing.expect(std.mem.find(u8, v3_raw, "\"op\":\"edit\"") != null);
    try std.testing.expect(std.mem.find(u8, v3_raw, "\"region\"") == null);

    // `#63.7`: User sets drafts=4, model calls set_plan(drafts=2), next turn rebuild MUST restore user_limits.drafts=4!
    try dstore.applyTurnLimits(gpa, mock.backend(), "s-reg", &ctx.tracker, .{ .drafts = 4, .check = true, .rounds = 3 }, "plan");
    var r_plan = try director.execute(gpa, &ctx, "set_plan", "{\"request\":\"plan\",\"checklist\":[{\"id\":\"c1\",\"text\":\"blue\"}],\"drafts\":2,\"rounds\":1}");
    defer r_plan.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), ctx.tracker.limits.drafts);
    try std.testing.expectEqual(@as(u32, 4), ctx.tracker.user_limits.drafts);

    var next_turn: v1.DirectorTracker = .{};
    defer next_turn.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-reg", &next_turn);
    try std.testing.expectEqual(@as(u32, 4), next_turn.user_limits.drafts);
    try std.testing.expectEqual(@as(?u32, 3), next_turn.user_limits.rounds);
    try std.testing.expectEqual(@as(u32, 2), next_turn.limits.drafts);
}

test "tools_v1 generate_image, Ideogram lint, inspect_region anti-re-zoom, and compare_images" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTestPngB64(gpa);
    defer gpa.free(png_b64);
    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true},
        \\{"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false}
        \\]}}
    );
    defer caps.deinit(gpa);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-img", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var r1 = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"a red mug\"}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r1.images.len);
    try std.testing.expectEqual(@as(u32, 1), mock.image_calls);

    var r_bad = try v1.execute(gpa, &ctx, "generate_image",
        \\{"model":"ideogram-4.6","prompt":"{\"compositional_deconstruction\":{\"elements\":[{\"type\":\"text\",\"bbox\":[500,100,400,900],\"text\":\"BAD\"}]}}"}
    );
    defer r_bad.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_bad.exit_code);
    try std.testing.expectEqual(@as(u32, 1), mock.image_calls);

    var r_ins1 = try v1.execute(gpa, &ctx, "inspect_region", "{\"source\":\"1\",\"bbox\":[0,0,500,500]}");
    defer r_ins1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ins1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_ins1.images.len);

    var r_ins2 = try v1.execute(gpa, &ctx, "inspect_region", "{\"source\":\"1\",\"bbox\":[10,10,490,490]}");
    defer r_ins2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), r_ins2.images.len);
    try std.testing.expect(std.mem.find(u8, r_ins2.output, "already zoomed") != null);

    var r_cmp = try v1.execute(gpa, &ctx, "compare_images", "{\"sources\":[\"1\",\"1\"]}");
    defer r_cmp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_cmp.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_cmp.images.len);
}

test "DirectorTracker detects duplicates, enforces max edit depth <= 2, and triggers stop rule" {
    const gpa = std.testing.allocator;
    var tr: v1.DirectorTracker = .{};
    defer tr.deinit(gpa);

    try tr.record(gpa, 1, "a red mug", 42, 1024, 1024, null);
    try std.testing.expectEqual(@as(?u32, 1), tr.findDuplicate("a red mug", 42, 1024, 1024));
    try std.testing.expectEqual(@as(?u32, null), tr.findDuplicate("a red mug", 43, 1024, 1024));

    try std.testing.expect(!tr.exceedsEditDepth(0));
    try tr.record(gpa, 2, "make warmer", 1, 1024, 1024, 0);
    try std.testing.expect(!tr.exceedsEditDepth(2));
    try tr.record(gpa, 3, "add steam", 2, 1024, 1024, 2);
    try std.testing.expect(tr.exceedsEditDepth(3));

    try std.testing.expect(!tr.recordAudit(2, false, "extra finger"));
    try std.testing.expect(tr.recordAudit(3, false, "extra finger"));
    try std.testing.expect(!tr.recordAudit(3, true, ""));
}
