//! `tau imagine` Art-Director orchestration primitives (`tau#13`):
//! - Canonical Scene Spec & Davidson Scene Graph (DSG) anti-regression checklist
//! - Duplicate `(prompt, seed, W, H)` rejection & hard anti-drift edit-depth guard (`depth <= 2`)
//! - Isolated ephemeral sub-agents (`audit_image` blind pairwise critic, `refine_image` `thinking=off`
//!   re-description + quality pass, `search_reference` gap-triggered SearXNG web + image search)
//! - Dynamic Art-Director system prompt & KV-safe iteration-ledger compaction template.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");

const Allocator = std.mem.Allocator;

/// Maximum linear edit depth before enforcing an anti-drift ancestor fork (`tau#13`).
pub const max_edit_depth: u32 = 2;

/// Recorded metadata for one generated or edited iteration in the current session.
pub const IterRecord = struct {
    n: u32,
    prompt_hash: u64,
    seed: u64,
    width: u32,
    height: u32,
    parent_source: ?u32 = null,
    edit_depth: u32 = 0,
    accepted: bool = false,
};

/// In-memory session guardrails for an Art-Director run (`tau#13`).
pub const DirectorTracker = struct {
    iters: std.ArrayList(IterRecord) = .empty,
    stale_reject_streak: u32 = 0,
    last_issue_hash: u64 = 0,

    /// Releases tracked iteration records.
    pub fn deinit(self: *DirectorTracker, gpa: Allocator) void {
        self.iters.deinit(gpa);
    }

    /// Computes a stable 64-bit hash of `(prompt, seed, width, height)` for duplicate detection.
    pub fn signatureHash(prompt: []const u8, seed: u64, width: u32, height: u32) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(prompt);
        h.update(std.mem.asBytes(&seed));
        h.update(std.mem.asBytes(&width));
        h.update(std.mem.asBytes(&height));
        return h.final();
    }

    /// Returns the existing iteration number if `(prompt, seed, width, height)` was already rendered.
    pub fn findDuplicate(self: *const DirectorTracker, prompt: []const u8, seed: u64, width: u32, height: u32) ?u32 {
        const sig = signatureHash(prompt, seed, width, height);
        for (self.iters.items) |it| {
            if (it.prompt_hash == sig and it.seed == seed and it.width == width and it.height == height) {
                return it.n;
            }
        }
        return null;
    }

    /// Computes the edit depth of `parent_iter` (`0` = base image -> depth `1`; `iter N` -> `depth(N) + 1`).
    pub fn nextEditDepth(self: *const DirectorTracker, parent_iter: ?u32) u32 {
        const pid = parent_iter orelse return 0;
        if (pid == 0) return 1;
        for (self.iters.items) |it| {
            if (it.n == pid) return it.edit_depth + 1;
        }
        return 1;
    }

    /// True if chaining another edit onto `parent_iter` would violate `max_edit_depth` (`<= 2`)
    /// and should instead fork from the last clean ancestor (`source 0` or root iteration).
    pub fn exceedsEditDepth(self: *const DirectorTracker, parent_iter: ?u32) bool {
        return self.nextEditDepth(parent_iter) > max_edit_depth;
    }

    /// Records a newly saved iteration.
    pub fn record(
        self: *DirectorTracker,
        gpa: Allocator,
        n: u32,
        prompt: []const u8,
        seed: u64,
        width: u32,
        height: u32,
        parent_iter: ?u32,
    ) Allocator.Error!void {
        const depth = self.nextEditDepth(parent_iter);
        try self.iters.append(gpa, .{
            .n = n,
            .prompt_hash = signatureHash(prompt, seed, width, height),
            .seed = seed,
            .width = width,
            .height = height,
            .parent_source = parent_iter,
            .edit_depth = depth,
        });
    }

    /// Records an audit outcome and returns `true` when the stop-rule triggers
    /// (2 consecutive rejects without introducing any new issue).
    pub fn recordAudit(self: *DirectorTracker, iter_n: u32, accepted: bool, issues_text: []const u8) bool {
        for (self.iters.items) |*it| {
            if (it.n == iter_n) it.accepted = accepted;
        }
        if (accepted) {
            self.stale_reject_streak = 0;
            self.last_issue_hash = 0;
            return false;
        }
        const h = std.hash.Wyhash.hash(0, issues_text);
        if (h == self.last_issue_hash and h != 0) {
            self.stale_reject_streak += 1;
        } else {
            self.last_issue_hash = h;
            self.stale_reject_streak = 1;
        }
        return self.stale_reject_streak >= 2;
    }
};

/// Additional Art-Director orchestration tool definitions (`search_reference`, `audit_image`, `refine_image`, `finish_imagine`).
pub const director_tool_defs = [_]tools.ToolDef{
    .{
        .name = "search_reference",
        .description = "Gap-triggered SearXNG web & image reference lookup (only for real-world/niche/specific entities, never for purely creative prompts). Downloads up to max_images candidates into refs/ref_rNN.png and attaches them for visual curation.",
        .parameters_json =
        \\{"type":"object","properties":{"goal":{"type":"string","description":"What factual or visual detail is needed"},"query":{"type":"string","description":"Precise search query for one entity/subject"},"mode":{"type":"string","enum":["text","visual"],"description":"\"text\" for web facts, \"visual\" for image search + download"},"max_images":{"type":"integer","minimum":1,"maximum":4,"description":"Max candidate reference images to download (default 2)"}},"required":["goal","query"]}
        ,
    },
    .{
        .name = "audit_image",
        .description = "Run an independent BLIND VLM auditor (isolated ephemeral context that never sees your reasoning) using VIEScore/EditScore rubric sqrt(SC * min(PQ, RC)) and your DSG atomic checklist. Supports pairwise A/B comparison when compare_with is set.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Iteration to audit (e.g. \"1\", \"2\")"},"compare_with":{"type":"string","description":"Optional second iteration for randomized blind pairwise A/B comparison"},"request":{"type":"string","description":"Current user brief (including latest directives)"},"checklist":{"type":"array","items":{"type":"string"},"description":"Atomic Yes/No DSG checklist items to verify"},"mode":{"type":"string","enum":["generate","edit"],"description":"\"edit\" includes source 0 alongside the candidate to detect unrequested drift"}},"required":["source","request"]}
        ,
    },
    .{
        .name = "refine_image",
        .description = "Self-enhancement pass: runs a thinking=off factual re-description of the winning iteration (quoting exact readable text verbatim, no new inventions), then runs a high-quality low-denoise pass and saves final.png.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Winning iteration ID (e.g. \"2\")"},"model":{"type":"string","description":"Optional target refiner model (default qwen-image-2.1-turbo)"},"denoise":{"type":"number","description":"Low-denoise strength 0.15..0.55 (default 0.32)"},"width":{"type":"integer","description":"Target width multiple of 16"},"height":{"type":"integer","description":"Target height multiple of 16"}},"required":["source"]}
        ,
    },
    .{
        .name = "finish_imagine",
        .description = "Mark the winning iteration as final.png in the session Artifact Store and conclude the run.",
        .parameters_json =
        \\{"type":"object","properties":{"source":{"type":"string","description":"Winning iteration ID (e.g. \"2\")"},"summary":{"type":"string","description":"Concise summary of the final image"}},"required":["source","summary"]}
        ,
    },
};

/// Returns `true` if `name` is one of the 4 Art-Director orchestration tools.
pub fn isDirectorTool(name: []const u8) bool {
    for (director_tool_defs) |d| {
        if (std.mem.eql(u8, d.name, name)) return true;
    }
    return false;
}

/// Builds the position-0 Art-Director system prompt for `tau imagine` (`tau#13`).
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
        \\You are `tau imagine`, an expert multimodal Art Director driving local `neutrino-serve` image models.
        \\{s}
        \\Model routing: {s}.
        \\
        \\Workflow (strictly follow):
        \\1. PLAN FIRST: Formulate a concise Canonical Scene Spec (subject, pose, setting, lighting, style, exact text) and a 3-6 item atomic Yes/No DSG checklist. Never bloat prompts across iterations — patch specific slots (or JSON elements for Ideogram 4.6) instead.
        \\2. GAP-TRIGGERED RESEARCH: Only call `search_reference` when the brief requires real-world/niche/specific visual facts (vehicles, architecture, uniforms, products). Skip for purely creative prompts. When using downloaded `ref_rNN` in `edit_image`, explicitly tag each ref's role ("use ref_r01 only for chassis geometry, ignore its lighting").
        \\3. MACRO-BATCH DRAFT -> POLISH: Prefer generating 2-4 fast drafts (`acceleration: "draft"`, `n: 2..4`) before spending full-quality passes. Never resubmit an identical `(prompt, seed, width, height)`.
        \\4. IDEOGRAM 4.6 JSON BBOX: When targeting `ideogram-4.6`, write the structured JSON prompt `{{"aspect_ratio":"...","high_level_description":"...","compositional_deconstruction":{{"background":"...","elements":[{{"type":"obj"|"text","bbox":[y0,x0,y1,x1],"text":"...","desc":"..."}}]}}}}` on the 0-1000 top-left grid.
        \\5. BLIND AUDIT: Call `audit_image` on your best candidate(s) (use `compare_with` for blind A/B comparison of top-2). Use `inspect_region` before claiming subtle text/hand/face defects.
        \\6. ANTI-DRIFT & STOP RULE: Never chain more than 2 edits linearly (`depth <= 2`); restart from clean ancestor if drift occurs. Cap refinement at 3 rounds; if 2 consecutive audits reject without new issues, pick the best iteration.
        \\7. SELF-ENHANCEMENT & FINISH: Optionally call `refine_image` (factual `thinking=off` re-description + low-denoise pass), then call `finish_imagine` with the winning iteration. Always write image prompts in ENGLISH; reply to the user in their language.
    ,
        .{ mode_note, model_note },
    );
}

/// Executes one Art-Director orchestration tool (`audit_image`, `refine_image`, `search_reference`, `finish_imagine`).
pub fn executeDirectorTool(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    model_name: []const u8,
    caps: *const llm.image_api.CapabilitiesInfo,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
    tracker: *DirectorTracker,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    if (std.mem.eql(u8, name, "audit_image")) {
        return execAuditImage(gpa, io, store_dir, session_id, model_name, caps, client, cancel_flag, tracker, arguments_json);
    }
    if (std.mem.eql(u8, name, "refine_image")) {
        return execRefineImage(gpa, io, store_dir, session_id, model_name, client, cancel_flag, arguments_json);
    }
    if (std.mem.eql(u8, name, "search_reference")) {
        return execSearchReference(gpa, io, store_dir, session_id, arguments_json);
    }
    if (std.mem.eql(u8, name, "finish_imagine")) {
        return execFinishImagine(gpa, io, store_dir, session_id, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown director tool '{s}'", .{name}), .exit_code = 1 };
}

fn execAuditImage(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    model_name: []const u8,
    caps: *const llm.image_api.CapabilitiesInfo,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
    tracker: *DirectorTracker,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        source: []const u8,
        compare_with: ?[]const u8 = null,
        request: []const u8,
        checklist: ?[]const []const u8 = null,
        mode: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for audit_image"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    var imgs: std.ArrayList([]u8) = .empty;
    defer {
        for (imgs.items) |im| gpa.free(im);
        imgs.deinit(gpa);
    }

    const is_edit = if (args.mode) |m| std.mem.eql(u8, m, "edit") else false;
    if (is_edit) {
        const p0 = try art.resolveSourcePath(gpa, "0");
        defer gpa.free(p0);
        if (std.Io.Dir.cwd().readFileAlloc(io, p0, gpa, .limited(32 << 20))) |b0| {
            defer gpa.free(b0);
            try imgs.append(gpa, try tools.image.encodePngDataUri(gpa, b0));
        } else |_| {
            // Optional base.png absent; proceed with candidate alone.
        }
    }

    const p1 = try art.resolveSourcePath(gpa, args.source);
    defer gpa.free(p1);
    const b1 = std.Io.Dir.cwd().readFileAlloc(io, p1, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(b1);
    try imgs.append(gpa, try tools.image.encodePngDataUri(gpa, b1));

    var pairwise = false;
    if (args.compare_with) |cw| {
        if (cw.len > 0) {
            const p2 = try art.resolveSourcePath(gpa, cw);
            defer gpa.free(p2);
            if (std.Io.Dir.cwd().readFileAlloc(io, p2, gpa, .limited(32 << 20))) |b2| {
                defer gpa.free(b2);
                try imgs.append(gpa, try tools.image.encodePngDataUri(gpa, b2));
                pairwise = true;
            } else |_| {
                // Ignore missing second candidate and fall back to single audit.
            }
        }
    }

    var brief: std.ArrayList(u8) = .empty;
    defer brief.deinit(gpa);
    try brief.print(gpa, "User request:\n{s}\n", .{args.request});
    if (args.checklist) |cl| {
        if (cl.len > 0) {
            try brief.appendSlice(gpa, "\nAtomic DSG Checklist (verify every item):\n");
            for (cl, 0..) |item, i| {
                try brief.print(gpa, "{d}. {s}\n", .{ i + 1, item });
            }
            // Pre-score every atomic DSG clause with 1-pass native VQAScore when supported (`neutrino#113`).
            if (caps.vision_vqa_score and imgs.items.len > 0) {
                const candidate_uri = if (is_edit and imgs.items.len >= 2) imgs.items[1] else imgs.items[0];
                var vqa_req: std.ArrayList(u8) = .empty;
                defer vqa_req.deinit(gpa);
                try vqa_req.appendSlice(gpa, "{\"image\":");
                try appendJsonEscaped(gpa, &vqa_req, candidate_uri);
                try vqa_req.appendSlice(gpa, ",\"clauses\":[");
                for (cl, 0..) |item, i| {
                    if (i > 0) try vqa_req.append(gpa, ',');
                    try appendJsonEscaped(gpa, &vqa_req, item);
                }
                try vqa_req.appendSlice(gpa, "]}");
                if (client.postVisionScore(gpa, vqa_req.items)) |vqa_resp| {
                    defer gpa.free(vqa_resp);
                    try brief.print(gpa, "\nObjective 1-pass VQAScore P(\"Yes\") per clause (use as calibrated evidence):\n{s}\n", .{vqa_resp});
                } else |_| {
                    // Best-effort: continue blind audit even if VQAScore endpoint is unavailable.
                }
            }
        }
    }
    if (is_edit) {
        try brief.appendSlice(gpa, "\nEDIT MODE: Image 1 is the ORIGINAL before the edit. Penalize any unrequested drift in identity, framing, colors, or background.\n");
    }
    if (pairwise) {
        try brief.print(gpa, "\nPAIRWISE BLIND COMPARISON: Candidate A = source '{s}', Candidate B = source '{s}'. Pick the winner that satisfies more checklist items without regressions.\n", .{ args.source, args.compare_with.? });
    }

    const auditor_sys =
        \\You are an independent, skeptical image auditor. You never see the art director's reasoning.
        \\Evaluate using VIEScore/EditScore: SC (semantic compliance 0-10), PQ (perceptual quality 0-10), RC (region/identity consistency 0-10), overall = sqrt(SC * min(PQ, RC)).
        \\Reply ONLY with a compact JSON object:
        \\{"accepted":bool,"winner":"A"|"B"|null,"scores":{"sc":0-10,"pq":0-10,"rc":0-10},"failed_checklist":[...],"issues":[{"desc":"...","severity":"minor|major|critical"}],"recommended_op":"accept|regenerate|edit|fork_ancestor","summary":"1-2 sentences"}
    ;

    const imgs_const: []const []const u8 = @ptrCast(imgs.items);
    const nodes = [_]protocol.SessionNode{
        .{ .id = "aud-sys", .kind = .system, .content = auditor_sys },
        .{ .id = "aud-usr", .kind = .user, .content = brief.items, .images = imgs_const },
    };

    var comp = client.completeStream(gpa, .{
        .model = model_name,
        .nodes = &nodes,
        .tool_mode = "none",
        .reasoning_effort = "low",
        .cache_policy = "ephemeral",
        .max_tokens = 1024,
    }, null, cancel_flag) catch |err| {
        return .{ .output = try gpa.print("error: blind auditor call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer comp.deinit(gpa);

    const accepted = std.mem.find(u8, comp.content, "\"accepted\":true") != null or
        std.mem.find(u8, comp.content, "\"accepted\": true") != null;
    const iter_n = std.fmt.parseInt(u32, args.source, 10) catch 0;
    const stop_triggered = tracker.recordAudit(iter_n, accepted, comp.content);

    if (stop_triggered) {
        return .{
            .output = try gpa.print("{s}\n\n[STOP RULE TRIGGERED: 2 consecutive rejects with no new issue — call finish_imagine with your best iteration or ask the user.]", .{comp.content}),
            .exit_code = 0,
        };
    }
    return .{ .output = try gpa.dupe(u8, comp.content), .exit_code = 0 };
}

fn execRefineImage(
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
        model: ?[]const u8 = null,
        denoise: ?f32 = null,
        width: ?u32 = null,
        height: ?u32 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for refine_image"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const src_path = try art.resolveSourcePath(gpa, args.source);
    defer gpa.free(src_path);
    const src_bytes = std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(src_bytes);
    const src_uri = try tools.image.encodePngDataUri(gpa, src_bytes);
    defer gpa.free(src_uri);

    // Step 1: thinking=off factual re-description of the winning image.
    const refiner_sys =
        \\You write the conditioning prompt for a low-denoise hires-fix refinement pass.
        \\DESCRIBE strictly what is already visible in the image in one concise English paragraph (subject, materials, lighting, palette, composition).
        \\Quote any readable text verbatim in double quotes. Do NOT request changes or invent new elements.
    ;
    const ref_imgs = [_][]const u8{src_uri};
    const nodes = [_]protocol.SessionNode{
        .{ .id = "ref-sys", .kind = .system, .content = refiner_sys },
        .{ .id = "ref-usr", .kind = .user, .content = "Describe this image factually for a low-denoise refinement pass.", .images = &ref_imgs },
    };
    var comp = client.completeStream(gpa, .{
        .model = model_name,
        .nodes = &nodes,
        .tool_mode = "none",
        .reasoning_effort = "off",
        .cache_policy = "ephemeral",
        .max_tokens = 384,
    }, null, cancel_flag) catch |err| {
        return .{ .output = try gpa.print("error: refiner prompt call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer comp.deinit(gpa);
    const desc = std.mem.trim(u8, comp.content, " \t\r\n");

    // Step 2: Run high-quality low-denoise pass via `/v1/images/edits`.
    const denoise: f32 = std.math.clamp(args.denoise orelse 0.32, 0.05, 0.85);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try appendJsonEscaped(gpa, &body, if (desc.len > 0) desc else "high-detail photograph preserving all existing details");
    if (args.model) |m| {
        try body.appendSlice(gpa, ",\"model\":");
        try appendJsonEscaped(gpa, &body, m);
    }
    if (args.width) |w| try body.print(gpa, ",\"width\":{d}", .{w});
    if (args.height) |h| try body.print(gpa, ",\"height\":{d}", .{h});
    try body.print(gpa, ",\"denoise\":{d:.3},\"images\":[", .{denoise});
    try appendJsonEscaped(gpa, &body, src_uri);
    try body.appendSlice(gpa, "]}");

    const resp = client.postImage(gpa, true, body.items) catch |err| {
        return .{ .output = try gpa.print("error: refine image pass failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(resp);

    var rp = std.json.parseFromSlice(std.json.Value, gpa, resp, .{}) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid JSON from neutrino refine pass"), .exit_code = 1 };
    };
    defer rp.deinit();
    const data_v = if (rp.value == .object) rp.value.object.get("data") else null;
    if (data_v == null or data_v.? != .array or data_v.?.array.items.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: empty refine image response"), .exit_code = 1 };
    }
    const b64_v = data_v.?.array.items[0].object.get("b64_json") orelse {
        return .{ .output = try gpa.dupe(u8, "error: missing b64_json in refine response"), .exit_code = 1 };
    };
    const out_png = tools.image.decodeBase64OrDataUri(gpa, b64_v.string) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid base64 in refine response"), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const iter_n = art.saveIteration(gpa, out_png, "{\"refined\":true}") catch |err| {
        return .{ .output = try gpa.print("error: failed to save refined iteration: {t}", .{err}), .exit_code = 1 };
    };
    const final_path = try gpa.print("{s}/final.png", .{art.root_dir});
    defer gpa.free(final_path);
    if (std.Io.Dir.cwd().createFile(io, final_path, .{ .truncate = true })) |f| {
        defer f.close(io);
        f.writeStreamingAll(io, out_png) catch {
            // Non-fatal: iteration PNG is already saved.
        };
    } else |_| {
        // Non-fatal: iteration PNG is already saved.
    }

    const out_imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(out_imgs);
    out_imgs[0] = try tools.image.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("refined source '{s}' -> saved as iteration {d} and final.png (denoise={d:.2})\nrefiner_prompt: {s}", .{
            args.source, iter_n, denoise, desc,
        }),
        .images = out_imgs,
        .exit_code = 0,
    };
}

fn execSearchReference(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        goal: []const u8,
        query: []const u8,
        mode: ?[]const u8 = null,
        max_images: ?u32 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for search_reference"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;
    const is_visual = if (args.mode) |m| std.mem.eql(u8, m, "visual") else false;
    const max_imgs: u32 = @min(args.max_images orelse 2, 4);

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    // Delegate HTTPS SearXNG JSON query + optional image download to a bounded python3 one-shot
    // (reuses system TLS + optional `pass infra/searxng-basic-auth` without pulling TLS into static Zig ELF).
    const py_script =
        \\import base64, io, json, os, pathlib, subprocess, sys, urllib.parse, urllib.request
        \\args = json.loads(sys.stdin.read())
        \\base = os.environ.get("TAU_SEARXNG_URL", "https://search.vsidot.fr").rstrip("/")
        \\auth = os.environ.get("TAU_SEARXNG_AUTH", "")
        \\if not auth:
        \\    try:
        \\        auth = subprocess.check_output(["pass", "infra/searxng-basic-auth"], text=True, timeout=3).splitlines()[0].strip()
        \\    except Exception:
        \\        auth = ""
        \\hdrs = {"User-Agent": "tau-imagine/1.0"}
        \\if auth and ":" in auth:
        \\    hdrs["Authorization"] = "Basic " + base64.b64encode(auth.encode()).decode()
        \\cat = "images" if args["visual"] else "general"
        \\q = urllib.parse.urlencode({"q": args["query"], "format": "json", "categories": cat})
        \\req = urllib.request.Request(f"{base}/search?{q}", headers=hdrs)
        \\with urllib.request.urlopen(req, timeout=15) as r:
        \\    data = json.loads(r.read().decode("utf-8", "replace"))
        \\results = data.get("results", [])[:6]
        \\saved = []
        \\if args["visual"]:
        \\    ref_dir = pathlib.Path(args["refs_dir"])
        \\    ref_dir.mkdir(parents=True, exist_ok=True)
        \\    existing = len(list(ref_dir.glob("ref_r*.png")))
        \\    for hit in results:
        \\        if len(saved) >= args["max_images"]:
        \\            break
        \\        u = hit.get("img_src") or ""
        \\        if not u.startswith("http"):
        \\            continue
        \\        try:
        \\            ireq = urllib.request.Request(u, headers={"User-Agent": "tau-imagine/1.0"})
        \\            with urllib.request.urlopen(ireq, timeout=10) as ir:
        \\                raw = ir.read(10_000_000)
        \\            from PIL import Image
        \\            with Image.open(io.BytesIO(raw)) as im:
        \\                im = im.convert("RGB")
        \\                if min(im.size) < 256:
        \\                    continue
        \\                if max(im.size) > 1024:
        \\                    s = 1024 / max(im.size)
        \\                    im = im.resize((round(im.width * s), round(im.height * s)), Image.LANCZOS)
        \\                existing += 1
        \\                rid = f"ref_r{existing:02d}"
        \\                out_p = ref_dir / f"{rid}.png"
        \\                im.save(out_p, "PNG")
        \\                saved.append({"id": rid, "path": str(out_p), "title": hit.get("title", ""), "url": u})
        \\        except Exception:
        \\            continue
        \\out = {"saved": saved, "snippets": [{"title": r.get("title",""), "url": r.get("url",""), "content": (r.get("content") or "")[:240]} for r in results[:5]]}
        \\print(json.dumps(out))
    ;

    const refs_dir = try gpa.print("{s}/refs", .{art.root_dir});
    defer gpa.free(refs_dir);
    const payload = try std.json.Stringify.valueAlloc(gpa, .{
        .query = args.query,
        .visual = is_visual,
        .max_images = max_imgs,
        .refs_dir = refs_dir,
    }, .{});
    defer gpa.free(payload);

    const r = try tools.config.runWithStdin(gpa, io, &.{ "python3", "-c", py_script }, ".", payload, 32 * 1024, 30_000);
    defer gpa.free(r.output);
    if (r.exit_code != 0) {
        return .{ .output = try gpa.print("error: search_reference failed (exit {d}): {s}", .{ r.exit_code, r.output }), .exit_code = 1 };
    }

    var out_imgs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out_imgs.items) |im| gpa.free(im);
        out_imgs.deinit(gpa);
    }
    var sp = std.json.parseFromSlice(std.json.Value, gpa, r.output, .{}) catch {
        return .{ .output = try gpa.dupe(u8, r.output), .exit_code = 0 };
    };
    defer sp.deinit();
    if (sp.value == .object) {
        if (sp.value.object.get("saved")) |sv| {
            if (sv == .array) {
                for (sv.array.items) |item| {
                    if (item != .object) continue;
                    const pv = item.object.get("path") orelse continue;
                    if (pv != .string) continue;
                    const raw = std.Io.Dir.cwd().readFileAlloc(io, pv.string, gpa, .limited(16 << 20)) catch continue;
                    defer gpa.free(raw);
                    try out_imgs.append(gpa, try tools.image.encodePngDataUri(gpa, raw));
                }
            }
        }
    }
    return .{
        .output = try gpa.print("search_reference ({s}): {s}", .{ args.goal, r.output }),
        .images = try out_imgs.toOwnedSlice(gpa),
        .exit_code = 0,
    };
}

fn execFinishImagine(
    gpa: Allocator,
    io: std.Io,
    store_dir: []const u8,
    session_id: []const u8,
    arguments_json: []const u8,
) Allocator.Error!tools.ToolResult {
    const Args = struct {
        source: []const u8,
        summary: []const u8,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for finish_imagine"), .exit_code = 2 };
    };
    defer parsed.deinit();

    var art = tools.image.ArtifactStore.init(gpa, io, store_dir, session_id) catch |err| {
        return .{ .output = try gpa.print("error: artifact store init failed: {t}", .{err}), .exit_code = 1 };
    };
    defer art.deinit(gpa);

    const src_path = try art.resolveSourcePath(gpa, parsed.value.source);
    defer gpa.free(src_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(32 << 20)) catch |err| {
        return .{ .output = try gpa.print("error: cannot read winning source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(bytes);

    const final_path = try gpa.print("{s}/final.png", .{art.root_dir});
    defer gpa.free(final_path);
    const f = std.Io.Dir.cwd().createFile(io, final_path, .{ .truncate = true }) catch |err| {
        return .{ .output = try gpa.print("error: cannot write final.png: {t}", .{err}), .exit_code = 1 };
    };
    defer f.close(io);
    f.writeStreamingAll(io, bytes) catch |err| {
        return .{ .output = try gpa.print("error: write final.png failed: {t}", .{err}), .exit_code = 1 };
    };

    return .{
        .output = try gpa.print("finished: copied source '{s}' -> {s}\nsummary: {s}", .{
            parsed.value.source, final_path, parsed.value.summary,
        }),
        .exit_code = 0,
    };
}

fn appendJsonEscaped(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (c < 0x20) try out.print(gpa, "\\u{x:0>4}", .{c}) else try out.append(gpa, c);
            },
        }
    }
    try out.append(gpa, '"');
}

test "DirectorTracker detects duplicates, enforces max edit depth <= 2, and triggers stop rule" {
    const gpa = std.testing.allocator;
    var tr: DirectorTracker = .{};
    defer tr.deinit(gpa);

    try tr.record(gpa, 1, "a red mug", 42, 1024, 1024, null);
    try std.testing.expectEqual(@as(?u32, 1), tr.findDuplicate("a red mug", 42, 1024, 1024));
    try std.testing.expectEqual(@as(?u32, null), tr.findDuplicate("a red mug", 43, 1024, 1024));

    // Edit chain: source 0 -> iter 2 (depth 1) -> iter 3 (depth 2) -> iter 4 would exceed depth 2!
    try std.testing.expect(!tr.exceedsEditDepth(0));
    try tr.record(gpa, 2, "make warmer", 1, 1024, 1024, 0);
    try std.testing.expect(!tr.exceedsEditDepth(2));
    try tr.record(gpa, 3, "add steam", 2, 1024, 1024, 2);
    try std.testing.expect(tr.exceedsEditDepth(3));

    // Stop rule: 2 consecutive rejects with same issues triggers stop.
    try std.testing.expect(!tr.recordAudit(2, false, "extra finger"));
    try std.testing.expect(tr.recordAudit(3, false, "extra finger"));
    // Acceptance resets the counter.
    try std.testing.expect(!tr.recordAudit(3, true, ""));
}
