//! Deterministic unit tests for `#111`:
//! - Writer, blind auditor, refiner, and layout extractor all resolve the thread's live
//!   model in one place (`Backend.completeForSession`), tracking mid-session model swaps.
//! - Non-vision thread model in `audit_image` reports the limitation clearly without
//!   silently swapping to `default_model`; an explicit `audit_model` is honored when set.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");
const v2 = @import("tools_v2.zig");

fn makeTinyPngAndB64(gpa: std.mem.Allocator) !struct { png: []u8, b64: []u8 } {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 128);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    errdefer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const b64 = try gpa.alloc(u8, enc_len);
    _ = std.base64.standard.Encoder.encode(b64, png_bytes);
    return .{ .png = png_bytes, .b64 = b64 };
}

test "imagine #111: writer, auditor, refiner, and layout extractor send thread model B and follow switch to C" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const img = try makeTinyPngAndB64(gpa);
    defer gpa.free(img.png);
    defer gpa.free(img.b64);

    var caps = try dc.parseCapabilities(gpa,
        \\{"llm":{"vision":true},"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\  {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_denoise":true}
        \\]}}
    );
    defer caps.deinit(gpa);

    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = img.b64,
        .session_model = "model-b-nemochonk",
        .model_vision = true,
    };
    defer mock.deinit();

    var ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-111",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer ctx.deinit(gpa);

    // 1. Writer (`generate_image` with `brief`) sends thread model B.
    mock.complete_reply = "{\"prompt\":\"A warm sunlit ceramic mug on oak wood.\",\"aspect\":\"1:1\"}";
    var r_gen1 = try v1.execute(gpa, &ctx, "generate_image", "{\"brief\":\"ceramic mug\"}");
    defer r_gen1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_gen1.exit_code);
    try std.testing.expectEqualStrings("model-b-nemochonk", mock.last_complete_model.?);

    // 2. Blind auditor (`audit_image`) sends thread model B with its own auditor prompt & schema.
    mock.complete_reply = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"clean\",\"recommended_op\":\"accept\"}";
    var r_aud1 = try director.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"ceramic mug\",\"checklist\":[\"ceramic mug\"]}");
    defer r_aud1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_aud1.exit_code);
    try std.testing.expectEqualStrings("model-b-nemochonk", mock.last_complete_model.?);
    try std.testing.expect(std.mem.find(u8, mock.last_complete_system.?, "independent, skeptical image auditor") != null);
    try std.testing.expect(mock.last_complete_response_format != null);

    // 3. Refiner (`refine_image`) sends thread model B.
    mock.complete_reply = "A detailed photograph of a ceramic mug on oak wood.";
    var r_ref1 = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref1.exit_code);
    try std.testing.expectEqualStrings("model-b-nemochonk", mock.last_complete_model.?);

    // 4. Layout extractor (`extract_layout_json`) sends thread model B.
    mock.complete_reply = "{\"high_level_description\":\"mug\",\"compositional_deconstruction\":{\"background\":\"oak\",\"elements\":[{\"type\":\"obj\",\"bbox\":[100,100,800,800],\"desc\":\"ceramic mug\"}]}}";
    var r_lay1 = try v2.execute(gpa, &ctx, "extract_layout_json", "{\"source\":\"1\"}");
    defer r_lay1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_lay1.exit_code);
    try std.testing.expectEqualStrings("model-b-nemochonk", mock.last_complete_model.?);

    // 5. Switch thread model live to C (simulating `POST /models/load` -> `setSessionModel`).
    mock.session_model = "model-c-heretic";

    mock.complete_reply = "{\"prompt\":\"A cobalt glass vase beside a sunlit window.\",\"aspect\":\"1:1\"}";
    var r_gen2 = try v1.execute(gpa, &ctx, "generate_image", "{\"brief\":\"cobalt glass vase\"}");
    defer r_gen2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_gen2.exit_code);
    try std.testing.expectEqualStrings("model-c-heretic", mock.last_complete_model.?);

    mock.complete_reply = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"clean\",\"recommended_op\":\"accept\"}";
    var r_aud2 = try director.execute(gpa, &ctx, "audit_image", "{\"source\":\"3\",\"request\":\"cobalt vase\",\"checklist\":[\"cobalt vase\"]}");
    defer r_aud2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_aud2.exit_code);
    try std.testing.expectEqualStrings("model-c-heretic", mock.last_complete_model.?);

    mock.complete_reply = "A detailed photograph of a cobalt glass vase.";
    var r_ref2 = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"3\"}");
    defer r_ref2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref2.exit_code);
    try std.testing.expectEqualStrings("model-c-heretic", mock.last_complete_model.?);

    mock.complete_reply = "{\"high_level_description\":\"vase\",\"compositional_deconstruction\":{\"background\":\"window\",\"elements\":[{\"type\":\"obj\",\"bbox\":[100,100,800,800],\"desc\":\"cobalt vase\"}]}}";
    var r_lay2 = try v2.execute(gpa, &ctx, "extract_layout_json", "{\"source\":\"3\"}");
    defer r_lay2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_lay2.exit_code);
    try std.testing.expectEqualStrings("model-c-heretic", mock.last_complete_model.?);
}

test "imagine #111: non-vision thread model skips audit clearly without silent swap, explicit audit_model honored" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const img = try makeTinyPngAndB64(gpa);
    defer gpa.free(img.png);
    defer gpa.free(img.b64);

    var caps = try dc.parseCapabilities(gpa,
        \\{"llm":{"vision":false},"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\  {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text"}
        \\]}}
    );
    defer caps.deinit(gpa);

    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = img.b64,
        .session_model = "text-only-coder-32b",
        .model_vision = false,
    };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-novis", "iters/iter_01.png", img.png);

    var ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-novis",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer ctx.deinit(gpa);

    // 1. Thread model has no vision -> audit reports clearly and makes ZERO `/complete` calls (no silent swap!).
    var r_skip = try director.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"cat\",\"checklist\":[\"cat\"]}");
    defer r_skip.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_skip.exit_code);
    try std.testing.expectEqual(@as(u32, 0), mock.complete_calls);
    try std.testing.expect(std.mem.find(u8, r_skip.output, "does not support vision") != null);
    try std.testing.expect(std.mem.find(u8, r_skip.output, "text-only-coder-32b") != null);

    // 2. Explicit audit_model configured on purpose (with vision) -> audit uses that model.
    ctx.audit_model = "dedicated-vision-auditor";
    mock.model_vision = true;
    mock.complete_reply = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"ok\",\"recommended_op\":\"accept\"}";
    var r_exp = try director.execute(gpa, &ctx, "audit_image", "{\"source\":\"1\",\"request\":\"cat\",\"checklist\":[\"cat\"]}");
    defer r_exp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_exp.exit_code);
    try std.testing.expectEqual(@as(u32, 1), mock.complete_calls);
    try std.testing.expectEqualStrings("dedicated-vision-auditor", mock.last_complete_model.?);
}
