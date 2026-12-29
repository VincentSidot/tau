//! Durable Image Director state (`plan.json`, `iters/iter_NN.json`,
//! `audits/iter_NN.json`, `left_defects.json`), structured JSON-schema audit
//! parsing, failed-ID-set stop rule, and cross-turn tracker rebuild (`#54`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const v1 = @import("tools_v1.zig");
const iprefs = @import("image_prefs.zig");
const aparse = @import("audit_parse.zig");

const Allocator = std.mem.Allocator;

/// Allowed upper bound for user-configured `limits.drafts` (`1..8`, `#68`).
pub const max_drafts: u32 = 8;
/// Allowed upper bound for user-configured numeric `limits.rounds` (`0..50`, `#68`).
pub const max_rounds: u32 = 50;
/// Default draft count when omitted.
pub const default_drafts: u32 = 3;
/// Default retouch round limit when omitted (`null` = unlimited).
pub const default_rounds: u32 = 3;

/// Result of strictly parsing and validating a user-supplied `limits` JSON object (`#68`).
pub const LimitsParseResult = union(enum) {
    ok: PlanLimits,
    err_msg: []u8,
};

/// User-configured autonomous budget limits passed from request/CLI/Studio (`#54`, `#68`).
pub const PlanLimits = struct {
    /// Draft count per macro-batch (default 3, allowed 1..8).
    drafts: u32 = default_drafts,
    /// Whether the blind auditor runs automatically (default true).
    check: bool = true,
    /// Maximum autonomous refinement rounds (`null` = no limit, `0` = never, `1..50`, default `3`).
    rounds: ?u32 = default_rounds,

    /// Custom JSON serializer so `rounds: null` is ALWAYS emitted explicitly as `"rounds":null`
    /// (never omitted even when `emit_null_optional_fields = false` and never turned into a sentinel, `#68`).
    pub fn jsonStringify(self: PlanLimits, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.beginObject();
        try jw.objectField("drafts");
        try jw.write(self.drafts);
        try jw.objectField("check");
        try jw.write(self.check);
        try jw.objectField("rounds");
        if (self.rounds) |r| {
            try jw.write(r);
        } else {
            try jw.write(null);
        }
        try jw.endObject();
    }

    /// Returns a defensively bounded copy (`drafts` 1..8, `rounds` `null` or `0..50`).
    pub fn normalized(self: PlanLimits) PlanLimits {
        return .{
            .drafts = std.math.clamp(self.drafts, 1, max_drafts),
            .check = self.check,
            .rounds = if (self.rounds) |r| @min(r, max_rounds) else null,
        };
    }

    /// Clamps a model-requested `PlanLimits` so user limits are a strict ceiling (`#57.4`, `#68`):
    /// - `drafts = min(user, model)`, `check = user and model`.
    /// - If user chose unlimited (`ceiling.rounds == null`), model may ask for less (numeric `0..50`) or keep `null`.
    /// - If user chose numeric `U`, model's `null` becomes `U`, and numeric `M` becomes `min(U, M)`.
    pub fn clampToCeiling(model_req: PlanLimits, ceiling: PlanLimits) PlanLimits {
        const m = model_req.normalized();
        const u = ceiling.normalized();
        const eff_rounds: ?u32 = if (u.rounds) |ur|
            if (m.rounds) |mr| @min(ur, mr) else ur
        else
            m.rounds;
        return .{
            .drafts = @min(u.drafts, m.drafts),
            .check = u.check and m.check,
            .rounds = eff_rounds,
        };
    }
};

/// Strictly parses and validates a `limits` JSON value against allowed ranges (`drafts` 1..8,
/// `check` boolean, `rounds` `null` or 0..50), inheriting omitted keys from `base` (`#68`).
/// Returns `.err_msg` (caller-owned) for any non-object, unknown key, wrong type, or out-of-range
/// number — NEVER silently clamps or drops `limits`.
pub fn parseAndValidateLimits(
    gpa: Allocator,
    base: PlanLimits,
    raw_val: std.json.Value,
) Allocator.Error!LimitsParseResult {
    if (raw_val != .object) {
        return .{ .err_msg = try gpa.dupe(u8, "invalid limits: expected JSON object with optional drafts (1..8), check (bool), rounds (null or 0..50)") };
    }
    var out = base;
    var it = raw_val.object.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, k, "drafts")) {
            if (v != .integer or v.integer < 1 or v.integer > max_drafts) {
                return .{ .err_msg = try gpa.print("invalid limits.drafts: allowed range is 1..{d}", .{max_drafts}) };
            }
            out.drafts = @intCast(v.integer);
        } else if (std.mem.eql(u8, k, "check")) {
            if (v != .bool) {
                return .{ .err_msg = try gpa.dupe(u8, "invalid limits.check: expected boolean") };
            }
            out.check = v.bool;
        } else if (std.mem.eql(u8, k, "rounds")) {
            switch (v) {
                .null => out.rounds = null,
                .integer => |n| {
                    if (n < 0 or n > max_rounds) {
                        return .{ .err_msg = try gpa.print("invalid limits.rounds: allowed range is 0..{d} (or null for no limit)", .{max_rounds}) };
                    }
                    out.rounds = @intCast(n);
                },
                else => {
                    return .{ .err_msg = try gpa.print("invalid limits.rounds: expected null or integer in 0..{d}", .{max_rounds}) };
                },
            }
        } else {
            return .{ .err_msg = try gpa.print("unknown field in limits: '{s}' (allowed: drafts, check, rounds)", .{k}) };
        }
    }
    return .{ .ok = out };
}

/// Computes the daemon agent `max_steps` budget for `lim` (`#68`):
/// - `rounds == null` (no limit) -> `null` (unlimited steps; `max_steps` never cuts the turn).
/// - `rounds == N` -> scales cleanly with `N` (`max(16, 8 + N * 3)` so e.g. 12 rounds get 44 steps).
pub fn stepBudgetForLimits(lim: PlanLimits) ?u32 {
    const r = lim.rounds orelse return null;
    return @max(@as(u32, 16), 8 + r * 3);
}

/// Returns `true` when `reason` is one of the canonical `#68` turn stop reasons.
pub fn isValidStopReason(reason: []const u8) bool {
    return std.mem.eql(u8, reason, "accepted") or
        std.mem.eql(u8, reason, "no_progress") or
        std.mem.eql(u8, reason, "round_limit") or
        std.mem.eql(u8, reason, "step_limit") or
        std.mem.eql(u8, reason, "cancelled");
}

/// Single atomic checklist requirement with a stable short ID (`"c1"`, `"c2"`, ...).
pub const ChecklistItem = struct {
    id: []const u8,
    text: []const u8,
};

/// Durable session plan stored at `plan.json` in the session Artifact Store.
pub const PlanRecord = struct {
    v: u32 = 1,
    request: []const u8,
    checklist: []const ChecklistItem = &.{},
    /// Active plan limits chosen by the model (clamped to `user_limits`).
    limits: PlanLimits = .{},
    /// Separate hard ceiling chosen by the user (`#63.7`: never shrunk by model `set_plan`).
    user_limits: ?PlanLimits = null,
    image: iprefs.ImagePrefs = .{},
    /// Resolved effective steps & guidance for the plan and why (`#92`).
    steps: ?u32 = null,
    guidance: ?f32 = null,
    steps_reason: ?[]const u8 = null,
    guidance_reason: ?[]const u8 = null,
    /// Optional prompt-guide provenance recorded when fallback `"generic"` is used (`#65`).
    guide: ?[]const u8 = null,
    /// Set to `"source"` when an edit/refine kept the source picture's framing (`#97`).
    aspect_from: ?[]const u8 = null,
    /// Starting source ID for the current request (e.g. `"1"` for kept picture, `"0"` for base photo, `#119`).
    starting_source: ?[]const u8 = null,
};

/// Guide provenance recorded on `VersionRecord` when the prompt writer ran (`#61`, `#65`).
/// When `fallback == true` (no model-specific guide matched), serializes as `"generic"`.
pub const GuideRef = struct {
    id: []const u8,
    version: []const u8 = "",
    fallback: bool = false,

    /// Serializes as `"generic"` when `fallback == true`, else `{"id":...,"version":...}`.
    pub fn jsonStringify(self: GuideRef, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        if (self.fallback or std.mem.eql(u8, self.id, "generic")) {
            try jw.write("generic");
            return;
        }
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("version");
        try jw.write(self.version);
        try jw.endObject();
    }

    /// Parses either `"generic"` string or `{"id":...,"version":...}` object.
    pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!GuideRef {
        const tok = try source.nextAlloc(a, options.allocate orelse .alloc_if_needed);
        switch (tok) {
            .string, .allocated_string => |s| return .{ .id = s, .version = "", .fallback = std.mem.eql(u8, s, "generic") },
            .object_begin => {
                var id: []const u8 = "";
                var ver: []const u8 = "";
                while (true) {
                    const ktok = try source.nextAlloc(a, options.allocate orelse .alloc_if_needed);
                    switch (ktok) {
                        .object_end => break,
                        .string, .allocated_string => |k| {
                            if (std.mem.eql(u8, k, "id")) {
                                const vt = try source.nextAlloc(a, options.allocate orelse .alloc_if_needed);
                                id = switch (vt) {
                                    .string, .allocated_string => |s| s,
                                    else => return error.UnexpectedToken,
                                };
                            } else if (std.mem.eql(u8, k, "version")) {
                                const vt = try source.nextAlloc(a, options.allocate orelse .alloc_if_needed);
                                ver = switch (vt) {
                                    .string, .allocated_string => |s| s,
                                    else => return error.UnexpectedToken,
                                };
                            } else {
                                try source.skipValue();
                            }
                        },
                        else => return error.UnexpectedToken,
                    }
                }
                return .{ .id = id, .version = ver, .fallback = std.mem.eql(u8, id, "generic") };
            },
            else => return error.UnexpectedToken,
        }
    }
};

/// Original desired pixel dimensions recorded when a version was drawn smaller (`#101`).
pub const AskedSize = struct {
    w: u32,
    h: u32,
};

/// Durable per-version lineage metadata stored at `iters/iter_NN.json`.
pub const VersionRecord = struct {
    v: u32 = 1,
    n: u32,
    /// Operation: `"generate" | "edit" | "refine" | "region" | "merge" | "compose"`.
    op: []const u8 = "generate",
    /// Parent source IDs (`"0"`, `"1"`, `"ref_r01"`, ...).
    parents: []const []const u8 = &.{},
    /// Optional short director brief before prompt-writer expansion (`#61`).
    brief: ?[]const u8 = null,
    prompt: []const u8 = "",
    /// Optional guide used by the prompt writer (`#61`).
    guide: ?GuideRef = null,
    /// True when the prompt writer failed/was cut and the brief was drawn as-is (`#116`).
    used_fallback: ?bool = null,
    model: []const u8 = "unknown",
    aspect: ?[]const u8 = null,
    /// Set to `"source"` when this edit kept the source picture's proportions (`#97`).
    aspect_from: ?[]const u8 = null,
    tier: ?[]const u8 = null,
    w: u32 = 1024,
    h: u32 = 1024,
    /// Wanted size before being brought down to fit VRAM or after a refusal (`#101`).
    asked: ?AskedSize = null,
    /// Why this size was chosen: `"fits" | "refused" | "director" | "user"` (`#101`).
    size_why: ?[]const u8 = null,
    seed: i64 = 0,
    steps: ?u32 = null,
    guidance: ?f32 = null,
    steps_reason: ?[]const u8 = null,
    guidance_reason: ?[]const u8 = null,
    rgba: ?bool = null,
    loras: []const iprefs.VersionLora = &.{},
    /// Trigger words injected for active LoRAs (`#63.5`).
    triggers: []const []const u8 = &.{},
    /// Optional 0..1000 `[y0, x0, y1, x1]` local retouch region.
    region: ?[4]u32 = null,
    /// Cumulative non-region edit depth since the original image (wear info; request-relative guard uses `<= 2`, `#113`).
    depth: u32 = 0,
    /// Lifecycle status: `"candidate" | "kept" | "dropped" | "final"`.
    status: []const u8 = "candidate",
    /// Optional turn stop reason recorded on kept/final versions (`accepted|no_progress|round_limit|step_limit|cancelled`, `#68`).
    stop_reason: ?[]const u8 = null,
};

/// One checklist item verdict emitted by the blind structured auditor.
pub const AuditVerdict = struct {
    id: []const u8,
    pass: bool,
    note: []const u8 = "",
    bbox: ?[4]u32 = null,
};

/// Durable per-version audit record stored at `audits/iter_NN.json`.
pub const AuditRecord = struct {
    v: u32 = 1,
    n: u32,
    accepted: bool,
    verdicts: []const AuditVerdict = &.{},
    /// Sorted unique IDs of active checklist items that failed (excluding left defects).
    failed_ids: []const []const u8 = &.{},
    /// Active checklist IDs not judged because the audit was cut or incomplete (`#121`).
    unjudged_ids: ?[]const []const u8 = null,
    summary: []const u8 = "",
    recommended_op: []const u8 = "edit",
    /// Present ONLY for pairwise comparisons (`#57.3`): iteration number compared against.
    compared_with: ?u32 = null,
    /// Present ONLY for pairwise comparisons (`#57.3`): winning iteration number.
    winner: ?u32 = null,
};

/// Top-level JSON answer returned by `audit_image` when `compare_with` is set (`#57.3`).
pub const PairwiseToolResponse = struct {
    v: u32 = 1,
    n: u32,
    accepted: bool,
    verdicts: []const AuditVerdict = &.{},
    failed_ids: []const []const u8 = &.{},
    unjudged_ids: ?[]const []const u8 = null,
    summary: []const u8 = "",
    recommended_op: []const u8 = "edit",
    compared_with: u32,
    winner: u32,
    reason: []const u8,
    other: AuditRecord,
};

/// Durable list of defect checklist IDs the user explicitly marked `leave` (`left_defects.json`).
pub const LeftDefectsRecord = struct {
    v: u32 = 1,
    ids: []const []const u8 = &.{},
};

/// Strict OpenAI `response_format` JSON schema enforcing single-image audit output (`#54`).
pub const auditor_response_format_json: []const u8 =
    \\{"type":"json_schema","json_schema":{"name":"image_audit","strict":true,"schema":{"type":"object","additionalProperties":false,"required":["accepted","verdicts","summary","recommended_op"],"properties":{"accepted":{"type":"boolean"},"verdicts":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","pass","note","bbox"],"properties":{"id":{"type":"string"},"pass":{"type":"boolean"},"note":{"type":"string"},"bbox":{"anyOf":[{"type":"null"},{"type":"array","minItems":4,"maxItems":4,"items":{"type":"integer","minimum":0,"maximum":1000}}]}}}},"summary":{"type":"string"},"recommended_op":{"type":"string","enum":["accept","regenerate","edit","region","fork_ancestor"]}}}}}
;

/// Strict OpenAI `response_format` JSON schema used ONLY for pairwise `compare_with` audits (`#57.3`).
pub const pairwise_audit_schema_json: []const u8 =
    \\{"type":"json_schema","json_schema":{"name":"image_pairwise_audit","strict":true,"schema":{"type":"object","additionalProperties":false,"required":["winner","reason","a","b"],"properties":{"winner":{"type":"string","enum":["A","B"]},"reason":{"type":"string"},"a":{"type":"object","additionalProperties":false,"required":["accepted","verdicts","summary","recommended_op"],"properties":{"accepted":{"type":"boolean"},"verdicts":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","pass","note","bbox"],"properties":{"id":{"type":"string"},"pass":{"type":"boolean"},"note":{"type":"string"},"bbox":{"anyOf":[{"type":"null"},{"type":"array","minItems":4,"maxItems":4,"items":{"type":"integer","minimum":0,"maximum":1000}}]}}}},"summary":{"type":"string"},"recommended_op":{"type":"string","enum":["accept","regenerate","edit","region","fork_ancestor"]}}},"b":{"type":"object","additionalProperties":false,"required":["accepted","verdicts","summary","recommended_op"],"properties":{"accepted":{"type":"boolean"},"verdicts":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","pass","note","bbox"],"properties":{"id":{"type":"string"},"pass":{"type":"boolean"},"note":{"type":"string"},"bbox":{"anyOf":[{"type":"null"},{"type":"array","minItems":4,"maxItems":4,"items":{"type":"integer","minimum":0,"maximum":1000}}]}}}},"summary":{"type":"string"},"recommended_op":{"type":"string","enum":["accept","regenerate","edit","region","fork_ancestor"]}}}}}}}
;

/// Arena-owned parsed pairwise audit result (`#57.3`).
pub const OwnedPairwiseAudit = struct {
    arena: std.heap.ArenaAllocator,
    winner_n: u32,
    loser_n: u32,
    reason: []const u8,
    a: AuditRecord,
    b: AuditRecord,

    /// Releases all owned strings and slices.
    pub fn deinit(self: *OwnedPairwiseAudit) void {
        self.arena.deinit();
    }
};

/// Arena-owned parsed `AuditRecord`.
pub const OwnedAudit = struct {
    arena: std.heap.ArenaAllocator,
    record: AuditRecord,

    /// Releases all owned strings and slices.
    pub fn deinit(self: *OwnedAudit) void {
        self.arena.deinit();
    }
};

/// Arena-owned parsed `PlanRecord`.
pub const OwnedPlan = struct {
    arena: std.heap.ArenaAllocator,
    record: PlanRecord,

    /// Releases all owned strings and slices.
    pub fn deinit(self: *OwnedPlan) void {
        self.arena.deinit();
    }
};

/// Arena-owned list of left defect IDs.
pub const OwnedLeftDefects = struct {
    arena: std.heap.ArenaAllocator,
    ids: []const []const u8,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedLeftDefects) void {
        self.arena.deinit();
    }

    /// True if `id` is already marked `leave`.
    pub fn contains(self: *const OwnedLeftDefects, id: []const u8) bool {
        for (self.ids) |item| {
            if (std.ascii.eqlIgnoreCase(item, id)) return true;
        }
        return false;
    }
};

/// Computes a canonical order-independent hash of a set of failed checklist IDs (`#54`).
pub const failedIdSetHash = aparse.failedIdSetHash;

/// Parses raw auditor LLM JSON output into a canonical `OwnedAudit` with per-verdict salvage (`#54`, `#72.1`).
pub const parseAuditResponse = aparse.parseAuditResponse;

/// Parses a pairwise comparison auditor reply into canonical `AuditRecord`s (`#57.3`, `#72.1`).
pub const parsePairwiseAuditResponse = aparse.parsePairwiseAuditResponse;

/// Resolves effective `steps`/`guidance` for `plan` from `caps` and `merged_prefs` (`#92`).
pub fn resolvePlanDrawParams(
    gpa: Allocator,
    caps: *const dc.CapabilitiesInfo,
    prefs: iprefs.ImagePrefs,
) Allocator.Error!iprefs.lora_ranges.ResolvedDrawParams {
    var combined: iprefs.lora_ranges.CombinedRanges = .{};
    if (prefs.loras) |ls| {
        if (ls.len > 0) {
            var comb = try iprefs.lora_ranges.combineLoraRanges(gpa, caps, ls);
            defer comb.deinit(gpa);
            if (comb == .ok) combined = comb.ok;
        }
    }
    const eff_model = iprefs.pickAutoModelForPrefs(caps, prefs) orelse prefs.model;
    return iprefs.lora_ranges.resolveDrawParams(
        combined,
        caps.findModel(eff_model),
        null,
        prefs.quality,
        prefs.steps,
        prefs.guidance,
        null,
        null,
    );
}

/// Records `aspect_from` (e.g. `"source"`) on `plan.json` so `GET /sessions/:id/plan` reflects
/// when an edit kept the source picture's proportions (`#97`).
pub fn recordPlanAspectFrom(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    aspect_from: ?[]const u8,
) Allocator.Error!void {
    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        const same = if (plan.record.aspect_from) |old|
            (if (aspect_from) |nf| std.mem.eql(u8, old, nf) else false)
        else
            aspect_from == null;
        if (same) return;
        var updated = plan.record;
        updated.aspect_from = aspect_from;
        savePlan(gpa, backend, sid, updated) catch |err| {
            std.log.scoped(.imagine).debug("recordPlanAspectFrom savePlan failed: {t}", .{err});
        };
    } else if (aspect_from != null) {
        savePlan(gpa, backend, sid, .{
            .v = 1,
            .request = "",
            .aspect_from = aspect_from,
        }) catch |err| {
            std.log.scoped(.imagine).debug("recordPlanAspectFrom initial plan save failed: {t}", .{err});
        };
    }
}

/// Replaces `image` preferences in `plan.json` (preserving `limits` and `checklist`)
/// and updates `tracker` BEFORE the first tool runs (`#60`, `#92`).
pub fn applyTurnImagePrefs(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    tracker: *v1.DirectorTracker,
    merged_prefs: iprefs.ImagePrefs,
    fallback_request: []const u8,
) Allocator.Error!void {
    return applyTurnImagePrefsWithCaps(gpa, backend, sid, tracker, merged_prefs, fallback_request, null);
}

/// Same as `applyTurnImagePrefs`, also populating resolved `steps`/`guidance` on `plan.json` when `caps_opt != null` (`#92`).
pub fn applyTurnImagePrefsWithCaps(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    tracker: *v1.DirectorTracker,
    merged_prefs: iprefs.ImagePrefs,
    fallback_request: []const u8,
    caps_opt: ?*const dc.CapabilitiesInfo,
) Allocator.Error!void {
    try tracker.setImagePrefs(gpa, merged_prefs);

    const resolved: iprefs.lora_ranges.ResolvedDrawParams = if (caps_opt) |caps|
        try resolvePlanDrawParams(gpa, caps, merged_prefs)
    else
        .{ .steps = merged_prefs.steps, .guidance = merged_prefs.guidance };

    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        var updated = plan.record;
        updated.image = merged_prefs;
        updated.steps = resolved.steps;
        updated.guidance = resolved.guidance;
        updated.steps_reason = resolved.steps_reason;
        updated.guidance_reason = resolved.guidance_reason;
        savePlan(gpa, backend, sid, updated) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnImagePrefs savePlan failed: {t}", .{err});
        };
    } else {
        savePlan(gpa, backend, sid, .{
            .v = 1,
            .request = fallback_request,
            .checklist = &.{},
            .limits = tracker.limits,
            .user_limits = tracker.user_limits,
            .image = merged_prefs,
            .steps = resolved.steps,
            .guidance = resolved.guidance,
            .steps_reason = resolved.steps_reason,
            .guidance_reason = resolved.guidance_reason,
        }) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnImagePrefs initial plan save failed: {t}", .{err});
        };
    }
}

/// Replaces `user_limits` and `limits` in `plan.json` (creating a minimal plan stub if none exists yet)
/// BEFORE the first tool runs when a turn specifies user `limits` (`#57.4`, `#63.7`).
pub fn applyTurnLimits(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    tracker: *v1.DirectorTracker,
    user_limits: PlanLimits,
    fallback_request: []const u8,
) Allocator.Error!void {
    const lim = user_limits.normalized();
    tracker.user_limits = lim;
    tracker.limits = lim;
    tracker.user_drafts_explicit = true;

    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        var updated = plan.record;
        updated.limits = lim;
        updated.user_limits = lim;
        savePlan(gpa, backend, sid, updated) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnLimits savePlan failed: {t}", .{err});
        };
    } else {
        savePlan(gpa, backend, sid, .{
            .v = 1,
            .request = fallback_request,
            .checklist = &.{},
            .limits = lim,
            .user_limits = lim,
        }) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnLimits initial plan save failed: {t}", .{err});
        };
    }
}

/// Formats a concise per-turn directive telling the model the user's limits
/// at the start of the turn without mutating the position-0 system prompt (`#57.4`, `#68`, `#72.2`).
/// `drafts` is exact on the first round (`drafts=1` draws 1 full-size picture directly); `rounds` is a ceiling.
pub fn formatLimitsDirective(gpa: Allocator, lim: PlanLimits) Allocator.Error![]u8 {
    const n = lim.normalized();
    const check_note: []const u8 = if (!n.check) "; check=false: do NOT call audit_image" else "";
    const drafts_note: []const u8 = if (n.drafts == 1)
        " (1 full-size picture directly, not a draft)"
    else
        " (exact count for the first round)";
    if (n.rounds) |r| {
        return gpa.print(
            "\n[USER LIMITS (omit drafts/check/rounds in set_plan — already set by user): drafts={d}{s}, check={}, rounds<={d}{s}{s}]",
            .{
                n.drafts,
                drafts_note,
                n.check,
                r,
                check_note,
                if (r == 0) "; rounds=0: never retouch autonomously after an audit" else "",
            },
        );
    }
    return gpa.print(
        "\n[USER LIMITS (omit drafts/check/rounds in set_plan — already set by user): drafts={d}{s}, check={}, rounds=unlimited (no round limit: retouch until the audit accepts, or until another try would not make it better; stop if the same defects repeat twice in a row){s}]",
        .{
            n.drafts,
            drafts_note,
            n.check,
            check_note,
        },
    );
}

/// Formats a per-turn directive naming the picture kept at the end of the previous request
/// so the director knows which source to start from without relying on visual memory (`#119`).
/// Returns `null` when no prior request has finished a picture yet.
pub fn formatStartingSourceDirective(
    gpa: Allocator,
    tracker: *const v1.DirectorTracker,
    has_base_photo: bool,
) Allocator.Error!?[]u8 {
    const kept = tracker.prior_kept_source orelse return null;
    if (has_base_photo) {
        return try gpa.print(
            "[STARTING PICTURE: Starting picture for this request: source {d} (kept at the end of the previous request). Source 0 is the original photo.]",
            .{kept},
        );
    }
    return try gpa.print(
        "[STARTING PICTURE: Starting picture for this request: source {d} (kept at the end of the previous request).]",
        .{kept},
    );
}

/// Saves `plan.json` into the session Artifact Store.
pub fn savePlan(gpa: Allocator, backend: dc.Backend, sid: []const u8, plan: PlanRecord) dc.BackendError!void {
    const body = try std.json.Stringify.valueAlloc(gpa, plan, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);
    try backend.putArtifact(gpa, sid, "plan.json", body);
}

/// Loads `plan.json` if present (returns `null` when missing or unreadable).
pub fn loadPlan(gpa: Allocator, backend: dc.Backend, sid: []const u8) Allocator.Error!?OwnedPlan {
    const raw = backend.getArtifact(gpa, sid, "plan.json") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const parsed = std.json.parseFromSlice(PlanRecord, a, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        arena.deinit();
        return null;
    };
    return .{ .arena = arena, .record = parsed.value };
}

/// Arena-owned parsed `VersionRecord`.
pub const OwnedVersion = struct {
    arena: std.heap.ArenaAllocator,
    record: VersionRecord,

    /// Releases all owned strings and slices.
    pub fn deinit(self: *OwnedVersion) void {
        self.arena.deinit();
    }
};

/// Loads `iters/iter_NN.json` if present (returns `null` when absent or unreadable, `#72.5`).
pub fn loadVersionRecord(gpa: Allocator, backend: dc.Backend, sid: []const u8, iter_n: u32) Allocator.Error!?OwnedVersion {
    if (iter_n == 0) return null;
    const rel = try gpa.print("iters/iter_{d:0>2}.json", .{iter_n});
    defer gpa.free(rel);
    const raw = backend.getArtifact(gpa, sid, rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const rec = parseVersionFlexible(arena.allocator(), iter_n, raw) orelse {
        arena.deinit();
        return null;
    };
    return .{ .arena = arena, .record = rec };
}

/// Saves a full `VersionRecord` into `iters/iter_NN.json`.
pub fn saveVersionRecord(gpa: Allocator, backend: dc.Backend, sid: []const u8, rec: VersionRecord) dc.BackendError!void {
    const rel = try gpa.print("iters/iter_{d:0>2}.json", .{rec.n});
    defer gpa.free(rel);
    const body = try std.json.Stringify.valueAlloc(gpa, rec, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);
    try backend.putArtifact(gpa, sid, rel, body);
}

/// Updates the `status` field (`"kept" | "dropped" | "final"`) of an existing `iters/iter_NN.json`.
pub fn updateVersionStatus(gpa: Allocator, backend: dc.Backend, sid: []const u8, iter_n: u32, new_status: []const u8) Allocator.Error!void {
    return updateVersionStatusWithReason(gpa, backend, sid, iter_n, new_status, null);
}

/// Updates the `status` and optional `stop_reason` of an existing `iters/iter_NN.json` (`#68`).
pub fn updateVersionStatusWithReason(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    iter_n: u32,
    new_status: []const u8,
    stop_reason: ?[]const u8,
) Allocator.Error!void {
    if (iter_n == 0) return;
    const rel = try gpa.print("iters/iter_{d:0>2}.json", .{iter_n});
    defer gpa.free(rel);
    const raw = backend.getArtifact(gpa, sid, rel) catch return;
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = parseVersionFlexible(a, iter_n, raw) orelse return;
    rec.status = new_status;
    if (stop_reason) |sr| rec.stop_reason = sr;
    saveVersionRecord(gpa, backend, sid, rec) catch |err| {
        std.log.scoped(.imagine).debug("updateVersionStatus save failed: {t}", .{err});
    };
}

/// Saves an `AuditRecord` into `audits/iter_NN.json`.
pub fn saveAuditRecord(gpa: Allocator, backend: dc.Backend, sid: []const u8, rec: AuditRecord) dc.BackendError!void {
    const rel = try gpa.print("audits/iter_{d:0>2}.json", .{rec.n});
    defer gpa.free(rel);
    const body = try std.json.Stringify.valueAlloc(gpa, rec, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);
    try backend.putArtifact(gpa, sid, rel, body);
}

/// Loads `left_defects.json` (returns empty list when absent).
pub fn loadLeftDefects(gpa: Allocator, backend: dc.Backend, sid: []const u8) Allocator.Error!OwnedLeftDefects {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const raw = backend.getArtifact(gpa, sid, "left_defects.json") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .arena = arena, .ids = &.{} },
    };
    defer gpa.free(raw);

    const parsed = std.json.parseFromSlice(LeftDefectsRecord, a, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return .{ .arena = arena, .ids = &.{} };
    return .{ .arena = arena, .ids = parsed.value.ids };
}

/// Appends `defect_id` to `left_defects.json` (idempotent) so it is no longer audited.
pub fn addLeftDefect(gpa: Allocator, backend: dc.Backend, sid: []const u8, defect_id: []const u8) dc.BackendError!void {
    const clean = std.mem.trim(u8, defect_id, " \t\r\n");
    if (clean.len == 0) return;

    var cur = try loadLeftDefects(gpa, backend, sid);
    defer cur.deinit();
    if (cur.contains(clean)) return;

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, cur.ids);
    try list.append(gpa, clean);

    const body = try std.json.Stringify.valueAlloc(gpa, LeftDefectsRecord{ .v = 1, .ids = list.items }, .{});
    defer gpa.free(body);
    try backend.putArtifact(gpa, sid, "left_defects.json", body);
}

/// Rebuilds `tracker` (versions, depths, duplicates, audit streak, rounds, limits) from
/// durable artifacts stored on `tau daemon` so every turn resumes with identical state (`#54`).
pub fn rebuildTrackerFromArtifacts(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    tracker: *v1.DirectorTracker,
) Allocator.Error!void {
    tracker.reset();

    var saved_starting_source: ?[]u8 = null;
    defer if (saved_starting_source) |ss| gpa.free(ss);
    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        const u_lim = (plan.record.user_limits orelse plan.record.limits).normalized();
        tracker.user_limits = u_lim;
        tracker.limits = PlanLimits.clampToCeiling(plan.record.limits, u_lim);
        tracker.user_drafts_explicit = plan.record.user_limits != null;
        try tracker.setImagePrefs(gpa, plan.record.image);
        if (plan.record.starting_source) |ss| {
            if (ss.len > 0) saved_starting_source = try gpa.dupe(u8, ss);
        }
    }

    const list_json = backend.listArtifacts(gpa, sid) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer gpa.free(list_json);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, list_json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;

    // 1. Rebuild versions from `versions[]` (or fall back to reading `iters/iter_NN.json` per iter).
    var loaded_any_version = false;
    if (root.get("versions")) |vv| {
        if (vv == .array) {
            for (vv.array.items) |entry| {
                if (entry != .object) continue;
                const entry_json = std.json.Stringify.valueAlloc(a, entry, .{}) catch continue;
                const n_val: u32 = if (entry.object.get("n")) |nv|
                    (if (nv == .integer and nv.integer > 0) @intCast(nv.integer) else 0)
                else
                    0;
                if (n_val == 0) continue;
                if (parseVersionFlexible(a, n_val, entry_json)) |rec| {
                    try applyVersionToTracker(gpa, tracker, rec);
                    loaded_any_version = true;
                }
            }
        }
    }

    if (!loaded_any_version) {
        if (root.get("iters")) |iv| {
            if (iv == .array) {
                for (iv.array.items) |entry| {
                    if (entry != .object) continue;
                    const n_val: u32 = if (entry.object.get("n")) |nv|
                        (if (nv == .integer and nv.integer > 0) @intCast(nv.integer) else 0)
                    else
                        0;
                    if (n_val == 0) continue;
                    const rel = try gpa.print("iters/iter_{d:0>2}.json", .{n_val});
                    defer gpa.free(rel);
                    if (backend.getArtifact(gpa, sid, rel) catch null) |raw| {
                        defer gpa.free(raw);
                        if (parseVersionFlexible(a, n_val, raw)) |rec| {
                            try applyVersionToTracker(gpa, tracker, rec);
                            continue;
                        }
                    }
                    // Legacy session without metadata JSON: register minimal iteration record.
                    try tracker.record(gpa, n_val, "", 0, 1024, 1024, null);
                }
            }
        }
    }

    if (saved_starting_source) |ss| {
        tracker.plan_starting_source = tracker.resolveSourceIter(ss);
    }

    // 2. Replay audits in ascending `n` order to restore exact stop-rule streak & audit count.
    // For pairwise comparisons (`compared_with != null`), replay ONLY the winner's record so
    // one comparison counts as 1 round and uses the winner's failed IDs (`#57.3`).
    var loaded_any_audit = false;
    if (root.get("audits")) |av| {
        if (av == .array) {
            for (av.array.items) |entry| {
                if (entry != .object) continue;
                const entry_json = std.json.Stringify.valueAlloc(a, entry, .{}) catch continue;
                const rec = std.json.parseFromSlice(AuditRecord, a, entry_json, .{
                    .ignore_unknown_fields = true,
                }) catch continue;
                loaded_any_audit = true;
                if (rec.value.unjudged_ids) |uj| {
                    if (uj.len > 0) continue;
                }
                if (rec.value.compared_with != null) {
                    if (rec.value.winner) |w| {
                        if (rec.value.n != w) continue;
                    }
                }
                const h = try failedIdSetHash(gpa, rec.value.failed_ids);
                const stop_triggered = tracker.recordAuditHash(rec.value.n, rec.value.accepted, h);
                tracker.updateStopReason(rec.value.accepted, stop_triggered);
            }
        }
    }
    if (!loaded_any_audit) {
        for (tracker.iters.items) |it| {
            const rel = try gpa.print("audits/iter_{d:0>2}.json", .{it.n});
            defer gpa.free(rel);
            const raw = backend.getArtifact(gpa, sid, rel) catch continue;
            defer gpa.free(raw);
            const rec = std.json.parseFromSlice(AuditRecord, a, raw, .{
                .ignore_unknown_fields = true,
            }) catch continue;
            if (rec.value.unjudged_ids) |uj| {
                if (uj.len > 0) continue;
            }
            if (rec.value.compared_with != null) {
                if (rec.value.winner) |w| {
                    if (rec.value.n != w) continue;
                }
            }
            const h = try failedIdSetHash(gpa, rec.value.failed_ids);
            const stop_triggered = tracker.recordAuditHash(rec.value.n, rec.value.accepted, h);
            tracker.updateStopReason(rec.value.accepted, stop_triggered);
        }
    }
}

fn applyVersionToTracker(gpa: Allocator, tracker: *v1.DirectorTracker, rec: VersionRecord) Allocator.Error!void {
    const parent_iter: ?u32 = if (rec.parents.len > 0)
        tracker.resolveSourceIter(rec.parents[0])
    else
        null;
    const seed_u64: u64 = if (rec.seed >= 0) @intCast(rec.seed) else 0;
    try tracker.recordFull(gpa, .{
        .n = rec.n,
        .prompt = rec.prompt,
        .seed = seed_u64,
        .width = rec.w,
        .height = rec.h,
        .parent_iter = parent_iter,
        .depth = rec.depth,
        .aspect = rec.aspect,
        .exempt_from_depth = v1.DirectorTracker.isDepthExemptOp(rec.op),
        .is_final = std.mem.eql(u8, rec.status, "final"),
    });
}

fn parseVersionFlexible(a: Allocator, fallback_n: u32, raw_json: []const u8) ?VersionRecord {
    const Flex = struct {
        v: u32 = 1,
        n: ?u32 = null,
        op: ?[]const u8 = null,
        parents: []const []const u8 = &.{},
        brief: ?[]const u8 = null,
        prompt: []const u8 = "",
        guide: ?GuideRef = null,
        used_fallback: ?bool = null,
        model: []const u8 = "unknown",
        aspect: ?[]const u8 = null,
        aspect_from: ?[]const u8 = null,
        tier: ?[]const u8 = null,
        w: ?u32 = null,
        h: ?u32 = null,
        asked: ?AskedSize = null,
        size_why: ?[]const u8 = null,
        width: ?u32 = null,
        height: ?u32 = null,
        seed: i64 = 0,
        steps: ?u32 = null,
        guidance: ?f32 = null,
        steps_reason: ?[]const u8 = null,
        guidance_reason: ?[]const u8 = null,
        rgba: ?bool = null,
        loras: []const iprefs.VersionLora = &.{},
        triggers: []const []const u8 = &.{},
        region: ?[4]u32 = null,
        depth: ?u32 = null,
        status: []const u8 = "candidate",
        stop_reason: ?[]const u8 = null,
        edit: ?bool = null,
    };
    const parsed = std.json.parseFromSlice(Flex, a, raw_json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    const f = parsed.value;
    const op = f.op orelse if (f.edit orelse false) "edit" else "generate";
    return .{
        .v = f.v,
        .n = f.n orelse fallback_n,
        .op = op,
        .parents = f.parents,
        .brief = f.brief,
        .prompt = f.prompt,
        .guide = f.guide,
        .used_fallback = f.used_fallback,
        .model = f.model,
        .aspect = f.aspect,
        .aspect_from = f.aspect_from,
        .tier = f.tier,
        .w = f.w orelse f.width orelse 1024,
        .h = f.h orelse f.height orelse 1024,
        .asked = f.asked,
        .size_why = f.size_why,
        .seed = f.seed,
        .steps = f.steps,
        .guidance = f.guidance,
        .steps_reason = f.steps_reason,
        .guidance_reason = f.guidance_reason,
        .rgba = f.rgba,
        .loras = f.loras,
        .triggers = f.triggers,
        .region = f.region,
        .depth = f.depth orelse 0,
        .status = f.status,
        .stop_reason = f.stop_reason,
    };
}
