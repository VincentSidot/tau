//! Shared artifact helpers, Ideogram 4.6 static JSON bbox linter, bbox IoU guard,
//! Art-Director system prompt, and `client_tools` definitions for `tau-imagine`.

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
/// Minimal pure-Zig 8-bit PNG codec + crop/zoom & RGBA compositor.
pub const png = @import("png.zig");

const Allocator = std.mem.Allocator;

/// Owned result produced by any `tau-imagine` local `client_tool`.
pub const ToolOutput = struct {
    output: []u8,
    images: [][]u8 = &.{},
    exit_code: i32 = 0,

    /// Releases owned `output` and any `images` data URIs.
    pub fn deinit(self: *ToolOutput, gpa: Allocator) void {
        gpa.free(self.output);
        for (self.images) |im| gpa.free(im);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// All 15 `tau-imagine` Art-Director tools registered as `client_tools` on `tau daemon`
/// (`timeout_ms = 0` disables timeout so multi-seed generation & refinement never expire).
pub const client_tool_defs = [_]protocol.ClientToolDef{
    .{
        .name = "set_plan",
        .description = "Persist the durable session Plan (plan.json) with the user request, a 3-6 item atomic checklist with stable IDs (\"c1\"..\"c6\"), and autonomous limits (drafts, check, rounds). Call this first before generating.",
        .parameters_json =
        \\{"type":"object","properties":{"request":{"type":"string","description":"Canonical user brief"},"checklist":{"type":"array","minItems":1,"maxItems":6,"items":{"type":"object","properties":{"id":{"type":"string","description":"Short stable ID e.g. c1, c2"},"text":{"type":"string","description":"Atomic Yes/No requirement"}},"required":["id","text"]}},"drafts":{"type":"integer","minimum":1,"maximum":8},"check":{"type":"boolean"},"rounds":{"type":"integer","minimum":0,"maximum":8}},"required":["request","checklist"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "leave_defect",
        .description = "Record that the user explicitly chose to leave/accept a checklist defect ID (left_defects.json) so it is no longer audited or counted against acceptance.",
        .parameters_json =
        \\{"type":"object","properties":{"id":{"type":"string","description":"Checklist item ID to mark as left/ignored (e.g. c2)"}},"required":["id"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "generate_image",
        .description = "Generate an image (or multi-seed draft batch) via tau daemon. Saves the result into the session Artifact Store and returns the rendered image directly into your visual context. For Ideogram 4.6, pass the structured JSON layout prompt with 0-1000 [y_min,x_min,y_max,x_max] bboxes.",
        .parameters_json =
        \\{"type":"object","properties":{"prompt":{"type":"string","description":"English image prompt (or Ideogram 4.6 JSON layout prompt with compositional_deconstruction.elements)"},"model":{"type":"string","description":"Optional model id: \"auto\", \"qwen-image-2.1-turbo\", or \"ideogram-4.6\""},"width":{"type":"integer","description":"Width multiple of 16 (default 1024)"},"height":{"type":"integer","description":"Height multiple of 16 (default 1024)"},"seed":{"type":"integer","description":"Optional deterministic seed"},"n":{"type":"integer","description":"Optional draft batch count 1..8 (single VRAM window)"},"steps":{"type":"integer","description":"Optional denoising steps"},"acceleration":{"type":"string","enum":["quality","draft"],"description":"\"draft\" enables DiCache fast preview; \"quality\" runs full exact DiT"},"rgba":{"type":"boolean","description":"Transparent RGBA output (Qwen-Image-2.1 only)"}},"required":["prompt"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "edit_image",
        .description = "Edit or compose from one or more reference sources (\"0\" for edit base image, \"1\"..\"N\" for previous iterations, \"ref_r01\" for session references, or a local image path) via multi-ref editing. Pass optional `region` [y0,x0,y1,x1] (0-1000) for local retouches.",
        .parameters_json =
        \\{"type":"object","properties":{"prompt":{"type":"string","description":"English edit instruction or ref-to-image description"},"sources":{"type":"array","items":{"type":"string"},"description":"Source artifact IDs: \"0\" (base), \"1\"..\"N\" (iteration), \"ref_rNN\", or file path"},"region":{"type":"array","minItems":4,"maxItems":4,"items":{"type":"integer","minimum":0,"maximum":1000},"description":"Optional 0-1000 [y0,x0,y1,x1] local retouch region"},"model":{"type":"string","description":"Optional model id"},"width":{"type":"integer","description":"Optional output width multiple of 16"},"height":{"type":"integer","description":"Optional output height multiple of 16"},"denoise":{"type":"number","description":"Optional img2img denoise strength 0.05..1.0 for refinement passes"},"seed":{"type":"integer","description":"Optional deterministic seed"},"steps":{"type":"integer","description":"Optional denoising steps"},"acceleration":{"type":"string","enum":["quality","draft"]}},"required":["prompt","sources"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "inspect_region",
        .description = "Crop and enlarge a region of an artifact (\"0\", \"1\"..\"N\", or \"ref_rNN\") for close visual inspection of text, faces, hands, or fine detail. Costs zero GPU time.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Artifact id: \"0\" (base), \"1\"..\"N\" (iteration), or \"ref_rNN\""},"bbox":{"type":"array","minItems":4,"maxItems":4,"items":{"type":"integer","minimum":0,"maximum":1000},"description":"[y_min, x_min, y_max, x_max] on a 0-1000 grid, top-left origin"},"question":{"type":"string","description":"What you are checking"}},"required":["source","bbox"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "compare_images",
        .description = "Compose two artifacts side-by-side (A on left, B on right) for direct visual comparison and drift checking. Costs zero GPU time.",
        .parameters_json =
        \\{"type":"object","properties":{"sources":{"type":"array","minItems":2,"maxItems":2,"items":{"type":"string"},"description":"Two artifact IDs [A, B], e.g. [\"0\", \"2\"] or [\"1\", \"2\"]"},"note":{"type":"string","description":"What you are comparing"}},"required":["sources"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "search_reference",
        .description = "Gap-triggered SearXNG web & image reference lookup (only for real-world/niche/specific entities, never for purely creative prompts). Downloads up to max_images candidates into refs/ref_rNN.png and attaches them for visual curation.",
        .parameters_json =
        \\{"type":"object","properties":{"goal":{"type":"string","description":"What factual or visual detail is needed"},"query":{"type":"string","description":"Precise search query for one entity/subject"},"mode":{"type":"string","enum":["text","visual"],"description":"\"text\" for web facts, \"visual\" for image search + download"},"max_images":{"type":"integer","minimum":1,"maximum":4,"description":"Max candidate reference images to download (default 2)"}},"required":["goal","query"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "audit_image",
        .description = "Run an independent BLIND VLM auditor (isolated ephemeral context that never sees your reasoning) using VIEScore/EditScore rubric sqrt(SC * min(PQ, RC)) and your DSG atomic checklist. Supports pairwise A/B comparison when compare_with is set.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Iteration to audit (e.g. \"1\", \"2\")"},"compare_with":{"type":"string","description":"Optional second iteration for randomized blind pairwise A/B comparison"},"request":{"type":"string","description":"Current user brief (including latest directives)"},"checklist":{"type":"array","items":{"type":"string"},"description":"Atomic Yes/No DSG checklist items to verify"},"mode":{"type":"string","enum":["generate","edit"],"description":"\"edit\" includes source 0 alongside the candidate to detect unrequested drift"}},"required":["source","request"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "refine_image",
        .description = "Self-enhancement pass: runs a thinking=off factual re-description of the winning iteration (quoting exact readable text verbatim, no new inventions), then runs a high-quality low-denoise pass and saves final.png.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Winning iteration ID (e.g. \"2\")"},"model":{"type":"string","description":"Optional target refiner model (default qwen-image-2.1-turbo)"},"denoise":{"type":"number","description":"Low-denoise strength 0.15..0.55 (default 0.32)"},"width":{"type":"integer","description":"Target width multiple of 16"},"height":{"type":"integer","description":"Target height multiple of 16"}},"required":["source"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "finish_imagine",
        .description = "Mark the winning iteration as final.png in the session Artifact Store and conclude the run.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Winning iteration ID (e.g. \"2\")"},"summary":{"type":"string","description":"Concise summary of the final image"}},"required":["source","summary"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "compose_layers",
        .description = "Composite one or more RGBA foreground layers (generated with rgba=true) onto an RGB background plate on CPU in <5 ms (zero drift on untouched layers), with optional low-denoise lighting/shadow harmonization.",
        .parameters_json =
        \\{"type":"object","properties":{"background":{"type":"string","description":"Background artifact ID (\"0\", \"1\"..\"N\", or \"ref_rNN\")"},"layers":{"type":"array","items":{"type":"object","properties":{"source":{"type":"string"},"x":{"type":"integer","minimum":0,"maximum":1000,"description":"Top-left X on 0-1000 grid"},"y":{"type":"integer","minimum":0,"maximum":1000,"description":"Top-left Y on 0-1000 grid"},"scale":{"type":"number","description":"Scale factor 0.05..2.0 (default 1.0)"}},"required":["source"]}},"harmonize_denoise":{"type":"number","description":"Optional low-denoise harmonization pass 0.10..0.45 (omit for pure lossless CPU composite)"},"prompt":{"type":"string","description":"Optional harmonization lighting/atmosphere description"}},"required":["background","layers"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "extract_layout_json",
        .description = "Reverse Layout (Ref-to-JSON): inspect a reference image/wireframe/poster and extract a validated Ideogram 4.6 compositional_deconstruction JSON with exact 0-1000 [y0,x0,y1,x1] bboxes.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Reference artifact ID (\"0\", \"1\"..\"N\", or \"ref_rNN\")"},"goal":{"type":"string","description":"Optional adaptation goal (e.g. keep layout, swap product/text)"}},"required":["source"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "merge_candidates",
        .description = "DAG Multi-Parent Merge: blend two iterations (e.g. composition of source A with lighting/style of source B) via multi-ref Qwen-Image-2.1 editing.",
        .parameters_json =
        \\{"type":"object","properties":{"sources":{"type":"array","minItems":2,"maxItems":2,"items":{"type":"string"},"description":"Two iteration/ref IDs [A, B] to merge"},"instructions":{"type":"string","description":"Explicit role-tagged merge instructions (what to take from Picture 1 vs Picture 2)"},"model":{"type":"string","description":"Optional target model (default qwen-image-2.1-turbo)"},"seed":{"type":"integer"}},"required":["sources","instructions"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "lock_asset",
        .description = "Asset Lock: pin a winning iteration/character/product as an immutable reference asset (refs/ref_locked_<label>.png) so all downstream shots preserve exact identity.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Artifact ID to lock (e.g. \"2\")"},"label":{"type":"string","description":"Short alphanumeric asset name (e.g. \"hero\", \"product\")"},"notes":{"type":"string","description":"What identity traits must remain invariant"}},"required":["source","label"]}
        ,
        .timeout_ms = 0,
    },
    .{
        .name = "taste_memory",
        .description = "Read or update lightweight User Taste Memory (liked style cues and negative preferences like 'no oversaturated HDR') persisted across sessions.",
        .parameters_json =
        \\{"type":"object","properties":{"action":{"type":"string","enum":["read","like","dislike"]},"note":{"type":"string","description":"Style cue or negative preference to record (for like/dislike)"}},"required":["action"]}
        ,
        .timeout_ms = 0,
    },
};

/// Builds the position-0 Art-Director system prompt for `tau-imagine`.
pub fn buildSystemPrompt(gpa: Allocator, mode: []const u8, model_hint: ?[]const u8) Allocator.Error![]u8 {
    const mode_note: []const u8 = if (std.mem.eql(u8, mode, "edit"))
        "MODE: EDIT / REF-TO-IMAGE. Source \"0\" is the original user image (base.png). Preserving untouched regions/identity is half the deliverable. Keep linear edit depth <= 2: if an attempt drifts, fork back from \"0\" (or the last clean ancestor) with consolidated instructions."
    else
        "MODE: GENERATE (Text-to-Image + optional Ref-to-Image).";

    const model_note: []const u8 = if (model_hint) |m|
        if (m.len > 0 and !std.ascii.eqlIgnoreCase(m, "auto")) m else "auto (route Ideogram 4.6 for posters/layout/typography via JSON bbox; Qwen-Image-2.1 for photoreal/multi-ref/edit/RGBA)"
    else
        "auto (route Ideogram 4.6 for posters/layout/typography via JSON bbox; Qwen-Image-2.1 for photoreal/multi-ref/edit/RGBA)";

    return gpa.print(
        \\You are `tau-imagine`, an expert multimodal Art Director powered by `tau daemon`.
        \\{s}
        \\Model routing: {s}.
        \\
        \\Workflow (strictly follow):
        \\1. PLAN FIRST: Call `set_plan` with the canonical request and a 3-6 item atomic Yes/No checklist with stable IDs (`c1`..`c6`). Never bloat prompts across iterations — patch specific slots (or JSON elements for Ideogram 4.6) instead. If the user says a defect is fine, call `leave_defect` with its checklist ID.
        \\2. GAP-TRIGGERED RESEARCH: Only call `search_reference` when the brief requires real-world/niche/specific visual facts (vehicles, architecture, uniforms, products). Skip for purely creative prompts. When using downloaded `ref_rNN` in `edit_image`, explicitly tag each ref's role ("use ref_r01 only for chassis geometry, ignore its lighting").
        \\3. MACRO-BATCH DRAFT -> POLISH: Prefer generating fast drafts (`acceleration: "draft"`, `n` within plan `limits.drafts`) before spending full-quality passes. Never resubmit an identical `(prompt, seed, width, height)`.
        \\4. IDEOGRAM 4.6 JSON BBOX: When targeting `ideogram-4.6`, write the structured JSON prompt `{{"aspect_ratio":"...","high_level_description":"...","compositional_deconstruction":{{"background":"...","elements":[{{"type":"obj"|"text","bbox":[y0,x0,y1,x1],"text":"...","desc":"..."}}]}}}}` on the 0-1000 top-left grid.
        \\5. BLIND AUDIT: When plan `limits.check` is true, call `audit_image` on your best candidate(s) (returns structured verdicts per checklist ID with optional 0-1000 defect `bbox`). Use `edit_image(..., region=[y0,x0,y1,x1])` for targeted local retouches and `inspect_region` before claiming subtle text/hand/face defects.
        \\6. ANTI-DRIFT & STOP RULE: Never chain more than 2 edits linearly (`depth <= 2`); restart from clean ancestor if drift occurs. Respect plan `limits.rounds` (default 3); if 2 consecutive audits reject the exact same set of failed checklist IDs, pick the best iteration or ask the user.
        \\7. SELF-ENHANCEMENT & FINISH: Optionally call `refine_image` (factual `thinking=off` re-description + low-denoise pass), then call `finish_imagine` with the winning iteration. Always write image prompts in ENGLISH; reply to the user in their language.
    ,
        .{ mode_note, model_note },
    );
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

/// Validates an Ideogram 4.6 JSON layout prompt before spending GPU time.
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

/// Maps an artifact source ID (`"0"`/`"base"`, `"1"`..`"N"`, `"iter_01"`, `"ref_r01"`, `"final"`)
/// to its relative daemon artifact path, or `null` when `source` is a raw local filesystem path.
pub fn sourceToRelArtifact(gpa: Allocator, source: []const u8) Allocator.Error!?[]u8 {
    const s = std.mem.trim(u8, source, " \t\r\n");
    if (std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "base")) {
        return try gpa.dupe(u8, "base.png");
    }
    if (std.mem.eql(u8, s, "final") or std.mem.eql(u8, s, "final.png")) {
        return try gpa.dupe(u8, "final.png");
    }
    if (std.fmt.parseInt(u32, s, 10) catch null) |n| {
        return try gpa.print("iters/iter_{d:0>2}.png", .{n});
    }
    if (std.mem.startsWith(u8, s, "ref_")) {
        if (std.mem.endsWith(u8, s, ".png")) return try gpa.print("refs/{s}", .{s});
        return try gpa.print("refs/{s}.png", .{s});
    }
    if (std.mem.startsWith(u8, s, "iter_")) {
        if (std.mem.endsWith(u8, s, ".png")) return try gpa.print("iters/{s}", .{s});
        return try gpa.print("iters/{s}.png", .{s});
    }
    return null;
}

/// Reads an image source either from `tau daemon`'s Artifact Store (for IDs `"0"`, `"1"`, `"ref_r01"`)
/// or directly from disk (for explicit local file paths).
pub fn readSourceBytes(
    gpa: Allocator,
    io: std.Io,
    backend: dc.Backend,
    sid: []const u8,
    source: []const u8,
) dc.BackendError![]u8 {
    if (try sourceToRelArtifact(gpa, source)) |rel| {
        defer gpa.free(rel);
        return backend.getArtifact(gpa, sid, rel);
    }
    return std.Io.Dir.cwd().readFileAlloc(io, source, gpa, .limited(32 << 20)) catch return error.NotFound;
}

/// Counts existing items in `list_json[field]` (`"iters"`, `"refs"`, `"crops"`) to pick the next 1-based index.
pub fn nextArtifactIndex(gpa: Allocator, backend: dc.Backend, sid: []const u8, field: []const u8) Allocator.Error!u32 {
    const raw = backend.listArtifacts(gpa, sid) catch return 1;
    defer gpa.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{}) catch return 1;
    defer parsed.deinit();
    if (parsed.value != .object) return 1;
    const arr = parsed.value.object.get(field) orelse return 1;
    if (arr != .array) return 1;
    return @intCast(arr.array.items.len + 1);
}

/// Saves a new iteration PNG (`iters/iter_NN.png`) and optional metadata JSON onto `tau daemon`.
pub fn saveIteration(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    next_n: u32,
    png_bytes: []const u8,
    meta_json: ?[]const u8,
) dc.BackendError!u32 {
    const img_rel = try gpa.print("iters/iter_{d:0>2}.png", .{next_n});
    defer gpa.free(img_rel);
    try backend.putArtifact(gpa, sid, img_rel, png_bytes);
    if (meta_json) |mj| {
        const meta_rel = try gpa.print("iters/iter_{d:0>2}.json", .{next_n});
        defer gpa.free(meta_rel);
        backend.putArtifact(gpa, sid, meta_rel, mj) catch |err| {
            std.log.scoped(.imagine).debug("non-fatal metadata upload failed for {s}: {t}", .{ meta_rel, err });
        };
    }
    return next_n;
}

/// Saves a derived crop or comparison PNG (`crops/<prefix>_NN.png`) onto `tau daemon`.
pub fn saveDerived(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    prefix: []const u8,
    png_bytes: []const u8,
) dc.BackendError![]u8 {
    const next_n = try nextArtifactIndex(gpa, backend, sid, "crops");
    const rel = try gpa.print("crops/{s}_{d:0>2}.png", .{ prefix, next_n });
    errdefer gpa.free(rel);
    try backend.putArtifact(gpa, sid, rel, png_bytes);
    return rel;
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
pub fn decodeBase64OrDataUri(gpa: Allocator, raw: []const u8) error{ OutOfMemory, InvalidBase64 }![]u8 {
    const payload = if (std.mem.find(u8, raw, ";base64,")) |idx| raw[idx + ";base64,".len ..] else raw;
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(payload) catch return error.InvalidBase64;
    const out = try gpa.alloc(u8, dec_len);
    errdefer gpa.free(out);
    std.base64.standard.Decoder.decode(out, payload) catch return error.InvalidBase64;
    return out;
}

/// Extracts the first PNG from an OpenAI/neutrino `/v1/images/*` JSON response.
pub fn extractFirstPngFromResp(gpa: Allocator, resp_json: []const u8) ?[]u8 {
    var rp = std.json.parseFromSlice(std.json.Value, gpa, resp_json, .{}) catch return null;
    defer rp.deinit();
    if (rp.value != .object) return null;
    const dv = rp.value.object.get("data") orelse return null;
    if (dv != .array or dv.array.items.len == 0 or dv.array.items[0] != .object) return null;
    const bv = dv.array.items[0].object.get("b64_json") orelse return null;
    if (bv != .string) return null;
    return decodeBase64OrDataUri(gpa, bv.string) catch null;
}

test "lintIdeogramJson validates bboxes and catches invalid bounds and text overlaps" {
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

test "sourceToRelArtifact resolves base, iterations, refs, and ignores raw file paths" {
    const gpa = std.testing.allocator;
    const r0 = (try sourceToRelArtifact(gpa, "0")).?;
    defer gpa.free(r0);
    try std.testing.expectEqualStrings("base.png", r0);

    const r2 = (try sourceToRelArtifact(gpa, "2")).?;
    defer gpa.free(r2);
    try std.testing.expectEqualStrings("iters/iter_02.png", r2);

    const rr = (try sourceToRelArtifact(gpa, "ref_r01")).?;
    defer gpa.free(rr);
    try std.testing.expectEqualStrings("refs/ref_r01.png", rr);

    try std.testing.expect((try sourceToRelArtifact(gpa, "/tmp/photo.png")) == null);
}

test {
    _ = png;
}
