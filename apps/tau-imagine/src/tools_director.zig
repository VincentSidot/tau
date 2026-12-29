//! Art-Director orchestration tools (`audit_image`, `refine_image`,
//! `search_reference`, `finish_imagine`) for `tau-imagine`.
//!
//! All AI calls (`POST /complete`, `POST /v1/vision/score`, `POST /v1/images/edits`)
//! and artifact persistence flow exclusively through `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const plan_helpers = @import("tools_director_plan.zig");
const sfmt = @import("source_format.zig");
const vram_retry = @import("vram_retry.zig");

const Allocator = std.mem.Allocator;

/// Dispatches `set_plan`, `leave_defect`, `audit_image`, `refine_image`, `search_reference`, and `finish_imagine`.
pub fn execute(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    if (std.mem.eql(u8, name, "set_plan")) {
        return plan_helpers.execSetPlan(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "leave_defect")) {
        return execLeaveDefect(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "audit_image")) {
        return execAuditImage(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "refine_image")) {
        return execRefineImage(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "search_reference")) {
        return execSearchReference(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "finish_imagine")) {
        return execFinishImagine(gpa, ctx, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown director tool '{s}'", .{name}), .exit_code = 1 };
}

fn execLeaveDefect(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct { id: []const u8 };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for leave_defect"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const id = std.mem.trim(u8, parsed.value.id, " \t\r\n");
    if (id.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: leave_defect requires non-empty id"), .exit_code = 2 };
    }
    dstore.addLeftDefect(gpa, ctx.backend, ctx.session_id, id) catch |err| {
        return .{ .output = try gpa.print("error: failed to save left_defects.json: {t}", .{err}), .exit_code = 1 };
    };
    return .{
        .output = try gpa.print("recorded left defect '{s}': excluded from future audits", .{id}),
        .exit_code = 0,
    };
}

fn execAuditImage(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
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

    // `#57.4`: when user disabled checks (`check == false`), call nobody and answer directly.
    if (!ctx.tracker.limits.check) {
        return .{
            .output = try gpa.dupe(u8, "skipped: automated checks are disabled by user limits (check=false); proceed without auditing."),
            .exit_code = 0,
        };
    }

    var imgs: std.ArrayList([]u8) = .empty;
    defer {
        for (imgs.items) |im| gpa.free(im);
        imgs.deinit(gpa);
    }

    const is_edit = if (args.mode) |m| std.mem.eql(u8, m, "edit") else false;
    if (is_edit) {
        if (art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, "0") catch null) |b0| {
            defer gpa.free(b0);
            try imgs.append(gpa, try art.encodePngDataUri(gpa, b0));
        }
    }

    const b1 = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(b1);
    try imgs.append(gpa, try art.encodePngDataUri(gpa, b1));

    var pairwise = false;
    if (args.compare_with) |cw| {
        if (cw.len > 0) {
            if (art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, cw) catch null) |b2| {
                defer gpa.free(b2);
                try imgs.append(gpa, try art.encodePngDataUri(gpa, b2));
                pairwise = true;
            }
        }
    }

    var plan_opt = try dstore.loadPlan(gpa, ctx.backend, ctx.session_id);
    defer if (plan_opt) |*p| p.deinit();
    var left_defects = try dstore.loadLeftDefects(gpa, ctx.backend, ctx.session_id);
    defer left_defects.deinit();

    var brief: std.ArrayList(u8) = .empty;
    defer brief.deinit(gpa);
    try brief.print(gpa, "User request:\n{s}\n", .{args.request});

    // Build active checklist from durable plan.json (excluding left defects) or inline checklist arg.
    var active_clauses: std.ArrayList([]const u8) = .empty;
    defer active_clauses.deinit(gpa);
    if (plan_opt) |p| {
        if (p.record.checklist.len > 0) {
            try brief.appendSlice(gpa, "\nAtomic Checklist (evaluate EVERY active id verbatim):\n");
            for (p.record.checklist) |item| {
                if (left_defects.contains(item.id)) continue;
                try brief.print(gpa, "- [{s}] {s}\n", .{ item.id, item.text });
                try active_clauses.append(gpa, item.text);
            }
        }
    } else if (args.checklist) |cl| {
        if (cl.len > 0) {
            try brief.appendSlice(gpa, "\nAtomic Checklist (use ids c1..cN):\n");
            for (cl, 0..) |item, i| {
                var id_buf: [16]u8 = undefined;
                const cid = std.mem.print(&id_buf, "c{d}", .{i + 1}) catch "c";
                if (left_defects.contains(cid)) continue;
                try brief.print(gpa, "- [{s}] {s}\n", .{ cid, item });
                try active_clauses.append(gpa, item);
            }
        }
    }
    if (active_clauses.items.len > 0 and ctx.caps.vision_vqa_score and imgs.items.len > 0) {
        const candidate_uri = if (is_edit and imgs.items.len >= 2) imgs.items[1] else imgs.items[0];
        var vqa_req: std.ArrayList(u8) = .empty;
        defer vqa_req.deinit(gpa);
        try vqa_req.appendSlice(gpa, "{\"image\":");
        try protocol.appendJsonString(gpa, &vqa_req, candidate_uri);
        try vqa_req.appendSlice(gpa, ",\"clauses\":[");
        for (active_clauses.items, 0..) |item, i| {
            if (i > 0) try vqa_req.append(gpa, ',');
            try protocol.appendJsonString(gpa, &vqa_req, item);
        }
        try vqa_req.appendSlice(gpa, "]}");
        if (ctx.backend.postVisionScore(gpa, vqa_req.items) catch null) |vqa_resp| {
            defer gpa.free(vqa_resp);
            try brief.print(gpa, "\nObjective 1-pass VQAScore P(\"Yes\") per clause (use as calibrated evidence):\n{s}\n", .{vqa_resp});
        }
    }
    if (is_edit) {
        try brief.appendSlice(gpa, "\nEDIT MODE: Image 1 is the ORIGINAL before the edit. Penalize any unrequested drift in identity, framing, colors, or background.\n");
    }
    if (pairwise) {
        try brief.print(gpa, "\nPAIRWISE BLIND COMPARISON: Candidate A = source '{s}', Candidate B = source '{s}'. Pick the winner that satisfies more checklist items without regressions.\n", .{ args.source, args.compare_with.? });
    }

    const auditor_sys: []const u8 = if (pairwise)
        \\You are an independent, skeptical image auditor comparing Candidate A (first candidate image) vs Candidate B (second candidate image). You never see the art director's reasoning.
        \\Evaluate EVERY active checklist ID separately for A (`a.verdicts`) AND for B (`b.verdicts`).
        \\Pick `"winner": "A"` or `"B"` with a concise `"reason"` explaining why the winner beats the other.
        \\Return ONLY valid JSON matching the pairwise audit schema.
    else
        \\You are an independent, skeptical image auditor. You never see the art director's reasoning.
        \\Return ONLY valid JSON matching the required schema:
        \\- `verdicts`: one entry per active checklist ID (`id`, `pass`, concise `note`, optional `bbox` [y0,x0,y1,x1] on 0..1000 grid pointing to the defect or null).
        \\- `accepted`: true only if every active checklist item passes without major quality/drift defects.
        \\- `recommended_op`: one of "accept" | "regenerate" | "edit" | "region" | "fork_ancestor".
    ;

    // `#111`: Resolve the thread's live model (or explicit `audit_model` if configured on purpose)
    // and check vision capability before calling `/complete` — never silently swap to `default_model`.
    const explicit_audit: ?[]const u8 = if (ctx.audit_model) |am| (if (am.len > 0) am else null) else null;
    var resolved_thread_model: ?[]u8 = null;
    defer if (resolved_thread_model) |m| gpa.free(m);
    const audit_model: ?[]const u8 = if (explicit_audit) |am| am else blk: {
        resolved_thread_model = try ctx.resolveThreadModel(gpa);
        break :blk resolved_thread_model;
    };
    if ((try ctx.modelSupportsVision(gpa, audit_model)) == false) {
        const label = audit_model orelse "current thread model";
        return .{
            .output = try gpa.print(
                "skipped: cannot audit image because model '{s}' does not support vision (no silent model swap). Proceed without visual audit or set TAU_IMAGINE_AUDIT_MODEL.",
                .{label},
            ),
            .exit_code = 0,
        };
    }

    const imgs_const: []const []const u8 = @ptrCast(imgs.items);
    const content = ctx.completeForThread(gpa, .{
        .model = audit_model,
        .system = auditor_sys,
        .prompt = brief.items,
        .images = imgs_const,
        .reasoning_effort = "low",
        .max_tokens = if (pairwise) 2560 else 2048,
        .response_format_json = if (pairwise) dstore.pairwise_audit_schema_json else dstore.auditor_response_format_json,
    }) catch |err| {
        return .{ .output = try gpa.print("error: blind auditor call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(content);

    const iter_n = std.fmt.parseInt(u32, args.source, 10) catch 0;
    if (pairwise) {
        const iter_b = std.fmt.parseInt(u32, args.compare_with.?, 10) catch 0;
        var pw = dstore.parsePairwiseAuditResponse(gpa, iter_n, iter_b, content, left_defects.ids) catch {
            return .{
                .output = try gpa.print("error: malformed pairwise auditor JSON response: {s}", .{content[0..@min(content.len, 256)]}),
                .exit_code = 1,
            };
        };
        defer pw.deinit();

        // Save both audit records (`audits/iter_<A>.json` and `audits/iter_<B>.json`) with numeric `compared_with` & `winner`.
        if (iter_n > 0) {
            dstore.saveAuditRecord(gpa, ctx.backend, ctx.session_id, pw.a) catch |err| {
                std.log.scoped(.imagine).debug("saveAuditRecord A failed: {t}", .{err});
            };
        }
        if (iter_b > 0) {
            dstore.saveAuditRecord(gpa, ctx.backend, ctx.session_id, pw.b) catch |err| {
                std.log.scoped(.imagine).debug("saveAuditRecord B failed: {t}", .{err});
            };
        }

        // Loser version becomes `"dropped"`; winner becomes `"kept"` if accepted (otherwise keeps status).
        if (pw.loser_n > 0) {
            try dstore.updateVersionStatus(gpa, ctx.backend, ctx.session_id, pw.loser_n, "dropped");
        }
        const winner_rec = if (pw.winner_n == iter_n) pw.a else pw.b;
        if (pw.winner_n > 0 and winner_rec.accepted) {
            try dstore.updateVersionStatusWithReason(gpa, ctx.backend, ctx.session_id, pw.winner_n, "kept", "accepted");
        }

        // One comparison counts as ONE round; stop rule uses the winner's failed_ids (`#57.3`, `#68`).
        const failed_hash = try dstore.failedIdSetHash(gpa, winner_rec.failed_ids);
        const stop_triggered = ctx.tracker.recordAuditHash(pw.winner_n, winner_rec.accepted, failed_hash);
        const rounds_reached = ctx.tracker.roundsLimitReached(winner_rec.accepted);
        ctx.tracker.updateStopReason(winner_rec.accepted, stop_triggered);

        const resp_payload: dstore.PairwiseToolResponse = .{
            .v = pw.a.v,
            .n = pw.a.n,
            .accepted = pw.a.accepted,
            .verdicts = pw.a.verdicts,
            .failed_ids = pw.a.failed_ids,
            .summary = pw.a.summary,
            .recommended_op = pw.a.recommended_op,
            .compared_with = iter_b,
            .winner = pw.winner_n,
            .reason = pw.reason,
            .other = pw.b,
        };
        const canonical = try std.json.Stringify.valueAlloc(gpa, resp_payload, .{ .emit_null_optional_fields = false });
        defer gpa.free(canonical);

        if (stop_triggered) {
            return .{
                .output = try gpa.print("{s}\n\n[STOP RULE TRIGGERED (stop_reason=no_progress): 2 consecutive rejects on the same failed checklist IDs — call finish_imagine with your best iteration or ask the user.]", .{canonical}),
                .exit_code = 0,
            };
        }
        if (rounds_reached) {
            return .{
                .output = try gpa.print("{s}\n\n[ROUND LIMIT REACHED (stop_reason=round_limit, {d}/{d}) — call finish_imagine with your best iteration or ask the user.]", .{ canonical, ctx.tracker.audit_rounds, ctx.tracker.limits.rounds orelse 0 }),
                .exit_code = 0,
            };
        }
        return .{ .output = try gpa.dupe(u8, canonical), .exit_code = 0 };
    }

    var owned_audit = dstore.parseAuditResponse(gpa, iter_n, content, left_defects.ids) catch {
        return .{
            .output = try gpa.print("error: malformed auditor JSON response (did not match audit schema): {s}", .{content[0..@min(content.len, 256)]}),
            .exit_code = 1,
        };
    };
    defer owned_audit.deinit();

    if (iter_n > 0) {
        dstore.saveAuditRecord(gpa, ctx.backend, ctx.session_id, owned_audit.record) catch |err| {
            std.log.scoped(.imagine).debug("saveAuditRecord failed: {t}", .{err});
        };
        if (owned_audit.record.accepted) {
            try dstore.updateVersionStatusWithReason(gpa, ctx.backend, ctx.session_id, iter_n, "kept", "accepted");
        }
    }

    const failed_hash = try dstore.failedIdSetHash(gpa, owned_audit.record.failed_ids);
    const stop_triggered = ctx.tracker.recordAuditHash(iter_n, owned_audit.record.accepted, failed_hash);
    const rounds_reached = ctx.tracker.roundsLimitReached(owned_audit.record.accepted);
    ctx.tracker.updateStopReason(owned_audit.record.accepted, stop_triggered);

    const canonical = try std.json.Stringify.valueAlloc(gpa, owned_audit.record, .{ .emit_null_optional_fields = false });
    defer gpa.free(canonical);

    if (stop_triggered) {
        return .{
            .output = try gpa.print("{s}\n\n[STOP RULE TRIGGERED (stop_reason=no_progress): 2 consecutive rejects on the same failed checklist IDs — call finish_imagine with your best iteration or ask the user.]", .{canonical}),
            .exit_code = 0,
        };
    }
    if (rounds_reached) {
        return .{
            .output = try gpa.print("{s}\n\n[ROUND LIMIT REACHED (stop_reason=round_limit, {d}/{d}) — call finish_imagine with your best iteration or ask the user.]", .{ canonical, ctx.tracker.audit_rounds, ctx.tracker.limits.rounds orelse 0 }),
            .exit_code = 0,
        };
    }
    return .{ .output = try gpa.dupe(u8, canonical), .exit_code = 0 };
}

fn execRefineImage(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        source: []const u8,
        model: ?[]const u8 = null,
        denoise: ?f32 = null,
        aspect: ?[]const u8 = null,
        megapixels: ?f64 = null,
        width: ?u32 = null,
        height: ?u32 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for refine_image"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;

    const src_bytes = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(src_bytes);
    const src_uri = try art.encodePngDataUri(gpa, src_bytes);
    defer gpa.free(src_uri);

    const refiner_sys =
        \\You write the conditioning prompt for a low-denoise hires-fix refinement pass.
        \\DESCRIBE strictly what is already visible in the image in one concise English paragraph (subject, materials, lighting, palette, composition).
        \\Quote any readable text verbatim in double quotes. Do NOT request changes or invent new elements.
    ;
    const ref_imgs = [_][]const u8{src_uri};
    const raw_desc = ctx.completeForThread(gpa, .{
        .system = refiner_sys,
        .prompt = "Describe this image factually for a low-denoise refinement pass.",
        .images = &ref_imgs,
        .reasoning_effort = "off",
        .max_tokens = 384,
    }) catch |err| {
        return .{ .output = try gpa.print("error: refiner prompt call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(raw_desc);
    const desc = std.mem.trim(u8, raw_desc, " \t\r\n");

    const denoise: f32 = std.math.clamp(args.denoise orelse 0.32, 0.05, 0.85);
    const parent_num = ctx.tracker.resolveSourceIter(args.source);
    const user_img = ctx.tracker.imagePrefs();
    // Preserve ALL user choices (`model`, `loras`, `seed`, `transparent`, `megapixels`/`tier`) in final refine pass (`#63.4`, `#94`).
    const eff_loras: []const iprefs.LoraRef = user_img.loras orelse &.{};
    const eff_rgba: ?bool = user_img.transparent;
    const eff_seed: ?u64 = user_img.seed;
    const eff_model: ?[]const u8 = if (iprefs.isExplicit(user_img.model))
        user_img.model
    else if (eff_loras.len > 0 or (eff_rgba orelse false) or user_img.steps != null or user_img.guidance != null)
        (iprefs.pickAutoModelForPrefs(ctx.caps, user_img) orelse args.model)
    else if (args.model) |am|
        am
    else
        ctx.caps.default_image_model;

    var src_sz: sfmt.EditSizeResult = .{ .width = 1328, .height = 1328 };
    var aspect_from_source = false;
    var eff_aspect: []const u8 = "1:1";
    var out_w: u32 = args.width orelse 1328;
    var out_h: u32 = args.height orelse 1328;
    var asked_w: u32 = 0;
    var asked_h: u32 = 0;
    var size_why: ?[]const u8 = if (user_img.megapixels != null or iprefs.isExplicit(user_img.tier) or iprefs.isExplicit(user_img.aspect))
        "user"
    else if (args.megapixels != null or args.width != null or args.height != null or iprefs.isExplicit(args.aspect))
        "director"
    else
        null;
    var target_sz: ?iprefs.ResolvedSize = null;
    const dir_mp: ?f64 = if (args.megapixels) |mp| (if (std.math.isFinite(mp) and mp >= 0.25) mp else null) else null;
    if (iprefs.isExplicit(user_img.aspect)) {
        eff_aspect = user_img.aspect.?;
        target_sz = iprefs.resolveTargetSize(ctx.caps, eff_model, eff_aspect, user_img.tier, user_img.megapixels orelse dir_mp, false);
        if (target_sz) |sz| {
            out_w = sz.width;
            out_h = sz.height;
        }
    } else if (iprefs.isExplicit(args.aspect)) {
        eff_aspect = args.aspect.?;
        target_sz = iprefs.resolveTargetSize(ctx.caps, eff_model, eff_aspect, user_img.tier, user_img.megapixels orelse dir_mp, false);
        if (target_sz) |sz| {
            out_w = sz.width;
            out_h = sz.height;
        }
    } else if (sfmt.readImageDimensions(src_bytes)) |dims| {
        // `#97`, `#101`: Keep real visible source proportions under `max_pixels_now_edit`.
        src_sz = sfmt.resolveEditSize(ctx.caps, eff_model, dims.width, dims.height, user_img.megapixels, user_img.tier, dir_mp, false);
        out_w = if (args.width != null and user_img.megapixels == null and dir_mp == null) args.width.? else src_sz.width;
        out_h = if (args.height != null and user_img.megapixels == null and dir_mp == null) args.height.? else src_sz.height;
        if (src_sz.brought_down and args.width == null) {
            asked_w = src_sz.asked_width;
            asked_h = src_sz.asked_height;
            size_why = "fits";
        }
        eff_aspect = src_sz.aspectLabel();
        aspect_from_source = true;
        try dstore.recordPlanAspectFrom(gpa, ctx.backend, ctx.session_id, "source");
    } else {
        eff_aspect = if (parent_num) |pn| (ctx.tracker.aspectForIter(pn) orelse "1:1") else "1:1";
        target_sz = iprefs.resolveTargetSize(ctx.caps, eff_model, eff_aspect, user_img.tier, user_img.megapixels orelse dir_mp, false);
        if (target_sz) |sz| {
            out_w = if (user_img.megapixels != null or dir_mp != null) sz.width else (args.width orelse sz.width);
            out_h = if (user_img.megapixels != null or dir_mp != null) sz.height else (args.height orelse sz.height);
        }
    }
    const ref_cl = sfmt.clampSizeToLiveCeiling(ctx.caps, eff_model, out_w, out_h, true);
    if (ref_cl.clamped) {
        if (asked_w == 0) {
            asked_w = out_w;
            asked_h = out_h;
        }
        out_w = ref_cl.width;
        out_h = ref_cl.height;
        size_why = "fits";
    }
    var send_src_uri = src_uri;
    var down_src_uri: ?[]u8 = null;
    defer if (down_src_uri) |u| gpa.free(u);
    if (try vram_retry.maybeDownscalePrimaryPngDataUri(gpa, src_bytes, out_w, out_h, false)) |u| {
        down_src_uri = u;
        send_src_uri = u;
    }

    const base_desc = if (desc.len > 0) desc else "high-detail photograph preserving all existing details";
    const ref_prompt = try iprefs.injectLoraTriggerWords(gpa, base_desc, ctx.caps, eff_loras);
    defer gpa.free(ref_prompt);

    const draw_p = try iprefs.lora_ranges.resolveForDraw(
        gpa,
        ctx.caps,
        eff_loras,
        eff_model,
        if (target_sz) |sz| sz.steps else null,
        user_img.quality,
        user_img.steps,
        user_img.guidance,
        null,
        null,
        null,
    );

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try protocol.appendJsonString(gpa, &body, ref_prompt);
    if (eff_model) |m| {
        if (m.len > 0) {
            try body.appendSlice(gpa, ",\"model\":");
            try protocol.appendJsonString(gpa, &body, m);
        }
    }
    try body.print(gpa, ",\"width\":{d},\"height\":{d}", .{ out_w, out_h });
    if (eff_seed) |sd| try body.print(gpa, ",\"seed\":{d}", .{sd});
    if (draw_p.steps) |st| try body.print(gpa, ",\"steps\":{d}", .{st});
    if (draw_p.guidance) |gd| try body.print(gpa, ",\"guidance\":{d}", .{gd});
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
    try body.print(gpa, ",\"denoise\":{d:.3},\"images\":[", .{denoise});
    try protocol.appendJsonString(gpa, &body, send_src_uri);
    try body.append(gpa, ']');
    try dc.appendImageStreamFields(gpa, &body, ctx.caps, ctx.session_id, ctx.call_id);
    try body.append(gpa, '}');

    var ref_note: std.ArrayList(u8) = .empty;
    defer ref_note.deinit(gpa);
    if (asked_w > 0 and (asked_w != out_w or asked_h != out_h)) {
        try ref_note.print(gpa, " (brought down from {d}x{d} to {d}x{d} to fit edit limit)", .{ asked_w, asked_h, out_w, out_h });
    }

    var call_out = try vram_retry.postImageWithVramRetry(
        gpa,
        ctx.backend,
        ctx.caps,
        eff_model,
        true,
        body.items,
        out_w,
        out_h,
        src_bytes,
        false,
    );
    const resp: []u8 = switch (call_out) {
        .ok => |*ok_res| blk: {
            if (ok_res.retried) {
                if (asked_w == 0) {
                    asked_w = ok_res.asked_w;
                    asked_h = ok_res.asked_h;
                }
                out_w = ok_res.actual_w;
                out_h = ok_res.actual_h;
                size_why = "refused";
                try ref_note.print(gpa, " (asked for {d}x{d}, drawn at {d}x{d}: no room for more now)", .{
                    ok_res.asked_w, ok_res.asked_h, ok_res.actual_w, ok_res.actual_h,
                });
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
        return .{ .output = try gpa.dupe(u8, "error: invalid image response from refine pass"), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    // Extract actual model/seed/dimensions from response when present so record reproduces the exact picture.
    var rec_model: []const u8 = eff_model orelse "qwen-image-2.1-turbo";
    var rec_seed: i64 = if (eff_seed) |sd| @intCast(sd) else 0;
    var rec_w: u32 = out_w;
    var rec_h: u32 = out_h;
    var resp_parsed = std.json.parseFromSlice(std.json.Value, gpa, resp, .{}) catch null;
    defer if (resp_parsed) |*rp| rp.deinit();
    if (resp_parsed) |rp| {
        if (rp.value == .object) {
            const ro = rp.value.object;
            if (ro.get("model")) |v| if (v == .string and v.string.len > 0) {
                rec_model = v.string;
            };
            if (ro.get("width")) |v| if (v == .integer and v.integer > 0) {
                rec_w = @intCast(v.integer);
            };
            if (ro.get("height")) |v| if (v == .integer and v.integer > 0) {
                rec_h = @intCast(v.integer);
            };
            if (ro.get("seed")) |v| if (v == .integer and v.integer != 0) {
                rec_seed = v.integer;
            };
            if (ro.get("data")) |dv| if (dv == .array and dv.array.items.len > 0 and dv.array.items[0] == .object) {
                if (dv.array.items[0].object.get("seed")) |sv| if (sv == .integer and sv.integer != 0) {
                    rec_seed = sv.integer;
                };
            };
        }
    }

    var ver_loras: std.ArrayList(iprefs.VersionLora) = .empty;
    defer ver_loras.deinit(gpa);
    for (eff_loras) |lr| {
        const title: []const u8 = if (ctx.caps.findAnyLora(lr.id)) |li| li.title else lr.id;
        try ver_loras.append(gpa, .{ .id = lr.id, .title = title, .strength = lr.effectiveStrength(ctx.caps) });
    }
    var trig_arena = std.heap.ArenaAllocator.init(gpa);
    defer trig_arena.deinit();
    const ver_triggers = try iprefs.collectActiveTriggers(trig_arena.allocator(), ctx.caps, eff_loras);

    const next_n = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
    const parents = [_][]const u8{args.source};
    const ref_asked: ?dstore.AskedSize = if (asked_w > 0 and asked_h > 0 and (asked_w != rec_w or asked_h != rec_h))
        .{ .w = asked_w, .h = asked_h }
    else
        null;
    const ref_depth = ctx.tracker.nextEditDepth(parent_num);
    const ref_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = next_n,
        .op = "refine",
        .parents = &parents,
        .prompt = ref_prompt,
        .model = rec_model,
        .aspect = eff_aspect,
        .aspect_from = if (aspect_from_source) "source" else null,
        .tier = if (iprefs.isExplicit(user_img.tier)) user_img.tier.? else "full",
        .w = rec_w,
        .h = rec_h,
        .asked = ref_asked,
        .size_why = size_why,
        .seed = rec_seed,
        .steps = draw_p.steps,
        .guidance = draw_p.guidance,
        .steps_reason = draw_p.steps_reason,
        .guidance_reason = draw_p.guidance_reason,
        .rgba = eff_rgba,
        .loras = ver_loras.items,
        .triggers = ver_triggers,
        .depth = ref_depth,
        .status = "final",
        .stop_reason = ctx.tracker.stop_reason orelse "accepted",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(ref_meta);
    const iter_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_n, out_png, ref_meta) catch |err| {
        return .{ .output = try gpa.print("error: failed to save refined iteration: {t}", .{err}), .exit_code = 1 };
    };
    try ctx.tracker.recordFull(gpa, .{
        .n = iter_n,
        .prompt = ref_prompt,
        .seed = if (rec_seed >= 0) @intCast(rec_seed) else 0,
        .width = rec_w,
        .height = rec_h,
        .parent_iter = parent_num,
        .depth = ref_depth,
        .aspect = eff_aspect,
        .is_final = true,
    });
    ctx.backend.putArtifact(gpa, ctx.session_id, "final.png", out_png) catch |err| {
        std.log.scoped(.imagine).debug("non-fatal final.png upload failed: {t}", .{err});
    };

    const out_imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(out_imgs);
    out_imgs[0] = try art.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("refined source '{s}' -> saved as iteration {d} and final.png ({d}x{d}, denoise={d:.2}){s}\nrefiner_prompt: {s}", .{
            args.source, iter_n, rec_w, rec_h, denoise, ref_note.items, desc,
        }),
        .images = out_imgs,
        .exit_code = 0,
    };
}

fn execSearchReference(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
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

    // Delegate HTTPS SearXNG lookup + optional image fetch to a bounded python3 one-shot
    // returning base64 PNGs in JSON so `tau-imagine` uploads them cleanly to `tau daemon`.
    const py_script =
        \\import base64, io, json, os, subprocess, sys, urllib.parse, urllib.request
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
        \\                buf = io.BytesIO()
        \\                im.save(buf, "PNG")
        \\                saved.append({"b64": base64.b64encode(buf.getvalue()).decode(), "title": hit.get("title", ""), "url": u})
        \\        except Exception:
        \\            continue
        \\out = {"saved": saved, "snippets": [{"title": r.get("title",""), "url": r.get("url",""), "content": (r.get("content") or "")[:240]} for r in results[:5]]}
        \\print(json.dumps(out))
    ;

    const payload = try std.json.Stringify.valueAlloc(gpa, .{
        .query = args.query,
        .visual = is_visual,
        .max_images = max_imgs,
    }, .{});
    defer gpa.free(payload);

    const r = try runPythonWithStdin(gpa, ctx.io, py_script, payload);
    defer gpa.free(r.output);
    if (r.exit_code != 0) {
        return .{ .output = try gpa.print("error: search_reference failed (exit {d}): {s}", .{ r.exit_code, r.output }), .exit_code = 1 };
    }

    var out_imgs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out_imgs.items) |im| gpa.free(im);
        out_imgs.deinit(gpa);
    }
    var summary: std.ArrayList(u8) = .empty;
    defer summary.deinit(gpa);
    try summary.print(gpa, "search_reference ({s}):", .{args.goal});

    var sp = std.json.parseFromSlice(std.json.Value, gpa, r.output, .{}) catch {
        try summary.print(gpa, " {s}", .{r.output});
        return .{ .output = try summary.toOwnedSlice(gpa), .exit_code = 0 };
    };
    defer sp.deinit();

    var next_ref = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "refs");
    if (sp.value == .object) {
        if (sp.value.object.get("saved")) |sv| {
            if (sv == .array) {
                for (sv.array.items) |item| {
                    if (item != .object) continue;
                    const bv = item.object.get("b64") orelse continue;
                    if (bv != .string) continue;
                    const raw = art.decodeBase64OrDataUri(gpa, bv.string) catch continue;
                    defer gpa.free(raw);
                    const rid = try gpa.print("ref_r{d:0>2}", .{next_ref});
                    defer gpa.free(rid);
                    const rel = try gpa.print("refs/{s}.png", .{rid});
                    defer gpa.free(rel);
                    ctx.backend.putArtifact(gpa, ctx.session_id, rel, raw) catch continue;
                    next_ref += 1;
                    try out_imgs.append(gpa, try art.encodePngDataUri(gpa, raw));
                    const title = if (item.object.get("title")) |tv| (if (tv == .string) tv.string else "") else "";
                    try summary.print(gpa, "\n- saved {s} ({s})", .{ rid, title });
                }
            }
        }
        if (sp.value.object.get("snippets")) |snv| {
            const sn_json = try std.json.Stringify.valueAlloc(gpa, snv, .{});
            defer gpa.free(sn_json);
            try summary.print(gpa, "\nsnippets: {s}", .{sn_json[0..@min(sn_json.len, 2048)]});
        }
    }
    return .{
        .output = try summary.toOwnedSlice(gpa),
        .images = try out_imgs.toOwnedSlice(gpa),
        .exit_code = 0,
    };
}

fn execFinishImagine(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        source: []const u8,
        summary: []const u8,
        reason: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for finish_imagine"), .exit_code = 2 };
    };
    defer parsed.deinit();

    const bytes = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, parsed.value.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read winning source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(bytes);

    const eff_reason: []const u8 = if (parsed.value.reason) |r|
        (if (dstore.isValidStopReason(r)) r else (ctx.tracker.stop_reason orelse "accepted"))
    else
        (ctx.tracker.stop_reason orelse "accepted");

    const win_num = ctx.tracker.resolveSourceIter(parsed.value.source);
    var win_ver_opt: ?dstore.OwnedVersion = if (win_num) |wn| try dstore.loadVersionRecord(gpa, ctx.backend, ctx.session_id, wn) else null;
    defer if (win_ver_opt) |*wv| wv.deinit();

    // `#72.5`: When the user chose a larger final size (`megapixels` or full tier) than the accepted draft,
    // automatically promote the winning draft to the chosen size preserving the exact scene/seed/LoRAs.
    // If the card cannot hold that size, keep the draft and tell the user explicitly (never silent!).
    const user_img = ctx.tracker.imagePrefs();
    const want_full_promote = user_img.megapixels != null or
        (if (win_ver_opt) |wv| (wv.record.tier != null and std.ascii.eqlIgnoreCase(wv.record.tier.?, "draft") and !(iprefs.isExplicit(user_img.tier) and std.ascii.eqlIgnoreCase(user_img.tier.?, "draft"))) else false);

    if (want_full_promote) {
        var cur_w: u32 = 0;
        var cur_h: u32 = 0;
        if (win_ver_opt) |wv| {
            cur_w = wv.record.w;
            cur_h = wv.record.h;
        }
        if (sfmt.readImageDimensions(bytes)) |dims| {
            if (cur_w == 0 or cur_h == 0 or dims.width > 16) {
                cur_w = dims.width;
                cur_h = dims.height;
            }
        }
        const eff_model: ?[]const u8 = if (iprefs.isExplicit(user_img.model))
            user_img.model
        else if (win_ver_opt) |wv|
            (if (!std.mem.eql(u8, wv.record.model, "unknown")) wv.record.model else (iprefs.pickAutoModelForPrefs(ctx.caps, user_img) orelse ctx.caps.default_image_model))
        else
            (iprefs.pickAutoModelForPrefs(ctx.caps, user_img) orelse ctx.caps.default_image_model);

        var prom_src_sz: sfmt.EditSizeResult = .{ .width = 0, .height = 0 };
        var prom_w: u32 = 0;
        var prom_h: u32 = 0;
        var eff_aspect: []const u8 = "1:1";
        var aspect_from_source = false;
        if (iprefs.isExplicit(user_img.aspect)) {
            eff_aspect = user_img.aspect.?;
            if (iprefs.resolveTargetSize(ctx.caps, eff_model, eff_aspect, user_img.tier, user_img.megapixels, false)) |sz| {
                const pcl = sfmt.clampSizeToLiveCeiling(ctx.caps, eff_model, sz.width, sz.height, true);
                prom_w = pcl.width;
                prom_h = pcl.height;
            }
        } else if (cur_w > 0 and cur_h > 0) {
            const prom_tier: []const u8 = if (iprefs.isExplicit(user_img.tier)) user_img.tier.? else "full";
            prom_src_sz = sfmt.resolveEditSize(ctx.caps, eff_model, cur_w, cur_h, user_img.megapixels, prom_tier, null, false);
            prom_w = prom_src_sz.width;
            prom_h = prom_src_sz.height;
            eff_aspect = prom_src_sz.aspectLabel();
            aspect_from_source = true;
            try dstore.recordPlanAspectFrom(gpa, ctx.backend, ctx.session_id, "source");
        } else {
            eff_aspect = if (win_ver_opt) |wv| (wv.record.aspect orelse "1:1") else "1:1";
            if (iprefs.resolveTargetSize(ctx.caps, eff_model, eff_aspect, user_img.tier, user_img.megapixels, false)) |sz| {
                const pcl = sfmt.clampSizeToLiveCeiling(ctx.caps, eff_model, sz.width, sz.height, true);
                prom_w = pcl.width;
                prom_h = pcl.height;
            }
        }

        if (prom_w > 0 and prom_h > 0) {
            const cur_px = @as(u64, cur_w) * cur_h;
            const tgt_px = @as(u64, prom_w) * prom_h;
            if (cur_px > 0 and cur_px * 100 < tgt_px * 85) {
                const prom = try plan_helpers.promoteDraftToTargetSize(
                    gpa,
                    ctx,
                    parsed.value.source,
                    bytes,
                    if (win_ver_opt) |wv| wv.record else null,
                    eff_model,
                    eff_aspect,
                    prom_w,
                    prom_h,
                    eff_reason,
                    if (aspect_from_source) "source" else null,
                );
                switch (prom) {
                    .promoted => |p| {
                        return .{
                            .output = try gpa.print(
                                "finished: promoted draft '{s}' ({d}x{d}) -> final.png at chosen size {d}x{d} (iteration {d})\nstop_reason: {s}\nsummary: {s}",
                                .{ parsed.value.source, cur_w, cur_h, p.w, p.h, p.iter_n, eff_reason, parsed.value.summary },
                            ),
                            .exit_code = 0,
                        };
                    },
                    .failed => |reason_msg| {
                        defer gpa.free(reason_msg);
                        ctx.backend.putArtifact(gpa, ctx.session_id, "final.png", bytes) catch |err| {
                            return .{ .output = try gpa.print("error: failed to save final.png: {t}", .{err}), .exit_code = 1 };
                        };
                        if (win_num) |wn| {
                            try dstore.updateVersionStatusWithReason(gpa, ctx.backend, ctx.session_id, wn, "final", eff_reason);
                            ctx.tracker.markFinal(wn);
                        }
                        return .{
                            .output = try gpa.print(
                                "finished (kept {d}x{d} draft as final.png — tell the user): could not render chosen size {d}x{d} ({s})\nstop_reason: {s}\nsummary: {s}",
                                .{ cur_w, cur_h, prom_w, prom_h, reason_msg, eff_reason, parsed.value.summary },
                            ),
                            .exit_code = 0,
                        };
                    },
                }
            }
        }
    }

    ctx.backend.putArtifact(gpa, ctx.session_id, "final.png", bytes) catch |err| {
        return .{ .output = try gpa.print("error: failed to save final.png: {t}", .{err}), .exit_code = 1 };
    };
    if (win_num) |wn| {
        try dstore.updateVersionStatusWithReason(gpa, ctx.backend, ctx.session_id, wn, "final", eff_reason);
        ctx.tracker.markFinal(wn);
    }

    return .{
        .output = try gpa.print("finished: saved source '{s}' -> final.png\nstop_reason: {s}\nsummary: {s}", .{
            parsed.value.source, eff_reason, parsed.value.summary,
        }),
        .exit_code = 0,
    };
}

fn runPythonWithStdin(
    gpa: Allocator,
    io: std.Io,
    script: []const u8,
    stdin_payload: []const u8,
) Allocator.Error!struct { output: []u8, exit_code: i32 } {
    var child = std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch {
        return .{ .output = try gpa.dupe(u8, "failed to spawn python3"), .exit_code = 127 };
    };
    errdefer child.kill(io);

    if (child.stdin) |in_f| {
        var wbuf: [4096]u8 = undefined;
        var w = in_f.writer(io, &wbuf);
        w.interface.writeAll(stdin_payload) catch |err| std.log.scoped(.imagine).debug("python stdin write failed: {t}", .{err});
        w.interface.flush() catch |err| std.log.scoped(.imagine).debug("python stdin flush failed: {t}", .{err});
        in_f.close(io);
        child.stdin = null;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (child.stdout) |out_f| {
        var rbuf: [4096]u8 = undefined;
        var r = out_f.reader(io, &rbuf);
        const bytes = r.interface.allocRemaining(gpa, .limited(8 << 20)) catch try gpa.dupe(u8, "");
        defer gpa.free(bytes);
        try out.appendSlice(gpa, bytes);
    }
    const term = child.wait(io) catch {
        return .{ .output = try out.toOwnedSlice(gpa), .exit_code = 1 };
    };
    const code: i32 = switch (term) {
        .exited => |c| @intCast(c),
        else => 1,
    };
    return .{ .output = try out.toOwnedSlice(gpa), .exit_code = code };
}

test {
    _ = @import("tools_director_test.zig");
}
