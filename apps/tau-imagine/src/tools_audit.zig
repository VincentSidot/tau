//! Independent blind VLM auditor (`audit_image`) with 4096-token budget,
//! truncation detection (`finish_reason`), strict active-checklist completeness,
//! single missing-items retry, and stop-rule exemption for incomplete reviews (`#115`, `#121`).

const std = @import("std");
const protocol = @import("protocol");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const aparse = @import("audit_parse.zig");
const plan_helpers = @import("tools_director_plan.zig");
const edge_check = @import("edge_check.zig");

const Allocator = std.mem.Allocator;

/// Token budget for blind single and pairwise audits (matches `#116` prompt writer budget, `#121`).
pub const audit_max_tokens: u32 = 4096;
/// Default longest-side pixel cap for images sent to the blind auditor (`#123`).
pub const audit_default_max_side: u32 = 768;
/// Higher longest-side cap used when the checklist mentions text or fine details (`#123`).
pub const audit_detail_max_side: u32 = 1024;

/// Picks the auditor image resolution cap (`#123`): `768` by default, `1024` when any
/// active checklist item (or the request if no checklist exists) involves quoted text or
/// small/fine details (text, labels, readouts, hands, faces, logos, numbers).
pub fn selectAuditImageMaxSide(request: []const u8, active_items: []const dstore.ChecklistItem) u32 {
    if (active_items.len > 0) {
        for (active_items) |item| {
            if (needsDetailResolution(item.text)) return audit_detail_max_side;
        }
        return audit_default_max_side;
    }
    return if (needsDetailResolution(request)) audit_detail_max_side else audit_default_max_side;
}

fn needsDetailResolution(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, '"') != null or
        std.mem.find(u8, text, "\xC2\xAB") != null or
        std.mem.find(u8, text, "\xE2\x80\x9C") != null)
    {
        return true;
    }
    const keywords = [_][]const u8{
        "text",    "word",    "letter",  "font",     "sign",    "label",
        "readout", "number",  "digit",   "hud",      "hand",    "finger",
        "face",    "eye",     "logo",    "title",    "caption", "watermark",
        "small",   "tiny",    "legible", "readable", "spell",   "detail",
        "texte",   "mot",     "lettre",  "main",     "doigt",   "visage",
        "chiffre", "lisible",
    };
    for (keywords) |kw| {
        if (containsAsciiIgnoreCase(text, kw)) return true;
    }
    return false;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn checkBareTransparentLayer(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    source: []const u8,
) Allocator.Error!?[]u8 {
    const iter_n = ctx.tracker.resolveSourceIter(source) orelse return null;
    if (iter_n == 0) return null;
    var owned_ver = (try dstore.loadVersionRecord(gpa, ctx.backend, ctx.session_id, iter_n)) orelse return null;
    defer owned_ver.deinit();
    if ((owned_ver.record.rgba orelse false) and !std.mem.eql(u8, owned_ver.record.op, "compose")) {
        return try gpa.print(
            "compose it first: iteration {d} is a bare transparent layer (rgba=true) not yet composited onto the background. Call compose_layers first, then audit the composed picture (0 rounds used).",
            .{iter_n},
        );
    }
    return null;
}

/// Executes `audit_image` (single-image or pairwise `compare_with`), verifying that every active
/// checklist item receives a verdict and retrying once for missing items when cut/incomplete (`#121`).
pub fn execAuditImage(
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

    // `#123.2`: Never spend GPU or an audit round reviewing a bare `rgba: true` transparent layer
    // before it has been composed onto the background with `compose_layers`.
    if (try checkBareTransparentLayer(gpa, ctx, args.source)) |msg| {
        return .{ .output = msg, .exit_code = 2 };
    }
    if (args.compare_with) |cw| {
        if (cw.len > 0) {
            if (try checkBareTransparentLayer(gpa, ctx, cw)) |msg| {
                return .{ .output = msg, .exit_code = 2 };
            }
        }
    }

    var plan_opt = try dstore.loadPlan(gpa, ctx.backend, ctx.session_id);
    defer if (plan_opt) |*p| p.deinit();
    var left_defects = try dstore.loadLeftDefects(gpa, ctx.backend, ctx.session_id);
    defer left_defects.deinit();

    var cl_arena = std.heap.ArenaAllocator.init(gpa);
    defer cl_arena.deinit();
    const cla = cl_arena.allocator();

    var active_items: std.ArrayList(dstore.ChecklistItem) = .empty;
    defer active_items.deinit(cla);
    var active_ids: std.ArrayList([]const u8) = .empty;
    defer active_ids.deinit(cla);
    var active_clauses: std.ArrayList([]const u8) = .empty;
    defer active_clauses.deinit(cla);

    if (plan_opt) |p| {
        for (p.record.checklist) |item| {
            if (left_defects.contains(item.id)) continue;
            try active_items.append(cla, item);
            try active_ids.append(cla, item.id);
            try active_clauses.append(cla, item.text);
        }
    } else if (args.checklist) |cl| {
        for (cl, 0..) |item, i| {
            const cid = try cla.print("c{d}", .{i + 1});
            if (left_defects.contains(cid)) continue;
            try active_items.append(cla, .{ .id = cid, .text = item });
            try active_ids.append(cla, cid);
            try active_clauses.append(cla, item);
        }
    }

    // `#123.1`: Cap auditor vision inputs at 768 px by default, or 1024 px when the checklist
    // inspects text or fine details (keeping `inspect_region` at full resolution).
    const max_img_side = selectAuditImageMaxSide(args.request, active_items.items);

    var imgs: std.ArrayList([]u8) = .empty;
    defer {
        for (imgs.items) |im| gpa.free(im);
        imgs.deinit(gpa);
    }

    const is_edit = if (args.mode) |m| std.mem.eql(u8, m, "edit") else false;
    var edit_ref_note: ?[]u8 = null;
    defer if (edit_ref_note) |n| gpa.free(n);
    var edit_src_bytes: ?[]u8 = null;
    defer if (edit_src_bytes) |sb| gpa.free(sb);
    if (is_edit) {
        var ref = try plan_helpers.loadAuditEditReference(gpa, ctx, args.source, max_img_side);
        defer ref.deinit(gpa);
        if (ref.data_uri) |uri| {
            try imgs.append(gpa, uri);
            ref.data_uri = null;
        }
        edit_src_bytes = ref.raw_bytes;
        ref.raw_bytes = null;
        edit_ref_note = ref.fallback_note;
        ref.fallback_note = null;
    }

    const b1 = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(b1);
    try imgs.append(gpa, try art.encodePngDataUriCapped(gpa, b1, max_img_side));

    var pairwise = false;
    var b2_bytes: ?[]u8 = null;
    defer if (b2_bytes) |b2| gpa.free(b2);
    if (args.compare_with) |cw| {
        if (cw.len > 0) {
            if (art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, cw) catch null) |b2| {
                b2_bytes = b2;
                try imgs.append(gpa, try art.encodePngDataUriCapped(gpa, b2, max_img_side));
                pairwise = true;
            }
        }
    }

    // `#128`: Pure-pixel 4-edge defect check in edit mode (no model needed; overrides VLM if collapsed).
    const edge_report_a: edge_check.EdgeReport = if (is_edit and edit_src_bytes != null)
        try edge_check.checkEditEdgesPng(gpa, edit_src_bytes.?, b1, args.request, active_items.items)
    else
        .{};
    const edge_report_b: edge_check.EdgeReport = if (is_edit and pairwise and edit_src_bytes != null and b2_bytes != null)
        try edge_check.checkEditEdgesPng(gpa, edit_src_bytes.?, b2_bytes.?, args.request, active_items.items)
    else
        .{};

    var brief: std.ArrayList(u8) = .empty;
    defer brief.deinit(gpa);
    try brief.print(gpa, "User request:\n{s}\n", .{args.request});
    if (active_items.items.len > 0) {
        try brief.appendSlice(gpa, "\nAtomic Checklist (evaluate EVERY active id verbatim):\n");
        for (active_items.items) |item| {
            try brief.print(gpa, "- [{s}] {s}\n", .{ item.id, item.text });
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
    var comp1 = ctx.completeDetailedForThread(gpa, .{
        .model = audit_model,
        .system = auditor_sys,
        .prompt = brief.items,
        .images = imgs_const,
        .reasoning_effort = "low",
        .max_tokens = audit_max_tokens,
        .response_format_json = if (pairwise) dstore.pairwise_audit_schema_json else dstore.auditor_response_format_json,
    }) catch |err| {
        return .{ .output = try gpa.print("error: blind auditor call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer comp1.deinit(gpa);
    const was_cut1 = comp1.wasTruncated(audit_max_tokens);

    const iter_n = std.fmt.parseInt(u32, args.source, 10) catch 0;
    if (pairwise) {
        const iter_b = std.fmt.parseInt(u32, args.compare_with.?, 10) catch 0;
        return finishPairwiseAudit(
            gpa,
            ctx,
            audit_model,
            auditor_sys,
            imgs_const,
            args.request,
            args.source,
            args.compare_with.?,
            is_edit,
            iter_n,
            iter_b,
            comp1.content,
            was_cut1,
            left_defects.ids,
            active_items.items,
            active_ids.items,
            edit_ref_note,
            edge_report_a,
            edge_report_b,
        );
    }

    return finishSingleAudit(
        gpa,
        ctx,
        audit_model,
        auditor_sys,
        imgs_const,
        args.request,
        is_edit,
        iter_n,
        comp1.content,
        was_cut1,
        left_defects.ids,
        active_items.items,
        active_ids.items,
        edit_ref_note,
        edge_report_a,
    );
}

fn finishSingleAudit(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    audit_model: ?[]const u8,
    auditor_sys: []const u8,
    imgs_const: []const []const u8,
    request: []const u8,
    is_edit: bool,
    iter_n: u32,
    raw_content: []const u8,
    was_cut1: bool,
    left_ids: []const []const u8,
    active_items: []const dstore.ChecklistItem,
    active_ids: []const []const u8,
    edit_ref_note: ?[]const u8,
    edge_report: edge_check.EdgeReport,
) Allocator.Error!art.ToolOutput {
    var owned_opt: ?dstore.OwnedAudit = aparse.parseAuditResponseWithChecklist(
        gpa,
        iter_n,
        raw_content,
        left_ids,
        active_ids,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedAudit => blk: {
            if (!was_cut1) {
                return .{
                    .output = try gpa.print("error: malformed auditor JSON response (did not match audit schema): {s}", .{raw_content[0..@min(raw_content.len, 256)]}),
                    .exit_code = 1,
                };
            }
            break :blk null;
        },
    };
    defer if (owned_opt) |*o| o.deinit();

    const missing1: []const []const u8 = if (owned_opt) |o| (o.record.unjudged_ids orelse &.{}) else active_ids;
    const need_retry = was_cut1 or missing1.len > 0;
    var still_cut_no_checklist = false;

    if (need_retry) {
        const retry_prompt = try buildMissingRetryPrompt(gpa, request, is_edit, false, "", "", active_items, missing1);
        defer gpa.free(retry_prompt);

        if (ctx.completeDetailedForThread(gpa, .{
            .model = audit_model,
            .system = auditor_sys,
            .prompt = retry_prompt,
            .images = imgs_const,
            .reasoning_effort = "low",
            .max_tokens = audit_max_tokens,
            .response_format_json = dstore.auditor_response_format_json,
        }) catch null) |reply2_val| {
            var reply2 = reply2_val;
            defer reply2.deinit(gpa);
            const was_cut2 = reply2.wasTruncated(audit_max_tokens);
            const retry_active = if (missing1.len > 0) missing1 else active_ids;
            if (aparse.parseAuditResponseWithChecklist(gpa, iter_n, reply2.content, left_ids, retry_active) catch null) |extra_val| {
                var extra = extra_val;
                defer extra.deinit();
                if (owned_opt) |*base| {
                    const merged = try aparse.mergeAuditVerdicts(gpa, base.record, extra.record, active_ids);
                    base.deinit();
                    owned_opt = merged;
                } else {
                    const full = try aparse.mergeAuditVerdicts(gpa, .{ .n = iter_n, .accepted = false }, extra.record, active_ids);
                    owned_opt = full;
                }
            } else if (was_cut2 and active_ids.len == 0) {
                still_cut_no_checklist = true;
            }
        } else if (active_ids.len == 0 and was_cut1) {
            still_cut_no_checklist = true;
        }
    }

    var final_audit: dstore.OwnedAudit = if (owned_opt) |o| blk: {
        owned_opt = null;
        break :blk o;
    } else try aparse.makeIncompleteAudit(gpa, iter_n, active_ids, "audit cut at token limit before judging checklist items");
    defer final_audit.deinit();

    const unjudged = final_audit.record.unjudged_ids orelse &.{};
    const is_incomplete = unjudged.len > 0 or still_cut_no_checklist;
    if (is_incomplete) {
        final_audit.record.accepted = false;
        if (std.mem.eql(u8, final_audit.record.recommended_op, "accept")) {
            final_audit.record.recommended_op = "edit";
        }
    }
    _ = try edge_check.applyToAuditRecord(final_audit.arena.allocator(), &final_audit.record, edge_report, left_ids);

    if (iter_n > 0) {
        dstore.saveAuditRecord(gpa, ctx.backend, ctx.session_id, final_audit.record) catch |err| {
            std.log.scoped(.imagine).debug("saveAuditRecord failed: {t}", .{err});
        };
        if (!is_incomplete and final_audit.record.accepted) {
            try dstore.updateVersionStatusWithReason(gpa, ctx.backend, ctx.session_id, iter_n, "kept", "accepted");
        }
    }

    var stop_triggered = false;
    var rounds_reached = false;
    if (!is_incomplete) {
        const failed_hash = try dstore.failedIdSetHash(gpa, final_audit.record.failed_ids);
        stop_triggered = ctx.tracker.recordAuditHash(iter_n, final_audit.record.accepted, failed_hash);
        rounds_reached = ctx.tracker.roundsLimitReached(final_audit.record.accepted);
        ctx.tracker.updateStopReason(final_audit.record.accepted, stop_triggered);
    }

    const canonical = try std.json.Stringify.valueAlloc(gpa, final_audit.record, .{ .emit_null_optional_fields = false });
    defer gpa.free(canonical);

    const base_out = try plan_helpers.formatAuditResultOutput(
        gpa,
        canonical,
        edit_ref_note,
        stop_triggered,
        rounds_reached,
        ctx.tracker.audit_rounds,
        ctx.tracker.limits.rounds orelse 0,
    );
    if (!is_incomplete) return .{ .output = base_out, .exit_code = 0 };
    defer gpa.free(base_out);

    return .{
        .output = try appendIncompleteNote(gpa, base_out, unjudged),
        .exit_code = 0,
    };
}

fn finishPairwiseAudit(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    audit_model: ?[]const u8,
    auditor_sys: []const u8,
    imgs_const: []const []const u8,
    request: []const u8,
    src_a: []const u8,
    src_b: []const u8,
    is_edit: bool,
    iter_n: u32,
    iter_b: u32,
    raw_content: []const u8,
    was_cut1: bool,
    left_ids: []const []const u8,
    active_items: []const dstore.ChecklistItem,
    active_ids: []const []const u8,
    edit_ref_note: ?[]const u8,
    edge_report_a: edge_check.EdgeReport,
    edge_report_b: edge_check.EdgeReport,
) Allocator.Error!art.ToolOutput {
    var pw_opt: ?dstore.OwnedPairwiseAudit = aparse.parsePairwiseAuditResponseWithChecklist(
        gpa,
        iter_n,
        iter_b,
        raw_content,
        left_ids,
        active_ids,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedAudit => blk: {
            if (!was_cut1) {
                return .{
                    .output = try gpa.print("error: malformed pairwise auditor JSON response: {s}", .{raw_content[0..@min(raw_content.len, 256)]}),
                    .exit_code = 1,
                };
            }
            break :blk null;
        },
    };
    defer if (pw_opt) |*p| p.deinit();

    var union_missing1 = try collectPairwiseMissing(gpa, pw_opt, active_ids);
    defer union_missing1.deinit(gpa);
    const need_retry = was_cut1 or union_missing1.items.len > 0;
    var still_cut_no_checklist = false;

    if (need_retry) {
        const retry_prompt = try buildMissingRetryPrompt(gpa, request, is_edit, true, src_a, src_b, active_items, union_missing1.items);
        defer gpa.free(retry_prompt);

        if (ctx.completeDetailedForThread(gpa, .{
            .model = audit_model,
            .system = auditor_sys,
            .prompt = retry_prompt,
            .images = imgs_const,
            .reasoning_effort = "low",
            .max_tokens = audit_max_tokens,
            .response_format_json = dstore.pairwise_audit_schema_json,
        }) catch null) |reply2_val| {
            var reply2 = reply2_val;
            defer reply2.deinit(gpa);
            const was_cut2 = reply2.wasTruncated(audit_max_tokens);
            const retry_active = if (union_missing1.items.len > 0) union_missing1.items else active_ids;
            if (aparse.parsePairwiseAuditResponseWithChecklist(gpa, iter_n, iter_b, reply2.content, left_ids, retry_active) catch null) |extra_val| {
                var extra = extra_val;
                defer extra.deinit();
                if (pw_opt) |*base| {
                    const merged = try aparse.mergePairwiseAudits(gpa, base.*, extra, active_ids);
                    base.deinit();
                    pw_opt = merged;
                } else {
                    var empty_base = try aparse.makeIncompletePairwise(gpa, iter_n, iter_b, active_ids, "");
                    defer empty_base.deinit();
                    pw_opt = try aparse.mergePairwiseAudits(gpa, empty_base, extra, active_ids);
                }
            } else if (was_cut2 and active_ids.len == 0) {
                still_cut_no_checklist = true;
            }
        } else if (active_ids.len == 0 and was_cut1) {
            still_cut_no_checklist = true;
        }
    }

    var pw: dstore.OwnedPairwiseAudit = if (pw_opt) |p| blk: {
        pw_opt = null;
        break :blk p;
    } else try aparse.makeIncompletePairwise(gpa, iter_n, iter_b, active_ids, "pairwise audit cut at token limit before judging checklist items");
    defer pw.deinit();

    var final_missing = try collectPairwiseMissing(gpa, pw, active_ids);
    defer final_missing.deinit(gpa);
    const is_incomplete = final_missing.items.len > 0 or still_cut_no_checklist;
    if (is_incomplete) {
        pw.a.accepted = false;
        pw.b.accepted = false;
        if (std.mem.eql(u8, pw.a.recommended_op, "accept")) pw.a.recommended_op = "edit";
        if (std.mem.eql(u8, pw.b.recommended_op, "accept")) pw.b.recommended_op = "edit";
    }
    const edge_bad_a = try edge_check.applyToAuditRecord(pw.arena.allocator(), &pw.a, edge_report_a, left_ids);
    const edge_bad_b = try edge_check.applyToAuditRecord(pw.arena.allocator(), &pw.b, edge_report_b, left_ids);
    if (edge_bad_a and !edge_bad_b and pw.winner_n == iter_n) {
        pw.winner_n = iter_b;
        pw.loser_n = iter_n;
        pw.a.winner = iter_b;
        pw.b.winner = iter_b;
    } else if (edge_bad_b and !edge_bad_a and pw.winner_n == iter_b) {
        pw.winner_n = iter_n;
        pw.loser_n = iter_b;
        pw.a.winner = iter_n;
        pw.b.winner = iter_n;
    }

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

    var stop_triggered = false;
    var rounds_reached = false;
    if (!is_incomplete) {
        if (pw.loser_n > 0) {
            try dstore.updateVersionStatus(gpa, ctx.backend, ctx.session_id, pw.loser_n, "dropped");
        }
        const winner_rec = if (pw.winner_n == iter_n) pw.a else pw.b;
        if (pw.winner_n > 0 and winner_rec.accepted) {
            try dstore.updateVersionStatusWithReason(gpa, ctx.backend, ctx.session_id, pw.winner_n, "kept", "accepted");
        }
        const failed_hash = try dstore.failedIdSetHash(gpa, winner_rec.failed_ids);
        stop_triggered = ctx.tracker.recordAuditHash(pw.winner_n, winner_rec.accepted, failed_hash);
        rounds_reached = ctx.tracker.roundsLimitReached(winner_rec.accepted);
        ctx.tracker.updateStopReason(winner_rec.accepted, stop_triggered);
    }

    const resp_payload: dstore.PairwiseToolResponse = .{
        .v = pw.a.v,
        .n = pw.a.n,
        .accepted = pw.a.accepted,
        .verdicts = pw.a.verdicts,
        .failed_ids = pw.a.failed_ids,
        .unjudged_ids = pw.a.unjudged_ids,
        .summary = pw.a.summary,
        .recommended_op = pw.a.recommended_op,
        .compared_with = iter_b,
        .winner = pw.winner_n,
        .reason = pw.reason,
        .other = pw.b,
    };
    const canonical = try std.json.Stringify.valueAlloc(gpa, resp_payload, .{ .emit_null_optional_fields = false });
    defer gpa.free(canonical);

    const base_out = try plan_helpers.formatAuditResultOutput(
        gpa,
        canonical,
        edit_ref_note,
        stop_triggered,
        rounds_reached,
        ctx.tracker.audit_rounds,
        ctx.tracker.limits.rounds orelse 0,
    );
    if (!is_incomplete) return .{ .output = base_out, .exit_code = 0 };
    defer gpa.free(base_out);

    return .{
        .output = try appendIncompleteNote(gpa, base_out, final_missing.items),
        .exit_code = 0,
    };
}

fn collectPairwiseMissing(
    gpa: Allocator,
    pw_opt: ?dstore.OwnedPairwiseAudit,
    active_ids: []const []const u8,
) Allocator.Error!std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    const pw = pw_opt orelse {
        for (active_ids) |id| try out.append(gpa, id);
        return out;
    };
    const unj_a = pw.a.unjudged_ids orelse &.{};
    const unj_b = pw.b.unjudged_ids orelse &.{};
    for (unj_a) |id| {
        if (!containsId(out.items, id)) try out.append(gpa, id);
    }
    for (unj_b) |id| {
        if (!containsId(out.items, id)) try out.append(gpa, id);
    }
    return out;
}

fn buildMissingRetryPrompt(
    gpa: Allocator,
    request: []const u8,
    is_edit: bool,
    pairwise: bool,
    src_a: []const u8,
    src_b: []const u8,
    active_items: []const dstore.ChecklistItem,
    missing_ids: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "User request:\n{s}\n", .{request});
    if (missing_ids.len > 0) {
        try out.appendSlice(gpa, "\nRETRY — your previous review was cut or incomplete. Keep reasoning very short and judge ONLY these missing checklist items:\n");
        for (active_items) |item| {
            if (containsId(missing_ids, item.id)) {
                try out.print(gpa, "- [{s}] {s}\n", .{ item.id, item.text });
            }
        }
    } else {
        try out.appendSlice(gpa, "\nRETRY — your previous review was cut at the token limit. Keep reasoning very short and return one concise complete JSON audit.\n");
    }
    if (is_edit) {
        try out.appendSlice(gpa, "\nEDIT MODE: Image 1 is the ORIGINAL before the edit.\n");
    }
    if (pairwise) {
        try out.print(gpa, "\nPAIRWISE BLIND COMPARISON: Candidate A = source '{s}', Candidate B = source '{s}'. Evaluate the missing items for both A and B.\n", .{ src_a, src_b });
    }
    return out.toOwnedSlice(gpa);
}

fn appendIncompleteNote(
    gpa: Allocator,
    base_out: []const u8,
    unjudged: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, base_out);
    if (unjudged.len > 0) {
        try out.appendSlice(gpa, "\n\n[INCOMPLETE AUDIT: ");
        for (unjudged, 0..) |id, i| {
            if (i > 0) try out.appendSlice(gpa, ", ");
            try out.appendSlice(gpa, id);
        }
        try out.appendSlice(gpa, if (unjudged.len == 1)
            " was not judged (review cut/incomplete; not accepted and not counted as a refusal for the stop rule).]"
        else
            " were not judged (review cut/incomplete; not accepted and not counted as a refusal for the stop rule).]");
    } else {
        try out.appendSlice(gpa, "\n\n[INCOMPLETE AUDIT: review was cut at the token limit (not accepted and not counted as a refusal for the stop rule).]");
    }
    return out.toOwnedSlice(gpa);
}

fn containsId(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(item, needle)) return true;
    }
    return false;
}
