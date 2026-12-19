//! Multimodal macro-batch host functions for `eval` (`#23`):
//! - `(img/generate {:prompt ... :seeds [...] | :n N :model ... :size ... :steps ...})`
//!   (single HTTP call / single `VramArbiter` lease -> `[ImageRef ...]` in `/void/self/media/`),
//! - `(img/edit {:image ref :prompt ... :mask ref? :denoise ... :seeds [...]})`,
//! - `(img/score img|[imgs] clause|[clauses])` (1-pass single or batch `images: [...]` `neutrino#144`),
//! - `(vram/workflow {:preset "image" | :rules [...]})` (`POST /v1/vram/workflows`).

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");
const eval_bridge = @import("eval_bridge.zig");

const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;
const EvalContext = eval_bridge.EvalContext;

/// Executes `(img/generate {:prompt "..." :seeds [101 202] | :n 2 ...})` in one HTTP macro-batch.
pub fn handleGenerate(ctx: EvalContext, aa: Allocator, args: []const Value, next_seq: *u32) EvalError!Value {
    if (args.len != 1 or args[0] != .map) {
        return makeErr(aa, "img/generate expects (img/generate {:prompt \"...\" :seeds [...] | :n N})");
    }
    const ms = args[0].map;
    const prompt_v = lisp.value.mapGet(ms, "prompt") orelse return makeErr(aa, "img/generate requires :prompt");
    if (prompt_v != .string or prompt_v.string.len == 0) return makeErr(aa, "img/generate :prompt must be non-empty string");

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(aa);
    try body.appendSlice(aa, "{\"prompt\":");
    try protocol.appendJsonString(aa, &body, prompt_v.string);
    try appendOptionalGenFields(aa, &body, ms);
    try body.appendSlice(aa, ",\"response_format\":\"b64_json\"}");

    const resp = ctx.client.postImage(ctx.gpa, false, body.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("img/generate failed: {t}", .{err}));
    };
    defer ctx.gpa.free(resp);
    return try storeGeneratedImages(ctx, aa, resp, next_seq, lisp.value.mapGet(ms, "seeds") != null or isMultiN(ms));
}

/// Executes `(img/edit {:image ref :prompt "..." :mask ref? :denoise 0.65 :seeds [...]})` in one HTTP call.
pub fn handleEdit(ctx: EvalContext, aa: Allocator, args: []const Value, next_seq: *u32) EvalError!Value {
    if (args.len != 1 or args[0] != .map) {
        return makeErr(aa, "img/edit expects (img/edit {:image ref :prompt \"...\" ...})");
    }
    const ms = args[0].map;
    const img_v = lisp.value.mapGet(ms, "image") orelse return makeErr(aa, "img/edit requires :image ImageRef");
    if (img_v != .image) return makeErr(aa, "img/edit :image must be an ImageRef");
    const prompt_v = lisp.value.mapGet(ms, "prompt") orelse return makeErr(aa, "img/edit requires :prompt");
    if (prompt_v != .string or prompt_v.string.len == 0) return makeErr(aa, "img/edit :prompt must be non-empty string");

    const data_uri = (try encodeMediaAsDataUri(ctx, aa, img_v.image.path)) orelse {
        return makeErr(aa, "img/edit could not read image bytes from /void/");
    };
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(aa);
    try body.appendSlice(aa, "{\"image\":");
    try protocol.appendJsonString(aa, &body, data_uri);
    try body.appendSlice(aa, ",\"prompt\":");
    try protocol.appendJsonString(aa, &body, prompt_v.string);
    if (lisp.value.mapGet(ms, "mask")) |mv| {
        if (mv == .image) {
            if (try encodeMediaAsDataUri(ctx, aa, mv.image.path)) |mask_uri| {
                try body.appendSlice(aa, ",\"mask\":");
                try protocol.appendJsonString(aa, &body, mask_uri);
            }
        }
    }
    if (lisp.value.mapGet(ms, "denoise")) |dv| {
        if (dv == .float) try body.print(aa, ",\"denoise\":{d:.3}", .{dv.float});
    }
    try appendOptionalGenFields(aa, &body, ms);
    try body.appendSlice(aa, ",\"response_format\":\"b64_json\"}");

    const resp = ctx.client.postImage(ctx.gpa, true, body.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("img/edit failed: {t}", .{err}));
    };
    defer ctx.gpa.free(resp);
    return try storeGeneratedImages(ctx, aa, resp, next_seq, lisp.value.mapGet(ms, "seeds") != null or isMultiN(ms));
}

/// Executes `(img/score img|[imgs] clause|[clauses])` via `POST /v1/vision/score`
/// (single image or 1-lease batch `images: [...]` `neutrino#144`).
pub fn handleScore(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 2) return makeErr(aa, "img/score expects (img/score img|[imgs] clause|[clauses])");
    var is_batch = false;
    var uris: std.ArrayList([]const u8) = .empty;
    errdefer uris.deinit(aa);
    if (args[0] == .image) {
        const uri = (try encodeMediaAsDataUri(ctx, aa, args[0].image.path)) orelse return makeErr(aa, "img/score image not found in /void/");
        try uris.append(aa, uri);
    } else if (args[0] == .vec) {
        is_batch = true;
        if (args[0].vec.len == 0 or args[0].vec.len > 8) return makeErr(aa, "img/score batch accepts 1..8 ImageRefs");
        for (args[0].vec) |v| {
            if (v != .image) return makeErr(aa, "img/score batch expects ImageRefs");
            const uri = (try encodeMediaAsDataUri(ctx, aa, v.image.path)) orelse return makeErr(aa, "img/score image not found in /void/");
            try uris.append(aa, uri);
        }
    } else {
        return makeErr(aa, "img/score first arg must be ImageRef or [ImageRef...]");
    }

    var clauses: std.ArrayList([]const u8) = .empty;
    errdefer clauses.deinit(aa);
    if (args[1] == .string) {
        try clauses.append(aa, args[1].string);
    } else if (args[1] == .vec) {
        for (args[1].vec) |v| {
            if (v == .string and v.string.len > 0) try clauses.append(aa, v.string);
        }
    }
    if (clauses.items.len == 0) return makeErr(aa, "img/score requires at least one clause string");

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(aa);
    try body.append(aa, '{');
    if (is_batch) {
        try body.appendSlice(aa, "\"images\":[");
        for (uris.items, 0..) |u, i| {
            if (i > 0) try body.append(aa, ',');
            try protocol.appendJsonString(aa, &body, u);
        }
        try body.appendSlice(aa, "],");
    } else {
        try body.appendSlice(aa, "\"image\":");
        try protocol.appendJsonString(aa, &body, uris.items[0]);
        try body.append(aa, ',');
    }
    try body.appendSlice(aa, "\"clauses\":[");
    for (clauses.items, 0..) |c, i| {
        if (i > 0) try body.append(aa, ',');
        try protocol.appendJsonString(aa, &body, c);
    }
    try body.appendSlice(aa, "]}");

    const resp = ctx.client.postVisionScore(ctx.gpa, body.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("img/score failed: {t}", .{err}));
    };
    defer ctx.gpa.free(resp);
    return lisp.value.fromJson(aa, resp) catch makeErr(aa, "img/score invalid JSON response");
}

/// Executes `(vram/workflow {:preset "image" | :rules [...]})` via `POST /v1/vram/workflows`.
pub fn handleVramWorkflow(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .map) {
        return makeErr(aa, "vram/workflow expects (vram/workflow {:preset \"image\" | :rules [...]})");
    }
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(aa);
    try lisp.value.toJson(aa, args[0], &body);
    const resp = ctx.client.postVramWorkflows(ctx.gpa, body.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("vram/workflow failed: {t}", .{err}));
    };
    defer ctx.gpa.free(resp);
    return lisp.value.fromJson(aa, resp) catch .{ .string = try aa.dupe(u8, resp) };
}

fn appendOptionalGenFields(aa: Allocator, body: *std.ArrayList(u8), ms: []const lisp.value.MapEntry) Allocator.Error!void {
    if (lisp.value.mapGet(ms, "model")) |v| {
        if (v == .string) {
            try body.appendSlice(aa, ",\"model\":");
            try protocol.appendJsonString(aa, body, v.string);
        }
    }
    if (lisp.value.mapGet(ms, "size")) |v| {
        if (v == .string) {
            try body.appendSlice(aa, ",\"size\":");
            try protocol.appendJsonString(aa, body, v.string);
        }
    }
    if (lisp.value.mapGet(ms, "steps")) |v| {
        if (v == .int and v.int > 0) try body.print(aa, ",\"steps\":{d}", .{v.int});
    }
    if (lisp.value.mapGet(ms, "cfg")) |v| {
        if (v == .float) try body.print(aa, ",\"cfg_scale\":{d:.3}", .{v.float});
    }
    if (lisp.value.mapGet(ms, "n")) |v| {
        if (v == .int and v.int > 0) try body.print(aa, ",\"n\":{d}", .{v.int});
    }
    if (lisp.value.mapGet(ms, "seeds")) |v| {
        if (v == .vec and v.vec.len > 0) {
            try body.appendSlice(aa, ",\"seeds\":[");
            var emitted: usize = 0;
            for (v.vec) |item| {
                if (item != .int) continue;
                if (emitted > 0) try body.append(aa, ',');
                try body.print(aa, "{d}", .{item.int});
                emitted += 1;
            }
            try body.append(aa, ']');
        }
    }
    if (lisp.value.mapGet(ms, "seed")) |v| {
        if (v == .int) try body.print(aa, ",\"seed\":{d}", .{v.int});
    }
}

fn isMultiN(ms: []const lisp.value.MapEntry) bool {
    if (lisp.value.mapGet(ms, "n")) |v| {
        if (v == .int and v.int > 1) return true;
    }
    return false;
}

fn encodeMediaAsDataUri(ctx: EvalContext, aa: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    const payload = try ctx.vfs.copyMediaBytes(ctx.gpa, path) orelse return null;
    defer ctx.gpa.free(payload.mime);
    defer ctx.gpa.free(payload.data);
    const enc_len = std.base64.standard.Encoder.calcSize(payload.data.len);
    const b64 = try ctx.gpa.alloc(u8, enc_len);
    defer ctx.gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, payload.data);
    return try aa.print("data:{s};base64,{s}", .{ payload.mime, b64 });
}

fn storeGeneratedImages(
    ctx: EvalContext,
    aa: Allocator,
    resp_json: []const u8,
    next_seq: *u32,
    prefer_vec: bool,
) EvalError!Value {
    const ImgItem = struct { b64_json: ?[]const u8 = null };
    const ImgResp = struct { data: []const ImgItem = &.{} };
    const parsed = std.json.parseFromSlice(ImgResp, ctx.gpa, resp_json, .{ .ignore_unknown_fields = true }) catch {
        return makeErr(aa, "img/generate invalid JSON response");
    };
    defer parsed.deinit();

    var refs: std.ArrayList(Value) = .empty;
    errdefer refs.deinit(aa);
    for (parsed.value.data) |item| {
        const b64 = item.b64_json orelse continue;
        const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch continue;
        const bytes = try ctx.gpa.alloc(u8, dec_len);
        defer ctx.gpa.free(bytes);
        std.base64.standard.Decoder.decode(bytes, b64) catch continue;
        const fname = try ctx.gpa.print("gen_{d}.png", .{next_seq.*});
        defer ctx.gpa.free(fname);
        next_seq.* += 1;
        const ref = ctx.vfs.storeAgentMedia(aa, ctx.agent_id, fname, "image/png", bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try refs.append(aa, .{ .image = ref });
    }
    if (refs.items.len == 0) return makeErr(aa, "img/generate returned no decodable images");
    if (!prefer_vec and refs.items.len == 1) return refs.items[0];
    return .{ .vec = try refs.toOwnedSlice(aa) };
}

fn makeErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}
