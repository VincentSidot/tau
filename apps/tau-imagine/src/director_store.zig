//! Durable Image Director state (`plan.json`, `iters/iter_NN.json`,
//! `audits/iter_NN.json`, `left_defects.json`), structured JSON-schema audit
//! parsing, failed-ID-set stop rule, and cross-turn tracker rebuild (`#54`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const v1 = @import("tools_v1.zig");
const iprefs = @import("image_prefs.zig");

const Allocator = std.mem.Allocator;

/// User-configured autonomous budget limits passed from request/CLI/Studio (`#54`).
pub const PlanLimits = struct {
    /// Draft count per macro-batch (default 3, clamped 1..8).
    drafts: u32 = 3,
    /// Whether the blind auditor runs automatically (default true).
    check: bool = true,
    /// Maximum autonomous refinement rounds (default 3, clamped 0..8).
    rounds: u32 = 3,

    /// Returns a clamped copy with safe upper bounds.
    pub fn normalized(self: PlanLimits) PlanLimits {
        return .{
            .drafts = std.math.clamp(self.drafts, 1, 8),
            .check = self.check,
            .rounds = @min(self.rounds, 8),
        };
    }

    /// Clamps a model-requested `PlanLimits` so user limits are a strict ceiling (`#57.4`):
    /// `drafts = min(user, model)`, `rounds = min(user, model)`, `check = user and model`.
    pub fn clampToCeiling(model_req: PlanLimits, ceiling: PlanLimits) PlanLimits {
        const m = model_req.normalized();
        const u = ceiling.normalized();
        return .{
            .drafts = @min(u.drafts, m.drafts),
            .check = u.check and m.check,
            .rounds = @min(u.rounds, m.rounds),
        };
    }
};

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
    limits: PlanLimits = .{},
    image: iprefs.ImagePrefs = .{},
};

/// Guide provenance recorded on `VersionRecord` when the prompt writer ran (`#61`).
pub const GuideRef = struct {
    id: []const u8,
    version: []const u8,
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
    model: []const u8 = "unknown",
    aspect: ?[]const u8 = null,
    tier: ?[]const u8 = null,
    w: u32 = 1024,
    h: u32 = 1024,
    seed: i64 = 0,
    steps: ?u32 = null,
    rgba: ?bool = null,
    loras: []const iprefs.VersionLora = &.{},
    /// Optional 0..1000 `[y0, x0, y1, x1]` local retouch region.
    region: ?[4]u32 = null,
    /// Linear edit depth (must stay `<= 2`).
    depth: u32 = 0,
    /// Lifecycle status: `"candidate" | "kept" | "dropped" | "final"`.
    status: []const u8 = "candidate",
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

/// Computes a canonical order-independent hash of a set of failed checklist IDs.
/// Two rejections with the exact same failed ID set (regardless of order or prose)
/// produce the exact same non-zero hash.
pub fn failedIdSetHash(gpa: Allocator, failed_ids: []const []const u8) Allocator.Error!u64 {
    if (failed_ids.len == 0) return 0;
    const sorted = try gpa.dupe([]const u8, failed_ids);
    defer gpa.free(sorted);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var h = std.hash.Wyhash.init(0x54_54_0001);
    var prev: ?[]const u8 = null;
    for (sorted) |id| {
        if (prev) |p| {
            if (std.mem.eql(u8, p, id)) continue;
        }
        h.update(id);
        h.update("\x00");
        prev = id;
    }
    const out = h.final();
    return if (out == 0) 1 else out;
}

/// Parses raw auditor LLM JSON output into a canonical `OwnedAudit`, filtering out any
/// checklist IDs listed in `left_ids` and deriving `failed_ids` deterministically.
pub fn parseAuditResponse(
    gpa: Allocator,
    iter_n: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!OwnedAudit {
    const trimmed = stripCodeFences(raw_reply);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.MalformedAudit;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const RawVerdict = struct {
        id: []const u8,
        pass: bool,
        note: []const u8 = "",
        bbox: ?[4]u32 = null,
    };
    const RawAudit = struct {
        accepted: ?bool = null,
        verdicts: ?[]const RawVerdict = null,
        summary: []const u8 = "",
        recommended_op: []const u8 = "edit",
    };

    const parsed = std.json.parseFromSlice(RawAudit, a, trimmed, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.MalformedAudit;
    const rec = try buildCanonicalAudit(a, iter_n, parsed.value, left_ids);
    return .{ .arena = arena, .record = rec };
}

/// Parses a pairwise comparison auditor reply (`{"winner":"A"|"B","reason":...,"a":...,"b":...}`)
/// into canonical `AuditRecord`s for both `iter_a` and `iter_b` (`#57.3`).
pub fn parsePairwiseAuditResponse(
    gpa: Allocator,
    iter_a: u32,
    iter_b: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!OwnedPairwiseAudit {
    const trimmed = stripCodeFences(raw_reply);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.MalformedAudit;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const RawPairwise = struct {
        winner: ?[]const u8 = null,
        reason: []const u8 = "",
        a: ?RawAuditShape = null,
        b: ?RawAuditShape = null,
    };
    const parsed = std.json.parseFromSlice(RawPairwise, a, trimmed, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.MalformedAudit;
    const w_str = parsed.value.winner orelse return error.MalformedAudit;
    const raw_a = parsed.value.a orelse return error.MalformedAudit;
    const raw_b = parsed.value.b orelse return error.MalformedAudit;

    const a_wins = if (std.ascii.eqlIgnoreCase(w_str, "A"))
        true
    else if (std.ascii.eqlIgnoreCase(w_str, "B"))
        false
    else
        return error.MalformedAudit;

    const winner_n: u32 = if (a_wins) iter_a else iter_b;
    const loser_n: u32 = if (a_wins) iter_b else iter_a;

    var rec_a = try buildCanonicalAudit(a, iter_a, raw_a, left_ids);
    var rec_b = try buildCanonicalAudit(a, iter_b, raw_b, left_ids);
    rec_a.compared_with = iter_b;
    rec_a.winner = winner_n;
    rec_b.compared_with = iter_a;
    rec_b.winner = winner_n;

    return .{
        .arena = arena,
        .winner_n = winner_n,
        .loser_n = loser_n,
        .reason = parsed.value.reason,
        .a = rec_a,
        .b = rec_b,
    };
}

const RawVerdictShape = struct {
    id: []const u8,
    pass: bool,
    note: []const u8 = "",
    bbox: ?[4]u32 = null,
};

const RawAuditShape = struct {
    accepted: ?bool = null,
    verdicts: ?[]const RawVerdictShape = null,
    summary: []const u8 = "",
    recommended_op: []const u8 = "edit",
};

fn buildCanonicalAudit(
    a: Allocator,
    iter_n: u32,
    raw: anytype,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!AuditRecord {
    const accepted_raw = raw.accepted orelse return error.MalformedAudit;
    const raw_verdicts = raw.verdicts orelse return error.MalformedAudit;

    var verdicts: std.ArrayList(AuditVerdict) = .empty;
    errdefer verdicts.deinit(a);
    var failed: std.ArrayList([]const u8) = .empty;
    errdefer failed.deinit(a);

    for (raw_verdicts) |rv| {
        const clean_id = std.mem.trim(u8, rv.id, " \t\r\n");
        if (clean_id.len == 0) continue;
        if (isInList(left_ids, clean_id)) continue;
        const clean_bbox: ?[4]u32 = if (rv.bbox) |b|
            if (b[0] < b[2] and b[1] < b[3] and b[2] <= 1000 and b[3] <= 1000) b else null
        else
            null;
        try verdicts.append(a, .{
            .id = clean_id,
            .pass = rv.pass,
            .note = rv.note,
            .bbox = clean_bbox,
        });
        if (!rv.pass) try failed.append(a, clean_id);
    }

    std.mem.sort([]const u8, failed.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);
    var unique_len: usize = 0;
    for (failed.items) |id| {
        if (unique_len == 0 or !std.mem.eql(u8, failed.items[unique_len - 1], id)) {
            failed.items[unique_len] = id;
            unique_len += 1;
        }
    }
    failed.shrinkRetainingCapacity(unique_len);

    const effective_accepted = if (verdicts.items.len > 0)
        (failed.items.len == 0)
    else
        accepted_raw;

    return .{
        .v = 1,
        .n = iter_n,
        .accepted = effective_accepted,
        .verdicts = try verdicts.toOwnedSlice(a),
        .failed_ids = try failed.toOwnedSlice(a),
        .summary = raw.summary,
        .recommended_op = raw.recommended_op,
    };
}

/// Replaces `image` preferences in `plan.json` (preserving `limits` and `checklist`)
/// and updates `tracker` BEFORE the first tool runs (`#60`).
pub fn applyTurnImagePrefs(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    tracker: *v1.DirectorTracker,
    merged_prefs: iprefs.ImagePrefs,
    fallback_request: []const u8,
) Allocator.Error!void {
    try tracker.setImagePrefs(gpa, merged_prefs);

    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        var updated = plan.record;
        updated.image = merged_prefs;
        savePlan(gpa, backend, sid, updated) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnImagePrefs savePlan failed: {t}", .{err});
        };
    } else {
        savePlan(gpa, backend, sid, .{
            .v = 1,
            .request = fallback_request,
            .checklist = &.{},
            .limits = tracker.user_limits,
            .image = merged_prefs,
        }) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnImagePrefs initial plan save failed: {t}", .{err});
        };
    }
}

/// Replaces `limits` in `plan.json` (creating a minimal plan stub if none exists yet)
/// BEFORE the first tool runs when a turn specifies user `limits` (`#57.4`).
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

    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        var updated = plan.record;
        updated.limits = lim;
        savePlan(gpa, backend, sid, updated) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnLimits savePlan failed: {t}", .{err});
        };
    } else {
        savePlan(gpa, backend, sid, .{
            .v = 1,
            .request = fallback_request,
            .checklist = &.{},
            .limits = lim,
        }) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnLimits initial plan save failed: {t}", .{err});
        };
    }
}

/// Formats a concise per-turn directive telling the model the user's hard limits
/// at the start of the turn without mutating the position-0 system prompt (`#57.4`).
pub fn formatLimitsDirective(gpa: Allocator, lim: PlanLimits) Allocator.Error![]u8 {
    const n = lim.normalized();
    return gpa.print(
        "\n[USER LIMITS (hard ceiling — you may use less, never more): drafts<={d}, check={}, rounds<={d}{s}{s}]",
        .{
            n.drafts,
            n.check,
            n.rounds,
            if (!n.check) "; check=false: do NOT call audit_image" else "",
            if (n.rounds == 0) "; rounds=0: never retouch autonomously after an audit" else "",
        },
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

    if (try loadPlan(gpa, backend, sid)) |plan_val| {
        var plan = plan_val;
        defer plan.deinit();
        const lim = plan.record.limits.normalized();
        tracker.limits = lim;
        tracker.user_limits = lim;
        try tracker.setImagePrefs(gpa, plan.record.image);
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
                if (rec.value.compared_with != null) {
                    if (rec.value.winner) |w| {
                        if (rec.value.n != w) continue;
                    }
                }
                const h = try failedIdSetHash(gpa, rec.value.failed_ids);
                _ = tracker.recordAuditHash(rec.value.n, rec.value.accepted, h);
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
            if (rec.value.compared_with != null) {
                if (rec.value.winner) |w| {
                    if (rec.value.n != w) continue;
                }
            }
            const h = try failedIdSetHash(gpa, rec.value.failed_ids);
            _ = tracker.recordAuditHash(rec.value.n, rec.value.accepted, h);
        }
    }
}

fn applyVersionToTracker(gpa: Allocator, tracker: *v1.DirectorTracker, rec: VersionRecord) Allocator.Error!void {
    const parent_iter: ?u32 = if (rec.parents.len > 0)
        std.fmt.parseInt(u32, rec.parents[0], 10) catch null
    else
        null;
    const seed_u64: u64 = if (rec.seed >= 0) @intCast(rec.seed) else 0;
    try tracker.recordWithMeta(gpa, rec.n, rec.prompt, seed_u64, rec.w, rec.h, parent_iter, rec.depth, rec.aspect);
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
        model: []const u8 = "unknown",
        aspect: ?[]const u8 = null,
        tier: ?[]const u8 = null,
        w: ?u32 = null,
        h: ?u32 = null,
        width: ?u32 = null,
        height: ?u32 = null,
        seed: i64 = 0,
        steps: ?u32 = null,
        rgba: ?bool = null,
        loras: []const iprefs.VersionLora = &.{},
        region: ?[4]u32 = null,
        depth: ?u32 = null,
        status: []const u8 = "candidate",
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
        .model = f.model,
        .aspect = f.aspect,
        .tier = f.tier,
        .w = f.w orelse f.width orelse 1024,
        .h = f.h orelse f.height orelse 1024,
        .seed = f.seed,
        .steps = f.steps,
        .rgba = f.rgba,
        .loras = f.loras,
        .region = f.region,
        .depth = f.depth orelse 0,
        .status = f.status,
    };
}

fn stripCodeFences(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "```")) {
        if (std.mem.findScalar(u8, s, '\n')) |nl| {
            s = s[nl + 1 ..];
        }
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, s, " \t\r\n"), "```")) {
            s = std.mem.trimEnd(u8, s, " \t\r\n");
            s = s[0 .. s.len - 3];
        }
        s = std.mem.trim(u8, s, " \t\r\n");
    }
    return s;
}

fn isInList(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(item, needle)) return true;
    }
    return false;
}

test "director_store #54: rebuild matches live tracker, stop rule on IDs, malformed audit, leave defect & legacy session" {
    const gpa = std.testing.allocator;

    // 1. Stop rule on failed ID set (two differently worded rejections with same failed IDs).
    const a1_raw =
        \\{"accepted":false,"verdicts":[{"id":"c1","pass":true,"note":"ok","bbox":null},{"id":"c2","pass":false,"note":"text misspelled","bbox":[10,20,100,400]}],"summary":"bad text","recommended_op":"edit"}
    ;
    const a2_raw =
        \\{"accepted":false,"verdicts":[{"id":"c2","pass":false,"note":"completely different wording about typography","bbox":[12,22,102,405]},{"id":"c1","pass":true,"note":"looks fine","bbox":null}],"summary":"still wrong letters","recommended_op":"region"}
    ;
    var aud1 = try parseAuditResponse(gpa, 1, a1_raw, &.{});
    defer aud1.deinit();
    var aud2 = try parseAuditResponse(gpa, 2, a2_raw, &.{});
    defer aud2.deinit();
    try std.testing.expect(!aud1.record.accepted);
    try std.testing.expect(!aud2.record.accepted);

    const h1 = try failedIdSetHash(gpa, aud1.record.failed_ids);
    const h2 = try failedIdSetHash(gpa, aud2.record.failed_ids);
    try std.testing.expectEqual(h1, h2);

    var live: v1.DirectorTracker = .{};
    defer live.deinit(gpa);
    live.limits = .{ .drafts = 4, .check = true, .rounds = 2 };
    try live.record(gpa, 1, "poster prompt", 42, 1024, 1024, null);
    try live.record(gpa, 2, "fix title", 43, 1024, 1024, 1);
    try std.testing.expect(!live.recordAuditHash(1, aud1.record.accepted, h1));
    try std.testing.expect(live.recordAuditHash(2, aud2.record.accepted, h2));

    // 2. Persist to MockBackend and rebuild from disk -> must equal live tracker!
    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    try savePlan(gpa, mock.backend(), "s-1", .{
        .request = "coffee poster",
        .checklist = &.{
            .{ .id = "c1", .text = "steaming cup" },
            .{ .id = "c2", .text = "title says CAFE" },
        },
        .limits = live.limits,
    });
    try mock.backend().putArtifact(gpa, "s-1", "iters/iter_01.png", "PNG1");
    try mock.backend().putArtifact(gpa, "s-1", "iters/iter_02.png", "PNG2");
    try saveVersionRecord(gpa, mock.backend(), "s-1", .{
        .n = 1,
        .op = "generate",
        .parents = &.{},
        .prompt = "poster prompt",
        .model = "ideogram-4.6",
        .w = 1024,
        .h = 1024,
        .seed = 42,
        .depth = 0,
    });
    try saveVersionRecord(gpa, mock.backend(), "s-1", .{
        .n = 2,
        .op = "region",
        .parents = &.{"1"},
        .prompt = "fix title",
        .model = "qwen-image-2.1-turbo",
        .w = 1024,
        .h = 1024,
        .seed = 43,
        .region = .{ 10, 20, 100, 400 },
        .depth = 1,
    });
    try saveAuditRecord(gpa, mock.backend(), "s-1", aud1.record);
    try saveAuditRecord(gpa, mock.backend(), "s-1", aud2.record);

    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-1", &rebuilt);

    try std.testing.expectEqual(live.limits.drafts, rebuilt.limits.drafts);
    try std.testing.expectEqual(live.limits.rounds, rebuilt.limits.rounds);
    try std.testing.expectEqual(live.iters.items.len, rebuilt.iters.items.len);
    try std.testing.expectEqual(live.iters.items[1].edit_depth, rebuilt.iters.items[1].edit_depth);
    try std.testing.expectEqual(live.findDuplicate("poster prompt", 42, 1024, 1024), rebuilt.findDuplicate("poster prompt", 42, 1024, 1024));
    try std.testing.expectEqual(live.stale_reject_streak, rebuilt.stale_reject_streak);
    try std.testing.expectEqual(live.last_issue_hash, rebuilt.last_issue_hash);

    // 3. `leave` defect excludes `c2` from audit -> becomes accepted!
    try addLeftDefect(gpa, mock.backend(), "s-1", "c2");
    var left = try loadLeftDefects(gpa, mock.backend(), "s-1");
    defer left.deinit();
    try std.testing.expect(left.contains("c2"));
    var aud_left = try parseAuditResponse(gpa, 2, a2_raw, left.ids);
    defer aud_left.deinit();
    try std.testing.expect(aud_left.record.accepted);
    try std.testing.expectEqual(@as(usize, 0), aud_left.record.failed_ids.len);

    // 4. Malformed audit returns error.MalformedAudit cleanly.
    try std.testing.expectError(error.MalformedAudit, parseAuditResponse(gpa, 1, "not json at all", &.{}));
    try std.testing.expectError(error.MalformedAudit, parseAuditResponse(gpa, 1, "{\"summary\":\"missing fields\"}", &.{}));

    // 5. Legacy session without any JSON records still rebuilds safely.
    var legacy_mock: v1.MockBackend = .{ .gpa = gpa };
    defer legacy_mock.deinit();
    try legacy_mock.backend().putArtifact(gpa, "s-old", "iters/iter_01.png", "PNG");
    var legacy_tr: v1.DirectorTracker = .{};
    defer legacy_tr.deinit(gpa);
    try rebuildTrackerFromArtifacts(gpa, legacy_mock.backend(), "s-old", &legacy_tr);
    try std.testing.expectEqual(@as(usize, 1), legacy_tr.iters.items.len);
}
