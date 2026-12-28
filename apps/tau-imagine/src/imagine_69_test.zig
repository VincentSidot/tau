//! Dedicated unit tests for ticket `#69` (`tau-imagine` client side):
//! - Empty offered list -> director prompt is identical to having no LoRAs at all.
//! - Two offered LoRAs, one `by_itself: true` -> prompt names ONLY the `by_itself` one (with `about`),
//!   while user can pick BOTH; director cannot autonomously pick the `by_itself: false` one.
//! - Non-offered LoRA in `image.loras` -> rejected with 400 naming its id.
//! - Omitted `strength` in `image.loras` -> resolves to user's configured default (NOT 1.0).
//! - Old session using a LoRA later removed from offered list -> `refine_image` still redraws it!
//! - CLI `tau-imagine loras` (`list`, `offer <id>`, `hide <id>`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const director = @import("tools_director.zig");
const main_mod = @import("main.zig");

const caps_with_qwen: []const u8 =
    \\{
    \\  "image": {
    \\    "enabled": true,
    \\    "loras_configured": true,
    \\    "default_model": "qwen-image-2.1-turbo",
    \\    "models": [
    \\      {"id": "qwen-image-2.1-turbo", "family": "Qwen-Image-2.1", "prompt_format": "natural_text", "supports_lora": true, "supports_rgba": true, "default_steps": 6},
    \\      {"id": "ideogram-4.6", "family": "Ideogram-4.6", "prompt_format": "json_bbox", "supports_lora": false, "default_steps": 12}
    \\    ]
    \\  }
    \\}
;

const offered_two_json: []const u8 =
    \\{
    \\  "loras": [
    \\    {
    \\      "id": "qwen21/ink_lines",
    \\      "title": "Ink Lines",
    \\      "models": ["qwen-image-2.1-turbo"],
    \\      "triggers": ["ink_draw"],
    \\      "strength": {"default": 0.72, "min": 0.0, "max": 1.5},
    \\      "about": "Ink drawings, thick lines",
    \\      "by_itself": true,
    \\      "offered": true,
    \\      "missing": false
    \\    },
    \\    {
    \\      "id": "qwen21/grainscape_qwen21",
    \\      "title": "Film Grain",
    \\      "models": ["qwen-image-2.1-turbo"],
    \\      "triggers": ["grainscape_look"],
    \\      "strength": {"default": 0.65, "min": 0.0, "max": 1.5},
    \\      "about": "Subtle film grain",
    \\      "by_itself": false,
    \\      "offered": true,
    \\      "missing": false
    \\    }
    \\  ]
    \\}
;

fn makeTinyPngB64(gpa: std.mem.Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 128);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const out = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
    _ = std.base64.standard.Encoder.encode(out, png_bytes);
    return out;
}

test "#69: empty offered list produces identical director directive to having no LoRAs at all" {
    const gpa = std.testing.allocator;

    var caps_none = try dc.parseCapabilities(gpa, caps_with_qwen);
    defer caps_none.deinit(gpa);
    const dir_none = try iprefs.formatImageDirective(gpa, .{}, &caps_none);
    defer gpa.free(dir_none);

    var caps_empty_offered = try dc.parseCapabilities(gpa, caps_with_qwen);
    defer caps_empty_offered.deinit(gpa);
    try dc.replaceOfferedLoras(gpa, &caps_empty_offered, "{\"loras\":[]}");
    const dir_empty = try iprefs.formatImageDirective(gpa, .{}, &caps_empty_offered);
    defer gpa.free(dir_empty);

    try std.testing.expectEqualStrings(dir_none, dir_empty);
    try std.testing.expect(std.mem.find(u8, dir_empty, "LORA") == null);

    // Requesting any LoRA when none are offered -> 400 naming its id!
    const req = [_]iprefs.LoraRef{.{ .id = "qwen21/grainscape_qwen21" }};
    const err_msg = (try iprefs.validateImagePrefs(gpa, &caps_empty_offered, .{ .loras = &req })).?;
    defer gpa.free(err_msg);
    try std.testing.expect(std.mem.find(u8, err_msg, "qwen21/grainscape_qwen21") != null);
    try std.testing.expect(std.mem.find(u8, err_msg, "not offered") != null);
}

test "#69.6+#69.7: two LoRAs offered (one by_itself) -> prompt names only by_itself; user picks both; omitted strength uses user default" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var caps = try dc.parseCapabilities(gpa, caps_with_qwen);
    defer caps.deinit(gpa);
    try dc.replaceOfferedLoras(gpa, &caps, offered_two_json);

    // 1. Prompt directive names ONLY `qwen21/ink_lines` (with `about`), NEVER `qwen21/grainscape_qwen21`!
    const dir = try iprefs.formatImageDirective(gpa, .{}, &caps);
    defer gpa.free(dir);
    try std.testing.expect(std.mem.find(u8, dir, "qwen21/ink_lines") != null);
    try std.testing.expect(std.mem.find(u8, dir, "Ink drawings, thick lines") != null);
    try std.testing.expect(std.mem.find(u8, dir, "qwen21/grainscape_qwen21") == null);

    // 2. User CAN pick BOTH offered LoRAs, and omitted `strength` resolves to user's default (0.72 and 0.65, NOT 1.0!).
    var raw_img = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"loras\":[{\"id\":\"qwen21/ink_lines\"},{\"id\":\"qwen21/grainscape_qwen21\"}]}",
        .{},
    );
    defer raw_img.deinit();
    var merged = try iprefs.mergeImagePrefsFromJson(gpa, .{}, raw_img.value);
    defer merged.deinit();
    try std.testing.expect((try iprefs.validateImagePrefs(gpa, &caps, merged.prefs)) == null);
    try iprefs.resolveLoraDefaults(merged.arena.allocator(), &merged.prefs, &caps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.72), merged.prefs.loras.?[0].strength.?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), merged.prefs.loras.?[1].strength.?, 0.001);

    // 3. Non-offered LoRA in `image.loras` -> refused with its name!
    const unoffered = [_]iprefs.LoraRef{.{ .id = "qwen21/secret_unoffered" }};
    const err_unoff = (try iprefs.validateImagePrefs(gpa, &caps, .{ .loras = &unoffered })).?;
    defer gpa.free(err_unoff);
    try std.testing.expect(std.mem.find(u8, err_unoff, "qwen21/secret_unoffered") != null);

    // 4. Director calling `generate_image` WITHOUT user order:
    //    - Rejected for `by_itself: false` (`grainscape_qwen21`)!
    //    - Allowed for `by_itself: true` (`ink_lines`), sending configured default strength `0.72`!
    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-69-dir", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var r_deny = try v1.execute(gpa, &ctx, "generate_image",
        \\{"prompt":"a lighthouse","loras":[{"id":"qwen21/grainscape_qwen21"}]}
    );
    defer r_deny.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_deny.exit_code);
    try std.testing.expect(std.mem.find(u8, r_deny.output, "by_itself=false") != null);

    var r_allow = try v1.execute(gpa, &ctx, "generate_image",
        \\{"prompt":"a lighthouse","loras":[{"id":"qwen21/ink_lines"}]}
    );
    defer r_allow.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_allow.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"strength\":0.72") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "ink_draw") != null);
}

test "#69.7: old session with a LoRA since removed from offered list can still be redrawn with refine_image" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 120);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);

    var caps = try dc.parseCapabilities(gpa, caps_with_qwen);
    defer caps.deinit(gpa);
    // Offered list is now EMPTY (LoRA was removed/hidden since!), while catalogue still knows its metadata.
    try dc.replaceOfferedLoras(gpa, &caps, "{\"loras\":[]}");
    try dc.replaceCatalogueLoras(gpa, &caps, offered_two_json);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64, .complete_reply = "A crisp ink drawing of a lighthouse" };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-old-lora", "iters/iter_01.png", png_bytes);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-old-lora", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);
    // Saved session plan had `qwen21/grainscape_qwen21` from before it was hidden.
    const old_loras = [_]iprefs.LoraRef{.{ .id = "qwen21/grainscape_qwen21", .strength = 0.65 }};
    try dstore.applyTurnImagePrefs(gpa, mock.backend(), "s-old-lora", &ctx.tracker, .{
        .model = "qwen-image-2.1-turbo",
        .loras = &old_loras,
    }, "old drawing");

    var r_ref = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"qwen21/grainscape_qwen21\"") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"strength\":0.65") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "grainscape_look") != null);
}

test "#69.8: CLI parseArgs supports tau-imagine loras list, offer <id>, hide <id>" {
    const c_list = try main_mod.parseArgs(&.{"loras"});
    try std.testing.expectEqual(main_mod.LorasAction.list, c_list.loras.action);
    try std.testing.expect(!c_list.loras.all);

    const c_all = try main_mod.parseArgs(&.{ "loras", "list", "--all", "--json" });
    try std.testing.expectEqual(main_mod.LorasAction.list, c_all.loras.action);
    try std.testing.expect(c_all.loras.all);
    try std.testing.expect(c_all.loras.json);

    const c_offer = try main_mod.parseArgs(&.{ "loras", "offer", "qwen21/grainscape_qwen21" });
    try std.testing.expectEqual(main_mod.LorasAction.offer, c_offer.loras.action);
    try std.testing.expectEqualStrings("qwen21/grainscape_qwen21", c_offer.loras.id.?);

    const c_hide = try main_mod.parseArgs(&.{ "loras", "hide", "qwen21/grainscape_qwen21" });
    try std.testing.expectEqual(main_mod.LorasAction.hide, c_hide.loras.action);
    try std.testing.expectEqualStrings("qwen21/grainscape_qwen21", c_hide.loras.id.?);

    try std.testing.expectError(error.MissingValue, main_mod.parseArgs(&.{ "loras", "offer" }));
}

test "#75: tau-imagine loras prints file path beside name and director prompt never includes file or trained_as" {
    const gpa = std.testing.allocator;
    const all_json =
        \\{"loras":[{"id":"qwen21/ink_lines","title":"Ink Lines","file":"/mnt/loras/qwen21/ink_lines.safetensors","trained_as":"ink_v3_copy","models":["qwen-image-2.1-turbo"],"triggers":["ink_draw"],"strength":{"default":0.72,"min":0.0,"max":1.5},"about":"Ink drawings","by_itself":true,"offered":true,"missing":false}]}
    ;
    const parsed = try dc.parseLorasJson(gpa, all_json);
    defer {
        for (parsed) |*l| l.deinit(gpa);
        gpa.free(parsed);
    }
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    var buf: [512]u8 = undefined;
    const line = main_mod.formatLoraCliLine(&buf, parsed[0]);
    try std.testing.expect(std.mem.find(u8, line, "Ink Lines") != null);
    try std.testing.expect(std.mem.find(u8, line, "/mnt/loras/qwen21/ink_lines.safetensors") != null);

    var caps = try dc.parseCapabilities(gpa, caps_with_qwen);
    defer caps.deinit(gpa);
    try dc.replaceOfferedLoras(gpa, &caps, all_json);
    const dir = try iprefs.formatImageDirective(gpa, .{}, &caps);
    defer gpa.free(dir);
    try std.testing.expect(std.mem.find(u8, dir, "/mnt/loras/") == null);
    try std.testing.expect(std.mem.find(u8, dir, "ink_v3_copy") == null);
}
