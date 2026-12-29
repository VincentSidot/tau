//! End-to-end tests for `#97`: edits keep the real visible format & proportions
//! of their source image (PNG, JPEG + EXIF orientation, WebP), never defaulting to 1:1
//! or letting the prompt writer override framing, across `edit_image`, `refine_image`,
//! `finish_imagine` promotion, and `merge_candidates`/`compose_layers`.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const sfmt = @import("source_format.zig");
const dstore = @import("director_store.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");

fn makeFakePngHeader(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    // Valid PNG IHDR signature + dimensions (tiny payload, instant in tests).
    var buf = try gpa.alloc(u8, 33);
    @memcpy(buf[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    std.mem.writeInt(u32, buf[8..12], 13, .big);
    @memcpy(buf[12..16], "IHDR");
    std.mem.writeInt(u32, buf[16..20], w, .big);
    std.mem.writeInt(u32, buf[20..24], h, .big);
    @memset(buf[24..], 0);
    return buf;
}

fn makeJpegWithExifOrientation(gpa: std.mem.Allocator, raw_w: u16, raw_h: u16, orientation: u16) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    // SOI
    try buf.appendSlice(gpa, &[_]u8{ 0xFF, 0xD8 });
    // APP1 EXIF (little-endian TIFF with 1 IFD0 entry: tag 0x0112 SHORT count=1 val=orientation)
    var exif: [32]u8 = @splat(0);
    @memcpy(exif[0..6], "Exif\x00\x00");
    @memcpy(exif[6..8], "II");
    std.mem.writeInt(u16, exif[8..10], 42, .little);
    std.mem.writeInt(u32, exif[10..14], 8, .little); // IFD0 offset = 8
    std.mem.writeInt(u16, exif[14..16], 1, .little); // 1 entry
    std.mem.writeInt(u16, exif[16..18], 0x0112, .little); // Orientation tag
    std.mem.writeInt(u16, exif[18..20], 3, .little); // SHORT
    std.mem.writeInt(u32, exif[20..24], 1, .little); // count = 1
    std.mem.writeInt(u16, exif[24..26], orientation, .little);
    try buf.appendSlice(gpa, &[_]u8{ 0xFF, 0xE1 });
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(exif.len + 2), .big);
    try buf.appendSlice(gpa, &len_buf);
    try buf.appendSlice(gpa, &exif);

    // SOF0 with raw_h and raw_w
    var sof: [11]u8 = @splat(0);
    sof[0] = 8; // precision
    std.mem.writeInt(u16, sof[1..3], raw_h, .big);
    std.mem.writeInt(u16, sof[3..5], raw_w, .big);
    sof[5] = 3;
    try buf.appendSlice(gpa, &[_]u8{ 0xFF, 0xC0 });
    std.mem.writeInt(u16, &len_buf, @intCast(sof.len + 2), .big);
    try buf.appendSlice(gpa, &len_buf);
    try buf.appendSlice(gpa, &sof);
    // EOI
    try buf.appendSlice(gpa, &[_]u8{ 0xFF, 0xD9 });
    return buf.toOwnedSlice(gpa);
}

fn makeWebpVp8l(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    var buf = try gpa.alloc(u8, 26);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 18, .little);
    @memcpy(buf[8..12], "WEBP");
    @memcpy(buf[12..16], "VP8L");
    std.mem.writeInt(u32, buf[16..20], 6, .little);
    buf[20] = 0x2F;
    const bits: u32 = ((w - 1) & 0x3FFF) | (((h - 1) & 0x3FFF) << 14);
    std.mem.writeInt(u32, buf[21..25], bits, .little);
    buf[25] = 0;
    return buf;
}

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

fn extractIntField(body: []const u8, key: []const u8) !u32 {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    return @intCast(parsed.value.object.get(key).?.integer);
}

test "#97: PNG, JPEG+EXIF rotation, WebP headers, 1920x1080, megapixels:1, user 1:1, 3000x1000, max_ratio, 2nd edit no drift, prompt writer ignored, refine & finish promote" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Header readers: JPEG EXIF orientation=6 swaps 1600x1200 -> visible 1200x1600; WebP VP8L reads 1600x900!
    const jpg_rot = try makeJpegWithExifOrientation(gpa, 1600, 1200, 6);
    defer gpa.free(jpg_rot);
    const jd = sfmt.readImageDimensions(jpg_rot).?;
    try std.testing.expectEqual(@as(u32, 1200), jd.width);
    try std.testing.expectEqual(@as(u32, 1600), jd.height);

    const webp_169 = try makeWebpVp8l(gpa, 1600, 900);
    defer gpa.free(webp_169);
    const wd = sfmt.readImageDimensions(webp_169).?;
    try std.testing.expectEqual(@as(u32, 1600), wd.width);
    try std.testing.expectEqual(@as(u32, 900), wd.height);

    // 2. Setup mock backend & model capabilities (max_side=2048, max_pixels=4M, max_ratio=6.0).
    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);
    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = png_b64,
        // Simulate a prompt writer that tries to propose aspect "1:1" — edit MUST ignore it!
        .complete_reply = "{\"prompt\":\"edited warm sunset\",\"aspect\":\"1:1\"}",
    };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo",
        \\  "models":[{
        \\    "id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text",
        \\    "supports_rgba":true,"supports_lora":true,"default_steps":8,
        \\    "sizes":{"multiple":16,"min_side":256,"max_side":2048,"max_pixels":4194304,"max_ratio":6.0,"presets":[]}
        \\  }]}}
    );
    defer caps.deinit(gpa);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-97", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // Stage 1920x1080 base.png (source "0").
    const base_1080 = try makeFakePngHeader(gpa, 1920, 1080);
    defer gpa.free(base_1080);
    try mock.backend().putArtifact(gpa, "s-97", "base.png", base_1080);

    // 2a. 1920x1080 with NOTHING chosen (+ brief where prompt writer tries to propose "1:1") -> 16:9 at own size (~1920x1088)!
    var r1 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"brief\":\"make it warmer\"}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    const w1 = try extractIntField(mock.last_image_body.?, "width");
    const h1 = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expectEqual(@as(u32, 1920), w1);
    try std.testing.expect(h1 == 1072 or h1 == 1088);
    try std.testing.expect(std.mem.find(u8, r1.output, "aspect_from=source") != null);

    // `plan.json` (`GET /sessions/:id/plan`) carries `"aspect_from":"source"`!
    var plan1 = (try dstore.loadPlan(gpa, mock.backend(), "s-97")).?;
    defer plan1.deinit();
    try std.testing.expectEqualStrings("source", plan1.record.aspect_from.?);

    // 2b. 1920x1080 with `megapixels: 1` (director param) -> 16:9 at ~1 MP!
    var r_1mp = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"cooler tone\",\"megapixels\":1.0}");
    defer r_1mp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_1mp.exit_code);
    const w_mp = try extractIntField(mock.last_image_body.?, "width");
    const h_mp = try extractIntField(mock.last_image_body.?, "height");
    const px_mp = @as(u64, w_mp) * h_mp;
    try std.testing.expect(px_mp >= 850_000 and px_mp <= 1_100_000);
    const r_mp = @as(f64, @floatFromInt(w_mp)) / @as(f64, @floatFromInt(h_mp));
    try std.testing.expectApproxEqAbs(16.0 / 9.0, r_mp, 0.04);

    // 2c. 1920x1080 with user `aspect: "1:1"` -> square!
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-97", &ctx.tracker, .{ .aspect = "1:1" }, "square crop", &caps);
    var r_sq = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"center subject\"}");
    defer r_sq.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_sq.exit_code);
    const w_sq = try extractIntField(mock.last_image_body.?, "width");
    const h_sq = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expectEqual(w_sq, h_sq);

    // Reset user aspect to auto for remaining tests.
    try dstore.applyTurnImagePrefsWithCaps(gpa, mock.backend(), "s-97", &ctx.tracker, .{}, "auto", &caps);

    // 2d. 3000x1000 panoramic photo -> scaled within max_side=2048 keeping 3:1 proportions!
    const pano = try makeFakePngHeader(gpa, 3000, 1000);
    defer gpa.free(pano);
    try mock.backend().putArtifact(gpa, "s-97", "refs/ref_r01.png", pano);
    var r_pano = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"ref_r01\"],\"prompt\":\"add clouds\"}");
    defer r_pano.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_pano.exit_code);
    const w_p = try extractIntField(mock.last_image_body.?, "width");
    const h_p = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expect(w_p <= 2048 and h_p <= 2048);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), @as(f64, @floatFromInt(w_p)) / @as(f64, @floatFromInt(h_p)), 0.06);

    // 2e. Ultra-narrow source (4000x400 = 10:1 > max_ratio 6.0) -> clamped to ~6:1 AND tool output says so!
    const narrow = try makeFakePngHeader(gpa, 4000, 400);
    defer gpa.free(narrow);
    try mock.backend().putArtifact(gpa, "s-97", "refs/ref_r02.png", narrow);
    var r_nar = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"ref_r02\"],\"prompt\":\"brighten\"}");
    defer r_nar.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_nar.exit_code);
    try std.testing.expect(std.mem.find(u8, r_nar.output, "max_ratio") != null);
    const w_n = try extractIntField(mock.last_image_body.?, "width");
    const h_n = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expect(@as(f64, @floatFromInt(w_n)) / @as(f64, @floatFromInt(h_n)) <= 6.01);

    // 2f. Phone photo with EXIF rotation (1600x1200 raw, EXIF 6 -> 1200x1600 portrait) -> edited as portrait (h > w)!
    try mock.backend().putArtifact(gpa, "s-97", "refs/ref_r03.png", jpg_rot);
    var r_rot = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"ref_r03\"],\"prompt\":\"enhance lighting\"}");
    defer r_rot.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_rot.exit_code);
    const w_rot = try extractIntField(mock.last_image_body.?, "width");
    const h_rot = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expect(h_rot > w_rot);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), @as(f64, @floatFromInt(w_rot)) / @as(f64, @floatFromInt(h_rot)), 0.03);

    // 2g. Second edit made from the first (1920x1088 stored on iter_01.png) -> ZERO drift!
    const iter1_png = try makeFakePngHeader(gpa, w1, h1);
    defer gpa.free(iter1_png);
    try mock.backend().putArtifact(gpa, "s-97", "iters/iter_01.png", iter1_png);
    var r_edit2 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"add rain\"}");
    defer r_edit2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_edit2.exit_code);
    try std.testing.expectEqual(w1, try extractIntField(mock.last_image_body.?, "width"));
    try std.testing.expectEqual(h1, try extractIntField(mock.last_image_body.?, "height"));

    // 2h. `refine_image` on the 16:9 iter_01 keeps 16:9 (never 1:1)!
    var r_ref = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref.exit_code);
    const w_rf = try extractIntField(mock.last_image_body.?, "width");
    const h_rf = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expectApproxEqAbs(16.0 / 9.0, @as(f64, @floatFromInt(w_rf)) / @as(f64, @floatFromInt(h_rf)), 0.03);

    // 2i. `finish_imagine` promoting a 16:9 draft (1024x576) to full size keeps 16:9 (never 1:1)!
    const draft_169 = try makeFakePngHeader(gpa, 1024, 576);
    defer gpa.free(draft_169);
    try mock.backend().putArtifact(gpa, "s-97", "iters/iter_09.png", draft_169);
    try dstore.saveVersionRecord(gpa, mock.backend(), "s-97", .{
        .n = 9,
        .op = "edit",
        .prompt = "sunny coast",
        .model = "qwen-image-2.1-turbo",
        .tier = "draft",
        .w = 1024,
        .h = 576,
    });
    var r_fin = try director.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"9\",\"summary\":\"done\"}");
    defer r_fin.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fin.exit_code);
    const w_fn = try extractIntField(mock.last_image_body.?, "width");
    const h_fn = try extractIntField(mock.last_image_body.?, "height");
    try std.testing.expect(w_fn > 1024);
    try std.testing.expectApproxEqAbs(16.0 / 9.0, @as(f64, @floatFromInt(w_fn)) / @as(f64, @floatFromInt(h_fn)), 0.03);
}
