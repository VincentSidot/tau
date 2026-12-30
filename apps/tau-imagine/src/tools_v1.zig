//! V1 `tau-imagine` tool handlers (`generate_image`, `edit_image`,
//! `inspect_region`, `compare_images`) and `DirectorTracker` guardrails
//! (duplicate `(prompt, seed, W, H)` rejection, anti-drift `edit_depth <= 2`,
//! anti-re-zoom `IoU > 0.6`, 2-reject stop rule).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const ideo_lint = @import("ideogram_lint.zig");
const pwriter = @import("prompt_writer.zig");
const plan_helpers = @import("tools_director_plan.zig");
const sfmt = @import("source_format.zig");
const vram_retry = @import("vram_retry.zig");

const dtracker = @import("director_tracker.zig");

const Allocator = std.mem.Allocator;

/// Maximum linear full-image edit retries within a single user request (`#113`).
pub const max_edit_depth = dtracker.max_edit_depth;
/// Recorded metadata for one generated or edited iteration in the current session.
pub const IterRecord = dtracker.IterRecord;
/// Result of walking the current user request's non-region edit chain back to its anchor (`#113`).
pub const RequestEditChain = dtracker.RequestEditChain;
/// Parameters for recording a tracked iteration with full lineage metadata (`#113`).
pub const RecordOpts = dtracker.RecordOpts;
/// In-memory session guardrails for an Art-Director run (rebuilt from disk every turn, `#54`).
pub const DirectorTracker = dtracker.DirectorTracker;
/// One previously inspected `(source, bbox)` recorded for anti-re-zoom (`IoU > 0.6`).
pub const InspectRecord = dtracker.InspectRecord;

/// Shared per-session execution context for all `tau-imagine` `client_tools`.
pub const ToolContext = struct {
    io: std.Io,
    session_id: []const u8,
    call_id: ?[]const u8 = null,
    taste_dir: []const u8,
    guides_dir: ?[]const u8 = null,
    /// Optional explicit audit model configured on purpose (`TAU_IMAGINE_AUDIT_MODEL`, `#111`).
    audit_model: ?[]const u8 = null,
    caps: *const dc.CapabilitiesInfo,
    backend: dc.Backend,
    inspected: std.ArrayList(InspectRecord) = .empty,
    tracker: DirectorTracker = .{},
    prompt_cache: pwriter.PromptCache = .{},

    /// Releases recorded inspection, prompt cache, and iteration tracking history.
    pub fn deinit(self: *ToolContext, gpa: Allocator) void {
        for (self.inspected.items) |*r| r.deinit(gpa);
        self.inspected.deinit(gpa);
        self.tracker.deinit(gpa);
        self.prompt_cache.deinit(gpa);
    }

    /// Resolves the live model bound to `self.session_id` (`#111`).
    pub fn resolveThreadModel(self: *const ToolContext, gpa: Allocator) Allocator.Error!?[]u8 {
        return self.backend.resolveSessionModel(gpa, self.session_id);
    }
    /// Returns whether `model_id` supports vision (`GET /models` or `caps.vision`), or `null` when unknown (`#111`).
    pub fn modelSupportsVision(self: *const ToolContext, gpa: Allocator, model_id: ?[]const u8) Allocator.Error!?bool {
        if (model_id) |m| {
            if (try self.backend.getModelVision(gpa, m)) |v| return v;
        }
        return if (self.caps.llm_vision_known) self.caps.vision else null;
    }
    /// Executes a stateless `POST /complete` call scoped to this thread's live model (`#111`).
    pub fn completeForThread(self: *const ToolContext, gpa: Allocator, req: protocol.CompleteRequest) dc.BackendError![]u8 {
        return self.backend.completeForSession(gpa, self.session_id, req);
    }
    /// Executes a stateless `POST /complete` call scoped to this thread's live model,
    /// returning both content and `finish_reason`/`completion_tokens` (`#111`, `#121`).
    pub fn completeDetailedForThread(self: *const ToolContext, gpa: Allocator, req: protocol.CompleteRequest) dc.BackendError!dc.CompleteReply {
        return self.backend.completeDetailedForSession(gpa, self.session_id, req);
    }
};

/// Dispatches `generate_image`, `edit_image`, `inspect_region`, and `compare_images`.
pub fn execute(
    gpa: Allocator,
    ctx: *ToolContext,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    if (std.mem.eql(u8, name, "generate_image")) {
        return execGenerateOrEdit(gpa, ctx, false, arguments_json);
    }
    if (std.mem.eql(u8, name, "edit_image")) {
        return execGenerateOrEdit(gpa, ctx, true, arguments_json);
    }
    if (std.mem.eql(u8, name, "inspect_region")) {
        return plan_helpers.execInspectRegion(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "compare_images")) {
        return plan_helpers.execCompareImages(gpa, ctx, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown v1 image tool '{s}'", .{name}), .exit_code = 1 };
}

fn execGenerateOrEdit(
    gpa: Allocator,
    ctx: *ToolContext,
    is_edit: bool,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        prompt: ?[]const u8 = null,
        brief: ?[]const u8 = null,
        model: ?[]const u8 = null,
        sources: ?[]const []const u8 = null,
        region: ?[4]u32 = null,
        aspect: ?[]const u8 = null,
        tier: ?[]const u8 = null,
        megapixels: ?f64 = null,
        width: ?u32 = null,
        height: ?u32 = null,
        seed: ?u64 = null,
        n: ?u32 = null,
        steps: ?u32 = null,
        guidance: ?f32 = null,
        denoise: ?f32 = null,
        acceleration: ?[]const u8 = null,
        rgba: ?bool = null,
        loras: ?[]const iprefs.LoraRef = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid JSON arguments for image tool"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;

    const raw_prompt_or_brief = args.prompt orelse args.brief orelse "";
    const base_prompt = std.mem.trim(u8, raw_prompt_or_brief, " \t\r\n");
    if (base_prompt.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: prompt (or brief) must be non-empty"), .exit_code = 2 };
    }

    // Apply user `image` orders as hard overrides over model arguments (`#60`).
    const user_img = ctx.tracker.imagePrefs();
    var user_notes: std.ArrayList(u8) = .empty;
    defer user_notes.deinit(gpa);

    const user_specified_loras = user_img.loras != null and user_img.loras.?.len > 0;
    const eff_loras: []const iprefs.LoraRef = if (user_img.loras) |ul| ul else (args.loras orelse &.{});
    const eff_rgba: ?bool = if (user_img.transparent) |ut| ut else args.rgba;
    const eff_seed: ?u64 = if (user_img.seed) |us| us else args.seed;
    const eff_accel: ?[]const u8 = if (iprefs.isExplicit(user_img.quality)) user_img.quality else args.acceleration;

    // Director may pick a LoRA on its own ONLY if offered with `by_itself == true` (`#69.6`).
    if (!user_specified_loras and eff_loras.len > 0) {
        for (eff_loras) |lr| {
            const info = ctx.caps.findLora(lr.id) orelse {
                return .{ .output = try gpa.print("error: LoRA '{s}' is not offered", .{lr.id}), .exit_code = 2 };
            };
            if (!info.by_itself) {
                return .{ .output = try gpa.print("error: LoRA '{s}' requires explicit user selection (by_itself=false)", .{lr.id}), .exit_code = 2 };
            }
        }
    }

    const has_model_constraints = eff_loras.len > 0 or (eff_rgba orelse false) or user_img.steps != null or user_img.guidance != null;
    const eff_model: ?[]const u8 = if (iprefs.isExplicit(user_img.model)) blk: {
        if (args.model) |am| {
            if (!std.ascii.eqlIgnoreCase(am, user_img.model.?)) {
                try user_notes.print(gpa, " (model {s} chosen by the user)", .{user_img.model.?});
            }
        }
        break :blk user_img.model;
    } else if (has_model_constraints) blk: {
        const tmp_p: iprefs.ImagePrefs = .{
            .model = "auto",
            .transparent = eff_rgba,
            .steps = user_img.steps,
            .guidance = user_img.guidance,
            .loras = eff_loras,
        };
        break :blk iprefs.pickAutoModelForPrefs(ctx.caps, tmp_p) orelse args.model;
    } else args.model;

    // `#113`: Request-relative anti-drift guard (<= 2 full-image edit retries per user request;
    // `region` edits are exempt, and refusals name the starting picture of THIS request).
    const will_apply_region = is_edit and args.region != null and ctx.caps.supportsRegionEdit(eff_model);
    var primary_parent_iter: ?u32 = null;
    if (is_edit) {
        if (args.sources) |srcs| {
            if (srcs.len > 0) {
                primary_parent_iter = ctx.tracker.resolveSourceIter(srcs[0]);
                if (ctx.tracker.exceedsEditDepthForOp(primary_parent_iter, will_apply_region)) {
                    const chain = ctx.tracker.inspectRequestEditChain(primary_parent_iter);
                    var anchor_buf: [32]u8 = undefined;
                    const anchor_str: []const u8 = if (chain.anchor_iter) |aid|
                        (std.mem.print(&anchor_buf, "{d}", .{aid}) catch srcs[0])
                    else
                        srcs[0];
                    return .{
                        .output = try gpa.print(
                            "error: anti-drift guard blocked chaining onto source '{s}' (edit depth > {d} in this request). Fork back from source \"{s}\" (the starting picture of this request) with consolidated instructions.",
                            .{ srcs[0], max_edit_depth, anchor_str },
                        ),
                        .exit_code = 2,
                    };
                }
                // `#119`: If a previous request finished/kept a picture and this edit starts from
                // an older source (e.g. "0"), allow it (user may want the original) but say so plainly.
                if (ctx.tracker.prior_kept_source) |kept_n| {
                    if (primary_parent_iter) |pid| {
                        if (pid < kept_n) {
                            if (pid == 0) {
                                try user_notes.print(
                                    gpa,
                                    " (note: this edit started from the original photo, not from the picture kept in the previous request (source {d}))",
                                    .{kept_n},
                                );
                            } else {
                                try user_notes.print(
                                    gpa,
                                    " (note: this edit started from an older iteration (source {d}), not from the picture kept in the previous request (source {d}))",
                                    .{ pid, kept_n },
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    // Validate model-proposed LoRAs / transparent / steps / guidance compatibility before spending GPU time.
    if (has_model_constraints) {
        if (try iprefs.validateImagePrefs(gpa, ctx.caps, .{
            .model = eff_model,
            .transparent = eff_rgba,
            .steps = user_img.steps,
            .guidance = user_img.guidance,
            .loras = eff_loras,
        })) |err_msg| {
            defer gpa.free(err_msg);
            return .{ .output = try gpa.print("error: {s}", .{err_msg}), .exit_code = 2 };
        }
    }

    // First round honours `user_limits.drafts` EXACTLY when explicitly chosen by the user (`#72.2`).
    // When absent, the director chooses `n`. When `drafts == 1`, draw ONE full-size picture, NOT a draft (`#72.5`).
    const is_first_round = !is_edit and ctx.tracker.iters.items.len == 0;
    var eff_n: u32 = if (is_first_round and ctx.tracker.user_drafts_explicit) ctx.tracker.user_limits.drafts else (args.n orelse 1);
    if (eff_n > ctx.tracker.limits.drafts and !(is_first_round and ctx.tracker.user_drafts_explicit)) eff_n = ctx.tracker.limits.drafts;
    if (eff_n == 0) eff_n = 1;
    if (is_first_round and ctx.tracker.user_drafts_explicit) {
        if (args.n) |an| {
            if (an != eff_n) {
                try user_notes.print(gpa, " (drew {d} draft(s) as requested by the user instead of {d})", .{ eff_n, an });
            }
        }
    }

    // Resolve aspect & size ("drafts are ALWAYS small ~1 MP", EXCEPT `drafts: 1` = 1 full-size picture, `#63.3`, `#72.5`).
    const is_draft_call = if (is_first_round and ctx.tracker.user_drafts_explicit and ctx.tracker.user_limits.drafts == 1)
        false
    else
        (eff_n > 1 or
            (if (args.tier) |t| std.ascii.eqlIgnoreCase(t, "draft") else false) or
            (if (args.acceleration) |a| std.ascii.eqlIgnoreCase(a, "draft") else false));
    const eff_tier: []const u8 = if (is_draft_call)
        "draft"
    else if (iprefs.isExplicit(user_img.tier))
        user_img.tier.?
    else if (iprefs.isExplicit(args.tier))
        args.tier.?
    else
        "full";

    var ref_uris: std.ArrayList([]u8) = .empty;
    defer {
        for (ref_uris.items) |u| gpa.free(u);
        ref_uris.deinit(gpa);
    }
    var primary_src_bytes: ?[]u8 = null;
    defer if (primary_src_bytes) |pb| gpa.free(pb);
    if (is_edit) {
        const srcs = args.sources orelse {
            return .{ .output = try gpa.dupe(u8, "error: edit_image requires at least one entry in 'sources'"), .exit_code = 2 };
        };
        if (srcs.len == 0) {
            return .{ .output = try gpa.dupe(u8, "error: edit_image requires non-empty 'sources'"), .exit_code = 2 };
        }
        for (srcs, 0..) |s, si| {
            const raw = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, s) catch |err| {
                return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ s, err }), .exit_code = 2 };
            };
            if (si == 0) {
                primary_src_bytes = raw;
            } else {
                defer gpa.free(raw);
            }
            try ref_uris.append(gpa, try art.encodePngDataUri(gpa, raw));
        }
    }

    var eff_parent_iter = primary_parent_iter;
    var req_w: u32 = args.width orelse 1024;
    var req_h: u32 = args.height orelse 1024;
    var asked_w: u32 = 0;
    var asked_h: u32 = 0;
    var size_why: ?[]const u8 = if (user_img.megapixels != null or iprefs.isExplicit(user_img.tier) or iprefs.isExplicit(user_img.aspect))
        "user"
    else if (args.megapixels != null or args.width != null or args.height != null or iprefs.isExplicit(args.aspect))
        "director"
    else
        null;
    var preset_steps: ?u32 = null;
    var eff_aspect: ?[]const u8 = null;
    var layer_aspect_buf: [32]u8 = undefined;
    var src_edit_size: sfmt.EditSizeResult = .{ .width = 1024, .height = 1024 };
    var aspect_from_source = false;
    var layer_matched_w: u32 = 0;
    var layer_matched_h: u32 = 0;

    // `#118`, `#120`: A transparent overlay layer drawn for an existing picture defaults to that picture's
    // exact size (unless user or director explicitly specified pixel size / megapixels / user aspect).
    if (!is_edit and (eff_rgba orelse false) and
        user_img.megapixels == null and !iprefs.isExplicit(user_img.aspect) and
        args.megapixels == null and args.width == null and args.height == null)
    {
        var tgt_w: u32 = 0;
        var tgt_h: u32 = 0;
        if (ctx.tracker.requestStartingSource()) |src_n| {
            if (src_n > 0) {
                if (ctx.tracker.iterDims(src_n)) |d| {
                    tgt_w = d.w;
                    tgt_h = d.h;
                }
            }
        }
        if (tgt_w == 0 or tgt_h == 0) {
            if (ctx.tracker.latestIterDims()) |d| {
                tgt_w = d.w;
                tgt_h = d.h;
            }
        }
        if (tgt_w == 0 or tgt_h == 0) {
            if (art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, "0") catch null) |base_raw| {
                defer gpa.free(base_raw);
                if (sfmt.readImageDimensions(base_raw)) |d| {
                    tgt_w = d.width;
                    tgt_h = d.height;
                }
            }
        }
        if (tgt_w > 0 and tgt_h > 0) {
            const aligned_w: u32 = @max(@as(u32, 16), ((tgt_w + 8) / 16) * 16);
            const aligned_h: u32 = @max(@as(u32, 16), ((tgt_h + 8) / 16) * 16);
            req_w = aligned_w;
            req_h = aligned_h;
            layer_matched_w = aligned_w;
            layer_matched_h = aligned_h;
            eff_aspect = sfmt.formatAspectLabel(&layer_aspect_buf, aligned_w, aligned_h);
            aspect_from_source = true;
            size_why = "source";
        }
    }

    if (!aspect_from_source) {
        if (iprefs.isExplicit(user_img.aspect)) {
            eff_aspect = user_img.aspect.?;
            if (args.region == null) {
                if (args.aspect) |aa| {
                    if (!std.mem.eql(u8, aa, eff_aspect.?)) try user_notes.print(gpa, " (format {s} chosen by the user)", .{eff_aspect.?});
                } else if (args.width != null or args.height != null) {
                    try user_notes.print(gpa, " (format {s} chosen by the user)", .{eff_aspect.?});
                }
            }
        } else if (iprefs.isExplicit(args.aspect)) {
            eff_aspect = args.aspect.?;
        } else if (is_edit) {
            // `#97`, `#101`: Edit keeps real visible proportions of the first source under `max_pixels_now_edit`.
            const src_dims: ?sfmt.ImageDims = if (primary_src_bytes) |pb|
                sfmt.readImageDimensions(pb)
            else if (eff_parent_iter) |pid|
                (if (ctx.tracker.iterDims(pid)) |d| .{ .width = d.w, .height = d.h } else null)
            else
                null;
            if (src_dims) |dims| {
                const dir_mp: ?f64 = if (args.megapixels) |mp| (if (std.math.isFinite(mp) and mp >= 0.25) mp else null) else null;
                src_edit_size = sfmt.resolveEditSize(ctx.caps, eff_model, dims.width, dims.height, user_img.megapixels, user_img.tier, dir_mp, is_draft_call);
                req_w = src_edit_size.width;
                req_h = src_edit_size.height;
                eff_aspect = src_edit_size.aspectLabel();
                aspect_from_source = true;
                if (src_edit_size.brought_down) {
                    asked_w = src_edit_size.asked_width;
                    asked_h = src_edit_size.asked_height;
                    size_why = "fits";
                    try user_notes.print(gpa, " (brought down from {d}x{d} to {d}x{d} to fit edit limit)", .{ asked_w, asked_h, req_w, req_h });
                }
                if (src_edit_size.ratio_clamped) {
                    try user_notes.print(gpa, " (source narrower/wider than model max_ratio; nearest allowed format {s}, aspect_from=source)", .{eff_aspect.?});
                } else {
                    try user_notes.print(gpa, " (kept source proportions {s}, aspect_from=source)", .{eff_aspect.?});
                }
                try dstore.recordPlanAspectFrom(gpa, ctx.backend, ctx.session_id, "source");
            } else if (eff_parent_iter) |pid| {
                eff_aspect = ctx.tracker.aspectForIter(pid);
            }
        } else if (args.width == null and args.height == null) {
            eff_aspect = "1:1";
        }
    }

    if (!aspect_from_source) {
        if (eff_aspect) |asp| {
            const eff_mp: ?f64 = user_img.megapixels orelse (if (args.megapixels) |mp| (if (std.math.isFinite(mp) and mp >= 0.25) mp else null) else null);
            if (iprefs.resolveTargetSize(ctx.caps, eff_model, asp, eff_tier, eff_mp, is_draft_call)) |sz| {
                req_w = sz.width;
                req_h = sz.height;
                preset_steps = sz.steps;
            }
        }
    }
    if (args.region == null) {
        const cl = sfmt.clampSizeToLiveCeiling(ctx.caps, eff_model, req_w, req_h, is_edit);
        if (cl.clamped) {
            if (asked_w == 0) {
                asked_w = req_w;
                asked_h = req_h;
            }
            req_w = cl.width;
            req_h = cl.height;
            size_why = "fits";
            try user_notes.print(gpa, " (brought down from {d}x{d} to {d}x{d} to fit current limit)", .{ asked_w, asked_h, req_w, req_h });
        }
    }
    // Resolve effective `steps` & `guidance` enforcing combined LoRA ranges and `quality` (`#92`).
    const draw_p = try iprefs.lora_ranges.resolveForDraw(
        gpa,
        ctx.caps,
        eff_loras,
        eff_model,
        preset_steps,
        eff_accel,
        user_img.steps,
        user_img.guidance,
        args.steps,
        args.guidance,
        &user_notes,
    );

    // `#74.1` & `#74.2`: Region edit MUST match the exact source pixel dimensions (fitting non-16-multiple sources first).
    // `aspect`, `tier`, and `megapixels` do NOT apply to region edits; final upscaling happens at `finish_imagine`.
    var region_matched_source = false;
    var fitted_parent_str: ?[]u8 = null;
    defer if (fitted_parent_str) |fp| gpa.free(fp);
    var fitted_src_png: ?[]u8 = null;
    defer if (fitted_src_png) |fp| gpa.free(fp);
    if (is_edit and args.region != null and primary_src_bytes != null) {
        var src_w: u32 = 0;
        var src_h: u32 = 0;
        if (sfmt.readImageDimensions(primary_src_bytes.?)) |dims| {
            src_w = dims.width;
            src_h = dims.height;
        } else if (eff_parent_iter) |pid| {
            if (ctx.tracker.iterDims(pid)) |dims| {
                src_w = dims.w;
                src_h = dims.h;
            }
        }
        if (src_w > 0 and src_h > 0) {
            if (src_w >= 16 and src_h >= 16 and ((src_w % 16 != 0) or (src_h % 16 != 0))) {
                if (try plan_helpers.fitSourceToMultiple16(gpa, ctx, primary_src_bytes.?, args.sources.?[0], eff_parent_iter, eff_model, eff_aspect)) |fit| {
                    if (fit.saved_iter) |sn| eff_parent_iter = sn;
                    fitted_parent_str = fit.parent_label;
                    fitted_src_png = fit.png_bytes;
                    gpa.free(ref_uris.items[0]);
                    ref_uris.items[0] = fit.data_uri;
                    src_w = fit.width;
                    src_h = fit.height;
                    try user_notes.print(gpa, " (fitted non-16-multiple source to {d}x{d})", .{ src_w, src_h });
                }
            }
            req_w = src_w;
            req_h = src_h;
            region_matched_source = true;
            try user_notes.print(gpa, " (region edit kept source size {d}x{d}; chosen final size applies at finish)", .{ req_w, req_h });
        }
    }

    // Prompt writer (`#61`, `#128`): runs when `brief` is given without explicit `prompt`,
    // OR when a `json_bbox` model (Ideogram) receives a plain-text `prompt` (not starting with `{`)
    // — plain text is treated as a brief and routed through the guide instead of failing.
    var written_opt: ?pwriter.WrittenPrompt = null;
    defer if (written_opt) |*w| w.deinit(gpa);
    var used_brief: ?[]const u8 = null;
    var used_guide: ?dstore.GuideRef = null;
    var used_brief_fallback = false;
    var active_text: []const u8 = base_prompt;
    const is_json_bbox_model = ctx.caps.isJsonBboxModel(eff_model);
    const plain_ideogram_as_brief = is_json_bbox_model and args.prompt != null and base_prompt.len > 0 and base_prompt[0] != '{';

    if ((args.prompt == null and args.brief != null) or plain_ideogram_as_brief) {
        used_brief = base_prompt;
        var plan_opt = try dstore.loadPlan(gpa, ctx.backend, ctx.session_id);
        defer if (plan_opt) |*p| p.deinit();
        const edit_imgs_const: []const []const u8 = @ptrCast(ref_uris.items);
        written_opt = try pwriter.writePrompt(gpa, ctx.io, ctx.backend, ctx.caps, ctx.guides_dir, &ctx.prompt_cache, .{
            .session_id = ctx.session_id,
            .brief = base_prompt,
            .model_id = eff_model,
            .aspect_hint = eff_aspect,
            .is_edit = is_edit,
            .primary_source_iter = primary_parent_iter,
            .transparent = eff_rgba orelse false,
            .loras = eff_loras,
            .checklist = if (eff_rgba orelse false) &.{} else (if (plan_opt) |p| p.record.checklist else &.{}),
            .edit_images = if (is_edit) edit_imgs_const else &.{},
        });
        if (written_opt.?.failure_reason) |reason| {
            return .{ .output = try gpa.print("error: prompt writer could not produce a valid {s} prompt (0 ms GPU spent): {s}", .{ eff_model orelse "image", reason }), .exit_code = 2 };
        }
        active_text = written_opt.?.prompt;
        if (written_opt.?.used_fallback) {
            used_brief_fallback = true;
            try user_notes.appendSlice(gpa, " (prompt writer fell back to brief as-is)");
        }
        const is_generic_fb = std.mem.startsWith(u8, written_opt.?.guide_id, "generic");
        used_guide = .{
            .id = if (is_generic_fb) "generic" else written_opt.?.guide_id,
            .version = written_opt.?.guide_version,
            .fallback = is_generic_fb,
        };
        if (is_generic_fb) {
            try user_notes.appendSlice(gpa, " (using generic prompt guide)");
            if (plan_opt) |p| {
                if (p.record.guide == null) {
                    var updated_plan = p.record;
                    updated_plan.guide = "generic";
                    dstore.savePlan(gpa, ctx.backend, ctx.session_id, updated_plan) catch |err| {
                        std.log.scoped(.imagine).debug("plan generic guide update skipped: {t}", .{err});
                    };
                }
            }
        }
        // User aspect always wins; for edits and source-matched transparent layers the prompt writer has NO say in format (`#97`, `#120`).
        if (!is_edit and !aspect_from_source and !region_matched_source and !iprefs.isExplicit(user_img.aspect) and !iprefs.isExplicit(args.aspect)) {
            if (written_opt.?.aspect) |wa| {
                if (iprefs.resolveTargetSize(ctx.caps, eff_model, wa, eff_tier, user_img.megapixels, is_draft_call)) |sz| {
                    eff_aspect = wa;
                    req_w = sz.width;
                    req_h = sz.height;
                    preset_steps = sz.steps;
                }
            }
        }
    }

    // Inject any missing LoRA trigger words into the prompt (`#60`).
    var prompt_owned = try iprefs.injectLoraTriggerWords(gpa, active_text, ctx.caps, eff_loras);
    defer gpa.free(prompt_owned);

    if (is_json_bbox_model or (prompt_owned.len > 0 and prompt_owned[0] == '{')) {
        var lint = try ideo_lint.lintAndNormalizeForOp(gpa, prompt_owned, is_json_bbox_model, .{
            .is_edit = is_edit,
            .has_region = args.region != null,
        });
        defer lint.deinit(gpa);
        if (!lint.valid) {
            return .{ .output = try gpa.print("error: Ideogram JSON bbox lint failed (0 ms GPU spent): {s}\nValid example: {s}", .{ lint.message, ideo_lint.short_valid_example }), .exit_code = 2 };
        }
        if (lint.normalized_json) |nj| {
            gpa.free(prompt_owned);
            prompt_owned = try gpa.dupe(u8, nj);
        }
        if (lint.adjustments) |adj| {
            try user_notes.print(gpa, " ({s})", .{adj});
        }
    }
    const prompt = prompt_owned;

    if (eff_seed) |sd| {
        if (eff_n == 1) {
            if (ctx.tracker.findDuplicate(prompt, sd, req_w, req_h)) |dup_n| {
                return .{
                    .output = try gpa.print("error: identical (prompt, seed={d}, {d}x{d}) already rendered as iteration {d}; change prompt or seed.", .{ sd, req_w, req_h, dup_n }),
                    .exit_code = 2,
                };
            }
        }
    }

    if (args.region) |reg| {
        if (reg[0] >= reg[2] or reg[1] >= reg[3] or reg[2] > 1000 or reg[3] > 1000) {
            return .{ .output = try gpa.dupe(u8, "error: region must be [y0,x0,y1,x1] within 0..1000 with y0<y1 and x0<x1"), .exit_code = 2 };
        }
    }

    // `#74.4`: Block 3rd identical attempt after 2 consecutive failures for the same cause (0 GPU spent).
    const op_tag: []const u8 = if (is_edit) (if (args.region != null) "region_edit" else "edit") else "generate";
    const call_op_hash = std.hash.Wyhash.hash(0x74_01, op_tag);
    if (ctx.tracker.isErrorLoopBlocked(call_op_hash)) {
        return .{
            .output = try gpa.dupe(u8, "error: this operation already failed twice in a row for the same reason; stop retrying and explain the issue directly to the user (do NOT silently replace a region edit with a full redraw)."),
            .exit_code = 2,
        };
    }

    // `#101`: Bring the primary source down in memory to match the edit size when proportions match.
    if (is_edit and !region_matched_source and ref_uris.items.len > 0) {
        if (try vram_retry.maybeDownscalePrimaryPngDataUri(gpa, primary_src_bytes, req_w, req_h, false)) |down_uri| {
            gpa.free(ref_uris.items[0]);
            ref_uris.items[0] = down_uri;
        }
    }

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try protocol.appendJsonString(gpa, &body, prompt);
    if (eff_model) |m| {
        if (m.len > 0) {
            try body.appendSlice(gpa, ",\"model\":");
            try protocol.appendJsonString(gpa, &body, m);
        }
    }
    try body.print(gpa, ",\"width\":{d},\"height\":{d}", .{ req_w, req_h });
    if (eff_seed) |sd| try body.print(gpa, ",\"seed\":{d}", .{sd});
    if (eff_n > 1) try body.print(gpa, ",\"n\":{d}", .{eff_n});
    if (draw_p.steps) |st| try body.print(gpa, ",\"steps\":{d}", .{st});
    if (draw_p.guidance) |gd| try body.print(gpa, ",\"guidance\":{d}", .{gd});
    if (args.denoise) |dn| try body.print(gpa, ",\"denoise\":{d:.3}", .{dn});
    if (eff_rgba) |rg| try body.print(gpa, ",\"rgba\":{}", .{rg});
    if (eff_loras.len > 0) {
        try body.appendSlice(gpa, ",\"loras\":[");
        for (eff_loras, 0..) |lr, li| {
            if (li > 0) try body.append(gpa, ',');
            try body.appendSlice(gpa, "{\"id\":");
            try protocol.appendJsonString(gpa, &body, lr.id);
            try body.print(gpa, ",\"strength\":{d:.2}}}", .{lr.effectiveStrength(ctx.caps)});
        }
        try body.append(gpa, ']');
    }
    var region_applied = false;
    if (is_edit) {
        if (args.region) |reg| {
            if (ctx.caps.supportsRegionEdit(eff_model)) {
                try body.print(gpa, ",\"region\":[{d},{d},{d},{d}]", .{ reg[0], reg[1], reg[2], reg[3] });
                region_applied = true;
            } else {
                try user_notes.appendSlice(gpa, " (note: region edit is not supported by this backend; performed a full-image edit instead)");
            }
        }
    }
    if (eff_accel) |acc| {
        if (std.mem.eql(u8, acc, "draft")) {
            try body.appendSlice(gpa, ",\"dicache\":\"fast\"");
        }
    }
    if (ref_uris.items.len > 0) {
        try body.appendSlice(gpa, ",\"images\":[");
        for (ref_uris.items, 0..) |u, idx| {
            if (idx > 0) try body.append(gpa, ',');
            try protocol.appendJsonString(gpa, &body, u);
        }
        try body.append(gpa, ']');
    }
    try dc.appendImageStreamFields(gpa, &body, ctx.caps, ctx.session_id, ctx.call_id);
    try body.append(gpa, '}');

    var call_out = try vram_retry.postImageWithVramRetry(
        gpa,
        ctx.backend,
        ctx.caps,
        eff_model,
        is_edit,
        body.items,
        req_w,
        req_h,
        primary_src_bytes,
        region_matched_source,
    );
    const resp_json: []u8 = switch (call_out) {
        .ok => |*ok_res| blk: {
            if (ok_res.retried) {
                if (asked_w == 0) {
                    asked_w = ok_res.asked_w;
                    asked_h = ok_res.asked_h;
                }
                req_w = ok_res.actual_w;
                req_h = ok_res.actual_h;
                size_why = "refused";
                try user_notes.print(gpa, " (asked for {d}x{d}, drawn at {d}x{d}: no room for more now)", .{
                    ok_res.asked_w, ok_res.asked_h, ok_res.actual_w, ok_res.actual_h,
                });
            }
            break :blk ok_res.resp_json;
        },
        .err => |*e| {
            defer e.deinit(gpa);
            const twice = ctx.tracker.recordToolError(call_op_hash, e.cause_key);
            return .{
                .output = try gpa.print("error: {s}{s}", .{
                    e.message,
                    if (twice) " This failed twice in a row — stop retrying and tell the user directly." else "",
                }),
                .exit_code = 1,
            };
        },
    };
    defer gpa.free(resp_json);

    var resp_parsed = std.json.parseFromSlice(std.json.Value, gpa, resp_json, .{}) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid JSON response from /v1/images"), .exit_code = 1 };
    };
    defer resp_parsed.deinit();
    if (resp_parsed.value != .object) {
        return .{ .output = try gpa.dupe(u8, "error: unexpected non-object response from /v1/images"), .exit_code = 1 };
    }
    const ro = resp_parsed.value.object;
    const data_val = ro.get("data") orelse {
        return .{ .output = try gpa.dupe(u8, "error: missing data array from /v1/images"), .exit_code = 1 };
    };
    if (data_val != .array or data_val.array.items.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: empty data array from /v1/images"), .exit_code = 1 };
    }
    ctx.tracker.clearErrorStreak();

    // `#72.3`: Never record `"unknown"` when the streamed response omits `model`: fall back to the requested/default model.
    const resp_model = if (ro.get("model")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "";
    const model_used: []const u8 = if (resp_model.len > 0)
        resp_model
    else if (eff_model) |em|
        (if (em.len > 0) em else (ctx.caps.default_image_model orelse "unknown"))
    else
        (ctx.caps.default_image_model orelse "unknown");
    const out_w: i64 = if (ro.get("width")) |v| (if (v == .integer) v.integer else 0) else 0;
    const out_h: i64 = if (ro.get("height")) |v| (if (v == .integer) v.integer else 0) else 0;
    const top_seed: i64 = if (ro.get("seed")) |v| (if (v == .integer) v.integer else 0) else 0;

    var next_iter = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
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
        const png_bytes = art.decodeBase64OrDataUri(gpa, b64_v.string) catch continue;
        defer gpa.free(png_bytes);
        var preserved_png: ?[]u8 = null;
        defer if (preserved_png) |pp| gpa.free(pp);
        if (region_applied and !(eff_rgba orelse false)) {
            if (fitted_src_png orelse primary_src_bytes) |region_src| {
                preserved_png = try art.png.preserveOutsideRegionPng(gpa, region_src, png_bytes, args.region.?);
            }
        }
        const final_png = preserved_png orelse png_bytes;

        const item_seed: i64 = if (item.object.get("seed")) |sv| (if (sv == .integer) sv.integer else top_seed) else top_seed;
        const depth = ctx.tracker.nextEditDepthForOp(eff_parent_iter, region_applied);
        const op_name: []const u8 = if (is_edit) (if (region_applied) "region" else "edit") else "generate";
        var fitted_parents_buf: [1][]const u8 = undefined;
        const parents_slice: []const []const u8 = if (fitted_parent_str) |fp| blk: {
            fitted_parents_buf[0] = fp;
            break :blk &fitted_parents_buf;
        } else (args.sources orelse &.{});
        var ver_loras: std.ArrayList(iprefs.VersionLora) = .empty;
        defer ver_loras.deinit(gpa);
        for (eff_loras) |lr| {
            const title: []const u8 = if (ctx.caps.findLora(lr.id)) |li| li.title else lr.id;
            try ver_loras.append(gpa, .{ .id = lr.id, .title = title, .strength = lr.effectiveStrength(ctx.caps) });
        }
        var trig_arena = std.heap.ArenaAllocator.init(gpa);
        defer trig_arena.deinit();
        const ver_triggers = try iprefs.collectActiveTriggers(trig_arena.allocator(), ctx.caps, eff_loras);

        const rec_w: u32 = if (out_w > 0) @intCast(out_w) else req_w;
        const rec_h: u32 = if (out_h > 0) @intCast(out_h) else req_h;
        const rec_asked: ?dstore.AskedSize = if (asked_w > 0 and asked_h > 0 and (asked_w != rec_w or asked_h != rec_h))
            .{ .w = asked_w, .h = asked_h }
        else
            null;
        const rec: dstore.VersionRecord = .{
            .v = 1,
            .n = next_iter,
            .op = op_name,
            .parents = parents_slice,
            .brief = used_brief,
            .prompt = prompt,
            .guide = used_guide,
            .used_fallback = if (used_brief_fallback) true else null,
            .model = model_used,
            .aspect = eff_aspect,
            .aspect_from = if (aspect_from_source) "source" else null,
            .tier = eff_tier,
            .w = rec_w,
            .h = rec_h,
            .asked = rec_asked,
            .size_why = size_why,
            .seed = item_seed,
            .steps = draw_p.steps,
            .guidance = draw_p.guidance,
            .steps_reason = draw_p.steps_reason,
            .guidance_reason = draw_p.guidance_reason,
            .rgba = eff_rgba,
            .loras = ver_loras.items,
            .triggers = ver_triggers,
            .region = if (region_applied) args.region else null,
            .depth = depth,
            .status = "candidate",
        };
        const meta = try std.json.Stringify.valueAlloc(gpa, rec, .{ .emit_null_optional_fields = false });
        defer gpa.free(meta);
        const iter_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_iter, final_png, meta) catch |err| {
            return .{ .output = try gpa.print("error: failed to save iteration: {t}", .{err}), .exit_code = 1 };
        };
        next_iter += 1;
        try ctx.tracker.recordFull(gpa, .{
            .n = iter_n,
            .prompt = prompt,
            .seed = if (item_seed >= 0) @intCast(item_seed) else 0,
            .width = req_w,
            .height = req_h,
            .parent_iter = eff_parent_iter,
            .depth = depth,
            .aspect = eff_aspect,
            .exempt_from_depth = region_applied,
        });
        try out_imgs.append(gpa, try art.encodePngDataUriCapped(gpa, final_png, 768));
        if (idx > 0) try summary.append(gpa, '\n');
        var layer_size_note_buf: [96]u8 = undefined;
        const layer_size_note: []const u8 = if (layer_matched_w > 0 and layer_matched_h > 0) blk: {
            if (rec.w == layer_matched_w and rec.h == layer_matched_h) {
                break :blk std.mem.print(&layer_size_note_buf, " (matched session picture size {d}x{d} for transparent layer)", .{ rec.w, rec.h }) catch "";
            }
            break :blk std.mem.print(&layer_size_note_buf, " (transparent layer targeted {d}x{d}, drawn at {d}x{d})", .{ layer_matched_w, layer_matched_h, rec.w, rec.h }) catch "";
        } else "";
        try summary.print(gpa, "saved iteration {d} (iters/iter_{d:0>2}.png, model={s}, {d}x{d}, tier={s}, seed={d}){s}{s} — image attached for visual inspection", .{
            iter_n, iter_n, model_used, rec.w, rec.h, eff_tier, item_seed, layer_size_note, user_notes.items,
        });
        // `#118`: Verify alpha channel after drawing with `rgba: true` so opaque layers are flagged immediately.
        if (eff_rgba orelse false) {
            if (try art.png.measurePngAlpha(gpa, final_png)) |alpha_stats| {
                if (alpha_stats.isEffectivelyOpaque()) {
                    try summary.print(
                        gpa,
                        " [WARNING: the layer is opaque, {d}% clear (min_alpha={d}) — redraw with rgba: true describing only the isolated foreground elements with no scene or background]",
                        .{ alpha_stats.clearPercent(), alpha_stats.min_alpha },
                    );
                }
            }
        }
    }

    if (out_imgs.items.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: no valid PNG images decoded from response"), .exit_code = 1 };
    }
    return .{
        .output = try summary.toOwnedSlice(gpa),
        .images = try out_imgs.toOwnedSlice(gpa),
        .exit_code = 0,
    };
}

/// In-memory mock `Backend` shared by unit tests across `tau-imagine`.
pub const MockBackend = @import("tools_v1_mock.zig").MockBackend;
