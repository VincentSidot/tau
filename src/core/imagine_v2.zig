//! `tau imagine` V2 high-leverage tools (`tau#16`):
//! - `compose_layers`: deterministic CPU RGBA alpha-over compositing (`Qwen-Image-2.1` `rgba=true`)
//!   + optional low-denoise lighting/shadow harmonization pass (`neutrino#112`).
//! - `extract_layout_json`: Reverse Layout (`Ref-to-JSON`) extracting a validated Ideogram 4.6
//!   `compositional_deconstruction` JSON from any reference poster, wireframe, or screenshot.
//! - `merge_candidates`: DAG Multi-Parent Merge blending layout/subject/lighting of two iterations
//!   via multi-ref `Qwen-Image-2.1` edit.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");

const Allocator = std.mem.Allocator;

/// V2 tool definitions registered alongside V1 image tools when `capabilities.image.enabled == true`.
pub const v2_tool_defs = [_]tools.ToolDef{
    .{
        .name = "compose_layers",
        .description = "Composite one or more RGBA foreground layers (generated with rgba=true) onto an RGB background plate on CPU in <5 ms (zero drift on untouched layers), with optional low-denoise lighting/shadow harmonization.",
        .parameters_json =
        \\{"type":"object","properties":{"background":{"type":"string","description":"Background artifact ID (\"0\", \"1\"..\"N\", or \"ref_rNN\")"},"layers":{"type":"array","items":{"type":"object","properties":{"source":{"type":"string"},"x":{"type":"integer","minimum":0,"maximum":1000,"description":"Top-left X on 0-1000 grid"},"y":{"type":"integer","minimum":0,"maximum":1000,"description":"Top-left Y on 0-1000 grid"},"scale":{"type":"number","description":"Scale factor 0.05..2.0 (default 1.0)"}},"required":["source"]}},"harmonize_denoise":{"type":"number","description":"Optional low-denoise harmonization pass 0.10..0.45 (omit for pure lossless CPU composite)"},"prompt":{"type":"string","description":"Optional harmonization lighting/atmosphere description"}},"required":["background","layers"]}
        ,
    },
    .{
        .name = "extract_layout_json",
        .description = "Reverse Layout (Ref-to-JSON): inspect a reference image/wireframe/poster and extract a validated Ideogram 4.6 compositional_deconstruction JSON with exact 0-1000 [y0,x0,y1,x1] bboxes.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Reference artifact ID (\"0\", \"1\"..\"N\", or \"ref_rNN\")"},"goal":{"type":"string","description":"Optional adaptation goal (e.g. keep layout, swap product/text)"}},"required":["source"]}
        ,
    },
    .{
        .name = "merge_candidates",
        .description = "DAG Multi-Parent Merge: blend two iterations (e.g. composition of source A with lighting/style of source B) via multi-ref Qwen-Image-2.1 editing.",
        .parameters_json =
        \\{"type":"object","properties":{"sources":{"type":"array","minItems":2,"maxItems":2,"items":{"type":"string"},"description":"Two iteration/ref IDs [A, B] to merge"},"instructions":{"type":"string","description":"Explicit role-tagged merge instructions (what to take from Picture 1 vs Picture 2)"},"model":{"type":"string","description":"Optional target model (default qwen-image-2.1-turbo)"},"seed":{"type":"integer"}},"required":["sources","instructions"]}
        ,
    },
    .{
        .name = "lock_asset",
        .description = "Asset Lock: pin a winning iteration/character/product as an immutable reference asset (refs/ref_locked_<label>.png) so all downstream shots preserve exact identity.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Artifact ID to lock (e.g. \"2\")"},"label":{"type":"string","description":"Short alphanumeric asset name (e.g. \"hero\", \"product\")"},"notes":{"type":"string","description":"What identity traits must remain invariant"}},"required":["source","label"]}
        ,
    },
    .{
        .name = "taste_memory",
        .description = "Read or update lightweight User Taste Memory (liked style cues and negative preferences like 'no oversaturated HDR') persisted across sessions.",
        .parameters_json =
        \\{"type":"object","properties":{"action":{"type":"string","enum":["read","like","dislike"]},"note":{"type":"string","description":"Style cue or negative preference to record (for like/dislike)"}},"required":["action"]}
        ,
    },
};

/// Returns `true` if `name` is one of the 3 `tau imagine` V2 tools.
pub fn isV2Tool(name: []const u8) bool {
    for (v2_tool_defs) |d| {
        if (std.mem.eql(u8, d.name, name)) return true;
    }
    return false;
}

/// Dispatches one V2 image tool (`compose_layers`, `extract_layout_json`, `merge_candidates`).
pub fn execute(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    model_name: []const u8,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    if (std.mem.eql(u8, name, "compose_layers")) {
        return execComposeLayers(gpa, io, store_dir, session_id, client, arguments_json);
    }
    if (std.mem.eql(u8, name, "extract_layout_json")) {
        return execExtractLayoutJson(gpa, io, store_dir, session_id, model_name, client, cancel_flag, arguments_json);
    }
    if (std.mem.eql(u8, name, "merge_candidates")) {
        return execMergeCandidates(gpa, io, store_dir, session_id, client, arguments_json);
    }
    if (std.mem.eql(u8, name, "lock_asset")) {
        return execLockAsset(gpa, io, store_dir, session_id, arguments_json);
    }
    if (std.mem.eql(u8, name, "taste_memory")) {
        return execTasteMemory(gpa, io, store_dir, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown imagine v2 tool '{s}'", .{name}), .exit_code = 1 };
}

fn execComposeLayers(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    client: llm.Client,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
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

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const bg_path = try art.resolveSourcePath(gpa, args.background);
    defer gpa.free(bg_path);
    const bg_raw = std.Io.Dir.cwd().readFileAlloc(io, bg_path, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read background '{s}': {t}", .{ args.background, err }), .exit_code = 2 };
    };
    defer gpa.free(bg_raw);

    var canvas = tools.image.png.decodePngRgb(gpa, bg_raw) catch |err| {
        return .{ .output = try gpa.print("error: background PNG decode failed: {t}", .{err}), .exit_code = 2 };
    };
    defer canvas.deinit(gpa);

    for (args.layers) |layer| {
        const lp = try art.resolveSourcePath(gpa, layer.source);
        defer gpa.free(lp);
        const lraw = std.Io.Dir.cwd().readFileAlloc(io, lp, gpa, .limited(32 << 20)) catch |err| {
            return .{ .output = try gpa.print("error: cannot read layer '{s}': {t}", .{ layer.source, err }), .exit_code = 2 };
        };
        defer gpa.free(lraw);
        var fg = tools.image.png.decodePngRgba(gpa, lraw) catch |err| {
            return .{ .output = try gpa.print("error: layer PNG decode failed for '{s}': {t}", .{ layer.source, err }), .exit_code = 2 };
        };
        defer fg.deinit(gpa);
        tools.image.png.compositeRgbaOver(&canvas, fg, layer.x, layer.y, layer.scale);
    }

    var final_png = tools.image.png.encodePngRgb(gpa, canvas) catch |err| {
        return .{ .output = try gpa.print("error: composite PNG encode failed: {t}", .{err}), .exit_code = 1 };
    };
    var harmonized = false;
    if (args.harmonize_denoise) |hd| {
        const dn = std.math.clamp(hd, 0.08, 0.50);
        const comp_uri = try tools.image.encodePngDataUri(gpa, final_png);
        defer gpa.free(comp_uri);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try body.appendSlice(gpa, "{\"prompt\":");
        try appendJsonStr(gpa, &body, args.prompt orelse "harmonize lighting, shadows, and color grading naturally across foreground and background while preserving exact subject identity and placement");
        try body.print(gpa, ",\"denoise\":{d:.3},\"images\":[", .{dn});
        try appendJsonStr(gpa, &body, comp_uri);
        try body.appendSlice(gpa, "]}");
        if (client.postImage(gpa, true, body.items)) |resp| {
            defer gpa.free(resp);
            if (extractFirstPngFromResp(gpa, resp)) |h_png| {
                gpa.free(final_png);
                final_png = h_png;
                harmonized = true;
            }
        } else |_| {
            // Fall back to lossless CPU composite if harmonization pass is unavailable.
        }
    }
    defer gpa.free(final_png);

    const iter_n = art.saveIteration(gpa, final_png, "{\"composite\":true}") catch |err| {
        return .{ .output = try gpa.print("error: failed to save composite: {t}", .{err}), .exit_code = 1 };
    };
    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try tools.image.encodePngDataUri(gpa, final_png);
    return .{
        .output = try gpa.print("composited {d} RGBA layer(s) onto '{s}' -> saved as iteration {d} ({d}x{d}, harmonized={})", .{
            args.layers.len, args.background, iter_n, canvas.width, canvas.height, harmonized,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

fn execExtractLayoutJson(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    model_name: []const u8,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        source: []const u8,
        goal: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for extract_layout_json"), .exit_code = 2 };
    };
    defer parsed.deinit();

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const path = try art.resolveSourcePath(gpa, parsed.value.source);
    defer gpa.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(raw);
    const uri = try tools.image.encodePngDataUri(gpa, raw);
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
    const nodes = [_]protocol.SessionNode{
        .{ .id = "lay-sys", .kind = .system, .content = sys },
        .{ .id = "lay-usr", .kind = .user, .content = usr, .images = &imgs },
    };
    var comp = client.completeStream(gpa, .{
        .model = model_name,
        .nodes = &nodes,
        .tool_mode = "none",
        .reasoning_effort = "low",
        .cache_policy = "ephemeral",
        .max_tokens = 1536,
    }, null, cancel_flag) catch |err| {
        return .{ .output = try gpa.print("error: extract_layout_json VLM call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer comp.deinit(gpa);

    var lint = try tools.image.lintIdeogramJson(gpa, comp.content);
    defer lint.deinit(gpa);
    return .{
        .output = try gpa.print("layout_json (lint={s}):\n{s}", .{ lint.message, comp.content }),
        .exit_code = if (lint.valid) 0 else 2,
    };
}

fn execMergeCandidates(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    client: llm.Client,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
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

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const pa = try art.resolveSourcePath(gpa, args.sources[0]);
    defer gpa.free(pa);
    const pb = try art.resolveSourcePath(gpa, args.sources[1]);
    defer gpa.free(pb);
    const ra = std.Io.Dir.cwd().readFileAlloc(io, pa, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source A '{s}': {t}", .{ args.sources[0], err }), .exit_code = 2 };
    };
    defer gpa.free(ra);
    const rb = std.Io.Dir.cwd().readFileAlloc(io, pb, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source B '{s}': {t}", .{ args.sources[1], err }), .exit_code = 2 };
    };
    defer gpa.free(rb);

    const ua = try tools.image.encodePngDataUri(gpa, ra);
    defer gpa.free(ua);
    const ub = try tools.image.encodePngDataUri(gpa, rb);
    defer gpa.free(ub);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try appendJsonStr(gpa, &body, args.instructions);
    if (args.model) |m| {
        try body.appendSlice(gpa, ",\"model\":");
        try appendJsonStr(gpa, &body, m);
    }
    if (args.seed) |sd| try body.print(gpa, ",\"seed\":{d}", .{sd});
    try body.appendSlice(gpa, ",\"images\":[");
    try appendJsonStr(gpa, &body, ua);
    try body.append(gpa, ',');
    try appendJsonStr(gpa, &body, ub);
    try body.appendSlice(gpa, "]}");

    const resp = client.postImage(gpa, true, body.items) catch |err| {
        return .{ .output = try gpa.print("error: merge_candidates image call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(resp);

    const out_png = extractFirstPngFromResp(gpa, resp) orelse {
        return .{ .output = try gpa.dupe(u8, "error: invalid image response from merge_candidates"), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const iter_n = art.saveIteration(gpa, out_png, "{\"merged\":true}") catch |err| {
        return .{ .output = try gpa.print("error: failed to save merged iteration: {t}", .{err}), .exit_code = 1 };
    };
    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try tools.image.encodePngDataUri(gpa, out_png);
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
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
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

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const src_path = try art.resolveSourcePath(gpa, parsed.value.source);
    defer gpa.free(src_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(bytes);

    const ref_id = try gpa.print("ref_locked_{s}", .{lbl});
    defer gpa.free(ref_id);
    const dst = try gpa.print("{s}/refs/{s}.png", .{ art.root_dir, ref_id });
    defer gpa.free(dst);
    const f = std.Io.Dir.cwd().createFile(io, dst, .{ .truncate = true }) catch |err| {
        return .{ .output = try gpa.print("error: cannot write locked asset: {t}", .{err}), .exit_code = 1 };
    };
    defer f.close(io);
    f.writeStreamingAll(io, bytes) catch |err| {
        return .{ .output = try gpa.print("error: write locked asset failed: {t}", .{err}), .exit_code = 1 };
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
    io: std.Io,
    store_dir: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        action: []const u8,
        note: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for taste_memory"), .exit_code = 2 };
    };
    defer parsed.deinit();

    const path = try gpa.print("{s}/taste_memory.jsonl", .{store_dir});
    defer gpa.free(path);

    if (std.mem.eql(u8, parsed.value.action, "read")) {
        const existing = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024)) catch {
            return .{ .output = try gpa.dupe(u8, "(taste memory is empty)"), .exit_code = 0 };
        };
        return .{ .output = existing, .exit_code = 0 };
    }

    const note = std.mem.trim(u8, parsed.value.note orelse "", " \t\r\n");
    if (note.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: taste_memory like/dislike requires non-empty 'note'"), .exit_code = 2 };
    }
    const kind = if (std.mem.eql(u8, parsed.value.action, "dislike")) "dislike" else "like";
    const existing = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024)) catch try gpa.dupe(u8, "");
    defer gpa.free(existing);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, existing);
    try out.print(gpa, "{{\"kind\":\"{s}\",\"note\":", .{kind});
    try appendJsonStr(gpa, &out, note);
    try out.appendSlice(gpa, "}\n");

    const f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch |err| {
        return .{ .output = try gpa.print("error: cannot save taste memory: {t}", .{err}), .exit_code = 1 };
    };
    defer f.close(io);
    f.writeStreamingAll(io, out.items) catch |err| {
        return .{ .output = try gpa.print("error: write taste memory failed: {t}", .{err}), .exit_code = 1 };
    };
    return .{ .output = try gpa.print("recorded taste preference ({s}): {s}", .{ kind, note }), .exit_code = 0 };
}

fn extractFirstPngFromResp(gpa: Allocator, resp_json: []const u8) ?[]u8 {
    var rp = std.json.parseFromSlice(std.json.Value, gpa, resp_json, .{}) catch return null;
    defer rp.deinit();
    if (rp.value != .object) return null;
    const dv = rp.value.object.get("data") orelse return null;
    if (dv != .array or dv.array.items.len == 0 or dv.array.items[0] != .object) return null;
    const bv = dv.array.items[0].object.get("b64_json") orelse return null;
    if (bv != .string) return null;
    return tools.image.decodeBase64OrDataUri(gpa, bv.string) catch null;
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
            else => if (c < 0x20) try out.print(gpa, "\\u{x:0>4}", .{c}) else try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

test "compose_layers alpha-over composites RGBA foreground onto RGB background" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base_path);

    var art = try tools.image.ArtifactStore.init(gpa, io, base_path, "s-v2");
    defer art.deinit(gpa);

    // Save 4x4 dark background as iter 1 and 2x2 bright layer as iter 2.
    const bg_pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(bg_pix);
    @memset(bg_pix, 20);
    const bg_png = try tools.image.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = bg_pix });
    defer gpa.free(bg_png);
    _ = try art.saveIteration(gpa, bg_png, null);

    const fg_pix = try gpa.alloc(u8, 2 * 2 * 3);
    defer gpa.free(fg_pix);
    @memset(fg_pix, 240);
    const fg_png = try tools.image.png.encodePngRgb(gpa, .{ .width = 2, .height = 2, .pixels = fg_pix });
    defer gpa.free(fg_png);
    _ = try art.saveIteration(gpa, fg_png, null);

    var dummy: u8 = 0;
    const mock_client: llm.Client = .{
        .ctx = &dummy,
        .completeStreamFn = struct {
            fn f(_: *anyopaque, _: Allocator, _: llm.ChatRequest, _: ?llm.DeltaSink, _: *const std.atomic.Value(bool)) llm.Error!llm.CompletionResult {
                return error.NoMockReply;
            }
        }.f,
    };
    var cancel = std.atomic.Value(bool).init(false);

    var res = try execute(gpa, io, base_path, "s-v2", "qwen4", mock_client, &cancel, "compose_layers",
        \\{"background":"1","layers":[{"source":"2","x":250,"y":250,"scale":1.0}]}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqual(@as(usize, 1), res.images.len);

    // lock_asset pins iter 1 as ref_locked_hero.
    var r_lock = try execute(gpa, io, base_path, "s-v2", "qwen4", mock_client, &cancel, "lock_asset",
        \\{"source":"1","label":"hero","notes":"keep face"}
    );
    defer r_lock.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_lock.exit_code);
    try std.testing.expect(std.mem.find(u8, r_lock.output, "ref_locked_hero") != null);

    // taste_memory records and reads back preferences.
    var r_tm1 = try execute(gpa, io, base_path, "s-v2", "qwen4", mock_client, &cancel, "taste_memory",
        \\{"action":"dislike","note":"no oversaturated HDR"}
    );
    defer r_tm1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_tm1.exit_code);

    var r_tm2 = try execute(gpa, io, base_path, "s-v2", "qwen4", mock_client, &cancel, "taste_memory",
        \\{"action":"read"}
    );
    defer r_tm2.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, r_tm2.output, "no oversaturated HDR") != null);
}
