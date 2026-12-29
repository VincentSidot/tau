//! Dedicated unit tests for ticket `#113`:
//! - Edit depth counts from the picture the current user request starts from (not `base.png`),
//!   surviving disk rebuilds (`rebuildTrackerFromArtifacts`) and explicit user anchors (`beginRequest`).
//! - Within one user request, the 3rd chained non-region retry is refused and names THAT request's
//!   starting source (never hardcoded `"0"`).
//! - Cumulative `depth` since the original image stays truthfully recorded on version JSONs.
//! - Four `region` edits in a row pass without hitting the anti-drift guard, and pixels outside
//!   the edited region remain byte-for-byte identical to the source image.
//! - System prompt aligns with the request-relative rule and recommends `rgba: true` + `compose_layers`
//!   for overlays (HUD, title, logo).

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const director = @import("tools_director.zig");

const caps_region_json: []const u8 =
    \\{
    \\  "image": {
    \\    "enabled": true,
    \\    "region_edit": true,
    \\    "default_model": "qwen-image-2.1-turbo",
    \\    "models": [
    \\      {
    \\        "id": "qwen-image-2.1-turbo",
    \\        "family": "Qwen-Image-2.1",
    \\        "prompt_format": "natural_text",
    \\        "supports_lora": true,
    \\        "supports_rgba": true,
    \\        "supports_region": true,
    \\        "default_steps": 6,
    \\        "sizes": {
    \\          "multiple": 16,
    \\          "min_side": 16,
    \\          "max_side": 2560,
    \\          "max_pixels": 4300000,
    \\          "max_ratio": 4.0
    \\        }
    \\      }
    \\    ]
    \\  }
    \\}
;

fn makePatternPng(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const pix = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(pix);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = (y * w + x) * 3;
            pix[off + 0] = @intCast((x * 13 + 7) % 251);
            pix[off + 1] = @intCast((y * 17 + 11) % 251);
            pix[off + 2] = @intCast(((x + y) * 9 + 3) % 251);
        }
    }
    return art.png.encodePngRgb(gpa, .{ .width = w, .height = h, .pixels = pix });
}

fn makeSolidRgbPng(gpa: std.mem.Allocator, w: u32, h: u32, r: u8, g: u8, b: u8) ![]u8 {
    const pix = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(pix);
    for (0..@as(usize, w) * h) |i| {
        pix[i * 3 + 0] = r;
        pix[i * 3 + 1] = g;
        pix[i * 3 + 2] = b;
    }
    return art.png.encodePngRgb(gpa, .{ .width = w, .height = h, .pixels = pix });
}

fn encodeRawB64(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    _ = std.base64.standard.Encoder.encode(out, raw);
    return out;
}

test "#113.1+#113.5: three finished user requests in a row edit 0->1->2->3 (in-memory and after disk rebuild) while preserving cumulative depth" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const base_png = try makePatternPng(gpa, 16, 16);
    defer gpa.free(base_png);
    const out_png = try makeSolidRgbPng(gpa, 16, 16, 40, 120, 200);
    defer gpa.free(out_png);
    const out_b64 = try encodeRawB64(gpa, out_png);
    defer gpa.free(out_b64);

    var caps = try dc.parseCapabilities(gpa, caps_region_json);
    defer caps.deinit(gpa);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = out_b64 };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-113-seq", "base.png", base_png);

    // Request 1: "make it cyberpunk" (0 -> 1, finish 1)
    {
        var ctx1: v1.ToolContext = .{ .io = io, .session_id = "s-113-seq", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
        defer ctx1.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-113-seq", &ctx1.tracker);
        ctx1.tracker.beginRequest();

        var e1 = try v1.execute(gpa, &ctx1, "edit_image", "{\"prompt\":\"make it cyberpunk\",\"sources\":[\"0\"]}");
        defer e1.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), e1.exit_code);

        var f1 = try director.execute(gpa, &ctx1, "finish_imagine", "{\"source\":\"1\",\"summary\":\"cyberpunk city\"}");
        defer f1.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), f1.exit_code);
    }

    // Request 2: "change the buildings" (rebuild from disk, 1 -> 2, finish 2)
    {
        var ctx2: v1.ToolContext = .{ .io = io, .session_id = "s-113-seq", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
        defer ctx2.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-113-seq", &ctx2.tracker);
        ctx2.tracker.beginRequest();

        var e2 = try v1.execute(gpa, &ctx2, "edit_image", "{\"prompt\":\"change the buildings\",\"sources\":[\"1\"]}");
        defer e2.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), e2.exit_code);

        var f2 = try director.execute(gpa, &ctx2, "finish_imagine", "{\"source\":\"2\",\"summary\":\"updated buildings\"}");
        defer f2.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), f2.exit_code);
    }

    // Request 3 (after full rebuild from disk, even WITHOUT calling beginRequest, because iter 2 is status="final"!):
    // "add a flight HUD" edits picture 2 -> iter 3 cleanly!
    {
        var ctx3: v1.ToolContext = .{ .io = io, .session_id = "s-113-seq", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
        defer ctx3.deinit(gpa);
        try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-113-seq", &ctx3.tracker);

        var e3 = try v1.execute(gpa, &ctx3, "edit_image", "{\"prompt\":\"add a flight HUD\",\"sources\":[\"2\"]}");
        defer e3.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), e3.exit_code);

        var f3 = try director.execute(gpa, &ctx3, "finish_imagine", "{\"source\":\"3\",\"summary\":\"added HUD\"}");
        defer f3.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), f3.exit_code);

        // Request 4 in-memory (same ToolContext, without rebuild): edits `"final"` -> iter 4 cleanly!
        var e4 = try v1.execute(gpa, &ctx3, "edit_image", "{\"prompt\":\"brighten cockpit lights\",\"sources\":[\"final\"]}");
        defer e4.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), e4.exit_code);
    }

    // Cumulative wear depth since base.png is preserved truthfully on every version JSON (1, 2, 3, 4)!
    var v1_rec = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-113-seq", 1)).?;
    defer v1_rec.deinit();
    var v2_rec = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-113-seq", 2)).?;
    defer v2_rec.deinit();
    var v3_rec = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-113-seq", 3)).?;
    defer v3_rec.deinit();
    var v4_rec = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-113-seq", 4)).?;
    defer v4_rec.deinit();

    try std.testing.expectEqual(@as(u32, 1), v1_rec.record.depth);
    try std.testing.expectEqual(@as(u32, 2), v2_rec.record.depth);
    try std.testing.expectEqual(@as(u32, 3), v3_rec.record.depth);
    try std.testing.expectEqual(@as(u32, 4), v4_rec.record.depth);
    try std.testing.expectEqualStrings("final", v1_rec.record.status);
    try std.testing.expectEqualStrings("final", v2_rec.record.status);
    try std.testing.expectEqualStrings("final", v3_rec.record.status);
}

test "#113.2: within one request, 3rd chained retry is refused and explicitly names THIS request's source (not '0')" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const base_png = try makePatternPng(gpa, 16, 16);
    defer gpa.free(base_png);
    const out_png = try makeSolidRgbPng(gpa, 16, 16, 80, 90, 100);
    defer gpa.free(out_png);
    const out_b64 = try encodeRawB64(gpa, out_png);
    defer gpa.free(out_b64);

    var caps = try dc.parseCapabilities(gpa, caps_region_json);
    defer caps.deinit(gpa);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = out_b64 };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-113-lim", "base.png", base_png);

    // Seed two finished requests: 0 -> 1 (final) -> 2 (final).
    {
        var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-113-lim", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
        defer ctx.deinit(gpa);
        var e1 = try v1.execute(gpa, &ctx, "edit_image", "{\"prompt\":\"step 1\",\"sources\":[\"0\"]}");
        defer e1.deinit(gpa);
        var f1 = try director.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"1\",\"summary\":\"done 1\"}");
        defer f1.deinit(gpa);
        var e2 = try v1.execute(gpa, &ctx, "edit_image", "{\"prompt\":\"step 2\",\"sources\":[\"1\"]}");
        defer e2.deinit(gpa);
        var f2 = try director.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"2\",\"summary\":\"done 2\"}");
        defer f2.deinit(gpa);
    }

    // Request 3 rebuilt from disk starting from accepted source "2":
    var ctx3: v1.ToolContext = .{ .io = io, .session_id = "s-113-lim", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx3.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-113-lim", &ctx3.tracker);
    ctx3.tracker.beginRequest();

    // Retry 1 in Request 3 (2 -> 3): allowed.
    var r1 = try v1.execute(gpa, &ctx3, "edit_image", "{\"prompt\":\"try 1 on 2\",\"sources\":[\"2\"]}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);

    // Retry 2 in Request 3 (3 -> 4): allowed.
    var r2 = try v1.execute(gpa, &ctx3, "edit_image", "{\"prompt\":\"try 2 on 3\",\"sources\":[\"3\"]}");
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r2.exit_code);

    // Retry 3 in Request 3 (4 -> refused): MUST fail before calling GPU and MUST name source "2", NOT "0"!
    const calls_before = mock.image_calls;
    var r3 = try v1.execute(gpa, &ctx3, "edit_image", "{\"prompt\":\"try 3 on 4\",\"sources\":[\"4\"]}");
    defer r3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r3.exit_code);
    try std.testing.expectEqual(calls_before, mock.image_calls);
    try std.testing.expect(std.mem.find(u8, r3.output, "source \"2\"") != null);
    try std.testing.expect(std.mem.find(u8, r3.output, "source \"0\"") == null);

    // Forking back from source "2" with consolidated instructions succeeds cleanly!
    var r_fork = try v1.execute(gpa, &ctx3, "edit_image", "{\"prompt\":\"consolidated on 2\",\"sources\":[\"2\"]}");
    defer r_fork.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fork.exit_code);
    try std.testing.expectEqual(calls_before + 1, mock.image_calls);

    // Also verify pointing at a non-final earlier picture ("3") in a brand-new user request resets anchor to "3":
    var ctx4: v1.ToolContext = .{ .io = io, .session_id = "s-113-lim", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx4.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-113-lim", &ctx4.tracker);
    ctx4.tracker.beginRequest();

    var n1 = try v1.execute(gpa, &ctx4, "edit_image", "{\"prompt\":\"resume from 3\",\"sources\":[\"3\"]}");
    defer n1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), n1.exit_code);
    var n2 = try v1.execute(gpa, &ctx4, "edit_image", "{\"prompt\":\"second on 6\",\"sources\":[\"6\"]}");
    defer n2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), n2.exit_code);
    var n3 = try v1.execute(gpa, &ctx4, "edit_image", "{\"prompt\":\"third on 7\",\"sources\":[\"7\"]}");
    defer n3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), n3.exit_code);
    try std.testing.expect(std.mem.find(u8, n3.output, "source \"3\"") != null);
    try std.testing.expect(std.mem.find(u8, n3.output, "source \"0\"") == null);
}

test "#113.3: four region edits in a row pass and pixels outside the edited region stay identical to the source" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const src_png = try makePatternPng(gpa, 16, 16);
    defer gpa.free(src_png);
    var src_rgb = try art.png.decodePngRgb(gpa, src_png);
    defer src_rgb.deinit(gpa);

    // Backend returns a completely different solid red image (250, 10, 20) across the entire 16x16 frame
    // to prove that `tau-imagine` strictly preserves every pixel outside the requested region.
    const edited_full_png = try makeSolidRgbPng(gpa, 16, 16, 250, 10, 20);
    defer gpa.free(edited_full_png);
    const edited_b64 = try encodeRawB64(gpa, edited_full_png);
    defer gpa.free(edited_b64);

    var caps = try dc.parseCapabilities(gpa, caps_region_json);
    defer caps.deinit(gpa);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = edited_b64 };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-113-reg", "base.png", src_png);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-113-reg", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // Chain 4 region edits in a row within the SAME request: 0 -> 1 -> 2 -> 3 -> 4!
    // Region [250, 250, 750, 750] on 16x16 maps exactly to pixels y in [4..12), x in [4..12).
    const sources = [_][]const u8{ "0", "1", "2", "3" };
    for (sources, 0..) |src_id, idx| {
        const args_json = try gpa.print(
            "{{\"prompt\":\"local fix {d}\",\"sources\":[\"{s}\"],\"region\":[250,250,750,750]}}",
            .{ idx + 1, src_id },
        );
        defer gpa.free(args_json);
        var res = try v1.execute(gpa, &ctx, "edit_image", args_json);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    }

    // Verify every saved region iteration has op="region" and cumulative depth=0 (did not increment).
    var v4 = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-113-reg", 4)).?;
    defer v4.deinit();
    try std.testing.expectEqualStrings("region", v4.record.op);
    try std.testing.expectEqual(@as(u32, 0), v4.record.depth);

    // Verify pixel-level preservation after 4 chained region edits:
    // - Outside [4..12) x [4..12): byte-for-byte identical to original `src_rgb`.
    // - Inside [4..12) x [4..12): updated to (250, 10, 20).
    const saved4_png = try mock.backend().getArtifact(gpa, "s-113-reg", "iters/iter_04.png");
    defer gpa.free(saved4_png);
    var saved4_rgb = try art.png.decodePngRgb(gpa, saved4_png);
    defer saved4_rgb.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 16), saved4_rgb.width);
    try std.testing.expectEqual(@as(u32, 16), saved4_rgb.height);
    for (0..16) |y| {
        for (0..16) |x| {
            const off = (y * 16 + x) * 3;
            const inside = (y >= 4 and y < 12 and x >= 4 and x < 12);
            if (inside) {
                try std.testing.expectEqual(@as(u8, 250), saved4_rgb.pixels[off + 0]);
                try std.testing.expectEqual(@as(u8, 10), saved4_rgb.pixels[off + 1]);
                try std.testing.expectEqual(@as(u8, 20), saved4_rgb.pixels[off + 2]);
            } else {
                try std.testing.expectEqual(src_rgb.pixels[off + 0], saved4_rgb.pixels[off + 0]);
                try std.testing.expectEqual(src_rgb.pixels[off + 1], saved4_rgb.pixels[off + 1]);
                try std.testing.expectEqual(src_rgb.pixels[off + 2], saved4_rgb.pixels[off + 2]);
            }
        }
    }

    // Even after rebuilding from disk mid-request, region edits remain exempt and do not block a 5th region edit
    // or a subsequent full edit on iter 4.
    var ctx_rebuilt: v1.ToolContext = .{ .io = io, .session_id = "s-113-reg", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx_rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-113-reg", &ctx_rebuilt.tracker);

    var r5 = try v1.execute(gpa, &ctx_rebuilt, "edit_image", "{\"prompt\":\"local fix 5\",\"sources\":[\"4\"],\"region\":[250,250,750,750]}");
    defer r5.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r5.exit_code);

    var full_after_reg = try v1.execute(gpa, &ctx_rebuilt, "edit_image", "{\"prompt\":\"full mood pass\",\"sources\":[\"5\"]}");
    defer full_after_reg.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), full_after_reg.exit_code);
}

test "#113.4+#113.6: system prompt aligns with request-relative edit depth and recommends transparent layer + compose_layers for overlays" {
    const gpa = std.testing.allocator;
    const prompt = try art.buildSystemPrompt(gpa, "edit", null);
    defer gpa.free(prompt);

    try std.testing.expect(std.mem.find(u8, prompt, "never go back before a picture the user") != null);
    try std.testing.expect(std.mem.find(u8, prompt, "region edits do not count") != null or std.mem.find(u8, prompt, "`region` edits do not count") != null);
    try std.testing.expect(std.mem.find(u8, prompt, "rgba: true") != null);
    try std.testing.expect(std.mem.find(u8, prompt, "compose_layers") != null);
    try std.testing.expect(std.mem.find(u8, prompt, "HUD") != null);
}
