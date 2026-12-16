//! Image Artifact Store, Ideogram 4.6 static JSON bbox linter, bbox IoU guard,
//! and native image tool schemas for `tau imagine` (`tau#12`).

const std = @import("std");
const tools = @import("root.zig");
/// Minimal pure-Zig 8-bit PNG codec + crop/zoom & side-by-side compositor.
pub const png = @import("png.zig");

const Allocator = std.mem.Allocator;

/// Native image tool definitions exposed automatically when `neutrino` advertises `image.enabled == true`.
pub const image_tool_defs = [_]tools.ToolDef{
    .{
        .name = "generate_image",
        .description = "Generate an image (or multi-seed draft batch) via neutrino-serve. Saves the result into the session Artifact Store and returns the rendered image directly into your visual context. For Ideogram 4.6, pass the structured JSON layout prompt with 0-1000 [y_min,x_min,y_max,x_max] bboxes.",
        .parameters_json =
        \\{"type":"object","properties":{"prompt":{"type":"string","description":"English image prompt (or Ideogram 4.6 JSON layout prompt with compositional_deconstruction.elements)"},"model":{"type":"string","description":"Optional model id: \"auto\", \"qwen-image-2.1-turbo\", or \"ideogram-4.6\""},"width":{"type":"integer","description":"Width multiple of 16 (default 1024)"},"height":{"type":"integer","description":"Height multiple of 16 (default 1024)"},"seed":{"type":"integer","description":"Optional deterministic seed"},"n":{"type":"integer","description":"Optional draft batch count 1..8 (single VRAM window)"},"steps":{"type":"integer","description":"Optional denoising steps"},"acceleration":{"type":"string","enum":["quality","draft"],"description":"\"draft\" enables DiCache fast preview; \"quality\" runs full exact DiT"},"rgba":{"type":"boolean","description":"Transparent RGBA output (Qwen-Image-2.1 only)"}},"required":["prompt"]}
        ,
    },
    .{
        .name = "edit_image",
        .description = "Edit or compose from one or more reference sources (\"0\" for edit base image, \"1\"..\"N\" for previous iterations, \"ref_r01\" for session references, or an absolute image path) via neutrino-serve multi-ref editing.",
        .parameters_json =
        \\{"type":"object","properties":{"prompt":{"type":"string","description":"English edit instruction or ref-to-image description"},"sources":{"type":"array","items":{"type":"string"},"description":"Source artifact IDs: \"0\" (base), \"1\"..\"N\" (iteration), \"ref_rNN\", or file path"},"model":{"type":"string","description":"Optional model id"},"width":{"type":"integer","description":"Optional output width multiple of 16"},"height":{"type":"integer","description":"Optional output height multiple of 16"},"denoise":{"type":"number","description":"Optional img2img denoise strength 0.05..1.0 for refinement passes"},"seed":{"type":"integer","description":"Optional deterministic seed"},"steps":{"type":"integer","description":"Optional denoising steps"},"acceleration":{"type":"string","enum":["quality","draft"]}},"required":["prompt","sources"]}
        ,
    },
    .{
        .name = "inspect_region",
        .description = "Crop and enlarge a region of an artifact (\"0\", \"1\"..\"N\", or \"ref_rNN\") for close visual inspection of text, faces, hands, or fine detail. Costs zero GPU time.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Artifact id: \"0\" (base), \"1\"..\"N\" (iteration), or \"ref_rNN\""},"bbox":{"type":"array","minItems":4,"maxItems":4,"items":{"type":"integer","minimum":0,"maximum":1000},"description":"[y_min, x_min, y_max, x_max] on a 0-1000 grid, top-left origin"},"question":{"type":"string","description":"What you are checking"}},"required":["source","bbox"]}
        ,
    },
    .{
        .name = "compare_images",
        .description = "Compose two artifacts side-by-side (A on left, B on right) for direct visual comparison and drift checking. Costs zero GPU time.",
        .parameters_json =
        \\{"type":"object","properties":{"sources":{"type":"array","minItems":2,"maxItems":2,"items":{"type":"string"},"description":"Two artifact IDs [A, B], e.g. [\"0\", \"2\"] or [\"1\", \"2\"]"},"note":{"type":"string","description":"What you are comparing"}},"required":["sources"]}
        ,
    },
};

/// Returns `true` if `name` is one of the 4 native `tau imagine` image tools.
pub fn isImageTool(name: []const u8) bool {
    for (image_tool_defs) |d| {
        if (std.mem.eql(u8, d.name, name)) return true;
    }
    return false;
}

/// Computes Intersection-over-Union (0.0..1.0) for two `[y0, x0, y1, x1]` bboxes.
pub fn bboxIoU(a: [4]u32, b: [4]u32) f64 {
    const y0 = @max(a[0], b[0]);
    const x0 = @max(a[1], b[1]);
    const y1 = @min(a[2], b[2]);
    const x1 = @min(a[3], b[3]);
    if (y1 <= y0 or x1 <= x0) return 0.0;
    const inter: f64 = @floatFromInt(@as(u64, y1 - y0) * @as(u64, x1 - x0));
    const area_a: f64 = @floatFromInt(@as(u64, a[2] -| a[0]) * @as(u64, a[3] -| a[1]));
    const area_b: f64 = @floatFromInt(@as(u64, b[2] -| b[0]) * @as(u64, b[3] -| b[1]));
    const uni = area_a + area_b - inter;
    if (uni <= 0.0) return 0.0;
    return inter / uni;
}

/// Result of static pre-GPU Ideogram 4.6 JSON bbox validation (`0 ms` GPU).
pub const IdeogramLintResult = struct {
    valid: bool,
    message: []u8,

    /// Releases owned message string.
    pub fn deinit(self: *IdeogramLintResult, gpa: Allocator) void {
        gpa.free(self.message);
    }
};

/// Validates an Ideogram 4.6 JSON layout prompt before spending GPU time (`tau#12`):
/// - Checks valid JSON object with `compositional_deconstruction.elements` array.
/// - Checks every element has valid `type` (`"obj"` | `"text"`) and `bbox` in `0..1000` (`y0 < y1`, `x0 < x1`).
/// - Requires non-empty `"text"` on `"text"` elements.
/// - Rejects accidental severe overlap (`IoU > 0.25`) between two `"text"` elements.
pub fn lintIdeogramJson(gpa: Allocator, prompt: []const u8) Allocator.Error!IdeogramLintResult {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') {
        return .{ .valid = true, .message = try gpa.dupe(u8, "plain-text prompt (non-JSON)") };
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch {
        return .{ .valid = false, .message = try gpa.dupe(u8, "invalid JSON syntax in Ideogram prompt") };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .valid = false, .message = try gpa.dupe(u8, "Ideogram JSON prompt must be a JSON object") };
    }

    const cd_val = parsed.value.object.get("compositional_deconstruction") orelse {
        return .{ .valid = false, .message = try gpa.dupe(u8, "missing 'compositional_deconstruction' object in Ideogram JSON prompt") };
    };
    if (cd_val != .object) {
        return .{ .valid = false, .message = try gpa.dupe(u8, "'compositional_deconstruction' must be an object") };
    }
    const elems_val = cd_val.object.get("elements") orelse {
        return .{ .valid = false, .message = try gpa.dupe(u8, "missing 'compositional_deconstruction.elements' array") };
    };
    if (elems_val != .array or elems_val.array.items.len == 0) {
        return .{ .valid = false, .message = try gpa.dupe(u8, "'elements' must be a non-empty array") };
    }

    var text_boxes: std.ArrayList([4]u32) = .empty;
    defer text_boxes.deinit(gpa);

    for (elems_val.array.items, 0..) |ev, idx| {
        if (ev != .object) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}] must be an object", .{idx}) };
        }
        const eo = ev.object;
        const tv = eo.get("type") orelse {
            return .{ .valid = false, .message = try gpa.print("elements[{d}] missing 'type' (\"obj\" or \"text\")", .{idx}) };
        };
        if (tv != .string or (!std.mem.eql(u8, tv.string, "obj") and !std.mem.eql(u8, tv.string, "text"))) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}].type must be \"obj\" or \"text\"", .{idx}) };
        }
        const bv = eo.get("bbox") orelse {
            return .{ .valid = false, .message = try gpa.print("elements[{d}] missing 'bbox' [y0,x0,y1,x1]", .{idx}) };
        };
        if (bv != .array or bv.array.items.len != 4) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}].bbox must have 4 integers [y0,x0,y1,x1]", .{idx}) };
        }
        var box: [4]u32 = undefined;
        for (bv.array.items, 0..) |coord, ci| {
            if (coord != .integer or coord.integer < 0 or coord.integer > 1000) {
                return .{ .valid = false, .message = try gpa.print("elements[{d}].bbox[{d}] out of 0..1000 range", .{ idx, ci }) };
            }
            box[ci] = @intCast(coord.integer);
        }
        if (box[0] >= box[2] or box[1] >= box[3]) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}].bbox must satisfy y0 < y1 and x0 < x1", .{idx}) };
        }
        if (std.mem.eql(u8, tv.string, "text")) {
            const txv = eo.get("text") orelse {
                return .{ .valid = false, .message = try gpa.print("elements[{d}] has type \"text\" but is missing 'text' field", .{idx}) };
            };
            if (txv != .string or std.mem.trim(u8, txv.string, " \t\r\n").len == 0) {
                return .{ .valid = false, .message = try gpa.print("elements[{d}].text must be a non-empty string", .{idx}) };
            }
            for (text_boxes.items, 0..) |prev, pi| {
                if (bboxIoU(prev, box) > 0.25) {
                    return .{
                        .valid = false,
                        .message = try gpa.print("text element {d} overlaps earlier text element {d} (IoU > 0.25); separate their bboxes", .{ idx, pi }),
                    };
                }
            }
            try text_boxes.append(gpa, box);
        }
    }

    return .{ .valid = true, .message = try gpa.print("ok ({d} elements, {d} text)", .{ elems_val.array.items.len, text_boxes.items.len }) };
}

/// Errors returned by `ArtifactStore` or base64 decoding.
pub const ArtifactError = error{
    OutOfMemory,
    IoFailed,
    InvalidBase64,
};

/// Per-session on-disk image artifact store (`<sessions_dir>/<session_id>.artifacts/`).
pub const ArtifactStore = struct {
    io: std.Io,
    root_dir: []u8,

    /// Initializes and creates `<store_dir>/<session_id>.artifacts/{refs,iters,crops}`.
    pub fn init(gpa: Allocator, io: std.Io, store_dir: []const u8, session_id: []const u8) ArtifactError!ArtifactStore {
        const root = try gpa.print("{s}/{s}.artifacts", .{ store_dir, session_id });
        errdefer gpa.free(root);
        const subdirs = [_][]const u8{ "", "/refs", "/iters", "/crops" };
        for (subdirs) |sub| {
            const p = try gpa.print("{s}{s}", .{ root, sub });
            defer gpa.free(p);
            std.Io.Dir.cwd().createDirPath(io, p) catch return error.IoFailed;
        }
        return .{ .io = io, .root_dir = root };
    }

    /// Releases owned root path.
    pub fn deinit(self: *ArtifactStore, gpa: Allocator) void {
        gpa.free(self.root_dir);
    }

    /// Saves a new iteration PNG (`iters/iter_NN.png`) and optional metadata JSON (`iters/iter_NN.json`),
    /// returning the 1-based iteration number.
    pub fn saveIteration(self: *const ArtifactStore, gpa: Allocator, png_bytes: []const u8, meta_json: ?[]const u8) ArtifactError!u32 {
        const next_n = try self.countPrefixedFiles(gpa, "iters", "iter_", ".png") + 1;
        const img_path = try gpa.print("{s}/iters/iter_{d:0>2}.png", .{ self.root_dir, next_n });
        defer gpa.free(img_path);
        try writeAllFile(self.io, img_path, png_bytes);
        if (meta_json) |mj| {
            const meta_path = try gpa.print("{s}/iters/iter_{d:0>2}.json", .{ self.root_dir, next_n });
            defer gpa.free(meta_path);
            try writeAllFile(self.io, meta_path, mj);
        }
        return next_n;
    }

    /// Saves a derived crop or comparison PNG into `crops/<prefix>_NN.png` and returns its path.
    pub fn saveDerived(self: *const ArtifactStore, gpa: Allocator, prefix: []const u8, png_bytes: []const u8) ArtifactError![]u8 {
        const next_n = try self.countPrefixedFiles(gpa, "crops", prefix, ".png") + 1;
        const path = try gpa.print("{s}/crops/{s}_{d:0>2}.png", .{ self.root_dir, prefix, next_n });
        errdefer gpa.free(path);
        try writeAllFile(self.io, path, png_bytes);
        return path;
    }

    /// Saves a reference image into `refs/ref_rNN.png` and returns its artifact ID (`"ref_rNN"`).
    pub fn saveRef(self: *const ArtifactStore, gpa: Allocator, png_bytes: []const u8) ArtifactError![]u8 {
        const next_n = try self.countPrefixedFiles(gpa, "refs", "ref_r", ".png") + 1;
        const id = try gpa.print("ref_r{d:0>2}", .{next_n});
        errdefer gpa.free(id);
        const path = try gpa.print("{s}/refs/{s}.png", .{ self.root_dir, id });
        defer gpa.free(path);
        try writeAllFile(self.io, path, png_bytes);
        return id;
    }

    /// Resolves `"0"`/`"base"`, `"1"`..`"N"`, `"iter_01"`, `"ref_r01"`, or an explicit file path.
    pub fn resolveSourcePath(self: *const ArtifactStore, gpa: Allocator, source: []const u8) Allocator.Error![]u8 {
        const s = std.mem.trim(u8, source, " \t\r\n");
        if (std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "base")) {
            return gpa.print("{s}/base.png", .{self.root_dir});
        }
        if (std.fmt.parseInt(u32, s, 10) catch null) |n| {
            return gpa.print("{s}/iters/iter_{d:0>2}.png", .{ self.root_dir, n });
        }
        if (std.mem.startsWith(u8, s, "ref_")) {
            if (std.mem.endsWith(u8, s, ".png")) return gpa.print("{s}/refs/{s}", .{ self.root_dir, s });
            return gpa.print("{s}/refs/{s}.png", .{ self.root_dir, s });
        }
        if (std.mem.startsWith(u8, s, "iter_")) {
            if (std.mem.endsWith(u8, s, ".png")) return gpa.print("{s}/iters/{s}", .{ self.root_dir, s });
            return gpa.print("{s}/iters/{s}.png", .{ self.root_dir, s });
        }
        return gpa.dupe(u8, s);
    }

    fn countPrefixedFiles(self: *const ArtifactStore, gpa: Allocator, sub: []const u8, prefix: []const u8, suffix: []const u8) Allocator.Error!u32 {
        const dir_path = try gpa.print("{s}/{s}", .{ self.root_dir, sub });
        defer gpa.free(dir_path);
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);
        var count: u32 = 0;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind == .file and std.mem.startsWith(u8, entry.name, prefix) and std.mem.endsWith(u8, entry.name, suffix)) {
                count += 1;
            }
        }
        return count;
    }
};

fn writeAllFile(io: std.Io, path: []const u8, bytes: []const u8) ArtifactError!void {
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return error.IoFailed;
    defer file.close(io);
    file.writeStreamingAll(io, bytes) catch return error.IoFailed;
}

/// Encodes raw PNG bytes as a `data:image/png;base64,...` URI.
pub fn encodePngDataUri(gpa: Allocator, png_bytes: []const u8) Allocator.Error![]u8 {
    const prefix = "data:image/png;base64,";
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const out = try gpa.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], png_bytes);
    return out;
}

/// Decodes a raw base64 string or `data:image/...;base64,...` URI into bytes.
pub fn decodeBase64OrDataUri(gpa: Allocator, raw: []const u8) ArtifactError![]u8 {
    const payload = if (std.mem.find(u8, raw, ";base64,")) |idx| raw[idx + ";base64,".len ..] else raw;
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(payload) catch return error.InvalidBase64;
    const out = try gpa.alloc(u8, dec_len);
    errdefer gpa.free(out);
    std.base64.standard.Decoder.decode(out, payload) catch return error.InvalidBase64;
    return out;
}

test "lintIdeogramJson validates valid bboxes and catches invalid bounds and text overlaps" {
    const gpa = std.testing.allocator;
    const good =
        \\{"aspect_ratio":"3:2","high_level_description":"Poster","compositional_deconstruction":{
        \\"background":"dark navy","elements":[
        \\{"type":"obj","bbox":[200,100,800,900],"desc":"Concorde jet"},
        \\{"type":"text","bbox":[50,100,150,900],"text":"AIR FRANCE 1976","desc":"bold sans"},
        \\{"type":"text","bbox":[850,200,950,800],"text":"ORLY","desc":"clean caps"}
        \\]}}
    ;
    var r_good = try lintIdeogramJson(gpa, good);
    defer r_good.deinit(gpa);
    try std.testing.expect(r_good.valid);

    const bad_overlap =
        \\{"compositional_deconstruction":{"elements":[
        \\{"type":"text","bbox":[100,100,200,500],"text":"HELLO"},
        \\{"type":"text","bbox":[110,110,210,510],"text":"WORLD"}
        \\]}}
    ;
    var r_ov = try lintIdeogramJson(gpa, bad_overlap);
    defer r_ov.deinit(gpa);
    try std.testing.expect(!r_ov.valid);

    const bad_bounds =
        \\{"compositional_deconstruction":{"elements":[
        \\{"type":"obj","bbox":[500,100,400,900],"desc":"inverted"}
        \\]}}
    ;
    var r_inv = try lintIdeogramJson(gpa, bad_bounds);
    defer r_inv.deinit(gpa);
    try std.testing.expect(!r_inv.valid);
}

test "ArtifactStore persists iterations, refs, and resolves source addresses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base_path);

    var store = try ArtifactStore.init(gpa, io, base_path, "s-test");
    defer store.deinit(gpa);

    const n1 = try store.saveIteration(gpa, "fake-png-1", "{\"seed\":1}");
    const n2 = try store.saveIteration(gpa, "fake-png-2", "{\"seed\":2}");
    try std.testing.expectEqual(@as(u32, 1), n1);
    try std.testing.expectEqual(@as(u32, 2), n2);

    const ref_id = try store.saveRef(gpa, "fake-ref");
    defer gpa.free(ref_id);
    try std.testing.expectEqualStrings("ref_r01", ref_id);

    const p0 = try store.resolveSourcePath(gpa, "0");
    defer gpa.free(p0);
    try std.testing.expect(std.mem.endsWith(u8, p0, "/base.png"));

    const p2 = try store.resolveSourcePath(gpa, "2");
    defer gpa.free(p2);
    try std.testing.expect(std.mem.endsWith(u8, p2, "/iters/iter_02.png"));

    const pr = try store.resolveSourcePath(gpa, "ref_r01");
    defer gpa.free(pr);
    try std.testing.expect(std.mem.endsWith(u8, pr, "/refs/ref_r01.png"));
}

test {
    _ = png;
}
