//! Unit and end-to-end tests for `image_prefs.zig` (`#60`, `#94`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const iprefs = @import("image_prefs.zig");
const dstore = @import("director_store.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");

const LoraRef = iprefs.LoraRef;

fn makeTinyPngB64(gpa: std.mem.Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 160);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
    _ = std.base64.standard.Encoder.encode(enc, png_bytes);
    return enc;
}

test "image_prefs #60: presets, validation (wrong-model LoRA & Ideogram transparent), tri-state merge & trigger words" {
    const gpa = std.testing.allocator;
    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"loras_configured":true,"default_model":"qwen-image-2.1-turbo",
        \\  "loras":[
        \\    {"id":"qwen21/grainscape","title":"Grainscape","family":"Qwen-Image-2.1","trigger_words":["grainscape film"],"note":"analog grain"},
        \\    {"id":"krea2/portrait_v1","title":"Krea Portrait","family":"Krea-2","trigger_words":["krea_style"]}
        \\  ],
        \\  "models":[
        \\    {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_lora":true,"default_steps":6},
        \\    {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_lora":false,"default_steps":12}
        \\  ]}}
    );
    defer caps.deinit(gpa);

    // 1. Built-in presets < 2048/side: 16:9 draft vs full.
    const d169 = iprefs.resolveSize(&caps, "qwen-image-2.1-turbo", "16:9", "draft").?;
    const f169 = iprefs.resolveSize(&caps, "qwen-image-2.1-turbo", "16:9", "full").?;
    try std.testing.expect(d169.width < f169.width and f169.width < 2048);
    try std.testing.expectEqual(@as(u32, 1024), d169.width);
    try std.testing.expectEqual(@as(u32, 576), d169.height);
    try std.testing.expectEqual(@as(u32, 1664), f169.width);
    try std.testing.expectEqual(@as(u32, 928), f169.height);

    // 2. LoRA made for another model (krea2) refused BEFORE any model call!
    const bad_lora = [_]LoraRef{.{ .id = "krea2/portrait_v1", .strength = 0.8 }};
    const err1 = (try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "qwen-image-2.1-turbo", .loras = &bad_lora })).?;
    defer gpa.free(err1);
    try std.testing.expect(std.mem.find(u8, err1, "not compatible") != null);

    // 3. Transparent on Ideogram refused!
    const err2 = (try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "ideogram-4.6", .transparent = true })).?;
    defer gpa.free(err2);
    try std.testing.expect(std.mem.find(u8, err2, "transparent") != null);

    // 4. Compatible LoRA passes validation & injects missing trigger words.
    const good_lora = [_]LoraRef{.{ .id = "qwen21/grainscape", .strength = 0.75 }};
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "auto", .loras = &good_lora }));
    const p_trig = try iprefs.injectLoraTriggerWords(gpa, "a foggy forest", &caps, &good_lora);
    defer gpa.free(p_trig);
    try std.testing.expect(std.mem.find(u8, p_trig, "grainscape film") != null);

    // 5. Tri-state merge: absent keeps, `null` clears (`loras: null`).
    var m1_val = try std.json.parseFromSlice(std.json.Value, gpa, "{\"aspect\":\"16:9\",\"loras\":[{\"id\":\"qwen21/grainscape\",\"strength\":0.8}]}", .{});
    defer m1_val.deinit();
    var p1 = try iprefs.mergeImagePrefsFromJson(gpa, .{}, m1_val.value);
    defer p1.deinit();
    try std.testing.expectEqualStrings("16:9", p1.prefs.aspect.?);
    try std.testing.expectEqual(@as(usize, 1), p1.prefs.loras.?.len);

    var m2_val = try std.json.parseFromSlice(std.json.Value, gpa, "{\"loras\":null}", .{});
    defer m2_val.deinit();
    var p2 = try iprefs.mergeImagePrefsFromJson(gpa, p1.prefs, m2_val.value);
    defer p2.deinit();
    try std.testing.expectEqualStrings("16:9", p2.prefs.aspect.?);
    try std.testing.expectEqual(@as(?[]const LoraRef, null), p2.prefs.loras);
}

test "image_prefs #60 end-to-end: user 16:9 overrides 1:1, 4 drafts -> full same ratio, plan persistence & rebuild request from iter_NN.json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"loras_configured":true,"default_model":"qwen-image-2.1-turbo",
        \\  "loras":[{"id":"qwen21/grainscape","title":"Grainscape","family":"Qwen-Image-2.1","trigger_words":["grain_look"]}],
        \\  "models":[
        \\    {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_lora":true,"default_steps":6},
        \\    {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_lora":false,"default_steps":12}
        \\  ]}}
    );
    defer caps.deinit(gpa);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-60", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // 1. User chooses 16:9 + LoRA; model asks for 1:1 -> mock Neutrino receives 16:9 (1024x576 for draft batch n=4)!
    const loras = [_]LoraRef{.{ .id = "qwen21/grainscape", .strength = 0.8 }};
    try dstore.applyTurnImagePrefs(gpa, mock.backend(), "s-60", &ctx.tracker, .{
        .aspect = "16:9",
        .loras = &loras,
    }, "wide sunset");

    var r_draft = try v1.execute(gpa, &ctx, "generate_image",
        \\{"prompt":"golden sunset over ocean","aspect":"1:1","n":4,"acceleration":"draft","seed":77}
    );
    defer r_draft.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_draft.exit_code);
    try std.testing.expect(std.mem.find(u8, r_draft.output, "format 16:9 chosen by the user") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"width\":1024,\"height\":576") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "grain_look") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"id\":\"qwen21/grainscape\"") != null);

    // 2. Final pass (refine_image) uses `full` preset of the SAME 16:9 ratio (1664x928)!
    var r_ref = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"width\":1664,\"height\":928") != null);

    // 3. Second turn without `image` keeps `aspect = 16:9` and `loras` from plan.json!
    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-60", &rebuilt);
    try std.testing.expectEqualStrings("16:9", rebuilt.imagePrefs().aspect.?);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.imagePrefs().loras.?.len);

    // 4. Rebuild a reproducible request from saved `iters/iter_01.json` alone!
    const v1_raw = try mock.backend().getArtifact(gpa, "s-60", "iters/iter_01.json");
    defer gpa.free(v1_raw);
    const v1_parsed = try std.json.parseFromSlice(dstore.VersionRecord, gpa, v1_raw, .{ .ignore_unknown_fields = true });
    defer v1_parsed.deinit();
    const vr = v1_parsed.value;
    try std.testing.expectEqualStrings("16:9", vr.aspect.?);
    try std.testing.expectEqualStrings("draft", vr.tier.?);
    try std.testing.expectEqual(@as(usize, 1), vr.loras.len);
    try std.testing.expectEqualStrings("Grainscape", vr.loras[0].title);

    const rebuilt_req = try iprefs.rebuildImageRequestJson(gpa, vr.prompt, vr.model, vr.w, vr.h, vr.seed, vr.steps, vr.rgba, vr.region, vr.loras);
    defer gpa.free(rebuilt_req);
    try std.testing.expect(std.mem.find(u8, rebuilt_req, "grain_look") != null);
    try std.testing.expect(std.mem.find(u8, rebuilt_req, "\"id\":\"qwen21/grainscape\"") != null);
    try std.testing.expect(std.mem.find(u8, rebuilt_req, "\"strength\":0.80") != null);
}

test "#94: base model vs turbo of same family — exact findModel, model-specific vs family LoRAs, range-aware auto & by_itself" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Turbo comes FIRST in models[] (default), base comes SECOND; both share family "Qwen-Image-2.1"
    // and base id "qwen-image-2.1" is both the prefix of turbo's id and case-insensitively the family name!
    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"loras_configured":true,"default_model":"qwen-image-2.1-turbo",
        \\  "models":[
        \\    {
        \\      "id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text",
        \\      "supports_rgba":true,"supports_lora":true,
        \\      "default_steps":8,"steps":{"min":4,"max":12,"default":8},
        \\      "guidance":{"min":0.0,"max":2.0,"default":1.0}
        \\    },
        \\    {
        \\      "id":"qwen-image-2.1","family":"Qwen-Image-2.1","prompt_format":"natural_text",
        \\      "supports_rgba":true,"supports_lora":true,
        \\      "default_steps":40,"steps":{"min":1,"max":50,"default":40},
        \\      "guidance":{"min":1.0,"max":10.0,"default":4.0}
        \\    }
        \\  ],
        \\  "loras":[
        \\    {
        \\      "id":"qwen21/base_detail","title":"Base Detail","offered":true,"by_itself":true,
        \\      "about":"Fine textures for base model",
        \\      "models":["qwen-image-2.1"],
        \\      "steps":{"min":20,"max":30}
        \\    },
        \\    {
        \\      "id":"qwen21/turbo_snap","title":"Turbo Snap","offered":true,
        \\      "models":["qwen-image-2.1-turbo"],
        \\      "steps":{"min":4,"max":8,"usual":6}
        \\    },
        \\    {
        \\      "id":"qwen21/family_both","title":"Shared Family LoRA","offered":true,
        \\      "models":["Qwen-Image-2.1"]
        \\    }
        \\  ]}}
    );
    defer caps.deinit(gpa);

    // 1. Exact id lookup beats family and prefix!
    try std.testing.expectEqualStrings("qwen-image-2.1", caps.findModel("qwen-image-2.1").?.id);
    try std.testing.expectEqual(@as(u32, 40), caps.findModel("qwen-image-2.1").?.default_steps);
    try std.testing.expectEqualStrings("qwen-image-2.1-turbo", caps.findModel("qwen-image-2.1-turbo").?.id);
    try std.testing.expectEqual(@as(u32, 8), caps.findModel("qwen-image-2.1-turbo").?.default_steps);

    // 2. Two models of one family, a LoRA kept for each:
    //    - `auto` picks the right one in both cases!
    //    - Naming the OTHER model in full answers 400!
    const base_lora = [_]LoraRef{.{ .id = "qwen21/base_detail", .strength = 1.0 }};
    const turbo_lora = [_]LoraRef{.{ .id = "qwen21/turbo_snap", .strength = 1.0 }};
    const fam_lora = [_]LoraRef{.{ .id = "qwen21/family_both", .strength = 1.0 }};

    try std.testing.expectEqualStrings("qwen-image-2.1", iprefs.pickAutoModelForPrefs(&caps, .{ .model = "auto", .loras = &base_lora }).?);
    try std.testing.expectEqualStrings("qwen-image-2.1", iprefs.pickAutoModelForPrefs(&caps, .{ .model = "auto", .loras = &base_lora, .steps = 24 }).?);
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "auto", .loras = &base_lora, .steps = 24 }));

    try std.testing.expectEqualStrings("qwen-image-2.1-turbo", iprefs.pickAutoModelForPrefs(&caps, .{ .model = "auto", .loras = &turbo_lora }).?);
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "auto", .loras = &turbo_lora }));

    // Naming the wrong model explicitly -> 400!
    const bad_base_on_turbo = (try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "qwen-image-2.1-turbo", .loras = &base_lora })).?;
    defer gpa.free(bad_base_on_turbo);
    try std.testing.expect(std.mem.find(u8, bad_base_on_turbo, "not compatible") != null);

    const bad_turbo_on_base = (try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "qwen-image-2.1", .loras = &turbo_lora })).?;
    defer gpa.free(bad_turbo_on_base);
    try std.testing.expect(std.mem.find(u8, bad_turbo_on_base, "not compatible") != null);

    // 3. `auto` with `steps: 24` and NO LoRA -> picks base model; with `steps: 8` -> picks default turbo; with `steps: 99` -> 400!
    try std.testing.expectEqualStrings("qwen-image-2.1", iprefs.pickAutoModelForPrefs(&caps, .{ .model = "auto", .steps = 24 }).?);
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "auto", .steps = 24 }));

    try std.testing.expectEqualStrings("qwen-image-2.1-turbo", iprefs.pickAutoModelForPrefs(&caps, .{ .model = "auto", .steps = 8 }).?);
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "auto", .steps = 8 }));

    const bad_99 = (try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "auto", .steps = 99 })).?;
    defer gpa.free(bad_99);
    try std.testing.expect(std.mem.find(u8, bad_99, "no available image model") != null);

    // 4. An entry that is a family name ("Qwen-Image-2.1") goes on working for BOTH models!
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "qwen-image-2.1-turbo", .loras = &fam_lora }));
    try std.testing.expectEqual(@as(?[]u8, null), try iprefs.validateImagePrefs(gpa, &caps, .{ .model = "qwen-image-2.1", .loras = &fam_lora }));

    // 5. `by_itself` LoRA for base model is shown under `auto` (and NOT under explicit turbo),
    //    and when the director uses it under `auto`, the request goes to `qwen-image-2.1`!
    const dir_auto = try iprefs.formatImageDirective(gpa, .{ .model = "auto" }, &caps);
    defer gpa.free(dir_auto);
    try std.testing.expect(std.mem.find(u8, dir_auto, "qwen21/base_detail") != null);

    const dir_turbo = try iprefs.formatImageDirective(gpa, .{ .model = "qwen-image-2.1-turbo" }, &caps);
    defer gpa.free(dir_turbo);
    try std.testing.expect(std.mem.find(u8, dir_turbo, "qwen21/base_detail") == null);

    // 6. Real draw requests reaching Neutrino:
    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);
    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-94", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // 6a. Explicit "qwen-image-2.1" WITHOUT LoRA -> sends model="qwen-image-2.1" and steps=40!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-94", &ctx.tracker, .{ .model = "qwen-image-2.1" }, "portrait", &caps);
    var r_base_default = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"studio portrait\"}");
    defer r_base_default.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_base_default.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"model\":\"qwen-image-2.1\"") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":40") != null);

    // 6b. Explicit "qwen-image-2.1" WITH base LoRA + steps=24 -> sends model="qwen-image-2.1" and steps=24!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-94", &ctx.tracker, .{
        .model = "qwen-image-2.1",
        .loras = &base_lora,
        .steps = 24,
    }, "portrait", &caps);
    var r_base_lora = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"textured portrait\"}");
    defer r_base_lora.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_base_lora.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"model\":\"qwen-image-2.1\"") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":24") != null);

    // 6c. `auto` with `steps: 24` and NO LoRA -> sends model="qwen-image-2.1" and steps=24!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-94", &ctx.tracker, .{ .model = "auto", .steps = 24 }, "landscape", &caps);
    var r_auto_24 = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"mountain sunrise\"}");
    defer r_auto_24.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_auto_24.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"model\":\"qwen-image-2.1\"") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":24") != null);

    // 6d. Director picks `by_itself` LoRA (`qwen21/base_detail`) under `auto` -> draws on `qwen-image-2.1` within 20..30 steps!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-94", &ctx.tracker, .{ .model = "auto" }, "fabric", &caps);
    var r_by_self = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"woven linen\",\"loras\":[{\"id\":\"qwen21/base_detail\"}]}");
    defer r_by_self.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_by_self.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"model\":\"qwen-image-2.1\"") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"steps\":30") != null);
}
