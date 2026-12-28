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

const Allocator = std.mem.Allocator;

/// Dispatches `set_plan`, `leave_defect`, `audit_image`, `refine_image`, `search_reference`, and `finish_imagine`.
pub fn execute(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    if (std.mem.eql(u8, name, "set_plan")) {
        return execSetPlan(gpa, ctx, arguments_json);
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

fn execSetPlan(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        request: []const u8,
        checklist: []const dstore.ChecklistItem,
        drafts: ?u32 = null,
        check: ?bool = null,
        rounds: ?u32 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for set_plan"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;
    if (args.checklist.len == 0 or args.checklist.len > 6) {
        return .{ .output = try gpa.dupe(u8, "error: checklist must have 1 to 6 atomic items"), .exit_code = 2 };
    }

    const limits = (dstore.PlanLimits{
        .drafts = args.drafts orelse ctx.tracker.limits.drafts,
        .check = args.check orelse ctx.tracker.limits.check,
        .rounds = args.rounds orelse ctx.tracker.limits.rounds,
    }).normalized();
    ctx.tracker.limits = limits;

    dstore.savePlan(gpa, ctx.backend, ctx.session_id, .{
        .v = 1,
        .request = args.request,
        .checklist = args.checklist,
        .limits = limits,
    }) catch |err| {
        return .{ .output = try gpa.print("error: failed to save plan.json: {t}", .{err}), .exit_code = 1 };
    };
    return .{
        .output = try gpa.print("saved plan.json ({d} checklist items, limits: drafts={d}, check={}, rounds={d})", .{
            args.checklist.len, limits.drafts, limits.check, limits.rounds,
        }),
        .exit_code = 0,
    };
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

    const auditor_sys =
        \\You are an independent, skeptical image auditor. You never see the art director's reasoning.
        \\Return ONLY valid JSON matching the required schema:
        \\- `verdicts`: one entry per active checklist ID (`id`, `pass`, concise `note`, optional `bbox` [y0,x0,y1,x1] on 0..1000 grid pointing to the defect or null).
        \\- `accepted`: true only if every active checklist item passes without major quality/drift defects.
        \\- `recommended_op`: one of "accept" | "regenerate" | "edit" | "region" | "fork_ancestor".
    ;

    const imgs_const: []const []const u8 = @ptrCast(imgs.items);
    const content = ctx.backend.complete(gpa, .{
        .system = auditor_sys,
        .prompt = brief.items,
        .images = imgs_const,
        .reasoning_effort = "low",
        .max_tokens = 1024,
        .response_format_json = dstore.auditor_response_format_json,
    }) catch |err| {
        return .{ .output = try gpa.print("error: blind auditor call failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(content);

    const iter_n = std.fmt.parseInt(u32, args.source, 10) catch 0;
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
            try dstore.updateVersionStatus(gpa, ctx.backend, ctx.session_id, iter_n, "kept");
        }
    }

    const failed_hash = try dstore.failedIdSetHash(gpa, owned_audit.record.failed_ids);
    const stop_triggered = ctx.tracker.recordAuditHash(iter_n, owned_audit.record.accepted, failed_hash);
    const rounds_reached = ctx.tracker.limits.rounds > 0 and ctx.tracker.audit_rounds >= ctx.tracker.limits.rounds and !owned_audit.record.accepted;

    const canonical = try std.json.Stringify.valueAlloc(gpa, owned_audit.record, .{ .emit_null_optional_fields = false });
    defer gpa.free(canonical);

    if (stop_triggered) {
        return .{
            .output = try gpa.print("{s}\n\n[STOP RULE TRIGGERED: 2 consecutive rejects on the same failed checklist IDs — call finish_imagine with your best iteration or ask the user.]", .{canonical}),
            .exit_code = 0,
        };
    }
    if (rounds_reached) {
        return .{
            .output = try gpa.print("{s}\n\n[ROUND LIMIT REACHED ({d}/{d}) — call finish_imagine with your best iteration or ask the user.]", .{ canonical, ctx.tracker.audit_rounds, ctx.tracker.limits.rounds }),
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
    const raw_desc = ctx.backend.complete(gpa, .{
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
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try protocol.appendJsonString(gpa, &body, if (desc.len > 0) desc else "high-detail photograph preserving all existing details");
    if (args.model) |m| {
        try body.appendSlice(gpa, ",\"model\":");
        try protocol.appendJsonString(gpa, &body, m);
    }
    if (args.width) |w| try body.print(gpa, ",\"width\":{d}", .{w});
    if (args.height) |h| try body.print(gpa, ",\"height\":{d}", .{h});
    try body.print(gpa, ",\"denoise\":{d:.3},\"images\":[", .{denoise});
    try protocol.appendJsonString(gpa, &body, src_uri);
    try body.appendSlice(gpa, "]}");

    const resp = ctx.backend.postImage(gpa, true, body.items) catch |err| {
        return .{ .output = try gpa.print("error: refine image pass failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(resp);

    const out_png = art.extractFirstPngFromResp(gpa, resp) orelse {
        return .{ .output = try gpa.dupe(u8, "error: invalid image response from refine pass"), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const next_n = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
    const parents = [_][]const u8{args.source};
    const parent_num = std.fmt.parseInt(u32, args.source, 10) catch null;
    const ref_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = next_n,
        .op = "refine",
        .parents = &parents,
        .prompt = desc,
        .model = args.model orelse "qwen-image-2.1-turbo",
        .w = args.width orelse 1024,
        .h = args.height orelse 1024,
        .seed = 0,
        .depth = ctx.tracker.nextEditDepth(parent_num),
        .status = "final",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(ref_meta);
    const iter_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_n, out_png, ref_meta) catch |err| {
        return .{ .output = try gpa.print("error: failed to save refined iteration: {t}", .{err}), .exit_code = 1 };
    };
    try ctx.tracker.record(gpa, iter_n, desc, 0, args.width orelse 1024, args.height orelse 1024, parent_num);
    ctx.backend.putArtifact(gpa, ctx.session_id, "final.png", out_png) catch |err| {
        std.log.scoped(.imagine).debug("non-fatal final.png upload failed: {t}", .{err});
    };

    const out_imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(out_imgs);
    out_imgs[0] = try art.encodePngDataUri(gpa, out_png);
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
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for finish_imagine"), .exit_code = 2 };
    };
    defer parsed.deinit();

    const bytes = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, parsed.value.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read winning source '{s}': {t}", .{ parsed.value.source, err }), .exit_code = 2 };
    };
    defer gpa.free(bytes);

    ctx.backend.putArtifact(gpa, ctx.session_id, "final.png", bytes) catch |err| {
        return .{ .output = try gpa.print("error: failed to save final.png: {t}", .{err}), .exit_code = 1 };
    };
    if (std.fmt.parseInt(u32, parsed.value.source, 10) catch null) |win_n| {
        try dstore.updateVersionStatus(gpa, ctx.backend, ctx.session_id, win_n, "final");
    }

    return .{
        .output = try gpa.print("finished: saved source '{s}' -> final.png\nsummary: {s}", .{
            parsed.value.source, parsed.value.summary,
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

test "tools_director audit_image uses VQAScore + ephemeral complete and finish_imagine writes final.png" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 120);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-dir", "iters/iter_01.png", png_bytes);

    var caps: dc.CapabilitiesInfo = .{ .vision = true, .vision_vqa_score = true, .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-dir", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var r_aud = try execute(gpa, &ctx, "audit_image",
        \\{"source":"1","request":"a red mug","checklist":["red mug visible"]}
    );
    defer r_aud.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_aud.exit_code);
    try std.testing.expect(std.mem.find(u8, r_aud.output, "accepted") != null);

    var r_fin = try execute(gpa, &ctx, "finish_imagine",
        \\{"source":"1","summary":"clean red mug"}
    );
    defer r_fin.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fin.exit_code);
    const final_bytes = try mock.backend().getArtifact(gpa, "s-dir", "final.png");
    defer gpa.free(final_bytes);
    try std.testing.expectEqualSlices(u8, png_bytes, final_bytes);
}
