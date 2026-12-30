//! Plan validation (`set_plan`, `#72.4`) and draft-to-final size promotion (`finish_imagine`, `#72.5`)
//! helpers for `tools_director.zig` (split out to stay well under the 1000-line file budget).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const guides = @import("guides.zig");
const ierr = @import("image_errors.zig");
const vram_retry = @import("vram_retry.zig");

const Allocator = std.mem.Allocator;

/// Outcome of attempting to promote an accepted draft up to the user's chosen final size (`#72.5`).
pub const PromoteOutcome = union(enum) {
    promoted: struct { iter_n: u32, w: u32, h: u32 },
    failed: []u8,
};

/// Executes `set_plan` with tolerant `rounds` parsing (`null`, `"null"`, `"unlimited"`, `"none"`,
/// or `0..50`) and explicit per-field error messages naming the bad field (`#72.4`).
pub fn execSetPlan(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, arguments_json, .{}) catch {
        return .{ .output = try gpa.dupe(u8, "error: set_plan arguments must be a valid JSON object"), .exit_code = 2 };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .output = try gpa.dupe(u8, "error: set_plan arguments must be a JSON object"), .exit_code = 2 };
    }
    const obj = parsed.value.object;

    const req_val = obj.get("request") orelse {
        return .{ .output = try gpa.dupe(u8, "error: set_plan missing required field 'request' (string)"), .exit_code = 2 };
    };
    if (req_val != .string or std.mem.trim(u8, req_val.string, " \t\r\n").len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: set_plan field 'request' must be a non-empty string"), .exit_code = 2 };
    }

    const cl_val = obj.get("checklist") orelse {
        return .{ .output = try gpa.dupe(u8, "error: set_plan missing required field 'checklist' (array of 1..6 items)"), .exit_code = 2 };
    };
    if (cl_val != .array or cl_val.array.items.len == 0 or cl_val.array.items.len > 6) {
        return .{ .output = try gpa.dupe(u8, "error: set_plan field 'checklist' must be an array with 1 to 6 atomic items"), .exit_code = 2 };
    }
    var cl_items: std.ArrayList(dstore.ChecklistItem) = .empty;
    defer cl_items.deinit(a);
    for (cl_val.array.items, 0..) |item, idx| {
        if (item != .object) {
            return .{ .output = try gpa.print("error: set_plan field 'checklist[{d}]' must be an object with 'id' and 'text'", .{idx}), .exit_code = 2 };
        }
        const id_v = item.object.get("id") orelse {
            return .{ .output = try gpa.print("error: set_plan field 'checklist[{d}].id' is required (string)", .{idx}), .exit_code = 2 };
        };
        const txt_v = item.object.get("text") orelse {
            return .{ .output = try gpa.print("error: set_plan field 'checklist[{d}].text' is required (string)", .{idx}), .exit_code = 2 };
        };
        if (id_v != .string or txt_v != .string) {
            return .{ .output = try gpa.print("error: set_plan field 'checklist[{d}]' must have string 'id' and 'text'", .{idx}), .exit_code = 2 };
        }
        try cl_items.append(a, .{ .id = id_v.string, .text = txt_v.string });
    }

    var req_drafts: u32 = ctx.tracker.user_limits.drafts;
    if (obj.get("drafts")) |dv| switch (dv) {
        .null => {},
        .integer => |n| {
            if (n < 1 or n > dstore.max_drafts) {
                return .{ .output = try gpa.print("error: set_plan field 'drafts' must be an integer between 1 and {d}", .{dstore.max_drafts}), .exit_code = 2 };
            }
            req_drafts = @intCast(n);
        },
        else => {
            return .{ .output = try gpa.print("error: set_plan field 'drafts' must be an integer between 1 and {d} (or omitted)", .{dstore.max_drafts}), .exit_code = 2 };
        },
    };

    var req_check: bool = ctx.tracker.user_limits.check;
    if (obj.get("check")) |cv| switch (cv) {
        .null => {},
        .bool => |b| req_check = b,
        else => {
            return .{ .output = try gpa.dupe(u8, "error: set_plan field 'check' must be a boolean (or omitted)"), .exit_code = 2 };
        },
    };

    var req_rounds: ?u32 = ctx.tracker.user_limits.rounds;
    if (obj.get("rounds")) |rv| switch (rv) {
        .null => req_rounds = null,
        .integer => |n| {
            if (n < 0 or n > dstore.max_rounds) {
                return .{ .output = try gpa.print("error: set_plan field 'rounds' must be null or an integer between 0 and {d}", .{dstore.max_rounds}), .exit_code = 2 };
            }
            req_rounds = @intCast(n);
        },
        .string => |s| {
            const tr = std.mem.trim(u8, s, " \t\r\n");
            if (std.ascii.eqlIgnoreCase(tr, "null") or std.ascii.eqlIgnoreCase(tr, "unlimited") or std.ascii.eqlIgnoreCase(tr, "none")) {
                req_rounds = null;
            } else if (std.fmt.parseInt(u32, tr, 10) catch null) |n| {
                if (n > dstore.max_rounds) {
                    return .{ .output = try gpa.print("error: set_plan field 'rounds' must be null, \"unlimited\", or an integer 0..{d}", .{dstore.max_rounds}), .exit_code = 2 };
                }
                req_rounds = n;
            } else {
                return .{ .output = try gpa.print("error: set_plan field 'rounds' has invalid value '{s}' (expected null, \"unlimited\", or integer 0..{d})", .{ tr, dstore.max_rounds }), .exit_code = 2 };
            }
        },
        else => {
            return .{ .output = try gpa.print("error: set_plan field 'rounds' must be null, \"unlimited\", or an integer 0..{d}", .{dstore.max_rounds}), .exit_code = 2 };
        },
    };

    var start_src_buf: [32]u8 = undefined;
    var plan_starting_source: ?[]const u8 = null;
    if (obj.get("starting_source")) |sv| switch (sv) {
        .null => {},
        .string => |s| {
            const tr = std.mem.trim(u8, s, " \t\r\n");
            if (tr.len > 0) plan_starting_source = tr;
        },
        .integer => |n| {
            if (n >= 0) {
                plan_starting_source = std.mem.print(&start_src_buf, "{d}", .{n}) catch null;
            }
        },
        else => {
            return .{ .output = try gpa.dupe(u8, "error: set_plan field 'starting_source' must be a source ID string (e.g. \"1\" or \"0\")"), .exit_code = 2 };
        },
    };
    if (plan_starting_source == null) {
        if (ctx.tracker.prior_kept_source) |kept_n| {
            plan_starting_source = std.mem.print(&start_src_buf, "{d}", .{kept_n}) catch null;
        }
    }
    ctx.tracker.plan_starting_source = if (plan_starting_source) |ss| ctx.tracker.resolveSourceIter(ss) else null;

    const model_req: dstore.PlanLimits = .{
        .drafts = req_drafts,
        .check = req_check,
        .rounds = req_rounds,
    };
    const limits = dstore.PlanLimits.clampToCeiling(model_req, ctx.tracker.user_limits);
    ctx.tracker.limits = limits;

    const user_img = ctx.tracker.imagePrefs();
    const eff_model = if (iprefs.isExplicit(user_img.model)) user_img.model else iprefs.pickAutoModelForPrefs(ctx.caps, user_img);
    var resolved_guide = try guides.resolveGuideForModel(gpa, ctx.io, ctx.guides_dir, ctx.caps, eff_model, false);
    defer resolved_guide.deinit();
    const plan_guide: ?[]const u8 = if (resolved_guide.doc.fallback) "generic" else null;

    const plan_draw = try dstore.resolvePlanDrawParams(gpa, ctx.caps, user_img);

    dstore.savePlan(gpa, ctx.backend, ctx.session_id, .{
        .v = 1,
        .request = req_val.string,
        .checklist = cl_items.items,
        .limits = limits,
        .user_limits = ctx.tracker.user_limits,
        .image = user_img,
        .steps = plan_draw.steps,
        .guidance = plan_draw.guidance,
        .steps_reason = plan_draw.steps_reason,
        .guidance_reason = plan_draw.guidance_reason,
        .guide = plan_guide,
        .starting_source = plan_starting_source,
    }) catch |err| {
        return .{ .output = try gpa.print("error: failed to save plan.json: {t}", .{err}), .exit_code = 1 };
    };
    var rounds_buf: [24]u8 = undefined;
    const rounds_str: []const u8 = if (limits.rounds) |r|
        (std.mem.print(&rounds_buf, "{d}", .{r}) catch "0")
    else
        "unlimited";
    var start_note_buf: [64]u8 = undefined;
    const start_note: []const u8 = if (plan_starting_source) |ss|
        (std.mem.print(&start_note_buf, ", starting_source={s}", .{ss}) catch "")
    else
        "";
    return .{
        .output = try gpa.print("saved plan.json ({d} checklist items, limits: drafts={d}, check={}, rounds={s}{s}{s})", .{
            cl_items.items.len,
            limits.drafts,
            limits.check,
            rounds_str,
            start_note,
            if (plan_guide != null) ", guide=generic (no dedicated prompt guide for this model)" else "",
        }),
        .exit_code = 0,
    };
}

/// Promotes an accepted smaller draft up to `(target_w, target_h)` via low-denoise img2img
/// preserving the winning version's exact prompt, seed, model, LoRAs, and transparency (`#72.5`).
pub fn promoteDraftToTargetSize(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    source_id: []const u8,
    src_bytes: []const u8,
    win_ver_opt: ?dstore.VersionRecord,
    eff_model: ?[]const u8,
    eff_aspect: []const u8,
    target_w: u32,
    target_h: u32,
    eff_reason: []const u8,
    aspect_from: ?[]const u8,
) Allocator.Error!PromoteOutcome {
    const src_uri = try art.encodePngDataUri(gpa, src_bytes);
    defer gpa.free(src_uri);

    const user_img = ctx.tracker.imagePrefs();
    const eff_loras: []const iprefs.LoraRef = user_img.loras orelse &.{};
    const eff_rgba: ?bool = user_img.transparent orelse (if (win_ver_opt) |wv| wv.rgba else null);
    const base_prompt: []const u8 = if (win_ver_opt) |wv|
        (if (wv.prompt.len > 0) wv.prompt else "high-detail photograph preserving the exact scene")
    else
        "high-detail photograph preserving the exact scene";
    const ref_prompt = try iprefs.injectLoraTriggerWords(gpa, base_prompt, ctx.caps, eff_loras);
    defer gpa.free(ref_prompt);

    const win_seed: ?i64 = if (user_img.seed) |sd|
        @intCast(sd)
    else if (win_ver_opt) |wv|
        (if (wv.seed > 0) wv.seed else null)
    else
        null;

    const draw_p = try iprefs.lora_ranges.resolveForDraw(
        gpa,
        ctx.caps,
        eff_loras,
        eff_model,
        null,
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
    try body.print(gpa, ",\"width\":{d},\"height\":{d}", .{ target_w, target_h });
    if (win_seed) |sd| try body.print(gpa, ",\"seed\":{d}", .{sd});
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
    try body.appendSlice(gpa, ",\"denoise\":0.300,\"images\":[");
    try protocol.appendJsonString(gpa, &body, src_uri);
    try body.append(gpa, ']');
    try dc.appendImageStreamFields(gpa, &body, ctx.caps, ctx.session_id, ctx.call_id);
    try body.append(gpa, '}');

    var call_out = try vram_retry.postImageWithVramRetry(
        gpa,
        ctx.backend,
        ctx.caps,
        eff_model,
        true,
        body.items,
        target_w,
        target_h,
        src_bytes,
        false,
    );
    var actual_w = target_w;
    var actual_h = target_h;
    var prom_asked: ?dstore.AskedSize = null;
    var prom_why: ?[]const u8 = if (user_img.megapixels != null or iprefs.isExplicit(user_img.tier)) "user" else null;
    const resp: []u8 = switch (call_out) {
        .ok => |*ok_res| blk: {
            if (ok_res.retried) {
                actual_w = ok_res.actual_w;
                actual_h = ok_res.actual_h;
                prom_asked = .{ .w = ok_res.asked_w, .h = ok_res.asked_h };
                prom_why = "refused";
            }
            break :blk ok_res.resp_json;
        },
        .err => |*e| return .{ .failed = e.message },
    };
    defer gpa.free(resp);

    const out_png = art.extractFirstPngFromResp(gpa, resp) orelse {
        const tr = try ierr.translateImageError(gpa, resp);
        return .{ .failed = tr.message };
    };
    defer gpa.free(out_png);

    const next_n = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
    const parents = [_][]const u8{source_id};
    const out_dims = art.png.readPngDimensions(out_png);
    const out_w: u32 = if (out_dims) |d| (if (d.width > 16) d.width else actual_w) else actual_w;
    const out_h: u32 = if (out_dims) |d| (if (d.height > 16) d.height else actual_h) else actual_h;

    var ver_loras: std.ArrayList(iprefs.VersionLora) = .empty;
    defer ver_loras.deinit(gpa);
    for (eff_loras) |lr| {
        const title: []const u8 = if (ctx.caps.findAnyLora(lr.id)) |li| li.title else lr.id;
        try ver_loras.append(gpa, .{ .id = lr.id, .title = title, .strength = lr.effectiveStrength(ctx.caps) });
    }
    var trig_arena = std.heap.ArenaAllocator.init(gpa);
    defer trig_arena.deinit();
    const ver_triggers = try iprefs.collectActiveTriggers(trig_arena.allocator(), ctx.caps, eff_loras);

    const parent_num = ctx.tracker.resolveSourceIter(source_id);
    const prom_depth = ctx.tracker.nextEditDepth(parent_num);
    const ref_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = next_n,
        .op = "refine",
        .parents = &parents,
        .prompt = ref_prompt,
        .model = eff_model orelse (ctx.caps.default_image_model orelse "unknown"),
        .aspect = eff_aspect,
        .aspect_from = aspect_from,
        .tier = "full",
        .w = out_w,
        .h = out_h,
        .asked = prom_asked,
        .size_why = prom_why,
        .seed = win_seed orelse 0,
        .steps = draw_p.steps,
        .guidance = draw_p.guidance,
        .steps_reason = draw_p.steps_reason,
        .guidance_reason = draw_p.guidance_reason,
        .rgba = eff_rgba,
        .loras = ver_loras.items,
        .triggers = ver_triggers,
        .depth = prom_depth,
        .status = "final",
        .stop_reason = eff_reason,
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(ref_meta);

    const saved_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_n, out_png, ref_meta) catch |err| {
        return .{ .failed = try gpa.print("failed to save promoted iteration: {t}", .{err}) };
    };
    try ctx.tracker.recordFull(gpa, .{
        .n = saved_n,
        .prompt = ref_prompt,
        .seed = if (win_seed) |sd| (if (sd >= 0) @intCast(sd) else 0) else 0,
        .width = out_w,
        .height = out_h,
        .parent_iter = parent_num,
        .depth = prom_depth,
        .aspect = eff_aspect,
        .is_final = true,
    });
    ctx.backend.putArtifact(gpa, ctx.session_id, "final.png", out_png) catch |err| {
        return .{ .failed = try gpa.print("failed to save final.png: {t}", .{err}) };
    };
    return .{ .promoted = .{ .iter_n = saved_n, .w = out_w, .h = out_h } };
}

/// Fitted source PNG outcome when a region edit's source dimensions are not multiples of 16 (`#74.2`).
pub const FittedSource = struct {
    width: u32,
    height: u32,
    data_uri: []u8,
    png_bytes: []u8,
    saved_iter: ?u32 = null,
    parent_label: ?[]u8 = null,
};

/// Resizes a non-multiple-of-16 PNG to the nearest multiple of 16, saves it as a fitted iteration,
/// and returns its encoded PNG data URI (`#74.2`). Returns `null` if decoding/encoding fails.
pub fn fitSourceToMultiple16(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    raw_png: []const u8,
    orig_source: []const u8,
    parent_iter: ?u32,
    eff_model: ?[]const u8,
    eff_aspect: ?[]const u8,
) Allocator.Error!?FittedSource {
    var dec = art.png.decodePngRgb(gpa, raw_png) catch |err| {
        std.log.scoped(.imagine).debug("fitSourceToMultiple16 decode skipped: {t}", .{err});
        return null;
    };
    defer dec.deinit(gpa);
    var fit = art.png.resizeToMultiple16(gpa, dec) catch |err| {
        std.log.scoped(.imagine).debug("fitSourceToMultiple16 resize skipped: {t}", .{err});
        return null;
    };
    defer fit.deinit(gpa);
    const fit_png = art.png.encodePngRgb(gpa, fit) catch |err| {
        std.log.scoped(.imagine).debug("fitSourceToMultiple16 encode skipped: {t}", .{err});
        return null;
    };
    errdefer gpa.free(fit_png);

    const fit_iter = try art.nextArtifactIndex(gpa, ctx.backend, ctx.session_id, "iters");
    const fit_parents = [_][]const u8{orig_source};
    const fit_depth = ctx.tracker.parentCumulativeDepth(parent_iter);
    const fit_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = fit_iter,
        .op = "fit",
        .parents = &fit_parents,
        .prompt = "fitted to multiple of 16 for local region edit",
        .model = eff_model orelse (ctx.caps.default_image_model orelse "fit"),
        .aspect = eff_aspect,
        .tier = "draft",
        .w = fit.width,
        .h = fit.height,
        .depth = fit_depth,
        .status = "candidate",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(fit_meta);

    var saved_n_opt: ?u32 = null;
    var parent_lbl: ?[]u8 = null;
    errdefer if (parent_lbl) |p| gpa.free(p);
    if (art.saveIteration(gpa, ctx.backend, ctx.session_id, fit_iter, fit_png, fit_meta)) |saved_n| {
        try ctx.tracker.recordFull(gpa, .{
            .n = saved_n,
            .prompt = "fit",
            .seed = 0,
            .width = fit.width,
            .height = fit.height,
            .parent_iter = parent_iter,
            .depth = fit_depth,
            .aspect = eff_aspect,
            .exempt_from_depth = true,
        });
        saved_n_opt = saved_n;
        parent_lbl = try gpa.print("{d}", .{saved_n});
    } else |err| {
        std.log.scoped(.imagine).debug("fitSourceToMultiple16 save skipped: {t}", .{err});
    }

    const uri = try art.encodePngDataUri(gpa, fit_png);
    return .{
        .width = fit.width,
        .height = fit.height,
        .data_uri = uri,
        .png_bytes = fit_png,
        .saved_iter = saved_n_opt,
        .parent_label = parent_lbl,
    };
}

/// Executes `compare_images`: renders a side-by-side comparison PNG of two source artifacts.
pub fn execCompareImages(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        sources: [2][]const u8,
        note: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: compare_images expects {\"sources\":[\"A\",\"B\"]}"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const srcs = parsed.value.sources;

    const ra = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, srcs[0]) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source A '{s}': {t}", .{ srcs[0], err }), .exit_code = 2 };
    };
    defer gpa.free(ra);
    const rb = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, srcs[1]) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source B '{s}': {t}", .{ srcs[1], err }), .exit_code = 2 };
    };
    defer gpa.free(rb);

    var da = art.png.decodePngRgb(gpa, ra) catch |err| {
        return .{ .output = try gpa.print("error: PNG decode failed for A '{s}': {t}", .{ srcs[0], err }), .exit_code = 2 };
    };
    defer da.deinit(gpa);
    var db = art.png.decodePngRgb(gpa, rb) catch |err| {
        return .{ .output = try gpa.print("error: PNG decode failed for B '{s}': {t}", .{ srcs[1], err }), .exit_code = 2 };
    };
    defer db.deinit(gpa);

    var side = art.png.composeSideBySide(gpa, da, db, 768) catch |err| {
        return .{ .output = try gpa.print("error: compare compose failed: {t}", .{err}), .exit_code = 1 };
    };
    defer side.deinit(gpa);

    const out_png = art.png.encodePngRgb(gpa, side) catch |err| {
        return .{ .output = try gpa.print("error: PNG encode failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const cmp_rel = art.saveDerived(gpa, ctx.backend, ctx.session_id, "compare", out_png) catch null;
    defer if (cmp_rel) |p| gpa.free(p);

    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try art.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("side-by-side comparison attached: A (left) = '{s}', B (right) = '{s}' ({d}x{d})", .{
            srcs[0], srcs[1], side.width, side.height,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

/// Executes `inspect_region`: crops and enlarges a `[y0, x0, y1, x1]` region on CPU with anti-re-zoom (`IoU > 0.6`).
pub fn execInspectRegion(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    const Args = struct {
        source: []const u8,
        bbox: [4]u32,
        question: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: inspect_region expects {\"source\":\"...\",\"bbox\":[y0,x0,y1,x1]}"), .exit_code = 2 };
    };
    defer parsed.deinit();
    const args = parsed.value;
    if (args.bbox[0] >= args.bbox[2] or args.bbox[1] >= args.bbox[3] or args.bbox[2] > 1000 or args.bbox[3] > 1000) {
        return .{ .output = try gpa.dupe(u8, "error: bbox must be [y0,x0,y1,x1] within 0..1000 with y0<y1 and x0<x1"), .exit_code = 2 };
    }

    for (ctx.inspected.items) |prev| {
        if (std.mem.eql(u8, prev.source, args.source) and art.bboxIoU(prev.bbox, args.bbox) > 0.6) {
            return .{
                .output = try gpa.print("refused: you already zoomed this region of source '{s}' (IoU > 0.6); re-inspecting yields nothing new.", .{args.source}),
                .exit_code = 0,
            };
        }
    }

    const raw = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, args.source) catch |err| {
        return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer gpa.free(raw);

    var decoded = art.png.decodePngRgb(gpa, raw) catch |err| {
        return .{ .output = try gpa.print("error: PNG decode failed for '{s}': {t}", .{ args.source, err }), .exit_code = 2 };
    };
    defer decoded.deinit(gpa);

    var zoomed = art.png.cropAndZoom(gpa, decoded, args.bbox, 384, 768) catch |err| {
        return .{ .output = try gpa.print("error: crop failed: {t}", .{err}), .exit_code = 1 };
    };
    defer zoomed.deinit(gpa);

    const out_png = art.png.encodePngRgb(gpa, zoomed) catch |err| {
        return .{ .output = try gpa.print("error: PNG encode failed: {t}", .{err}), .exit_code = 1 };
    };
    defer gpa.free(out_png);

    const crop_rel = art.saveDerived(gpa, ctx.backend, ctx.session_id, "inspect", out_png) catch null;
    defer if (crop_rel) |p| gpa.free(p);

    try ctx.inspected.append(gpa, .{
        .source = try gpa.dupe(u8, args.source),
        .bbox = args.bbox,
    });

    const imgs = try gpa.alloc([]u8, 1);
    errdefer gpa.free(imgs);
    imgs[0] = try art.encodePngDataUri(gpa, out_png);
    return .{
        .output = try gpa.print("zoomed crop of source '{s}' bbox [{d},{d},{d},{d}] ({d}x{d}) attached", .{
            args.source, args.bbox[0], args.bbox[1], args.bbox[2], args.bbox[3], zoomed.width, zoomed.height,
        }),
        .images = imgs,
        .exit_code = 0,
    };
}

/// Loaded reference image for an edit-mode `audit_image` comparison (`#115`, `#128`).
pub const AuditEditRef = struct {
    /// PNG data URI of the comparison image, or `null` if neither anchor nor parent could be read.
    data_uri: ?[]u8 = null,
    /// Raw PNG bytes of the reference image for pure-pixel edge comparison (`#128`).
    raw_bytes: ?[]u8 = null,
    /// Optional diagnostic note when the request anchor could not be read and we fell back to the parent.
    fallback_note: ?[]u8 = null,

    /// Releases owned allocations.
    pub fn deinit(self: *AuditEditRef, gpa: Allocator) void {
        if (self.data_uri) |u| gpa.free(u);
        if (self.raw_bytes) |b| gpa.free(b);
        if (self.fallback_note) |n| gpa.free(n);
    }
};

/// Resolves and reads Image 1 for `audit_image` in `mode: "edit"` (`#115`):
/// 1. Uses the current request's starting source via `DirectorTracker.requestAnchorForIter`
///    (same `inspectRequestEditChain` function used by `#113`).
/// 2. If that source cannot be read, falls back to the version's recorded parent and returns
///    a clear `fallback_note` for the audit result.
pub fn loadAuditEditReference(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    source: []const u8,
    max_side: u32,
) Allocator.Error!AuditEditRef {
    const target_iter = ctx.tracker.resolveSourceIter(source);
    const anchor_iter: u32 = if (target_iter) |tn| ctx.tracker.requestAnchorForIter(tn) else 0;
    var anchor_buf: [32]u8 = undefined;
    const anchor_label = std.mem.print(&anchor_buf, "{d}", .{anchor_iter}) catch "0";

    if (art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, anchor_label) catch null) |raw| {
        errdefer gpa.free(raw);
        const uri = try art.encodePngDataUriCapped(gpa, raw, max_side);
        return .{ .data_uri = uri, .raw_bytes = raw };
    }

    // Fallback: read the direct recorded parent of `target_iter` (from version record or tracker).
    var owned_ver: ?dstore.OwnedVersion = null;
    defer if (owned_ver) |*ov| ov.deinit();
    var parent_buf: [32]u8 = undefined;
    var parent_label: ?[]const u8 = null;

    if (target_iter) |tn| {
        if (tn > 0) {
            owned_ver = dstore.loadVersionRecord(gpa, ctx.backend, ctx.session_id, tn) catch null;
            if (owned_ver) |ov| {
                if (ov.record.parents.len > 0 and ov.record.parents[0].len > 0) {
                    parent_label = ov.record.parents[0];
                }
            }
            if (parent_label == null) {
                if (ctx.tracker.parentSourceForIter(tn)) |pid| {
                    parent_label = std.mem.print(&parent_buf, "{d}", .{pid}) catch null;
                }
            }
        }
    }

    if (parent_label) |pl| {
        if (!std.mem.eql(u8, pl, anchor_label)) {
            if (art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, pl) catch null) |raw_p| {
                errdefer gpa.free(raw_p);
                const uri_p = try art.encodePngDataUriCapped(gpa, raw_p, max_side);
                errdefer gpa.free(uri_p);
                const note_p = try gpa.print(
                    "[NOTE: request starting source '{s}' could not be read; compared against recorded parent '{s}' instead.]",
                    .{ anchor_label, pl },
                );
                return .{
                    .data_uri = uri_p,
                    .raw_bytes = raw_p,
                    .fallback_note = note_p,
                };
            }
        }
    }

    return .{
        .fallback_note = try gpa.print(
            "[NOTE: request starting source '{s}' could not be read; audited candidate without reference image.]",
            .{anchor_label},
        ),
    };
}

/// Appends optional fallback / stop-rule / round-limit notes onto an `audit_image` JSON output (`#115`).
pub fn formatAuditResultOutput(
    gpa: Allocator,
    canonical: []const u8,
    fallback_note: ?[]const u8,
    stop_triggered: bool,
    rounds_reached: bool,
    audit_rounds: u32,
    rounds_limit: u32,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, canonical);
    if (fallback_note) |note| {
        try out.print(gpa, "\n\n{s}", .{note});
    }
    if (stop_triggered) {
        try out.appendSlice(gpa, "\n\n[STOP RULE TRIGGERED (stop_reason=no_progress): 2 consecutive rejects on the same failed checklist IDs — call finish_imagine with your best iteration or ask the user.]");
    } else if (rounds_reached) {
        try out.print(gpa, "\n\n[ROUND LIMIT REACHED (stop_reason=round_limit, {d}/{d}) — call finish_imagine with your best iteration or ask the user.]", .{ audit_rounds, rounds_limit });
    }
    return out.toOwnedSlice(gpa);
}
