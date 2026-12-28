//! Tolerant JSON audit parser with per-verdict salvage (`#72.1`), pairwise comparison
//! parsing (`#57.3`), and canonical failed-ID-set hashing (`#54`).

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

/// Parses raw auditor LLM JSON output into a canonical `OwnedAudit` (`#54`, `#72.1`):
/// - Logs the entire raw auditor reply at debug level so truncation/formatting causes are visible.
/// - Tolerates one or more broken verdict entries (wrong bbox type/length, missing fields, or
///   mid-JSON truncation) by keeping every valid verdict and deriving `accepted` from them.
/// - Returns `error.MalformedAudit` ONLY when zero valid verdicts survive (and no valid `accepted`
///   with an explicit empty `verdicts` array was present).
pub fn parseAuditResponse(
    gpa: Allocator,
    iter_n: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.OwnedAudit {
    log.debug("raw auditor reply ({d} bytes): {s}", .{ raw_reply.len, raw_reply });
    const trimmed = stripCodeFences(raw_reply);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.MalformedAudit;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Primary path: full JSON value parse (tolerates broken individual verdicts inside `verdicts[]`).
    if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .allocate = .alloc_always })) |parsed| {
        if (parsed.value == .object) {
            const rec = try buildCanonicalAuditFromObj(a, iter_n, parsed.value.object, left_ids);
            return .{ .arena = arena, .record = rec };
        }
    } else |err| {
        log.debug("full auditor JSON parse failed ({t}); attempting per-verdict salvage", .{err});
    }

    // Salvage path (`#72.1`): outer JSON was truncated or had a syntax error inside one verdict.
    // Scan inside `"verdicts":[...]` and keep every complete valid `{...}` verdict object.
    const salvaged = try salvageVerdictsFromRaw(a, iter_n, trimmed, left_ids);
    if (salvaged) |rec| {
        return .{ .arena = arena, .record = rec };
    }
    return error.MalformedAudit;
}

/// Parses a pairwise comparison auditor reply (`{"winner":"A"|"B","reason":...,"a":...,"b":...}`)
/// into canonical `AuditRecord`s for both `iter_a` and `iter_b` (`#57.3`, `#72.1`).
pub fn parsePairwiseAuditResponse(
    gpa: Allocator,
    iter_a: u32,
    iter_b: u32,
    raw_reply: []const u8,
    left_ids: []const []const u8,
) (Allocator.Error || error{MalformedAudit})!dstore.OwnedPairwiseAudit {
    log.debug("raw pairwise auditor reply ({d} bytes): {s}", .{ raw_reply.len, raw_reply });
    const trimmed = stripCodeFences(raw_reply);
    if (trimmed.len == 0 or trimmed[0] != '{') return error.MalformedAudit;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{
        .allocate = .alloc_always,
    }) catch return error.MalformedAudit;
    if (parsed.value != .object) return error.MalformedAudit;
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

    var rec_a = try buildCanonicalAuditFromObj(a, iter_a, obj_a.object, left_ids);
    var rec_b = try buildCanonicalAuditFromObj(a, iter_b, obj_b.object, left_ids);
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

fn buildCanonicalAuditFromObj(
    a: Allocator,
    iter_n: u32,
    obj: std.json.ObjectMap,
    left_ids: []const []const u8,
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
                    try verdicts.append(a, vd);
                    if (!vd.pass) try failed.append(a, vd.id);
                }
            }
        }
    }

    // Refuse ONLY when zero verdicts survived AND there wasn't an explicit valid `accepted` + empty `verdicts` array.
    if (verdicts.items.len == 0) {
        if (!(accepted_opt != null and had_verdicts_array and raw_verdict_count == 0)) {
            return error.MalformedAudit;
        }
    }

    return finalizeAudit(a, iter_n, &verdicts, &failed, accepted_opt, summary, rec_op);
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

fn salvageVerdictsFromRaw(
    a: Allocator,
    iter_n: u32,
    raw: []const u8,
    left_ids: []const []const u8,
) Allocator.Error!?dstore.AuditRecord {
    const v_pos = std.mem.find(u8, raw, "\"verdicts\"") orelse return null;
    const arr_start = std.mem.findScalarPos(u8, raw, v_pos, '[') orelse return null;

    var verdicts: std.ArrayList(dstore.AuditVerdict) = .empty;
    errdefer verdicts.deinit(a);
    var failed: std.ArrayList([]const u8) = .empty;
    errdefer failed.deinit(a);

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
        if (depth != 0) break; // Truncated final object; stop and keep all earlier valid verdicts.
        const slice = raw[obj_start..i];
        if (std.json.parseFromSlice(std.json.Value, a, slice, .{ .allocate = .alloc_always })) |vp| {
            if (parseSingleVerdict(vp.value, left_ids)) |vd| {
                try verdicts.append(a, vd);
                if (!vd.pass) try failed.append(a, vd.id);
            }
        } else |err| {
            log.debug("skipping malformed salvaged verdict object: {t}", .{err});
        }
    }

    if (verdicts.items.len == 0) return null;
    return try finalizeAudit(a, iter_n, &verdicts, &failed, null, "partial audit salvaged", "edit");
}

fn finalizeAudit(
    a: Allocator,
    iter_n: u32,
    verdicts: *std.ArrayList(dstore.AuditVerdict),
    failed: *std.ArrayList([]const u8),
    accepted_opt: ?bool,
    summary: []const u8,
    rec_op: []const u8,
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

    const effective_accepted = if (verdicts.items.len > 0)
        (failed.items.len == 0)
    else
        (accepted_opt orelse false);

    return .{
        .v = 1,
        .n = iter_n,
        .accepted = effective_accepted,
        .verdicts = try verdicts.toOwnedSlice(a),
        .failed_ids = try failed.toOwnedSlice(a),
        .summary = summary,
        .recommended_op = if (effective_accepted) "accept" else rec_op,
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
