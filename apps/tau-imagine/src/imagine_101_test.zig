//! End-to-end tests for `#101`: `max_pixels_now_edit` edit ceiling, in-memory
//! source downscaling, automatic single fit-retry on `vram_too_small` (`fits`
//! from neutrino `#189` or fallback), numeric error reporting on double refusal,
//! version `asked`/`size_why` provenance, and director context size notice.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const sfmt = @import("source_format.zig");
const dstore = @import("director_store.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");
const studio = @import("studio.zig");

fn makeFakePngHeader(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    var buf = try gpa.alloc(u8, 33);
    @memcpy(buf[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    std.mem.writeInt(u32, buf[8..12], 13, .big);
    @memcpy(buf[12..16], "IHDR");
    std.mem.writeInt(u32, buf[16..20], w, .big);
    std.mem.writeInt(u32, buf[20..24], h, .big);
    @memset(buf[24..], 0);
    return buf;
}

fn makeTinyPngB64(gpa: std.mem.Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 128);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
    _ = std.base64.standard.Encoder.encode(enc, png_bytes);
    return enc;
}

fn extractU32(body: []const u8, key: []const u8) !u32 {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    return @intCast(parsed.value.object.get(key).?.integer);
}

test "#101: edit stays under max_pixels_now_edit, new picture uses max_pixels_now, user 4 MP clamped, auto-retry on vram_too_small with fits, double refusal reports numbers, fallback without max_pixels_now_edit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);

    // Capabilities matching the measured qwen-image-2.1-turbo values:
    // max_pixels=4300800, max_pixels_now=4300800, max_pixels_now_edit=3211264, max_side=3072.
    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo",
        \\  "models":[{
        \\    "id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text",
        \\    "supports_rgba":true,"supports_lora":true,"default_steps":8,
        \\    "sizes":{"multiple":16,"min_side":256,"max_side":3072,"max_pixels":4300800,"max_pixels_now":4300800,"max_pixels_now_edit":3211264,"max_ratio":6.0,"presets":[]}
        \\  }]}}
    );
    defer caps.deinit(gpa);

    try std.testing.expectEqual(@as(?u64, 4_300_800), caps.image_models[0].constraints.max_pixels_now);
    try std.testing.expectEqual(@as(?u64, 3_211_264), caps.image_models[0].constraints.max_pixels_now_edit);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-101", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // Stage 3840x2160 (4K 16:9) base.png (source "0").
    const base_4k = try makeFakePngHeader(gpa, 3840, 2160);
    defer gpa.free(base_4k);
    try mock.backend().putArtifact(gpa, "s-101", "base.png", base_4k);

    // 1. Edit of 3840x2160 source with nothing chosen: stays <= max_pixels_now_edit (3,211,264) in 16:9 within rounding to 16!
    var r_edit = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"make the sky warmer\"}");
    defer r_edit.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_edit.exit_code);
    const ew = try extractU32(mock.last_image_body.?, "width");
    const eh = try extractU32(mock.last_image_body.?, "height");
    try std.testing.expect(@as(u64, ew) * @as(u64, eh) <= 3_211_264);
    try std.testing.expectEqual(@as(u32, 0), ew % 16);
    try std.testing.expectEqual(@as(u32, 0), eh % 16);
    const e_ratio = @as(f64, @floatFromInt(ew)) / @as(f64, @floatFromInt(eh));
    try std.testing.expect(@abs(e_ratio - (16.0 / 9.0)) < 0.02);

    // Version metadata records `asked` and `size_why: "fits"`!
    var v1_rec = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-101", 1)).?;
    defer v1_rec.deinit();
    try std.testing.expect(v1_rec.record.asked != null);
    try std.testing.expectEqualStrings("fits", v1_rec.record.size_why.?);

    // 2. New picture (`generate_image`) with 16:9 full still goes up to `max_pixels_now` (4,300,800 > 3,211,264)!
    var r_gen = try v1.execute(gpa, &ctx, "generate_image", "{\"prompt\":\"mountain sunset\",\"aspect\":\"16:9\",\"tier\":\"full\"}");
    defer r_gen.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_gen.exit_code);
    const gw = try extractU32(mock.last_image_body.?, "width");
    const gh = try extractU32(mock.last_image_body.?, "height");
    try std.testing.expect(@as(u64, gw) * @as(u64, gh) > 3_211_264);
    try std.testing.expect(@as(u64, gw) * @as(u64, gh) <= 4_300_800);

    // 3. Edit with user `megapixels: 4.0` is brought down to `max_pixels_now_edit` and says so in the note!
    try ctx.tracker.setImagePrefs(gpa, .{ .megapixels = 4.0 });
    var r_mp4 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"brighter clouds\"}");
    defer r_mp4.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_mp4.exit_code);
    const mw = try extractU32(mock.last_image_body.?, "width");
    const mh = try extractU32(mock.last_image_body.?, "height");
    try std.testing.expect(@as(u64, mw) * @as(u64, mh) <= 3_211_264);
    try std.testing.expect(std.mem.find(u8, r_mp4.output, "brought down") != null);
    try ctx.tracker.setImagePrefs(gpa, .{});

    // 4. Simulated `vram_too_small` refusal with `"fits": {"w": 1920, "h": 1088}` -> automatic single retry succeeds at 1920x1088!
    const refusal_fits =
        \\{"error":{"code":"vram_too_small","message":"too large","need_mib":19527,"available_mib":15455,"max_pixels_now":3211264,"max_pixels_now_edit":2088960,"fits":{"w":1920,"h":1088}}}
    ;
    const q1 = [_]?[]const u8{ refusal_fits, null };
    mock.image_raw_queue = &q1;
    mock.image_queue_pos = 0;
    const calls_before = mock.image_calls;

    var r_retry = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"golden hour\",\"seed\":77}");
    defer r_retry.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_retry.exit_code);
    try std.testing.expectEqual(calls_before + 2, mock.image_calls);
    try std.testing.expectEqual(@as(u32, 1920), try extractU32(mock.last_image_body.?, "width"));
    try std.testing.expectEqual(@as(u32, 1088), try extractU32(mock.last_image_body.?, "height"));
    try std.testing.expectEqual(@as(u32, 77), try extractU32(mock.last_image_body.?, "seed"));
    try std.testing.expect(std.mem.find(u8, r_retry.output, "drawn at 1920x1088: no room for more now") != null);

    var v_retry = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-101", 4)).?;
    defer v_retry.deinit();
    try std.testing.expectEqual(@as(u32, 1920), v_retry.record.w);
    try std.testing.expectEqual(@as(u32, 1088), v_retry.record.h);
    try std.testing.expect(v_retry.record.asked != null);
    try std.testing.expectEqualStrings("refused", v_retry.record.size_why.?);

    // 5. Two consecutive `vram_too_small` refusals -> error exposes requested size, need/free MiB, and largest fitting size!
    const refusal_second =
        \\{"error":{"code":"vram_too_small","message":"still too large","need_mib":16200,"available_mib":12000,"max_pixels_now":2088960,"max_pixels_now_edit":1500000,"fits":{"w":1600,"h":896}}}
    ;
    const q2 = [_]?[]const u8{ refusal_fits, refusal_second };
    mock.image_raw_queue = &q2;
    mock.image_queue_pos = 0;

    var r_dbl = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"misty morning\"}");
    defer r_dbl.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), r_dbl.exit_code);
    try std.testing.expect(std.mem.find(u8, r_dbl.output, "1920x1088") != null);
    try std.testing.expect(std.mem.find(u8, r_dbl.output, "16200 MiB") != null);
    try std.testing.expect(std.mem.find(u8, r_dbl.output, "12000 MiB") != null);
    try std.testing.expect(std.mem.find(u8, r_dbl.output, "1600x896") != null);
    mock.image_raw_queue = &.{};
    mock.image_queue_pos = 0;

    // 6. Promotion at `finish_imagine`: double refusal keeps the accepted draft as `final.png` with numeric details!
    ctx.tracker.clearErrorStreak();
    try ctx.tracker.setImagePrefs(gpa, .{ .megapixels = 3.0 });
    // Create a small 1024x576 draft as iter 5.
    const small_png = try makeFakePngHeader(gpa, 1024, 576);
    defer gpa.free(small_png);
    const meta5 = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .n = 5,
        .op = "edit",
        .prompt = "sunset",
        .model = "qwen-image-2.1-turbo",
        .aspect = "16:9",
        .tier = "draft",
        .w = 1024,
        .h = 576,
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(meta5);
    _ = try art.saveIteration(gpa, mock.backend(), "s-101", 5, small_png, meta5);

    const refusal_none =
        \\{"error":{"code":"vram_too_small","message":"no room","need_mib":18000,"available_mib":4000,"fits":null}}
    ;
    const q3 = [_]?[]const u8{refusal_none};
    mock.image_raw_queue = &q3;
    mock.image_queue_pos = 0;
    var r_fin = try director.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"5\",\"summary\":\"kept draft\"}");
    defer r_fin.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fin.exit_code);
    try std.testing.expect(std.mem.find(u8, r_fin.output, "kept 1024x576 draft as final.png") != null);
    try std.testing.expect(std.mem.find(u8, r_fin.output, "18000 MiB") != null);
    try std.testing.expect(std.mem.find(u8, r_fin.output, "4000 MiB") != null);
    mock.image_raw_queue = &.{};

    // 7. Capabilities WITHOUT `max_pixels_now_edit` fall back to `max_pixels_now` (exact previous behavior).
    var caps_old = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo",
        \\  "models":[{
        \\    "id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text",
        \\    "supports_rgba":true,"supports_lora":true,"default_steps":8,
        \\    "sizes":{"multiple":16,"min_side":256,"max_side":3072,"max_pixels":4300800,"max_pixels_now":4300800,"max_ratio":6.0,"presets":[]}
        \\  }]}}
    );
    defer caps_old.deinit(gpa);
    const old_sz = sfmt.resolveEditSize(&caps_old, "qwen-image-2.1-turbo", 3840, 2160, null, null, null, false);
    try std.testing.expect(@as(u64, old_sz.width) * @as(u64, old_sz.height) > 3_211_264);
    try std.testing.expect(@as(u64, old_sz.width) * @as(u64, old_sz.height) <= 4_300_800);

    // 8. Director turn context line reports source 0 real size and largest edit now!
    const ctx_line = try sfmt.formatSourceContextLineAlloc(gpa, &caps, "qwen-image-2.1-turbo", 3840, 2160);
    defer gpa.free(ctx_line);
    try std.testing.expect(std.mem.startsWith(u8, ctx_line, "source 0: 3840x2160; largest edit now: "));
    const prepared = try studio.prepareTurnBodyWithImageAndSource(gpa, "{\"content\":\"warm sky\"}", .{}, .{}, &caps, ctx_line);
    defer gpa.free(prepared);
    try std.testing.expect(std.mem.find(u8, prepared, ctx_line) != null);
}
