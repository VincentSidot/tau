//! Tolerant JSON audit parser with per-verdict salvage (`#72.1`), pairwise comparison
//! parsing (`#57.3`), canonical failed-ID-set hashing (`#54`), and strict active-checklist
//! completeness verification + retry merge (`#121`).

const std = @import("std");
const dstore = @import("director_store.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.imagine);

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

/// Parses raw auditor LLM JSON output into a canonical `OwnedAudit` without requiring
/// a specific active checklist ID set (backwards-compatible helper).
pub fn parseAuditResponse(
    gpa: Allocator,
    iter_n: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.OwnedAudit {
    return parseAuditResponseWithChecklist(gpa, iter_n, raw_reply, left_ids, &.{});
}

/// Parses raw auditor LLM JSON output into a canonical `OwnedAudit` (`#54`, `#72.1`, `#121`):
/// - Keeps every valid verdict even when outer JSON was cut mid-stream.
/// - Checks every ID in `active_ids`; any active ID missing a verdict is listed in
///   `unjudged_ids` (neither passed nor failed) and forces `accepted = false`.
pub fn parseAuditResponseWithChecklist(
    gpa: Allocator,
    iter_n: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
    active_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.OwnedAudit {
    log.debug("raw auditor reply ({d} bytes)", .{raw_reply.len});
    const trimmed = stripCodeFences(raw_reply);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.MalformedAudit;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .allocate = .alloc_always })) |parsed| {
        if (parsed.value == .object) {
            const rec = try buildCanonicalAuditFromObj(a, iter_n, parsed.value.object, left_ids, active_ids);
            return .{ .arena = arena, .record = rec };
        }
    } else |err| {
        log.debug("full auditor JSON parse failed ({t}); attempting per-verdict salvage", .{err});
    }

    const salvaged = try salvageVerdictsFromRaw(a, iter_n, trimmed, left_ids, active_ids);
    if (salvaged) |rec| {
        return .{ .arena = arena, .record = rec };
    }
    return error.MalformedAudit;
}

/// Parses a pairwise comparison auditor reply without requiring an explicit checklist ID set.
pub fn parsePairwiseAuditResponse(
    gpa: Allocator,
    iter_a: u32,
    iter_b: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.OwnedPairwiseAudit {
    return parsePairwiseAuditResponseWithChecklist(gpa, iter_a, iter_b, raw_reply, left_ids, &.{});
}

/// Parses a pairwise comparison auditor reply (`{"winner":"A"|"B","reason":...,"a":...,"b":...}`)
/// enforcing completeness against `active_ids` and salvaging partial verdicts when cut (`#57.3`, `#72.1`, `#121`).
pub fn parsePairwiseAuditResponseWithChecklist(
    gpa: Allocator,
    iter_a: u32,
    iter_b: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
    active_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.OwnedPairwiseAudit {
    log.debug("raw pairwise auditor reply ({d} bytes)", .{raw_reply.len});
    const trimmed = stripCodeFences(raw_reply);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.MalformedAudit;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .allocate = .alloc_always })) |parsed| {
        if (parsed.value == .object) {
            const root = parsed.value.object;
            const w_val = root.get("winner") orelse return error.MalformedAudit;
            if (w_val != .string) return error.MalformedAudit;
            const a_wins = if (std.ascii.eqlIgnoreCase(w_val.string, "A"))
                true
            else if (std.ascii.eqlIgnoreCase(w_val.string, "B"))
                false
            else
                return error.MalformedAudit;

            const obj_a = root.get("a") orelse return error.MalformedAudit;
            const obj_b = root.get("b") orelse return error.MalformedAudit;
            if (obj_a != .object or obj_b != .object) return error.MalformedAudit;

            const reason: []const u8 = if (root.get("reason")) |rv| (if (rv == .string) rv.string else "") else "";
            const winner_n: u32 = if (a_wins) iter_a else iter_b;
            const loser_n: u32 = if (a_wins) iter_b else iter_a;

            var rec_a = try buildCanonicalAuditFromObj(a, iter_a, obj_a.object, left_ids, active_ids);
            var rec_b = try buildCanonicalAuditFromObj(a, iter_b, obj_b.object, left_ids, active_ids);
            rec_a.compared_with = iter_b;
            rec_a.winner = winner_n;
            rec_b.compared_with = iter_a;
            rec_b.winner = winner_n;

            return .{
                .arena = arena,
                .winner_n = winner_n,
                .loser_n = loser_n,
                .reason = reason,
                .a = rec_a,
                .b = rec_b,
            };
        }
    } else |err| {
        log.debug("full pairwise auditor JSON parse failed ({t}); attempting partial salvage", .{err});
    }

    if (try salvagePairwiseFromRaw(a, iter_a, iter_b, trimmed, left_ids, active_ids)) |res| {
        return .{
            .arena = arena,
            .winner_n = res.winner_n,
            .loser_n = res.loser_n,
            .reason = res.reason,
            .a = res.a,
            .b = res.b,
        };
    }
    return error.MalformedAudit;
}

/// Builds an incomplete `OwnedAudit` when a cut reply yielded zero valid verdicts (`#121`).
pub fn makeIncompleteAudit(
    gpa: Allocator,
    iter_n: u32,
    active_ids: []const []const u8,
    summary: []const u8,
) Allocator.Error!dstore.OwnedAudit {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const unj = try dupeStringSlice(a, active_ids);
    return .{
        .arena = arena,
        .record = .{
            .v = 1,
            .n = iter_n,
            .accepted = false,
            .verdicts = &.{},
            .failed_ids = &.{},
            .unjudged_ids = if (unj.len > 0) unj else null,
            .summary = try a.dupe(u8, summary),
            .recommended_op = "edit",
        },
    };
}

/// Builds an incomplete `OwnedPairwiseAudit` when a cut pairwise reply yielded zero valid verdicts (`#121`).
pub fn makeIncompletePairwise(
    gpa: Allocator,
    iter_a: u32,
    iter_b: u32,
    active_ids: []const []const u8,
    summary: []const u8,
) Allocator.Error!dstore.OwnedPairwiseAudit {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const unj_a = try dupeStringSlice(a, active_ids);
    const unj_b = try dupeStringSlice(a, active_ids);
    const sum_dup = try a.dupe(u8, summary);
    return .{
        .arena = arena,
        .winner_n = iter_a,
        .loser_n = iter_b,
        .reason = sum_dup,
        .a = .{
            .v = 1,
            .n = iter_a,
            .accepted = false,
            .verdicts = &.{},
            .failed_ids = &.{},
            .unjudged_ids = if (unj_a.len > 0) unj_a else null,
            .summary = sum_dup,
            .recommended_op = "edit",
            .compared_with = iter_b,
            .winner = iter_a,
        },
        .b = .{
            .v = 1,
            .n = iter_b,
            .accepted = false,
            .verdicts = &.{},
            .failed_ids = &.{},
            .unjudged_ids = if (unj_b.len > 0) unj_b else null,
            .summary = sum_dup,
            .recommended_op = "edit",
            .compared_with = iter_a,
            .winner = iter_a,
        },
    };
}

/// Merges retry verdicts (`extra`) into a partial first-pass `AuditRecord` (`base`) and
/// recomputes `failed_ids`, `unjudged_ids`, `accepted`, and `recommended_op` (`#121`).
pub fn mergeAuditVerdicts(
    gpa: Allocator,
    base: dstore.AuditRecord,
    extra: dstore.AuditRecord,
    active_ids: []const []const u8,
) Allocator.Error!dstore.OwnedAudit {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const merged = try mergeRecordIntoArena(a, base, extra, active_ids);
    return .{ .arena = arena, .record = merged };
}

/// Merges retry pairwise verdicts into a partial first-pass `OwnedPairwiseAudit` (`#121`).
pub fn mergePairwiseAudits(
    gpa: Allocator,
    base: dstore.OwnedPairwiseAudit,
    extra: dstore.OwnedPairwiseAudit,
    active_ids: []const []const u8,
) Allocator.Error!dstore.OwnedPairwiseAudit {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var ma = try mergeRecordIntoArena(a, base.a, extra.a, active_ids);
    var mb = try mergeRecordIntoArena(a, base.b, extra.b, active_ids);

    const winner_n = if (extra.reason.len > 0 and !std.mem.eql(u8, extra.reason, "partial pairwise audit salvaged"))
        extra.winner_n
    else
        base.winner_n;
    const loser_n = if (winner_n == ma.n) mb.n else ma.n;
    const reason_src = if (extra.reason.len > 0 and !std.mem.eql(u8, extra.reason, "partial pairwise audit salvaged"))
        extra.reason
    else
        base.reason;

    ma.compared_with = mb.n;
    ma.winner = winner_n;
    mb.compared_with = ma.n;
    mb.winner = winner_n;

    return .{
        .arena = arena,
        .winner_n = winner_n,
        .loser_n = loser_n,
        .reason = try a.dupe(u8, reason_src),
        .a = ma,
        .b = mb,
    };
}

fn mergeRecordIntoArena(
    a: Allocator,
    base: dstore.AuditRecord,
    extra: dstore.AuditRecord,
    active_ids: []const []const u8,
) Allocator.Error!dstore.AuditRecord {
    var verdicts: std.ArrayList(dstore.AuditVerdict) = .empty;
    errdefer verdicts.deinit(a);
    var failed: std.ArrayList([]const u8) = .empty;
    errdefer failed.deinit(a);

    for (base.verdicts) |vd| {
        const dup_v = dstore.AuditVerdict{
            .id = try a.dupe(u8, vd.id),
            .pass = vd.pass,
            .note = try a.dupe(u8, vd.note),
            .bbox = vd.bbox,
        };
        try verdicts.append(a, dup_v);
        if (!dup_v.pass) try failed.append(a, dup_v.id);
    }
    for (extra.verdicts) |vd| {
        if (hasVerdictForId(verdicts.items, vd.id)) continue;
        const dup_v = dstore.AuditVerdict{
            .id = try a.dupe(u8, vd.id),
            .pass = vd.pass,
            .note = try a.dupe(u8, vd.note),
            .bbox = vd.bbox,
        };
        try verdicts.append(a, dup_v);
        if (!dup_v.pass) try failed.append(a, dup_v.id);
    }

    const summary_src = if (extra.summary.len > 0 and !std.mem.eql(u8, extra.summary, "partial audit salvaged"))
        extra.summary
    else
        base.summary;
    const rec_op_src = if (!std.mem.eql(u8, extra.recommended_op, "accept") and extra.recommended_op.len > 0)
        extra.recommended_op
    else
        base.recommended_op;

    return finalizeAudit(
        a,
        base.n,
        &verdicts,
        &failed,
        null,
        try a.dupe(u8, summary_src),
        try a.dupe(u8, rec_op_src),
        active_ids,
    );
}

fn buildCanonicalAuditFromObj(
    a: Allocator,
    iter_n: u32,
    obj: std.json.ObjectMap,
    left_ids: []const []const u8,
    active_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.AuditRecord {
    const accepted_opt: ?bool = if (obj.get("accepted")) |av| (if (av == .bool) av.bool else null) else null;
    const summary: []const u8 = if (obj.get("summary")) |sv| (if (sv == .string) sv.string else "") else "";
    const rec_op: []const u8 = if (obj.get("recommended_op")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else "edit") else "edit";

    var verdicts: std.ArrayList(dstore.AuditVerdict) = .empty;
    errdefer verdicts.deinit(a);
    var failed: std.ArrayList([]const u8) = .empty;
    errdefer failed.deinit(a);

    var had_verdicts_array = false;
    var raw_verdict_count: usize = 0;
    if (obj.get("verdicts")) |vv| {
        if (vv == .array) {
            had_verdicts_array = true;
            raw_verdict_count = vv.array.items.len;
            for (vv.array.items) |item| {
                if (parseSingleVerdict(item, left_ids)) |vd| {
                    if (!hasVerdictForId(verdicts.items, vd.id)) {
                        try verdicts.append(a, vd);
                        if (!vd.pass) try failed.append(a, vd.id);
                    }
                }
            }
        }
    }

    if (verdicts.items.len == 0) {
        if (!(accepted_opt != null and had_verdicts_array and raw_verdict_count == 0)) {
            return error.MalformedAudit;
        }
    }

    return finalizeAudit(a, iter_n, &verdicts, &failed, accepted_opt, summary, rec_op, active_ids);
}

fn parseSingleVerdict(item: std.json.Value, left_ids: []const []const u8) ?dstore.AuditVerdict {
    if (item != .object) return null;
    const o = item.object;
    const id_v = o.get("id") orelse return null;
    if (id_v != .string) return null;
    const clean_id = std.mem.trim(u8, id_v.string, " \t\r\n");
    if (clean_id.len == 0) return null;
    if (isInList(left_ids, clean_id)) return null;

    const pass_v = o.get("pass") orelse return null;
    if (pass_v != .bool) return null;

    const note: []const u8 = if (o.get("note")) |nv| (if (nv == .string) nv.string else "") else "";
    const bbox = parseOptionalBbox(o.get("bbox"));
    return .{
        .id = clean_id,
        .pass = pass_v.bool,
        .note = note,
        .bbox = bbox,
    };
}

fn parseOptionalBbox(val_opt: ?std.json.Value) ?[4]u32 {
    const val = val_opt orelse return null;
    if (val != .array or val.array.items.len != 4) return null;
    var b: [4]u32 = undefined;
    for (val.array.items, 0..) |c, i| {
        const n: i64 = switch (c) {
            .integer => |iv| iv,
            .float => |fv| if (std.math.isFinite(fv)) @intFromFloat(@round(fv)) else return null,
            else => return null,
        };
        if (n < 0 or n > 1000) return null;
        b[i] = @intCast(n);
    }
    if (b[0] < b[2] and b[1] < b[3]) return b;
    return null;
}

fn salvageVerdictsFromSlice(
    a: Allocator,
    raw: []const u8,
    left_ids: []const []const u8,
    verdicts: *std.ArrayList(dstore.AuditVerdict),
    failed: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const v_pos = std.mem.find(u8, raw, "\"verdicts\"") orelse return;
    const arr_start = std.mem.findScalarPos(u8, raw, v_pos, '[') orelse return;

    var i: usize = arr_start + 1;
    while (i < raw.len) {
        while (i < raw.len and raw[i] != '{' and raw[i] != ']') : (i += 1) {}
        if (i >= raw.len or raw[i] == ']') break;
        const obj_start = i;
        var depth: usize = 0;
        var in_str = false;
        var esc = false;
        while (i < raw.len) : (i += 1) {
            const ch = raw[i];
            if (in_str) {
                if (esc) {
                    esc = false;
                } else if (ch == '\\') {
                    esc = true;
                } else if (ch == '"') {
                    in_str = false;
                }
                continue;
            }
            if (ch == '"') {
                in_str = true;
            } else if (ch == '{') {
                depth += 1;
            } else if (ch == '}') {
                depth -|= 1;
                if (depth == 0) {
                    i += 1;
                    break;
                }
            }
        }
        if (depth != 0) break;
        const slice = raw[obj_start..i];
        if (std.json.parseFromSlice(std.json.Value, a, slice, .{ .allocate = .alloc_always })) |vp| {
            if (parseSingleVerdict(vp.value, left_ids)) |vd| {
                if (!hasVerdictForId(verdicts.items, vd.id)) {
                    try verdicts.append(a, vd);
                    if (!vd.pass) try failed.append(a, vd.id);
                }
            }
        } else |err| {
            log.debug("skipping malformed salvaged verdict object: {t}", .{err});
        }
    }
}

fn salvageVerdictsFromRaw(
    a: Allocator,
    iter_n: u32,
    raw: []const u8,
    left_ids: []const []const u8,
    active_ids: []const []const u8,
) Allocator.Error!?dstore.AuditRecord {
    var verdicts: std.ArrayList(dstore.AuditVerdict) = .empty;
    errdefer verdicts.deinit(a);
    var failed: std.ArrayList([]const u8) = .empty;
    errdefer failed.deinit(a);

    try salvageVerdictsFromSlice(a, raw, left_ids, &verdicts, &failed);
    if (verdicts.items.len == 0) return null;
    return try finalizeAudit(a, iter_n, &verdicts, &failed, null, "partial audit salvaged", "edit", active_ids);
}

const SalvagedPairwise = struct {
    winner_n: u32,
    loser_n: u32,
    reason: []const u8,
    a: dstore.AuditRecord,
    b: dstore.AuditRecord,
};

fn salvagePairwiseFromRaw(
    a: Allocator,
    iter_a: u32,
    iter_b: u32,
    raw: []const u8,
    left_ids: []const []const u8,
    active_ids: []const []const u8,
) Allocator.Error!?SalvagedPairwise {
    const pos_a = std.mem.find(u8, raw, "\"a\"");
    const pos_b = std.mem.find(u8, raw, "\"b\"");
    if (pos_a == null and pos_b == null) return null;

    const slice_a: []const u8 = if (pos_a) |pa| blk: {
        const end_a = if (pos_b) |pb| (if (pb > pa) pb else raw.len) else raw.len;
        break :blk raw[pa..end_a];
    } else "";
    const slice_b: []const u8 = if (pos_b) |pb| blk: {
        const end_b = if (pos_a) |pa| (if (pa > pb) pa else raw.len) else raw.len;
        break :blk raw[pb..end_b];
    } else "";

    var va: std.ArrayList(dstore.AuditVerdict) = .empty;
    errdefer va.deinit(a);
    var fa: std.ArrayList([]const u8) = .empty;
    errdefer fa.deinit(a);
    var vb: std.ArrayList(dstore.AuditVerdict) = .empty;
    errdefer vb.deinit(a);
    var fb: std.ArrayList([]const u8) = .empty;
    errdefer fb.deinit(a);
    if (slice_a.len > 0) try salvageVerdictsFromSlice(a, slice_a, left_ids, &va, &fa);
    if (slice_b.len > 0) try salvageVerdictsFromSlice(a, slice_b, left_ids, &vb, &fb);
    if (va.items.len == 0 and vb.items.len == 0) return null;

    var rec_a = try finalizeAudit(a, iter_a, &va, &fa, null, "partial pairwise audit salvaged", "edit", active_ids);
    var rec_b = try finalizeAudit(a, iter_b, &vb, &fb, null, "partial pairwise audit salvaged", "edit", active_ids);
    const a_wins = std.mem.find(u8, raw, "\"winner\":\"B\"") == null and
        std.mem.find(u8, raw, "\"winner\": \"B\"") == null;
    const winner_n = if (a_wins) iter_a else iter_b;
    const loser_n = if (a_wins) iter_b else iter_a;
    rec_a.compared_with = iter_b;
    rec_a.winner = winner_n;
    rec_b.compared_with = iter_a;
    rec_b.winner = winner_n;
    return .{
        .winner_n = winner_n,
        .loser_n = loser_n,
        .reason = "partial pairwise audit salvaged",
        .a = rec_a,
        .b = rec_b,
    };
}

fn finalizeAudit(
    a: Allocator,
    iter_n: u32,
    verdicts: *std.ArrayList(dstore.AuditVerdict),
    failed: *std.ArrayList([]const u8),
    accepted_opt: ?bool,
    summary: []const u8,
    rec_op: []const u8,
    active_ids: []const []const u8,
) Allocator.Error!dstore.AuditRecord {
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

    // `#121`: Every active checklist item MUST have a verdict before the review can be accepted.
    // Missing items are recorded in `unjudged_ids` (neither passed nor failed).
    var unjudged: std.ArrayList([]const u8) = .empty;
    errdefer unjudged.deinit(a);
    for (active_ids) |aid| {
        if (!hasVerdictForId(verdicts.items, aid) and !isInList(unjudged.items, aid)) {
            try unjudged.append(a, try a.dupe(u8, aid));
        }
    }
    const has_unjudged = unjudged.items.len > 0;

    const effective_accepted = if (has_unjudged)
        false
    else if (verdicts.items.len > 0)
        (failed.items.len == 0)
    else if (active_ids.len > 0)
        false
    else
        (accepted_opt orelse false);

    const eff_op: []const u8 = if (effective_accepted)
        "accept"
    else if (std.mem.eql(u8, rec_op, "accept") or rec_op.len == 0)
        "edit"
    else
        rec_op;

    return .{
        .v = 1,
        .n = iter_n,
        .accepted = effective_accepted,
        .verdicts = try verdicts.toOwnedSlice(a),
        .failed_ids = try failed.toOwnedSlice(a),
        .unjudged_ids = if (has_unjudged) try unjudged.toOwnedSlice(a) else null,
        .summary = summary,
        .recommended_op = eff_op,
    };
}

fn hasVerdictForId(verdicts: []const dstore.AuditVerdict, id: []const u8) bool {
    for (verdicts) |vd| {
        if (std.ascii.eqlIgnoreCase(vd.id, id)) return true;
    }
    return false;
}

fn dupeStringSlice(a: Allocator, src: []const []const u8) Allocator.Error![]const []const u8 {
    if (src.len == 0) return &.{};
    const out = try a.alloc([]const u8, src.len);
    for (src, 0..) |s, i| out[i] = try a.dupe(u8, s);
    return out;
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
