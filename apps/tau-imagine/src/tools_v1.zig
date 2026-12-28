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
const pwriter = @import("prompt_writer.zig");

const Allocator = std.mem.Allocator;

/// Maximum linear edit depth before enforcing an anti-drift ancestor fork.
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
    aspect_buf: [16]u8 = @splat(0),
    aspect_len: u8 = 0,

    /// Returns the stored aspect ratio label (e.g. `"16:9"`), or `null` if unknown.
    pub fn aspectSlice(self: *const IterRecord) ?[]const u8 {
        if (self.aspect_len == 0) return null;
        return self.aspect_buf[0..self.aspect_len];
    }
};

/// In-memory session guardrails for an Art-Director run (rebuilt from disk every turn, `#54`).
pub const DirectorTracker = struct {
    iters: std.ArrayList(IterRecord) = .empty,
    stale_reject_streak: u32 = 0,
    last_issue_hash: u64 = 0,
    audit_rounds: u32 = 0,
    limits: dstore.PlanLimits = .{},
    /// Hard ceiling chosen by the user (`#57.4`); model may choose less, never more.
    user_limits: dstore.PlanLimits = .{},
    /// User-chosen image orders (`#60`) persisted in `plan.json`.
    image_prefs_owned: ?iprefs.OwnedImagePrefs = null,

    /// Releases tracked iteration records and image preferences.
    pub fn deinit(self: *DirectorTracker, gpa: Allocator) void {
        self.iters.deinit(gpa);
        if (self.image_prefs_owned) |*p| p.deinit();
    }

    /// Resets tracked state while keeping capacity for cross-turn rebuild.
    pub fn reset(self: *DirectorTracker) void {
        self.iters.clearRetainingCapacity();
        self.stale_reject_streak = 0;
        self.last_issue_hash = 0;
        self.audit_rounds = 0;
        self.limits = .{};
        self.user_limits = .{};
        if (self.image_prefs_owned) |*p| {
            p.deinit();
            self.image_prefs_owned = null;
        }
    }

    /// Returns the active user `ImagePrefs` (all-null/auto when unset).
    pub fn imagePrefs(self: *const DirectorTracker) iprefs.ImagePrefs {
        if (self.image_prefs_owned) |p| return p.prefs;
        return .{};
    }

    /// Replaces the stored user `ImagePrefs` with an owned deep copy.
    pub fn setImagePrefs(self: *DirectorTracker, gpa: Allocator, next: iprefs.ImagePrefs) Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const cloned = try iprefs.clonePrefs(arena.allocator(), next);
        if (self.image_prefs_owned) |*old| old.deinit();
        self.image_prefs_owned = .{ .arena = arena, .prefs = cloned };
    }

    /// Looks up the recorded aspect ratio of iteration `n`, if present.
    pub fn aspectForIter(self: *const DirectorTracker, n: u32) ?[]const u8 {
        for (self.iters.items) |*it| {
            if (it.n == n) return it.aspectSlice();
        }
        return null;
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

    /// True if chaining another edit onto `parent_iter` would violate `max_edit_depth` (`<= 2`).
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
        try self.recordWithDepth(gpa, n, prompt, seed, width, height, parent_iter, depth);
    }

    /// Records an iteration with an explicit restored `depth` (used when rebuilding from disk).
    pub fn recordWithDepth(
        self: *DirectorTracker,
        gpa: Allocator,
        n: u32,
        prompt: []const u8,
        seed: u64,
        width: u32,
        height: u32,
        parent_iter: ?u32,
        depth: u32,
    ) Allocator.Error!void {
        try self.recordWithMeta(gpa, n, prompt, seed, width, height, parent_iter, depth, null);
    }

    /// Records an iteration with explicit `depth` and optional `aspect` label (`#60`).
    pub fn recordWithMeta(
        self: *DirectorTracker,
        gpa: Allocator,
        n: u32,
        prompt: []const u8,
        seed: u64,
        width: u32,
        height: u32,
        parent_iter: ?u32,
        depth: u32,
        aspect_opt: ?[]const u8,
    ) Allocator.Error!void {
        var rec: IterRecord = .{
            .n = n,
            .prompt_hash = signatureHash(prompt, seed, width, height),
            .seed = seed,
            .width = width,
            .height = height,
            .parent_source = parent_iter,
            .edit_depth = depth,
        };
        if (aspect_opt) |asp| {
            const len = @min(asp.len, rec.aspect_buf.len);
            @memcpy(rec.aspect_buf[0..len], asp[0..len]);
            rec.aspect_len = @intCast(len);
        }
        try self.iters.append(gpa, rec);
    }

    /// Records an audit outcome using a canonical hash of the failed checklist ID set (`#54`),
    /// returning `true` when the stop rule triggers (2 consecutive rejects on the same failed ID set).
    pub fn recordAuditHash(self: *DirectorTracker, iter_n: u32, accepted: bool, failed_set_hash: u64) bool {
        self.audit_rounds += 1;
        for (self.iters.items) |*it| {
            if (it.n == iter_n) it.accepted = accepted;
        }
        if (accepted) {
            self.stale_reject_streak = 0;
            self.last_issue_hash = 0;
            return false;
        }
        if (failed_set_hash != 0 and failed_set_hash == self.last_issue_hash) {
            self.stale_reject_streak += 1;
        } else {
            self.last_issue_hash = failed_set_hash;
            self.stale_reject_streak = 1;
        }
        return self.stale_reject_streak >= 2;
    }

    /// Convenience wrapper hashing raw text (kept for legacy tests).
    pub fn recordAudit(self: *DirectorTracker, iter_n: u32, accepted: bool, issues_text: []const u8) bool {
        const h = if (issues_text.len > 0) std.hash.Wyhash.hash(0, issues_text) else 0;
        return self.recordAuditHash(iter_n, accepted, h);
    }
};

/// One previously inspected `(source, bbox)` recorded for anti-re-zoom (`IoU > 0.6`).
pub const InspectRecord = struct {
    source: []u8,
    bbox: [4]u32,

    /// Releases owned source string.
    pub fn deinit(self: *InspectRecord, gpa: Allocator) void {
        gpa.free(self.source);
    }
};

/// Shared per-session execution context for all `tau-imagine` `client_tools`.
pub const ToolContext = struct {
    io: std.Io,
    session_id: []const u8,
    taste_dir: []const u8,
    guides_dir: ?[]const u8 = null,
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
        return execInspectRegion(gpa, ctx, arguments_json);
    }
    if (std.mem.eql(u8, name, "compare_images")) {
        return execCompareImages(gpa, ctx, arguments_json);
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
        width: ?u32 = null,
        height: ?u32 = null,
        seed: ?u64 = null,
        n: ?u32 = null,
        steps: ?u32 = null,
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

    var primary_parent_iter: ?u32 = null;
    if (is_edit) {
        if (args.sources) |srcs| {
            if (srcs.len > 0) {
                primary_parent_iter = std.fmt.parseInt(u32, srcs[0], 10) catch null;
                if (ctx.tracker.exceedsEditDepth(primary_parent_iter)) {
                    return .{
                        .output = try gpa.print("error: anti-drift guard blocked chaining onto source '{s}' (edit depth > {d}). Fork back from source \"0\" or an earlier clean iteration with consolidated instructions.", .{
                            srcs[0], max_edit_depth,
                        }),
                        .exit_code = 2,
                    };
                }
            }
        }
    }

    // Apply user `image` orders as hard overrides over model arguments (`#60`).
    const user_img = ctx.tracker.imagePrefs();
    var user_notes: std.ArrayList(u8) = .empty;
    defer user_notes.deinit(gpa);

    const eff_loras: []const iprefs.LoraRef = if (user_img.loras) |ul| ul else (args.loras orelse &.{});
    const eff_rgba: ?bool = if (user_img.transparent) |ut| ut else args.rgba;
    const eff_seed: ?u64 = if (user_img.seed) |us| us else args.seed;
    const eff_accel: ?[]const u8 = if (iprefs.isExplicit(user_img.quality)) user_img.quality else args.acceleration;

    const eff_model: ?[]const u8 = if (iprefs.isExplicit(user_img.model)) blk: {
        if (args.model) |am| {
            if (!std.ascii.eqlIgnoreCase(am, user_img.model.?)) {
                try user_notes.print(gpa, " (model {s} chosen by the user)", .{user_img.model.?});
            }
        }
        break :blk user_img.model;
    } else if (eff_loras.len > 0 or (eff_rgba orelse false)) blk: {
        const tmp_p: iprefs.ImagePrefs = .{ .model = "auto", .transparent = eff_rgba, .loras = eff_loras };
        break :blk iprefs.pickAutoModelForPrefs(ctx.caps, tmp_p) orelse args.model;
    } else args.model;

    // Validate model-proposed LoRAs / transparent compatibility before spending GPU time.
    if (eff_loras.len > 0 or (eff_rgba orelse false)) {
        if (try iprefs.validateImagePrefs(gpa, ctx.caps, .{
            .model = eff_model,
            .transparent = eff_rgba,
            .loras = eff_loras,
        })) |err_msg| {
            defer gpa.free(err_msg);
            return .{ .output = try gpa.print("error: {s}", .{err_msg}), .exit_code = 2 };
        }
    }

    // Resolve aspect & tier ("draft small, finish large"; edits inherit parent ratio unless specified).
    const is_draft_call = (args.n orelse 1) > 1 or
        (if (eff_accel) |a| std.ascii.eqlIgnoreCase(a, "draft") else false);
    const eff_tier: []const u8 = if (iprefs.isExplicit(user_img.tier))
        user_img.tier.?
    else if (iprefs.isExplicit(args.tier))
        args.tier.?
    else if (is_draft_call)
        "draft"
    else
        "full";

    const parent_aspect: ?[]const u8 = if (is_edit) blk: {
        if (primary_parent_iter) |pid| break :blk ctx.tracker.aspectForIter(pid);
        break :blk null;
    } else null;

    var eff_aspect: ?[]const u8 = null;
    if (iprefs.isExplicit(user_img.aspect)) {
        eff_aspect = user_img.aspect.?;
        if (args.aspect) |aa| {
            if (!std.mem.eql(u8, aa, eff_aspect.?)) {
                try user_notes.print(gpa, " (format {s} chosen by the user)", .{eff_aspect.?});
            }
        } else if (args.width != null or args.height != null) {
            try user_notes.print(gpa, " (format {s} chosen by the user)", .{eff_aspect.?});
        }
    } else if (iprefs.isExplicit(args.aspect)) {
        eff_aspect = args.aspect.?;
    } else if (parent_aspect) |pa| {
        eff_aspect = pa;
    } else if (args.width == null and args.height == null) {
        eff_aspect = "1:1";
    }

    var req_w: u32 = args.width orelse 1024;
    var req_h: u32 = args.height orelse 1024;
    var preset_steps: ?u32 = null;
    if (eff_aspect) |asp| {
        if (iprefs.resolveSize(ctx.caps, eff_model, asp, eff_tier)) |sz| {
            req_w = sz.width;
            req_h = sz.height;
            preset_steps = sz.steps;
        }
    }
    const eff_steps: ?u32 = args.steps orelse preset_steps;

    var ref_uris: std.ArrayList([]u8) = .empty;
    defer {
        for (ref_uris.items) |u| gpa.free(u);
        ref_uris.deinit(gpa);
    }
    if (is_edit) {
        const srcs = args.sources orelse {
            return .{ .output = try gpa.dupe(u8, "error: edit_image requires at least one entry in 'sources'"), .exit_code = 2 };
        };
        if (srcs.len == 0) {
            return .{ .output = try gpa.dupe(u8, "error: edit_image requires non-empty 'sources'"), .exit_code = 2 };
        }
        for (srcs) |s| {
            const raw = art.readSourceBytes(gpa, ctx.io, ctx.backend, ctx.session_id, s) catch |err| {
                return .{ .output = try gpa.print("error: cannot read source '{s}': {t}", .{ s, err }), .exit_code = 2 };
            };
            defer gpa.free(raw);
            try ref_uris.append(gpa, try art.encodePngDataUri(gpa, raw));
        }
    }

    // Prompt writer (`#61`): runs ONLY when `brief` is given without explicit `prompt`.
    // When `prompt` is given directly, the writer is skipped completely.
    var written_opt: ?pwriter.WrittenPrompt = null;
    defer if (written_opt) |*w| w.deinit(gpa);
    var used_brief: ?[]const u8 = null;
    var used_guide: ?dstore.GuideRef = null;
    var active_text: []const u8 = base_prompt;

    if (args.prompt == null and args.brief != null) {
        used_brief = base_prompt;
        var plan_opt = try dstore.loadPlan(gpa, ctx.backend, ctx.session_id);
        defer if (plan_opt) |*p| p.deinit();
        const edit_imgs_const: []const []const u8 = @ptrCast(ref_uris.items);
        written_opt = try pwriter.writePrompt(gpa, ctx.io, ctx.backend, ctx.caps, ctx.guides_dir, &ctx.prompt_cache, .{
            .brief = base_prompt,
            .model_id = eff_model,
            .aspect_hint = eff_aspect,
            .is_edit = is_edit,
            .transparent = eff_rgba orelse false,
            .loras = eff_loras,
            .checklist = if (plan_opt) |p| p.record.checklist else &.{},
            .edit_images = if (is_edit) edit_imgs_const else &.{},
        });
        active_text = written_opt.?.prompt;
        used_guide = .{ .id = written_opt.?.guide_id, .version = written_opt.?.guide_version };
        // User aspect always wins; writer's suggested aspect applies only if user & model left it auto.
        if (!iprefs.isExplicit(user_img.aspect) and !iprefs.isExplicit(args.aspect) and parent_aspect == null) {
            if (written_opt.?.aspect) |wa| {
                if (iprefs.resolveSize(ctx.caps, eff_model, wa, eff_tier)) |sz| {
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

    if (ctx.caps.isJsonBboxModel(eff_model) or (prompt_owned.len > 0 and prompt_owned[0] == '{')) {
        var lint = try art.lintIdeogramJson(gpa, prompt_owned);
        defer lint.deinit(gpa);
        if (!lint.valid) {
            return .{
                .output = try gpa.print("error: Ideogram JSON bbox lint failed (0 ms GPU spent): {s}", .{lint.message}),
                .exit_code = 2,
            };
        }
        if (lint.normalized_json) |nj| {
            gpa.free(prompt_owned);
            prompt_owned = try gpa.dupe(u8, nj);
        }
    }
    const prompt = prompt_owned;

    if (eff_seed) |sd| {
        if ((args.n orelse 1) == 1) {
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
    if (args.n) |n_cnt| try body.print(gpa, ",\"n\":{d}", .{@min(n_cnt, ctx.tracker.limits.drafts)});
    if (eff_steps) |st| try body.print(gpa, ",\"steps\":{d}", .{st});
    if (args.denoise) |dn| try body.print(gpa, ",\"denoise\":{d:.3}", .{dn});
    if (eff_rgba) |rg| try body.print(gpa, ",\"rgba\":{}", .{rg});
    if (eff_loras.len > 0) {
        try body.appendSlice(gpa, ",\"loras\":[");
        for (eff_loras, 0..) |lr, li| {
            if (li > 0) try body.append(gpa, ',');
            try body.appendSlice(gpa, "{\"id\":");
            try protocol.appendJsonString(gpa, &body, lr.id);
            try body.print(gpa, ",\"strength\":{d:.2}}}", .{lr.strength});
        }
        try body.append(gpa, ']');
    }
    if (is_edit) {
        if (args.region) |reg| {
            if (ctx.caps.supportsRegionEdit(eff_model)) {
                try body.print(gpa, ",\"region\":[{d},{d},{d},{d}]", .{ reg[0], reg[1], reg[2], reg[3] });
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
    try body.append(gpa, '}');

    const resp_json = ctx.backend.postImage(gpa, is_edit, body.items) catch |err| {
        return .{ .output = try gpa.print("error: tau daemon /v1/images request failed: {t}", .{err}), .exit_code = 1 };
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
        if (ro.get("error")) |ev| {
            if (ev == .string and ev.string.len > 0) {
                return .{ .output = try gpa.print("error: {s}", .{ev.string}), .exit_code = 1 };
            }
            if (ev == .object) {
                if (ev.object.get("message")) |mv| {
                    if (mv == .string and mv.string.len > 0) {
                        return .{ .output = try gpa.print("error: {s}", .{mv.string}), .exit_code = 1 };
                    }
                }
            }
        }
        return .{ .output = try gpa.print("error: image generation error: {s}", .{resp_json[0..@min(resp_json.len, 512)]}), .exit_code = 1 };
    };
    if (data_val != .array or data_val.array.items.len == 0) {
        return .{ .output = try gpa.dupe(u8, "error: empty data array from /v1/images"), .exit_code = 1 };
    }

    const model_used = if (ro.get("model")) |v| (if (v == .string) v.string else "unknown") else "unknown";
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
        const item_seed: i64 = if (item.object.get("seed")) |sv| (if (sv == .integer) sv.integer else top_seed) else top_seed;
        const depth = ctx.tracker.nextEditDepth(primary_parent_iter);
        const op_name: []const u8 = if (is_edit) (if (args.region != null) "region" else "edit") else "generate";
        const parents_slice: []const []const u8 = args.sources orelse &.{};
        var ver_loras: std.ArrayList(iprefs.VersionLora) = .empty;
        defer ver_loras.deinit(gpa);
        for (eff_loras) |lr| {
            const title: []const u8 = if (ctx.caps.findLora(lr.id)) |li| li.title else lr.id;
            try ver_loras.append(gpa, .{ .id = lr.id, .title = title, .strength = lr.strength });
        }

        const rec: dstore.VersionRecord = .{
            .v = 1,
            .n = next_iter,
            .op = op_name,
            .parents = parents_slice,
            .brief = used_brief,
            .prompt = prompt,
            .guide = used_guide,
            .model = model_used,
            .aspect = eff_aspect,
            .tier = eff_tier,
            .w = if (out_w > 0) @intCast(out_w) else req_w,
            .h = if (out_h > 0) @intCast(out_h) else req_h,
            .seed = item_seed,
            .steps = eff_steps,
            .rgba = eff_rgba,
            .loras = ver_loras.items,
            .region = if (is_edit) args.region else null,
            .depth = depth,
            .status = "candidate",
        };
        const meta = try std.json.Stringify.valueAlloc(gpa, rec, .{ .emit_null_optional_fields = false });
        defer gpa.free(meta);
        const iter_n = art.saveIteration(gpa, ctx.backend, ctx.session_id, next_iter, png_bytes, meta) catch |err| {
            return .{ .output = try gpa.print("error: failed to save iteration: {t}", .{err}), .exit_code = 1 };
        };
        next_iter += 1;
        try ctx.tracker.recordWithMeta(gpa, iter_n, prompt, if (item_seed >= 0) @intCast(item_seed) else 0, req_w, req_h, primary_parent_iter, depth, eff_aspect);
        try out_imgs.append(gpa, try art.encodePngDataUri(gpa, png_bytes));
        if (idx > 0) try summary.append(gpa, '\n');
        try summary.print(gpa, "saved iteration {d} (iters/iter_{d:0>2}.png, model={s}, {d}x{d}, tier={s}, seed={d}){s} — image attached for visual inspection", .{
            iter_n, iter_n, model_used, rec.w, rec.h, eff_tier, item_seed, user_notes.items,
        });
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

fn execInspectRegion(
    gpa: Allocator,
    ctx: *ToolContext,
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

fn execCompareImages(
    gpa: Allocator,
    ctx: *ToolContext,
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

/// In-memory mock `Backend` shared by unit tests across `tools_v1`, `tools_director`, and `tools_v2`.
pub const MockBackend = struct {
    gpa: Allocator,
    png_b64: []const u8 = "",
    complete_reply: []const u8 = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"good\",\"recommended_op\":\"accept\"}",
    complete_calls: u32 = 0,
    image_calls: u32 = 0,
    last_image_body: ?[]u8 = null,
    files: std.StringHashMapUnmanaged([]u8) = .empty,

    /// Releases all stored in-memory artifacts.
    pub fn deinit(self: *MockBackend) void {
        if (self.last_image_body) |b| self.gpa.free(b);
        var it = self.files.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*);
        }
        self.files.deinit(self.gpa);
    }

    /// Returns a `dc.Backend` handle backed by this mock.
    pub fn backend(self: *MockBackend) dc.Backend {
        return .{
            .ctx = self,
            .postImageFn = postImageImpl,
            .postVisionScoreFn = postVisionScoreImpl,
            .completeFn = completeImpl,
            .putArtifactFn = putArtifactImpl,
            .getArtifactFn = getArtifactImpl,
            .listArtifactsFn = listArtifactsImpl,
        };
    }

    fn postImageImpl(ctx: *anyopaque, gpa: Allocator, _: bool, body: []const u8) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.image_calls += 1;
        if (self.last_image_body) |old| self.gpa.free(old);
        self.last_image_body = try self.gpa.dupe(u8, body);
        return try gpa.print(
            "{{\"model\":\"qwen-image-2.1-turbo\",\"width\":4,\"height\":4,\"seed\":42,\"data\":[{{\"b64_json\":\"{s}\",\"seed\":42}}]}}",
            .{self.png_b64},
        );
    }

    fn postVisionScoreImpl(_: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError![]u8 {
        return try gpa.dupe(u8, "{\"scores\":[0.98]}");
    }

    fn completeImpl(ctx: *anyopaque, gpa: Allocator, _: protocol.CompleteRequest) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.complete_calls += 1;
        return try gpa.dupe(u8, self.complete_reply);
    }

    fn putArtifactImpl(ctx: *anyopaque, _: Allocator, _: []const u8, rel: []const u8, bytes: []const u8) dc.BackendError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const val = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(val);
        if (self.files.getPtr(rel)) |existing| {
            self.gpa.free(existing.*);
            existing.* = val;
            return;
        }
        const key = try self.gpa.dupe(u8, rel);
        errdefer self.gpa.free(key);
        try self.files.put(self.gpa, key, val);
    }

    fn getArtifactImpl(ctx: *anyopaque, gpa: Allocator, _: []const u8, rel: []const u8) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const data = self.files.get(rel) orelse return error.NotFound;
        return try gpa.dupe(u8, data);
    }

    fn listArtifactsImpl(ctx: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        var iters: u32 = 0;
        var crops: u32 = 0;
        var ver_keys: std.ArrayList([]const u8) = .empty;
        defer ver_keys.deinit(gpa);
        var aud_keys: std.ArrayList([]const u8) = .empty;
        defer aud_keys.deinit(gpa);
        var it = self.files.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, "iters/") and std.mem.endsWith(u8, k.*, ".png")) iters += 1;
            if (std.mem.startsWith(u8, k.*, "crops/") and std.mem.endsWith(u8, k.*, ".png")) crops += 1;
            if (std.mem.startsWith(u8, k.*, "iters/") and std.mem.endsWith(u8, k.*, ".json")) try ver_keys.append(gpa, k.*);
            if (std.mem.startsWith(u8, k.*, "audits/") and std.mem.endsWith(u8, k.*, ".json")) try aud_keys.append(gpa, k.*);
        }
        const sort_asc = struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        };
        std.mem.sort([]const u8, ver_keys.items, {}, sort_asc.lessThan);
        std.mem.sort([]const u8, aud_keys.items, {}, sort_asc.lessThan);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "{\"iters\":[");
        for (0..iters) |i| {
            if (i > 0) try out.append(gpa, ',');
            try out.print(gpa, "{{\"n\":{d}}}", .{i + 1});
        }
        try out.appendSlice(gpa, "],\"crops\":[");
        for (0..crops) |i| {
            if (i > 0) try out.append(gpa, ',');
            try out.print(gpa, "\"c{d}.png\"", .{i + 1});
        }
        try out.appendSlice(gpa, "],\"refs\":[],\"plan\":");
        try out.appendSlice(gpa, self.files.get("plan.json") orelse "null");
        try out.appendSlice(gpa, ",\"left_defects\":");
        try out.appendSlice(gpa, self.files.get("left_defects.json") orelse "{\"v\":1,\"ids\":[]}");
        try out.appendSlice(gpa, ",\"versions\":[");
        for (ver_keys.items, 0..) |k, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, self.files.get(k).?);
        }
        try out.appendSlice(gpa, "],\"audits\":[");
        for (aud_keys.items, 0..) |k, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, self.files.get(k).?);
        }
        try out.appendSlice(gpa, "]}");
        return out.toOwnedSlice(gpa);
    }
};

test "tools_v1 generate_image, Ideogram lint, inspect_region anti-re-zoom, and compare_images" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 180);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const png_b64 = try gpa.alloc(u8, enc_len);
    defer gpa.free(png_b64);
    _ = std.base64.standard.Encoder.encode(png_b64, png_bytes);

    var mock: MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true},
        \\{"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false}
        \\]}}
    );
    defer caps.deinit(gpa);

    var ctx: ToolContext = .{ .io = io, .session_id = "s-img", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    var r1 = try execute(gpa, &ctx, "generate_image", "{\"prompt\":\"a red mug\"}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r1.images.len);
    try std.testing.expectEqual(@as(u32, 1), mock.image_calls);

    var r_bad = try execute(gpa, &ctx, "generate_image",
        \\{"model":"ideogram-4.6","prompt":"{\"compositional_deconstruction\":{\"elements\":[{\"type\":\"text\",\"bbox\":[500,100,400,900],\"text\":\"BAD\"}]}}"}
    );
    defer r_bad.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_bad.exit_code);
    try std.testing.expectEqual(@as(u32, 1), mock.image_calls);

    var r_ins1 = try execute(gpa, &ctx, "inspect_region", "{\"source\":\"1\",\"bbox\":[0,0,500,500]}");
    defer r_ins1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ins1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_ins1.images.len);

    var r_ins2 = try execute(gpa, &ctx, "inspect_region", "{\"source\":\"1\",\"bbox\":[10,10,490,490]}");
    defer r_ins2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), r_ins2.images.len);
    try std.testing.expect(std.mem.find(u8, r_ins2.output, "already zoomed") != null);

    var r_cmp = try execute(gpa, &ctx, "compare_images", "{\"sources\":[\"1\",\"1\"]}");
    defer r_cmp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_cmp.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_cmp.images.len);
}

test "DirectorTracker detects duplicates, enforces max edit depth <= 2, and triggers stop rule" {
    const gpa = std.testing.allocator;
    var tr: DirectorTracker = .{};
    defer tr.deinit(gpa);

    try tr.record(gpa, 1, "a red mug", 42, 1024, 1024, null);
    try std.testing.expectEqual(@as(?u32, 1), tr.findDuplicate("a red mug", 42, 1024, 1024));
    try std.testing.expectEqual(@as(?u32, null), tr.findDuplicate("a red mug", 43, 1024, 1024));

    try std.testing.expect(!tr.exceedsEditDepth(0));
    try tr.record(gpa, 2, "make warmer", 1, 1024, 1024, 0);
    try std.testing.expect(!tr.exceedsEditDepth(2));
    try tr.record(gpa, 3, "add steam", 2, 1024, 1024, 2);
    try std.testing.expect(tr.exceedsEditDepth(3));

    try std.testing.expect(!tr.recordAudit(2, false, "extra finger"));
    try std.testing.expect(tr.recordAudit(3, false, "extra finger"));
    try std.testing.expect(!tr.recordAudit(3, true, ""));
}
