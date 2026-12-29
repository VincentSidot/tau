//! V2 `tau-imagine` high-leverage tools (`compose_layers`, `extract_layout_json`,
//! `merge_candidates`, `lock_asset`, `taste_memory`) talking exclusively to
//! `tau daemon` via `daemon_client.Backend`.

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const sfmt = @import("source_format.zig");
const vram_retry = @import("vram_retry.zig");

const Allocator = std.mem.Allocator;

/// Dispatches `compose_layers`, `extract_layout_json`, `merge_candidates`, `lock_asset`, `taste_memory`.
pub fn execute(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    if (std.mem.eql(u8, name, "compose_layers")) {
        return execComposeLayers(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "extract_layout_json")) {
        return execExtractLayoutJson(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "merge_candidates")) {
        return execMergeCandidates(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "lock_asset")) {
        return execLockAsset(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "taste_memory")) {
        return execTasteMemory(gpa, ctx, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown v2 imagine tool '{s}'", .{name}), .exit_code = 1 };
}

fn execComposeLayers(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const LayerArg = struct {
        source: []const u8,
        x: u32 = 0,
        y: u32 = 0,
        scale: f32 = 1.0,
    };
    const Args = struct {
        background: []const u8,
        layers: []const LayerArg,
        harmonize_denoise: ?f32 = null,
        prompt: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for compose_layers"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;
    if (args.layers.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: compose_layers requires at least one layer"), .exit_code = 2 };
    }

    const bg_raw = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.background) catch |err| {
        return .{ .output = try gpa.print("error: cannot read background '{s}': {t}", .{ args.background, err }), .exit_code = 2 };
    };
    defer gpa.free(bg_raw);

    var canvas = art.png.decodePngRgb(gpa, bg_raw) catch |err| {
        return .{ .output = try gpa.print("error: background PNG decode failed: {t}", .{err}), .exit_code = 2 };
    };
    defer canvas.deinit(gpa);

    var overflow_notes: std.ArrayList(u8) = .empty;
    defer overflow_notes.deinit(gpa);

    for (args.layers) |layer| {
        const l_raw = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, layer.source) catch |err| {
            return .{ .output = try gpa.print("error: cannot read layer '{s}': {t}", .{ layer.source, err }), .exit_code = 2 };
        };
        defer gpa.free(l_raw);
        var fg = art.png.decodePngRgba(gpa, l_raw) catch |err| {
            return .{ .output = try gpa.print("error: layer '{s}' PNG decode failed: {t}", .{ layer.source, err }), .exit_code = 2 };
        };
        defer fg.deinit(gpa);

        // `#118`: Refuse an opaque layer that covers the whole background (would hide the underlying
        // picture completely). Small opaque overlays (e.g. a corner photo) and clear RGBA layers stay allowed.
        const alpha = art.png.measureAlpha(fg);
        const cov_pct = art.png.layerCoveragePercent(canvas.width, canvas.height, fg.width, fg.height, layer.x, layer.y, layer.scale);
        if (alpha.isEffectivelyOpaque() and cov_pct >= 95) {
            return .{
                .output = try gpa.print(
                    "error: refused to compose layer '{s}': the layer is opaque ({d}% clear, min_alpha={d}) and covers {d}% of background '{s}' ({d}x{d}), which would hide the underlying picture. Redraw the layer with rgba=true describing ONLY the foreground elements (no background or scene), or place/scale it over a sub-region.",
                    .{ layer.source, alpha.clearPercent(), alpha.min_alpha, cov_pct, args.background, canvas.width, canvas.height },
                ),
                .exit_code = 2,
            };
        }

        // `#120`: When a layer overflows the background at the asked scale, allow it (cropping can be
        // wanted) but tell the director plainly with the scale that would fit.
        const ov = art.png.measureLayerOverflow(canvas.width, canvas.height, fg.width, fg.height, layer.x, layer.y, layer.scale);
        if (ov.outside_percent > 0) {
            var sbuf: [24]u8 = undefined;
            const fit_str = formatScaleShort(&sbuf, ov.fit_scale);
            try overflow_notes.print(
                gpa,
                " (note: layer {s} is {d}x{d}, {d}% falls outside the {d}x{d} background; scale {s} fits)",
                .{ layer.source, fg.width, fg.height, ov.outside_percent, canvas.width, canvas.height, fit_str },
            );
        }

        art.png.compositeRgbaOver(&canvas, fg, layer.x, layer.y, layer.scale);
    }

    const comp_png = art.png.encodePngRgb(gpa, canvas) catch |err| {
        return .{ .output = try gpa.print("error: composite PNG encode failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(comp_png);

    var final_png = comp_png;
    var owned_harm: ?[]u8 = null;
    defer if (owned_harm) |h| gpa.free(h);

    const user_img = ctx.tracker.imagePrefs();
    var out_w: u32 = canvas.width;
    var out_h: u32 = canvas.height;
    var comp_aspect_buf: [32]u8 = undefined;
    var comp_aspect: []const u8 = sfmt.formatAspectLabel(&comp_aspect_buf, canvas.width, canvas.height);
    var comp_aspect_from: ?[]const u8 = "source";

    if (args.harmonize_denoise) |hd| {
        const den = std.math.clamp(hd, 0.10, 0.45);
        const hsz = sfmt.resolveEditSize(ctx.caps, user_img.model, canvas.width, canvas.height, user_img.megapixels, user_img.tier, null, false);
        out_w = hsz.width;
        out_h = hsz.height;
        comp_aspect = sfmt.formatAspectLabel(&comp_aspect_buf, out_w, out_h);
        const uri = (try vram_retry.maybeDownscalePrimaryPngDataUri(gpa, comp_png, out_w, out_h, false)) orelse try art.encodePngDataUri(gpa, comp_png);
        defer gpa.free(uri);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try body.appendSlice(gpa, "{\"prompt\":");
        try protocol.appendJsonString(gpa, &body, args.prompt orelse "harmonize lighting, shadows, and color grading seamlessly while preserving exact placement and identity of every subject");
        try body.print(gpa, ",\"width\":{d},\"height\":{d},\"denoise\":{d:.3},\"images\":[", .{ out_w, out_h, den });
        try protocol.appendJsonString(gpa, &body, uri);
        try body.appendSlice(gpa, "]}");
        var h_out = try vram_retry.postImageWithVramRetry(gpa, ctx.backend, ctx.caps, user_img.model, true, body.items, out_w, out_h, comp_png, false);
        switch (h_out) {
            .ok => |*ok_res| {
                defer ok_res.deinit(gpa);
                out_w = ok_res.actual_w;
                out_h = ok_res.actual_h;
                if (art.extractFirstPngFromResp(gpa, ok_res.resp_json)) |h_png| {
                    owned_harm = h_png;
                    final_png = h_png;
                    try dstore.recordPlanAspectFrom(gpa, ctx.backend, ctx.session_id, "source");
                }
            },
            .err => |*e| e.deinit(gpa),
        }
    } else {
        comp_aspect_from = null;
    }

    const next_n = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
    var parents_list: std.ArrayList([]const u8) = .empty;
    defer parents_list.deinit(gpa);
    try parents_list.append(gpa, args.background);
    for (args.layers) |l| try parents_list.append(gpa, l.source);
    const comp_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = next_n,
        .op = "compose",
        .parents = parents_list.items,
        .prompt = args.prompt orelse "",
        .model = if (owned_harm != null) "qwen-image-2.1-turbo" else "cpu-composite",
        .aspect = comp_aspect,
        .aspect_from = comp_aspect_from,
        .w = out_w,
        .h = out_h,
        .depth = 0,
        .status = "candidate",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(comp_meta);
    const iter_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_n, final_png, comp_meta) catch |err| {
        return .{ .output = try gpa.print("error: failed to save composite iteration: {t}", .{err}), .exit_code = 1 };
    };
    try ctx.tracker.recordFull(gpa, .{
        .n = iter_n,
        .prompt = args.prompt orelse "",
        .seed = 0,
        .width = out_w,
        .height = out_h,
        .parent_iter = null,
        .depth = 0,
        .aspect = comp_aspect,
        .exempt_from_depth = true,
    });

    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try art.encodePngDataUriCapped(gpa, final_png, 768);
    return .{
        .output = try gpa.print("composited {d} layer(s) onto '{s}' -> saved as iteration {d} ({d}x{d}, harmonized={}){s}", .{
            args.layers.len, args.background, iter_n, canvas.width, canvas.height, owned_harm != null, overflow_notes.items,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

fn formatScaleShort(buf: *[24]u8, scale: f32) []const u8 {
    var s = std.mem.print(buf, "{d:.2}", .{scale}) catch return "1";
    if (std.mem.findScalar(u8, s, '.') != null) {
        while (s.len > 0 and s[s.len - 1] == '0') s = s[0 .. s.len - 1];
        if (s.len > 0 and s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    }
    return s;
}

fn execExtractLayoutJson(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        source: []const u8,
        goal: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for extract_layout_json"), .exit_code = 2 };
    };
    defer parsed.deinit();

    const raw = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, parsed.value.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(raw);
    const uri = try art.encodePngDataUri(gpa, raw);
    defer gpa.free(uri);

    const sys =
        \\You extract an Ideogram 4.6 layout specification JSON from a reference image.
        \\Output ONLY valid JSON matching:
        \\{"aspect_ratio":"W:H","high_level_description":"...","compositional_deconstruction":{"background":"...","elements":[{"type":"obj"|"text","bbox":[y0,x0,y1,x1],"text":"...","desc":"..."}]}}
        \\Use 0-1000 top-left coordinates. Isolate literal text in "text" on "type":"text" elements. No markdown fences.
    ;
    const usr = try gpa.print("Extract the exact spatial layout JSON from this image.{s}{s}", .{
        if (parsed.value.goal != null) "\nAdaptation goal: " else "",
        parsed.value.goal orelse "",
    });
    defer gpa.free(usr);

    const imgs = [_][]const u8{uri};
    const content = ctx.completeForThread(gpa, .{
        .system = sys,
        .prompt = usr,
        .images = &imgs,
        .reasoning_effort = "low",
        .max_tokens = 1536,
    }) catch |err| {
        return .{ .output = try gpa.print("error: extract_layout_json VLM call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(content);

    var lint = try art.lintIdeogramJson(gpa, content);
    defer lint.deinit(gpa);
    return .{
        .output = try gpa.print("layout_json (lint={s}):\n{s}", .{ lint.message, content }),
        .exit_code = if (lint.valid) 0 else 2,
    };
}

fn execMergeCandidates(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        sources: [2][]const u8,
        instructions: []const u8,
        model: ?[]const u8 = null,
        seed: ?u64 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for merge_candidates"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;

    const ra = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.sources[0]) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source A '{s}': {t}", .{ args.sources[0], err }), .exit_code = 2 };
    };
    defer gpa.free(ra);
    const rb = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.sources[1]) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source B '{s}': {t}", .{ args.sources[1], err }), .exit_code = 2 };
    };
    defer gpa.free(rb);

    const ua = try art.encodePngDataUri(gpa, ra);
    defer gpa.free(ua);
    const ub = try art.encodePngDataUri(gpa, rb);
    defer gpa.free(ub);

    const user_img = ctx.tracker.imagePrefs();
    const eff_model: ?[]const u8 = if (iprefs.isExplicit(user_img.model)) user_img.model else args.model;
    var merge_w: u32 = 1024;
    var merge_h: u32 = 1024;
    var merge_asked_w: u32 = 0;
    var merge_asked_h: u32 = 0;
    var merge_why: ?[]const u8 = if (user_img.megapixels != null or iprefs.isExplicit(user_img.tier) or iprefs.isExplicit(user_img.aspect)) "user" else null;
    var merge_aspect: ?[]const u8 = null;
    var merge_src_sz: sfmt.EditSizeResult = .{ .width = 1024, .height = 1024 };
    var merge_aspect_from: ?[]const u8 = null;
    if (iprefs.isExplicit(user_img.aspect)) {
        merge_aspect = user_img.aspect.?;
        if (iprefs.resolveTargetSize(ctx.caps, eff_model, merge_aspect.?, user_img.tier, user_img.megapixels, false)) |sz| {
            merge_w = sz.width;
            merge_h = sz.height;
        }
    } else if (sfmt.readImageDimensions(ra)) |dims| {
        merge_src_sz = sfmt.resolveEditSize(ctx.caps, eff_model, dims.width, dims.height, user_img.megapixels, user_img.tier, null, false);
        merge_w = merge_src_sz.width;
        merge_h = merge_src_sz.height;
        if (merge_src_sz.brought_down) {
            merge_asked_w = merge_src_sz.asked_width;
            merge_asked_h = merge_src_sz.asked_height;
            merge_why = "fits";
        }
        merge_aspect = merge_src_sz.aspectLabel();
        merge_aspect_from = "source";
        try dstore.recordPlanAspectFrom(gpa, ctx.backend, ctx.session_id, "source");
    }
    const mcl = sfmt.clampSizeToLiveCeiling(ctx.caps, eff_model, merge_w, merge_h, true);
    if (mcl.clamped) {
        if (merge_asked_w == 0) {
            merge_asked_w = merge_w;
            merge_asked_h = merge_h;
        }
        merge_w = mcl.width;
        merge_h = mcl.height;
        merge_why = "fits";
    }
    const send_ua_owned = try vram_retry.maybeDownscalePrimaryPngDataUri(gpa, ra, merge_w, merge_h, false);
    defer if (send_ua_owned) |u| gpa.free(u);
    const send_ua = send_ua_owned orelse ua;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try protocol.appendJsonString(gpa, &body, args.instructions);
    if (eff_model) |m| {
        try body.appendSlice(gpa, ",\"model\":");
        try protocol.appendJsonString(gpa, &body, m);
    }
    try body.print(gpa, ",\"width\":{d},\"height\":{d}", .{ merge_w, merge_h });
    if (args.seed) |sd| try body.print(gpa, ",\"seed\":{d}", .{sd});
    try body.appendSlice(gpa, ",\"images\":[");
    try protocol.appendJsonString(gpa, &body, send_ua);
    try body.append(gpa, ',');
    try protocol.appendJsonString(gpa, &body, ub);
    try body.appendSlice(gpa, "]}");

    var m_out = try vram_retry.postImageWithVramRetry(gpa, ctx.backend, ctx.caps, eff_model, true, body.items, merge_w, merge_h, ra, false);
    const resp: []u8 = switch (m_out) {
        .ok => |*ok_res| blk: {
            if (ok_res.retried) {
                if (merge_asked_w == 0) {
                    merge_asked_w = ok_res.asked_w;
                    merge_asked_h = ok_res.asked_h;
                }
                merge_w = ok_res.actual_w;
                merge_h = ok_res.actual_h;
                merge_why = "refused";
            }
            break :blk ok_res.resp_json;
        },
        .err => |*e| {
            defer e.deinit(gpa);
            return .{ .output = try gpa.print("error: {s}", .{e.message}), .exit_code = 1 };
        },
    };
    defer gpa.free(resp);

    const out_png = art.extractFirstPngFromResp(gpa, resp) orelse {
        return .{ .output = try gpa.dupe(u8, "error: invalid image response from merge_candidates"), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const next_n = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
    const merge_asked: ?dstore.AskedSize = if (merge_asked_w > 0 and merge_asked_h > 0 and (merge_asked_w != merge_w or merge_asked_h != merge_h))
        .{ .w = merge_asked_w, .h = merge_asked_h }
    else
        null;
    const merge_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = next_n,
        .op = "merge",
        .parents = &args.sources,
        .prompt = args.instructions,
        .model = eff_model orelse "qwen-image-2.1-turbo",
        .aspect = merge_aspect,
        .aspect_from = merge_aspect_from,
        .w = merge_w,
        .h = merge_h,
        .asked = merge_asked,
        .size_why = merge_why,
        .seed = if (args.seed) |sd| @intCast(sd) else 0,
        .depth = 1,
        .status = "candidate",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(merge_meta);
    const iter_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_n, out_png, merge_meta) catch |err| {
        return .{ .output = try gpa.print("error: failed to save merged iteration: {t}", .{err}), .exit_code = 1 };
    };
    try ctx.tracker.record(gpa, iter_n, args.instructions, args.seed orelse 0, merge_w, merge_h, null);
    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try art.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("merged '{s}' + '{s}' -> saved as iteration {d} (image attached)", .{
            args.sources[0], args.sources[1], iter_n,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

fn execLockAsset(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        source: []const u8,
        label: []const u8,
        notes: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for lock_asset"), .exit_code = 2 };
    };
    defer parsed.deinit();

    var clean_lbl: [32]u8 = undefined;
    var clen: usize = 0;
    for (parsed.value.label) |c| {
        if (clen >= clean_lbl.len) break;
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '-') {
            clean_lbl[clen] = c;
            clen += 1;
        }
    }
    if (clen == 0) {
        return .{ .output = try gpa.dupe(u8, "error: lock_asset label must contain alphanumeric characters"), .exit_code = 2 };
    }
    const lbl = clean_lbl[0..clen];

    const bytes = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, parsed.value.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(bytes);

    const ref_id = try gpa.print("ref_locked_{s}", .{lbl});
    defer gpa.free(ref_id);
    const rel = try gpa.print("refs/{s}.png", .{ref_id});
    defer gpa.free(rel);
    ctx.backend.putArtifact(gpa, ctx.session_id, rel, bytes) catch |err| {
        return .{ .output = try gpa.print("error: cannot save locked asset: {t}", .{err}), .exit_code = 1 };
    };

    return .{
        .output = try gpa.print("locked asset '{s}' from source '{s}' (address as \"{s}\" in edit_image / merge_candidates). notes: {s}", .{
            lbl, parsed.value.source, ref_id, parsed.value.notes orelse "(none)",
        }),
        .exit_code = 0,
    };
}

fn execTasteMemory(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        action: []const u8,
        note: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for taste_memory"), .exit_code = 2 };
    };
    defer parsed.deinit();

    const path = try gpa.print("{s}/taste_memory.jsonl", .{ctx.taste_dir});
    defer gpa.free(path);

    if (std.mem.eql(u8, parsed.value.action, "read")) {
        const existing = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, gpa, .limited(256 * 1024)) catch {
            return .{ .output = try gpa.dupe(u8, "(taste memory is empty)"), .exit_code = 0 };
        };
        return .{ .output = existing, .exit_code = 0 };
    }

    // In a `--private` (`p-*`) session, taste memory is read-only and leaves nothing on disk (`#91`).
    if (protocol.isPrivateSessionId(ctx.session_id)) {
        return .{
            .output = try gpa.dupe(u8, "private session: taste memory is read-only and nothing is saved on disk"),
            .exit_code = 0,
        };
    }

    std.Io.Dir.cwd().createDirPath(ctx.io, ctx.taste_dir) catch |err| {
        std.log.scoped(.imagine).debug("taste_dir createDirPath skipped: {t}", .{err});
    };

    const note = std.mem.trim(u8, parsed.value.note orelse "", " \t\r\n");
    if (note.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: taste_memory like/dislike requires non-empty 'note'"), .exit_code = 2 };
    }
    const kind = if (std.mem.eql(u8, parsed.value.action, "dislike")) "dislike" else "like";
    const existing = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, gpa, .limited(256 * 1024)) catch try gpa.dupe(u8, "");
    defer gpa.free(existing);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, existing);
    try out.print(gpa, "{{\"kind\":\"{s}\",\"note\":", .{kind});
    try protocol.appendJsonString(gpa, &out, note);
    try out.appendSlice(gpa, "}\n");

    const f = std.Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = true }) catch |err| {
        return .{ .output = try gpa.print("error: cannot save taste memory: {t}", .{err}), .exit_code = 1 };
    };
    defer f.close(ctx.io);
    f.writeStreamingAll(ctx.io, out.items) catch |err| {
        return .{ .output = try gpa.print("error: write taste memory failed: {t}", .{err}), .exit_code = 1 };
    };
    return .{ .output = try gpa.print("recorded taste preference ({s}): {s}", .{ kind, note }), .exit_code = 0 };
}

test "tools_v2 compose_layers, lock_asset, and taste_memory work cleanly over daemon Backend" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const taste_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(taste_path);

    const bg_pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(bg_pix);
    @memset(bg_pix, 20);
    const bg_png = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = bg_pix });
    defer gpa.free(bg_png);

    const fg_pix = try gpa.alloc(u8, 2 * 2 * 3);
    defer gpa.free(fg_pix);
    @memset(fg_pix, 240);
    const fg_png = try art.png.encodePngRgb(gpa, .{ .width = 2, .height = 2, .pixels = fg_pix });
    defer gpa.free(fg_png);

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-v2", "iters/iter_01.png", bg_png);
    try mock.backend().putArtifact(gpa, "s-v2", "iters/iter_02.png", fg_png);

    var caps: dc.CapabilitiesInfo = .{ .vision = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-v2", .taste_dir = taste_path, .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var res = try execute(gpa, &ctx, "compose_layers",
        \\{"background":"1","layers":[{"source":"2","x":250,"y":250,"scale":1.0}]}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqual(@as(usize, 1), res.images.len);

    var r_lock = try execute(gpa, &ctx, "lock_asset",
        \\{"source":"1","label":"hero","notes":"keep face"}
    );
    defer r_lock.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_lock.exit_code);
    try std.testing.expect(std.mem.find(u8, r_lock.output, "ref_locked_hero") != null);

    var r_tm1 = try execute(gpa, &ctx, "taste_memory",
        \\{"action":"dislike","note":"no oversaturated HDR"}
    );
    defer r_tm1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_tm1.exit_code);

    var r_tm2 = try execute(gpa, &ctx, "taste_memory",
        \\{"action":"read"}
    );
    defer r_tm2.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, r_tm2.output, "no oversaturated HDR") != null);

    // `#91`: private session (`p-*`) reads taste_memory without creating dirs, and refuses writes.
    const priv_taste = try gpa.print("{s}/priv_never_created", .{taste_path});
    defer gpa.free(priv_taste);
    var pctx: v1.ToolContext = .{ .io = io, .session_id = "p-91-priv", .taste_dir = priv_taste, .caps = &caps, .backend = mock.backend() };
    defer pctx.deinit(gpa);
    var pr_read = try execute(gpa, &pctx, "taste_memory", "{\"action\":\"read\"}");
    defer pr_read.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), pr_read.exit_code);
    var pr_write = try execute(gpa, &pctx, "taste_memory", "{\"action\":\"like\",\"note\":\"secret preference\"}");
    defer pr_write.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), pr_write.exit_code);
    try std.testing.expect(std.mem.find(u8, pr_write.output, "private session") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, priv_taste, .{}));
}
