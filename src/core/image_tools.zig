//! Native `tau imagine` image tool executor (`generate_image`, `edit_image`,
//! `inspect_region`, `compare_images`, `tau#12`).
//!
//! Bridges `tools.image.ArtifactStore` + `tools.image.png` + `llm.Client.postImage`
//! so every generated, edited, cropped, or compared image is persisted on disk and
//! attached directly to the `.tool` DAG node (`ToolResult.images`) for Qwen4 Vision.

const std = @import("std");
const llm = @import("llm");
const tools = @import("tools");
const imagine = @import("imagine.zig");

const Allocator = std.mem.Allocator;

/// One previously inspected `(source, bbox)` recorded for anti-re-zoom (`IoU > 0.6`).
pub const InspectRecord = struct {
    source: []u8,
    bbox: [4]u32,

    /// Releases owned source string.
    pub fn deinit(self: *InspectRecord, gpa: Allocator) void {
        gpa.free(self.source);
    }
};

/// Per-turn/session state for native image tools (anti-re-zoom tracker, capabilities & director guardrails).
pub const ImageToolContext = struct {
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    caps: *const llm.image_api.CapabilitiesInfo,
    inspected: std.ArrayList(InspectRecord) = .empty,
    tracker: imagine.DirectorTracker = .{},

    /// Releases recorded inspection and iteration tracking history.
    pub fn deinit(self: *ImageToolContext, gpa: Allocator) void {
        for (self.inspected.items) |*r| r.deinit(gpa);
        self.inspected.deinit(gpa);
        self.tracker.deinit(gpa);
    }
};

/// Dispatches one native image tool call (`generate_image`, `edit_image`, `inspect_region`, `compare_images`).
pub fn execute(
    gpa: Allocator,
    ctx: *ImageToolContext,
    client: llm.Client,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    if (std.mem.eql(u8, name, "generate_image")) {
        return execGenerateOrEdit(gpa, ctx, client, false, arguments_json);
    }
    if (std.mem.eql(u8, name, "edit_image")) {
        return execGenerateOrEdit(gpa, ctx, client, true, arguments_json);
    }
    if (std.mem.eql(u8, name, "inspect_region")) {
        return execInspectRegion(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "compare_images")) {
        return execCompareImages(gpa, ctx, arguments_json);
    }
    return .{
        .output = try gpa.print("error: unknown image tool '{s}'", .{name}),
        .exit_code = 1,
    };
}

fn execGenerateOrEdit(
    gpa: Allocator,
    ctx: *ImageToolContext,
    client: llm.Client,
    is_edit: bool,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        prompt: []const u8,
        model: ?[]const u8 = null,
        sources: ?[]const []const u8 = null,
        width: ?u32 = null,
        height: ?u32 = null,
        seed: ?u64 = null,
        n: ?u32 = null,
        steps: ?u32 = null,
        denoise: ?f32 = null,
        acceleration: ?[]const u8 = null,
        rgba: ?bool = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid JSON arguments for image tool"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;

    const prompt = std.mem.trim(u8, args.prompt, " \t\r\n");
    if (prompt.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: prompt must be non-empty"), .exit_code = 2 };
    }

    // Duplicate `(prompt, seed, width, height)` rejection (`tau#13`).
    const req_w = args.width orelse 1024;
    const req_h = args.height orelse 1024;
    if (args.seed) |sd| {
        if ((args.n orelse 1) == 1) {
            if (ctx.tracker.findDuplicate(prompt, sd, req_w, req_h)) |dup_n| {
                return .{
                    .output = try gpa.print("error: identical (prompt, seed={d}, {d}x{d}) already rendered as iteration {d}; change prompt or seed.", .{ sd, req_w, req_h, dup_n }),
                    .exit_code = 2,
                };
            }
        }
    }

    // Anti-drift edit-depth guard (`depth <= 2`, `tau#13`): warn/block chaining >= 3 edits linearly.
    var primary_parent_iter: ?u32 = null;
    if (is_edit) {
        if (args.sources) |srcs| {
            if (srcs.len > 0) {
                primary_parent_iter = std.fmt.parseInt(u32, srcs[0], 10) catch null;
                if (ctx.tracker.exceedsEditDepth(primary_parent_iter)) {
                    return .{
                        .output = try gpa.print("error: anti-drift guard blocked chaining onto source '{s}' (edit depth > {d}). Fork back from source \"0\" or an earlier clean iteration with consolidated instructions.", .{
                            srcs[0], imagine.max_edit_depth,
                        }),
                        .exit_code = 2,
                    };
                }
            }
        }
    }

    // 0 ms pre-GPU static Ideogram 4.6 JSON bbox validation.
    if (ctx.caps.isJsonBboxModel(args.model) or prompt[0] == '{') {
        var lint = try tools.image.lintIdeogramJson(gpa, prompt);
        defer lint.deinit(gpa);
        if (!lint.valid) {
            return .{
                .output = try gpa.print("error: Ideogram JSON bbox lint failed (0 ms GPU spent): {s}", .{lint.message}),
                .exit_code = 2,
            };
        }
    }

    var art = tools.image.ArtifactStore.init(gpa, ctx.io, ctx.store_dir, ctx.session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    // Resolve and base64-encode reference sources for `edit_image`.
    var ref_uris: std.ArrayList([]u8) = .empty;
    defer {
        for (ref_uris.items) |u| gpa.free(u);
        ref_uris.deinit(gpa);
    }
    if (is_edit) {
        const srcs = args.sources orelse {
            return .{ .output = try gpa.dupe(u8, "error: edit_image requires at least one entry in 'sources'"), .exit_code = 2 };
        };
        if (srcs.len == 0) {
            return .{ .output = try gpa.dupe(u8, "error: edit_image requires non-empty 'sources'"), .exit_code = 2 };
        }
        for (srcs) |s| {
            const path = try art.resolveSourcePath(gpa, s);
            defer gpa.free(path);
            const raw = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, gpa, .limited(32 << 20)) catch |err| {
                return .{ .output = try gpa.print("error: cannot read source '{s}' ({s}): {t}", .{ s, path, err }), .exit_code = 2 };
            };
            defer gpa.free(raw);
            try ref_uris.append(gpa, try tools.image.encodePngDataUri(gpa, raw));
        }
    }

    // Build upstream neutrino `/v1/images/{generations,edits}` JSON body.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try appendJsonStr(gpa, &body, prompt);
    if (args.model) |m| {
        if (m.len > 0) {
            try body.appendSlice(gpa, ",\"model\":");
            try appendJsonStr(gpa, &body, m);
        }
    }
    if (args.width) |w| try body.print(gpa, ",\"width\":{d}", .{w});
    if (args.height) |h| try body.print(gpa, ",\"height\":{d}", .{h});
    if (args.seed) |sd| try body.print(gpa, ",\"seed\":{d}", .{sd});
    if (args.n) |n_cnt| try body.print(gpa, ",\"n\":{d}", .{n_cnt});
    if (args.steps) |st| try body.print(gpa, ",\"steps\":{d}", .{st});
    if (args.denoise) |dn| try body.print(gpa, ",\"denoise\":{d:.3}", .{dn});
    if (args.rgba) |rg| try body.print(gpa, ",\"rgba\":{}", .{rg});
    if (args.acceleration) |acc| {
        if (std.mem.eql(u8, acc, "draft")) {
            try body.appendSlice(gpa, ",\"dicache\":\"fast\"");
        }
    }
    if (ref_uris.items.len > 0) {
        try body.appendSlice(gpa, ",\"images\":[");
        for (ref_uris.items, 0..) |u, idx| {
            if (idx > 0) try body.append(gpa, ',');
            try appendJsonStr(gpa, &body, u);
        }
        try body.append(gpa, ']');
    }
    try body.append(gpa, '}');

    const resp_json = client.postImage(gpa, is_edit, body.items) catch |err| {
        return .{ .output = try gpa.print("error: neutrino image request failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(resp_json);

    var resp_parsed = std.json.parseFromSlice(std.json.Value, gpa, resp_json, .{}) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid JSON response from neutrino /v1/images"), .exit_code = 1 };
    };
    defer resp_parsed.deinit();
    if (resp_parsed.value != .object) {
        return .{ .output = try gpa.dupe(u8, "error: unexpected non-object response from neutrino /v1/images"), .exit_code = 1 };
    }
    const ro = resp_parsed.value.object;
    const data_val = ro.get("data") orelse {
        return .{ .output = try gpa.print("error: neutrino image error: {s}", .{resp_json[0..@min(resp_json.len, 512)]}), .exit_code = 1 };
    };
    if (data_val != .array or data_val.array.items.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: empty data array from neutrino /v1/images"), .exit_code = 1 };
    }

    const model_used = if (ro.get("model")) |v| (if (v == .string) v.string else "unknown") else "unknown";
    const out_w: i64 = if (ro.get("width")) |v| (if (v == .integer) v.integer else 0) else 0;
    const out_h: i64 = if (ro.get("height")) |v| (if (v == .integer) v.integer else 0) else 0;
    const top_seed: i64 = if (ro.get("seed")) |v| (if (v == .integer) v.integer else 0) else 0;

    var out_imgs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out_imgs.items) |im| gpa.free(im);
        out_imgs.deinit(gpa);
    }
    var summary: std.ArrayList(u8) = .empty;
    defer summary.deinit(gpa);

    for (data_val.array.items, 0..) |item, idx| {
        if (item != .object) continue;
        const b64_v = item.object.get("b64_json") orelse continue;
        if (b64_v != .string) continue;
        const png_bytes = tools.image.decodeBase64OrDataUri(gpa, b64_v.string) catch continue;
        defer gpa.free(png_bytes);
        const item_seed: i64 = if (item.object.get("seed")) |sv| (if (sv == .integer) sv.integer else top_seed) else top_seed;

        const meta = try gpa.print("{{\"model\":\"{s}\",\"width\":{d},\"height\":{d},\"seed\":{d},\"edit\":{}}}", .{
            model_used, out_w, out_h, item_seed, is_edit,
        });
        defer gpa.free(meta);
        const iter_n = art.saveIteration(gpa, png_bytes, meta) catch |err| {
            return .{ .output = try gpa.print("error: failed to save iteration: {t}", .{err}), .exit_code = 1 };
        };
        try ctx.tracker.record(gpa, iter_n, prompt, if (item_seed >= 0) @intCast(item_seed) else 0, req_w, req_h, primary_parent_iter);
        try out_imgs.append(gpa, try tools.image.encodePngDataUri(gpa, png_bytes));
        if (idx > 0) try summary.append(gpa, '\n');
        try summary.print(gpa, "saved iteration {d} (iters/iter_{d:0>2}.png, model={s}, {d}x{d}, seed={d}) — image attached for visual inspection", .{
            iter_n, iter_n, model_used, out_w, out_h, item_seed,
        });
    }

    if (out_imgs.items.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: no valid PNG images decoded from neutrino response"), .exit_code = 1 };
    }
    return .{
        .output = try summary.toOwnedSlice(gpa),
        .images = try out_imgs.toOwnedSlice(gpa),
        .exit_code = 0,
    };
}

fn execInspectRegion(
    gpa: Allocator,
    ctx: *ImageToolContext,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        source: []const u8,
        bbox: [4]u32,
        question: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: inspect_region expects {\"source\":\"...\",\"bbox\":[y0,x0,y1,x1]}"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;
    if (args.bbox[0] >= args.bbox[2] or args.bbox[1] >= args.bbox[3] or args.bbox[2] > 1000 or args.bbox[3] > 1000) {
        return .{ .output = try gpa.dupe(u8, "error: bbox must be [y0,x0,y1,x1] within 0..1000 with y0<y1 and x0<x1"), .exit_code = 2 };
    }

    // Anti-re-zoom guard (`IoU > 0.6`).
    for (ctx.inspected.items) |prev| {
        if (std.mem.eql(u8, prev.source, args.source) and tools.image.bboxIoU(prev.bbox, args.bbox) > 0.6) {
            return .{
                .output = try gpa.print("refused: you already zoomed this region of source '{s}' (IoU > 0.6); re-inspecting yields nothing new.", .{args.source}),
                .exit_code = 0,
            };
        }
    }

    var art = tools.image.ArtifactStore.init(gpa, ctx.io, ctx.store_dir, ctx.session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const path = try art.resolveSourcePath(gpa, args.source);
    defer gpa.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(raw);

    var decoded = tools.image.png.decodePngRgb(gpa, raw) catch |err| {
        return .{ .output = try gpa.print("error: PNG decode failed for '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer decoded.deinit(gpa);

    var zoomed = tools.image.png.cropAndZoom(gpa, decoded, args.bbox, 384, 768) catch |err| {
        return .{ .output = try gpa.print("error: crop failed: {t}", .{err}), .exit_code = 1 };
    };
    defer zoomed.deinit(gpa);

    const out_png = tools.image.png.encodePngRgb(gpa, zoomed) catch |err| {
        return .{ .output = try gpa.print("error: PNG encode failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const crop_path = art.saveDerived(gpa, "inspect", out_png) catch null;
    defer if (crop_path) |p| gpa.free(p);

    try ctx.inspected.append(gpa, .{
        .source = try gpa.dupe(u8, args.source),
        .bbox = args.bbox,
    });

    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try tools.image.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("zoomed crop of source '{s}' bbox [{d},{d},{d},{d}] ({d}x{d}) attached", .{
            args.source, args.bbox[0], args.bbox[1], args.bbox[2], args.bbox[3], zoomed.width, zoomed.height,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

fn execCompareImages(
    gpa: Allocator,
    ctx: *ImageToolContext,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        sources: [2][]const u8,
        note: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: compare_images expects {\"sources\":[\"A\",\"B\"]}"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const srcs = parsed.value.sources;

    var art = tools.image.ArtifactStore.init(gpa, ctx.io, ctx.store_dir, ctx.session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const pa = try art.resolveSourcePath(gpa, srcs[0]);
    defer gpa.free(pa);
    const pb = try art.resolveSourcePath(gpa, srcs[1]);
    defer gpa.free(pb);

    const ra = std.Io.Dir.cwd().readFileAlloc(ctx.io, pa, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source A '{s}': {t}", .{ srcs[0], err }), .exit_code = 2 };
    };
    defer gpa.free(ra);
    const rb = std.Io.Dir.cwd().readFileAlloc(ctx.io, pb, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source B '{s}': {t}", .{ srcs[1], err }), .exit_code = 2 };
    };
    defer gpa.free(rb);

    var da = tools.image.png.decodePngRgb(gpa, ra) catch |err| {
        return .{ .output = try gpa.print("error: PNG decode failed for A '{s}': {t}", .{ srcs[0], err }), .exit_code = 2 };
    };
    defer da.deinit(gpa);
    var db = tools.image.png.decodePngRgb(gpa, rb) catch |err| {
        return .{ .output = try gpa.print("error: PNG decode failed for B '{s}': {t}", .{ srcs[1], err }), .exit_code = 2 };
    };
    defer db.deinit(gpa);

    var side = tools.image.png.composeSideBySide(gpa, da, db, 768) catch |err| {
        return .{ .output = try gpa.print("error: compare compose failed: {t}", .{err}), .exit_code = 1 };
    };
    defer side.deinit(gpa);

    const out_png = tools.image.png.encodePngRgb(gpa, side) catch |err| {
        return .{ .output = try gpa.print("error: PNG encode failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const cmp_path = art.saveDerived(gpa, "compare", out_png) catch null;
    defer if (cmp_path) |p| gpa.free(p);

    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try tools.image.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("side-by-side comparison attached: A (left) = '{s}', B (right) = '{s}' ({d}x{d})", .{
            srcs[0], srcs[1], side.width, side.height,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

fn appendJsonStr(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (c < 0x20) {
                    try out.print(gpa, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(gpa, c);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

const MockImageClient = struct {
    png_b64: []const u8,
    calls: u32 = 0,

    fn completeStream(_: *anyopaque, _: Allocator, _: llm.ChatRequest, _: ?llm.DeltaSink, _: *const std.atomic.Value(bool)) llm.Error!llm.CompletionResult {
        return error.NoMockReply;
    }

    fn postImage(ctx: *anyopaque, gpa: Allocator, _: bool, _: []const u8) llm.Error![]u8 {
        const self: *MockImageClient = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return try gpa.print(
            "{{\"model\":\"qwen-image-2.1-turbo\",\"width\":4,\"height\":4,\"seed\":42,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":42}}]}}",
            .{self.png_b64},
        );
    }

    fn client(self: *MockImageClient) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStream,
            .postImageFn = postImage,
        };
    }
};

test "image_tools generate_image, lintIdeogramJson, inspect_region anti-re-zoom, and compare_images" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base_path);

    // Build a valid 4x4 PNG and base64-encode it for the mock neutrino response.
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 180);
    const png_bytes = try tools.image.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const png_b64 = try gpa.alloc(u8, enc_len);
    defer gpa.free(png_b64);
    _ = std.base64.standard.Encoder.encode(png_b64, png_bytes);

    var mock: MockImageClient = .{ .png_b64 = png_b64 };
    var caps = try llm.image_api.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true},
        \\{"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false}
        \\]}}
    );
    defer caps.deinit(gpa);

    var ctx: ImageToolContext = .{ .io = io, .store_dir = base_path, .session_id = "s-img", .caps = &caps };
    defer ctx.deinit(gpa);

    // 1. generate_image saves iter_01.png and attaches data URI image.
    var r1 = try execute(gpa, &ctx, mock.client(), "generate_image", "{\"prompt\":\"a red mug\"}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r1.images.len);
    try std.testing.expect(std.mem.startsWith(u8, r1.images[0], "data:image/png;base64,"));
    try std.testing.expectEqual(@as(u32, 1), mock.calls);

    // 2. Ideogram JSON bbox lint blocks bad bbox before calling neutrino (mock.calls stays 1).
    var r_bad = try execute(gpa, &ctx, mock.client(), "generate_image",
        \\{"model":"ideogram-4.6","prompt":"{\"compositional_deconstruction\":{\"elements\":[{\"type\":\"text\",\"bbox\":[500,100,400,900],\"text\":\"BAD\"}]}}"}
    );
    defer r_bad.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_bad.exit_code);
    try std.testing.expectEqual(@as(u32, 1), mock.calls);

    // 3. inspect_region succeeds first time, refuses duplicate IoU > 0.6 second time.
    var r_ins1 = try execute(gpa, &ctx, mock.client(), "inspect_region", "{\"source\":\"1\",\"bbox\":[0,0,500,500]}");
    defer r_ins1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ins1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_ins1.images.len);

    var r_ins2 = try execute(gpa, &ctx, mock.client(), "inspect_region", "{\"source\":\"1\",\"bbox\":[10,10,490,490]}");
    defer r_ins2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), r_ins2.images.len);
    try std.testing.expect(std.mem.find(u8, r_ins2.output, "already zoomed") != null);

    // 4. compare_images composes A/B side-by-side.
    var r_cmp = try execute(gpa, &ctx, mock.client(), "compare_images", "{\"sources\":[\"1\",\"1\"]}");
    defer r_cmp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_cmp.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_cmp.images.len);
}
