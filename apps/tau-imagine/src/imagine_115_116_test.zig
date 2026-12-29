//! Deterministic unit tests for `#115` (edit audit compares with the current
//! request's starting source + parent fallback note) and `#116` (4096 max_tokens
//! for all prompt writers, truncated reply detection + retry, and brief fallback
//! reporting in tool output & `VersionRecord.used_fallback`).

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

fn makeSolidPng(gpa: Allocator, r: u8, g: u8, b: u8) ![]u8 {
    var px: [16 * 16 * 3]u8 = undefined;
    for (0..16 * 16) |i| px[i * 3 ..][0..3].* = .{ r, g, b };
    return protocol.png.encodeRgb(gpa, .{ .width = 16, .height = 16, .pixels = &px });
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

fn b64Alloc(gpa: Allocator, raw: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

test "#115: edit audit compares against request starting source (in-memory, after disk rebuild, 2nd try, and unreadable anchor fallback)" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Distinct solid-color PNGs so Image 1 URI uniquely identifies which picture the auditor received.
    const png_base = try makeSolidPng(gpa, 10, 20, 30);
    defer gpa.free(png_base);
    const png_req1_final = try makeSolidPng(gpa, 100, 110, 120);
    defer gpa.free(png_req1_final);
    const png_req2_try1 = try makeSolidPng(gpa, 200, 50, 50);
    defer gpa.free(png_req2_try1);
    const png_req2_try2 = try makeSolidPng(gpa, 50, 200, 50);
    defer gpa.free(png_req2_try2);

    const uri_base = try art.encodePngDataUri(gpa, png_base);
    defer gpa.free(uri_base);
    const uri_req1_final = try art.encodePngDataUri(gpa, png_req1_final);
    defer gpa.free(uri_req1_final);
    const uri_req2_try1 = try art.encodePngDataUri(gpa, png_req2_try1);
    defer gpa.free(uri_req2_try1);
    const uri_req2_try2 = try art.encodePngDataUri(gpa, png_req2_try2);
    defer gpa.free(uri_req2_try2);

    const b64_final = try b64Alloc(gpa, png_req1_final);
    defer gpa.free(b64_final);
    const b64_try1 = try b64Alloc(gpa, png_req2_try1);
    defer gpa.free(b64_try1);
    const b64_try2 = try b64Alloc(gpa, png_req2_try2);
    defer gpa.free(b64_try2);

    const resp_final = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":16,\"height\":16,\"seed\":1,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":1}}]}}", .{b64_final});
    defer gpa.free(resp_final);
    const resp_try1 = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":16,\"height\":16,\"seed\":2,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":2}}]}}", .{b64_try1});
    defer gpa.free(resp_try1);
    const resp_try2 = try gpa.print("{{\"model\":\"qwen-image-2.1-turbo\",\"width\":16,\"height\":16,\"seed\":3,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":3}}]}}", .{b64_try2});
    defer gpa.free(resp_try2);

    const queue = [_]?[]const u8{ resp_final, resp_try1, resp_try2 };
    var mb: mock_mod.MockBackend = .{
        .gpa = gpa,
        .image_raw_queue = &queue,
    };
    defer mb.deinit();
    try mb.backend().putArtifact(gpa, "s-115", "base.png", png_base);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);
    var ctx: v1.ToolContext = .{
        .io = io,
        .backend = mb.backend(),
        .caps = &caps,
        .session_id = "s-115",
        .taste_dir = tmp_abs,
    };
    defer ctx.deinit(gpa);

    // 1. Request 1: edit photo "0" -> iter 1; audit compares against base photo "0", then finish as final.
    {
        var e1 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"0\"],\"prompt\":\"cyberpunk night\",\"seed\":1}");
        defer e1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e1.exit_code);

        var a1 = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"cyberpunk night\",\"mode\":\"edit\"}");
        defer a1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a1.exit_code);
        try testing.expectEqual(@as(usize, 2), mb.last_complete_images.len);
        try testing.expectEqualStrings(uri_base, mb.last_complete_images[0]);
        try testing.expectEqualStrings(uri_req1_final, mb.last_complete_images[1]);

        var fin1 = try vdir.execute(gpa, &ctx, "finish_imagine", "{\"source\":\"1\",\"summary\":\"night city\"}");
        defer fin1.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), fin1.exit_code);
    }

    // 2. Request 2 (in-memory): beginRequest -> edit iter 1 -> iter 2; audit compares against iter 1 (NOT base "0")!
    ctx.tracker.beginRequest();
    {
        var e2 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"1\"],\"prompt\":\"add neon billboards\",\"seed\":2}");
        defer e2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e2.exit_code);

        var a2 = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"2\",\"request\":\"add neon billboards\",\"mode\":\"edit\"}");
        defer a2.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a2.exit_code);
        try testing.expectEqual(@as(usize, 2), mb.last_complete_images.len);
        try testing.expectEqualStrings(uri_req1_final, mb.last_complete_images[0]);
        try testing.expectEqualStrings(uri_req2_try1, mb.last_complete_images[1]);
    }

    // 3. Second try within Request 2: edit iter 2 -> iter 3; audit STILL compares against iter 1 (request source), NOT iter 2!
    {
        var e3 = try v1.execute(gpa, &ctx, "edit_image", "{\"sources\":[\"2\"],\"prompt\":\"bigger neon billboards\",\"seed\":3}");
        defer e3.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), e3.exit_code);

        var a3 = try vdir.execute(gpa, &ctx, "audit_image", "{\"source\":\"3\",\"request\":\"add neon billboards\",\"mode\":\"edit\"}");
        defer a3.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a3.exit_code);
        try testing.expectEqual(@as(usize, 2), mb.last_complete_images.len);
        try testing.expectEqualStrings(uri_req1_final, mb.last_complete_images[0]);
        try testing.expectEqualStrings(uri_req2_try2, mb.last_complete_images[1]);
    }

    // 4. Rebuild tracker from disk artifacts and re-audit iter 2 & iter 3: STILL compares against iter 1!
    var rebuilt_ctx: v1.ToolContext = .{
        .io = io,
        .backend = mb.backend(),
        .caps = &caps,
        .session_id = "s-115",
        .taste_dir = tmp_abs,
    };
    defer rebuilt_ctx.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mb.backend(), "s-115", &rebuilt_ctx.tracker);
    {
        var a2_disk = try vdir.execute(gpa, &rebuilt_ctx, "audit_image", "{\"source\":\"2\",\"request\":\"add neon billboards\",\"mode\":\"edit\"}");
        defer a2_disk.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a2_disk.exit_code);
        try testing.expectEqual(@as(usize, 2), mb.last_complete_images.len);
        try testing.expectEqualStrings(uri_req1_final, mb.last_complete_images[0]);

        var a3_disk = try vdir.execute(gpa, &rebuilt_ctx, "audit_image", "{\"source\":\"3\",\"request\":\"add neon billboards\",\"mode\":\"edit\"}");
        defer a3_disk.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a3_disk.exit_code);
        try testing.expectEqual(@as(usize, 2), mb.last_complete_images.len);
        try testing.expectEqualStrings(uri_req1_final, mb.last_complete_images[0]);
        try testing.expectEqualStrings(uri_req2_try2, mb.last_complete_images[1]);
    }

    // 5. Fallback when request starting source ("1") cannot be read: audit iter 3 falls back to recorded parent ("2") and notes it!
    if (mb.files.fetchRemove("iters/iter_01.png")) |kv| {
        gpa.free(kv.key);
        gpa.free(kv.value);
    }
    {
        var a3_fb = try vdir.execute(gpa, &rebuilt_ctx, "audit_image", "{\"source\":\"3\",\"request\":\"add neon billboards\",\"mode\":\"edit\"}");
        defer a3_fb.deinit(gpa);
        try testing.expectEqual(@as(i32, 0), a3_fb.exit_code);
        try testing.expectEqual(@as(usize, 2), mb.last_complete_images.len);
        try testing.expectEqualStrings(uri_req2_try1, mb.last_complete_images[0]);
        try testing.expectEqualStrings(uri_req2_try2, mb.last_complete_images[1]);
        try testing.expect(std.mem.find(u8, a3_fb.output, "recorded parent '2'") != null);
    }
}

test "#116: plain-text writer gets 4096 tokens, retries a cut answer once, and reports fallback on double cut" {
    const gpa = testing.allocator;
    const io = testing.io;

    const png_stub = try makeSolidPng(gpa, 80, 90, 100);
    defer gpa.free(png_stub);
    const png_b64 = try b64Alloc(gpa, png_stub);
    defer gpa.free(png_b64);

    var caps = try makeCaps(gpa);
    defer caps.deinit(gpa);

    // 1. Cut answer (`finish_reason = "length"`), then a good one -> 2 calls, 4096 max_tokens, good prompt cached, `used_fallback == false`.
    {
        const replies = [_]mock_mod.MockCompleteReply{
            .{ .content = "{\"prompt\":\"A futuristic flight HUD overlaid on the night city with translucent cyan pitch ladder and", .completion_tokens = 4096, .finish_reason = "length" },
            .{ .content = "{\"prompt\":\"Add a crisp translucent cyan flight HUD overlay with pitch ladder and compass across the night skyline.\"}", .completion_tokens = 320, .finish_reason = "stop" },
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .png_b64 = png_b64,
            .complete_meta_queue = &replies,
        };
        defer mb.deinit();

        var cache: pwriter.PromptCache = .{};
        defer cache.deinit(gpa);

        var wp = try pwriter.writePrompt(gpa, io, mb.backend(), &caps, null, &cache, .{
            .session_id = "s-116",
            .brief = "add a flight HUD",
            .model_id = "qwen-image-2.1-turbo",
            .is_edit = false,
        });
        defer wp.deinit(gpa);

        try testing.expectEqual(@as(u32, 2), mb.complete_calls);
        try testing.expectEqual(@as(?u32, 4096), mb.last_complete_max_tokens);
        try testing.expect(!wp.used_fallback);
        try testing.expectEqualStrings("Add a crisp translucent cyan flight HUD overlay with pitch ladder and compass across the night skyline.", wp.prompt);
        try testing.expectEqual(@as(usize, 1), cache.entries.items.len);
    }

    // 2. Two cut answers in a row (one via finish_reason="length", one via completion_tokens==4096 with null finish_reason):
    //    never caches, falls back to the brief verbatim, tool output notes it, and saved VersionRecord has `used_fallback: true`.
    {
        const replies = [_]mock_mod.MockCompleteReply{
            .{ .content = "A detailed cockpit HUD with glowing green", .completion_tokens = 4096, .finish_reason = "length" },
            .{ .content = "Still rambling until token cap", .completion_tokens = 4096, .finish_reason = null },
        };
        var mb: mock_mod.MockBackend = .{
            .gpa = gpa,
            .png_b64 = png_b64,
            .complete_meta_queue = &replies,
        };
        defer mb.deinit();

        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        var ctx: v1.ToolContext = .{
            .io = io,
            .backend = mb.backend(),
            .caps = &caps,
            .session_id = "s-116-fb",
            .taste_dir = tmp_abs,
        };
        defer ctx.deinit(gpa);

        var out = try v1.execute(gpa, &ctx, "generate_image", "{\"brief\":\"add a flight HUD\",\"model\":\"qwen-image-2.1-turbo\",\"seed\":7}");
        defer out.deinit(gpa);

        try testing.expectEqual(@as(i32, 0), out.exit_code);
        try testing.expectEqual(@as(u32, 2), mb.complete_calls);
        try testing.expectEqual(@as(?u32, 4096), mb.last_complete_max_tokens);
        try testing.expectEqual(@as(usize, 0), ctx.prompt_cache.entries.items.len);
        try testing.expect(std.mem.find(u8, out.output, "prompt writer fell back to brief as-is") != null);
        try testing.expect(std.mem.find(u8, mb.last_image_body.?, "\"prompt\":\"add a flight HUD\"") != null);

        var ver = (try dstore.loadVersionRecord(gpa, mb.backend(), "s-116-fb", 1)).?;
        defer ver.deinit();
        try testing.expectEqual(@as(?bool, true), ver.record.used_fallback);
        try testing.expectEqualStrings("add a flight HUD", ver.record.prompt);
    }
}
