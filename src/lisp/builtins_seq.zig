//! Collection, string, linear-NFA regex, and JSON builtins for `src/lisp/` (`#21`).

const std = @import("std");
const parser = @import("parser.zig");
const val = @import("value.zig");
const regex = @import("regex.zig");
const eval_mod = @import("eval.zig");
const builtins = @import("builtins.zig");

const Span = parser.Span;
const Value = val.Value;
const Evaluator = eval_mod.Evaluator;
const EvalError = eval_mod.EvalError;

/// Unary string transformation selector.
pub const StringUnaryKind = enum { trim, lower, upper };
/// Binary string predicate selector.
pub const StringPredKind = enum { includes, starts, ends };

fn asSeq(ev: *Evaluator, v: Value, span: Span) EvalError![]const Value {
    return switch (v) {
        .nil => &.{},
        .list => |ls| ls,
        .vec => |vs| vs,
        .map => |ms| blk: {
            const out = ev.aa.alloc(Value, ms.len) catch |err| return ev.mapAllocErr(err, span);
            for (ms, 0..) |e, i| {
                const pair = ev.aa.alloc(Value, 2) catch |err| return ev.mapAllocErr(err, span);
                pair[0] = .{ .keyword = e.key };
                pair[1] = e.value;
                out[i] = .{ .vec = pair };
            }
            break :blk out;
        },
        else => ev.fail(error.TypeError, span, "expected collection (list/vec/map/nil), got {s}", .{v.typeName()}),
    };
}

/// Implements `(map f coll)`.
pub fn biMap(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "map expects (map f coll)", .{});
    const seq = try asSeq(ev, args[1], span);
    const out = ev.aa.alloc(Value, seq.len) catch |err| return ev.mapAllocErr(err, span);
    for (seq, 0..) |item, i| {
        const single = [_]Value{item};
        out[i] = try ev.callValue(args[0], &single, span);
    }
    return .{ .vec = out };
}

/// Implements `(filter pred coll)` and `(remove pred coll)`.
pub fn biFilter(ev: *Evaluator, args: []const Value, span: Span, invert: bool) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "filter/remove expects 2 args", .{});
    const seq = try asSeq(ev, args[1], span);
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    for (seq) |item| {
        const single = [_]Value{item};
        const keep = (try ev.callValue(args[0], &single, span)).isTruthy();
        if (keep != invert) {
            out.append(ev.aa, item) catch |err| return ev.mapAllocErr(err, span);
        }
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(reduce f [init] coll)`.
pub fn biReduce(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 and args.len != 3) return ev.fail(error.ArityError, span, "reduce expects 2 or 3 args", .{});
    const seq = try asSeq(ev, if (args.len == 3) args[2] else args[1], span);
    var acc: Value = undefined;
    var start_idx: usize = 0;
    if (args.len == 3) {
        acc = args[1];
    } else {
        if (seq.len == 0) return try ev.callValue(args[0], &.{}, span);
        acc = seq[0];
        start_idx = 1;
    }
    for (seq[start_idx..]) |item| {
        const pair = [_]Value{ acc, item };
        acc = try ev.callValue(args[0], &pair, span);
    }
    return acc;
}

/// Implements `(keep f coll)`.
pub fn biKeep(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "keep expects 2 args", .{});
    const seq = try asSeq(ev, args[1], span);
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    for (seq) |item| {
        const single = [_]Value{item};
        const res = try ev.callValue(args[0], &single, span);
        if (res != .nil) out.append(ev.aa, res) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(mapcat f coll)`.
pub fn biMapcat(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "mapcat expects 2 args", .{});
    const seq = try asSeq(ev, args[1], span);
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    for (seq) |item| {
        const single = [_]Value{item};
        const sub = try asSeq(ev, try ev.callValue(args[0], &single, span), span);
        out.appendSlice(ev.aa, sub) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(flatten coll)`.
pub fn biFlatten(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "flatten expects 1 arg", .{});
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    try flattenRec(ev, args[0], &out, span, 0);
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

fn flattenRec(ev: *Evaluator, v: Value, out: *std.ArrayList(Value), span: Span, depth: usize) EvalError!void {
    if (depth > 32) return ev.fail(error.BudgetDepthExceeded, span, "flatten nesting too deep", .{});
    if (v == .vec) {
        for (v.vec) |item| try flattenRec(ev, item, out, span, depth + 1);
    } else if (v != .nil) {
        out.append(ev.aa, v) catch |err| return ev.mapAllocErr(err, span);
    }
}

/// Implements `(distinct coll)`.
pub fn biDistinct(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "distinct expects 1 arg", .{});
    const seq = try asSeq(ev, args[0], span);
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    for (seq) |item| {
        var dup = false;
        for (out.items) |prev| {
            if (prev.eql(item)) {
                dup = true;
                break;
            }
        }
        if (!dup) out.append(ev.aa, item) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(take n coll)` and `(drop n coll)`.
pub fn biTakeDrop(ev: *Evaluator, args: []const Value, span: Span, is_take: bool) EvalError!Value {
    if (args.len != 2 or args[0] != .int) return ev.fail(error.ArityError, span, "take/drop expects (take n coll)", .{});
    const seq = try asSeq(ev, args[1], span);
    const n: usize = if (args[0].int <= 0) 0 else @min(@as(usize, @intCast(args[0].int)), seq.len);
    return .{ .vec = if (is_take) seq[0..n] else seq[n..] };
}

/// Implements `(first coll)` and `(last coll)`.
pub fn biFirstLast(ev: *Evaluator, args: []const Value, span: Span, is_first: bool) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "first/last expects 1 arg", .{});
    const seq = try asSeq(ev, args[0], span);
    if (seq.len == 0) return .nil;
    return if (is_first) seq[0] else seq[seq.len - 1];
}

/// Implements `(rest coll)`.
pub fn biRest(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "rest expects 1 arg", .{});
    const seq = try asSeq(ev, args[0], span);
    return .{ .vec = if (seq.len <= 1) &.{} else seq[1..] };
}

/// Implements `(nth coll idx [default])`.
pub fn biNth(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 and args.len != 3) return ev.fail(error.ArityError, span, "nth expects 2 or 3 args", .{});
    if (args[1] != .int) return ev.fail(error.TypeError, span, "nth index must be int", .{});
    const seq = try asSeq(ev, args[0], span);
    const idx = args[1].int;
    if (idx < 0 or @as(usize, @intCast(idx)) >= seq.len) {
        if (args.len == 3) return args[2];
        return ev.fail(error.MissingKey, span, "nth index {d} out of bounds (len {d})", .{ idx, seq.len });
    }
    return seq[@intCast(idx)];
}

/// Implements `(count x)`.
pub fn biCount(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "count expects 1 arg", .{});
    return .{ .int = switch (args[0]) {
        .nil => 0,
        .string => |s| @intCast(s.len),
        .list => |ls| @intCast(ls.len),
        .vec => |vs| @intCast(vs.len),
        .map => |ms| @intCast(ms.len),
        else => return ev.fail(error.TypeError, span, "count unsupported on {s}", .{args[0].typeName()}),
    } };
}

/// Implements `(empty? x)`.
pub fn biEmpty(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    const c = try biCount(ev, args, span);
    return .{ .bool = c.int == 0 };
}

/// Implements `(conj coll x...)`.
pub fn biConj(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len < 2) return ev.fail(error.ArityError, span, "conj expects at least 2 args", .{});
    switch (args[0]) {
        .list => |ls| {
            // Clojure list conj prepends elements in order (each item at the head).
            const extra = args[1..];
            const out = ev.aa.alloc(Value, ls.len + extra.len) catch |err| return ev.mapAllocErr(err, span);
            for (extra, 0..) |item, i| out[extra.len - 1 - i] = item;
            @memcpy(out[extra.len..], ls);
            return .{ .list = out };
        },
        .nil, .vec => {
            const base: []const Value = if (args[0] == .vec) args[0].vec else &.{};
            const out = ev.aa.alloc(Value, base.len + args.len - 1) catch |err| return ev.mapAllocErr(err, span);
            @memcpy(out[0..base.len], base);
            @memcpy(out[base.len..], args[1..]);
            return .{ .vec = out };
        },
        .map => |ms| {
            var entries = ms;
            for (args[1..]) |pair| {
                if (pair == .vec and pair.vec.len == 2) {
                    const k = pair.vec[0].asKey() orelse return ev.fail(error.TypeError, span, "conj map entry key must be keyword/string", .{});
                    entries = val.mapAssoc(ev.aa, entries, k, pair.vec[1]) catch |err| return ev.mapAllocErr(err, span);
                } else if (pair == .map) {
                    for (pair.map) |e| entries = val.mapAssoc(ev.aa, entries, e.key, e.value) catch |err| return ev.mapAllocErr(err, span);
                } else {
                    return ev.fail(error.TypeError, span, "conj on map expects [k v] or map", .{});
                }
            }
            return .{ .map = entries };
        },
        else => return ev.fail(error.TypeError, span, "conj unsupported on {s}", .{args[0].typeName()}),
    }
}

/// Implements `(concat coll...)`.
pub fn biConcat(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    for (args) |a| {
        const seq = try asSeq(ev, a, span);
        out.appendSlice(ev.aa, seq) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(sort-by keyfn coll)`.
pub fn biSortBy(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "sort-by expects (sort-by keyfn coll)", .{});
    const seq = try asSeq(ev, args[1], span);
    const Pair = struct { item: Value, key: Value };
    const pairs = ev.aa.alloc(Pair, seq.len) catch |err| return ev.mapAllocErr(err, span);
    for (seq, 0..) |item, i| {
        const single = [_]Value{item};
        pairs[i] = .{ .item = item, .key = try ev.callValue(args[0], &single, span) };
    }
    var i: usize = 1;
    while (i < pairs.len) : (i += 1) {
        const cur = pairs[i];
        var j = i;
        while (j > 0 and compareSortKey(cur.key, pairs[j - 1].key) < 0) : (j -= 1) {
            pairs[j] = pairs[j - 1];
        }
        pairs[j] = cur;
    }
    const out = ev.aa.alloc(Value, pairs.len) catch |err| return ev.mapAllocErr(err, span);
    for (pairs, 0..) |p, idx| out[idx] = p.item;
    return .{ .vec = out };
}

fn compareSortKey(a: Value, b: Value) i8 {
    if (a == .nil and b == .nil) return 0;
    if (a == .nil) return -1;
    if (b == .nil) return 1;
    if (builtins.asNumber(a)) |na| {
        if (builtins.asNumber(b)) |nb| {
            if (na < nb) return -1;
            if (na > nb) return 1;
            return 0;
        }
    }
    if (a.asKey()) |sa| {
        if (b.asKey()) |sb| {
            return switch (std.mem.order(u8, sa, sb)) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            };
        }
    }
    if (a == .bool and b == .bool) {
        if (a.bool == b.bool) return 0;
        return if (!a.bool) -1 else 1;
    }
    return 0;
}

/// Implements `(group-by f coll)`.
pub fn biGroupBy(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "group-by expects (group-by f coll)", .{});
    const seq = try asSeq(ev, args[1], span);
    var entries: []const val.MapEntry = &.{};
    for (seq) |item| {
        const single = [_]Value{item};
        const kv = try ev.callValue(args[0], &single, span);
        const k = try valueToKeyStr(ev, kv, span);
        const prev = if (val.mapGet(entries, k)) |pv| pv.vec else &[_]Value{};
        const next_vec = ev.aa.alloc(Value, prev.len + 1) catch |err| return ev.mapAllocErr(err, span);
        @memcpy(next_vec[0..prev.len], prev);
        next_vec[prev.len] = item;
        entries = val.mapAssoc(ev.aa, entries, k, .{ .vec = next_vec }) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .map = entries };
}

/// Implements `(frequencies coll)`.
pub fn biFrequencies(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "frequencies expects 1 arg", .{});
    const seq = try asSeq(ev, args[0], span);
    var entries: []const val.MapEntry = &.{};
    for (seq) |item| {
        const k = try valueToKeyStr(ev, item, span);
        const prev: i64 = if (val.mapGet(entries, k)) |pv| pv.int else 0;
        entries = val.mapAssoc(ev.aa, entries, k, .{ .int = prev + 1 }) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .map = entries };
}

fn valueToKeyStr(ev: *Evaluator, v: Value, span: Span) EvalError![]const u8 {
    if (v.asKey()) |k| return k;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(ev.aa);
    val.formatEdn(ev.aa, v, &buf, 256) catch |err| return ev.mapAllocErr(err, span);
    return buf.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span);
}

/// Implements `(partition n coll)`.
pub fn biPartition(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[0] != .int or args[0].int <= 0) {
        return ev.fail(error.ArityError, span, "partition expects (partition positive-n coll)", .{});
    }
    const n: usize = @intCast(args[0].int);
    const seq = try asSeq(ev, args[1], span);
    const chunks = seq.len / n;
    const out = ev.aa.alloc(Value, chunks) catch |err| return ev.mapAllocErr(err, span);
    for (0..chunks) |i| {
        out[i] = .{ .vec = seq[i * n .. (i + 1) * n] };
    }
    return .{ .vec = out };
}

/// Implements `(zipmap keys vals)`.
pub fn biZipmap(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "zipmap expects 2 collections", .{});
    const ks = try asSeq(ev, args[0], span);
    const vs = try asSeq(ev, args[1], span);
    const n = @min(ks.len, vs.len);
    var entries: []const val.MapEntry = &.{};
    for (0..n) |i| {
        const k = try valueToKeyStr(ev, ks[i], span);
        entries = val.mapAssoc(ev.aa, entries, k, vs[i]) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .map = entries };
}

/// Implements `(some pred coll)` and `(every? pred coll)`.
pub fn biSomeEvery(ev: *Evaluator, args: []const Value, span: Span, is_every: bool) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "some/every? expects 2 args", .{});
    const seq = try asSeq(ev, args[1], span);
    for (seq) |item| {
        const single = [_]Value{item};
        const res = try ev.callValue(args[0], &single, span);
        if (is_every) {
            if (!res.isTruthy()) return .{ .bool = false };
        } else {
            if (res.isTruthy()) return res;
        }
    }
    return if (is_every) .{ .bool = true } else .nil;
}

/// Implements `(into target source)`.
pub fn biInto(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "into expects (into target source)", .{});
    const src = try asSeq(ev, args[1], span);
    var acc = args[0];
    for (src) |item| {
        const pair = [_]Value{ acc, item };
        acc = try biConj(ev, &pair, span);
    }
    return acc;
}

/// Implements `(range end)`, `(range start end)`, and `(range start end step)`.
pub fn biRange(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    var start_v: i64 = 0;
    var end_v: i64 = 0;
    var step_v: i64 = 1;
    if (args.len == 1 and args[0] == .int) {
        end_v = args[0].int;
    } else if (args.len == 2 and args[0] == .int and args[1] == .int) {
        start_v = args[0].int;
        end_v = args[1].int;
    } else if (args.len == 3 and args[0] == .int and args[1] == .int and args[2] == .int and args[2].int != 0) {
        start_v = args[0].int;
        end_v = args[1].int;
        step_v = args[2].int;
    } else {
        return ev.fail(error.ArityError, span, "range expects 1..3 int args with non-zero step", .{});
    }
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    var cur = start_v;
    while ((step_v > 0 and cur < end_v) or (step_v < 0 and cur > end_v)) : (cur += step_v) {
        try ev.stepCheck(span);
        out.append(ev.aa, .{ .int = cur }) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(reverse coll)`.
pub fn biReverse(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "reverse expects 1 arg", .{});
    const seq = try asSeq(ev, args[0], span);
    const out = ev.aa.alloc(Value, seq.len) catch |err| return ev.mapAllocErr(err, span);
    for (seq, 0..) |item, i| out[seq.len - 1 - i] = item;
    return .{ .vec = out };
}

/// Implements `(vec coll)`.
pub fn biVec(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "vec expects 1 arg", .{});
    return .{ .vec = try asSeq(ev, args[0], span) };
}

/// Implements `(str args...)`.
pub fn biStr(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ev.aa);
    for (args) |a| {
        switch (a) {
            .nil => {},
            .string => |s| out.appendSlice(ev.aa, s) catch |err| return ev.mapAllocErr(err, span),
            .keyword => |k| out.appendSlice(ev.aa, k) catch |err| return ev.mapAllocErr(err, span),
            else => val.formatEdn(ev.aa, a, &out, 64 * 1024) catch |err| return ev.mapAllocErr(err, span),
        }
    }
    return .{ .string = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(subs s start [end])`.
pub fn biSubs(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if ((args.len != 2 and args.len != 3) or args[0] != .string or args[1] != .int) {
        return ev.fail(error.ArityError, span, "subs expects (subs s start [end])", .{});
    }
    const s = args[0].string;
    const st: usize = if (args[1].int < 0) 0 else @min(@as(usize, @intCast(args[1].int)), s.len);
    const en: usize = if (args.len == 3) blk: {
        if (args[2] != .int) return ev.fail(error.TypeError, span, "subs end must be int", .{});
        break :blk if (args[2].int < 0) 0 else @min(@as(usize, @intCast(args[2].int)), s.len);
    } else s.len;
    if (st >= en) return .{ .string = "" };
    return .{ .string = s[st..en] };
}

/// Implements `(join sep coll)`.
pub fn biJoin(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[0] != .string) return ev.fail(error.ArityError, span, "join expects (join sep coll)", .{});
    const seq = try asSeq(ev, args[1], span);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ev.aa);
    for (seq, 0..) |item, i| {
        if (i > 0) out.appendSlice(ev.aa, args[0].string) catch |err| return ev.mapAllocErr(err, span);
        const single = [_]Value{item};
        const piece = try biStr(ev, &single, span);
        out.appendSlice(ev.aa, piece.string) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .string = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(split s sep)`.
pub fn biSplit(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) {
        return ev.fail(error.ArityError, span, "split expects (split s sep)", .{});
    }
    const s = args[0].string;
    const sep = args[1].string;
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    if (sep.len == 0) {
        out.append(ev.aa, .{ .string = s }) catch |err| return ev.mapAllocErr(err, span);
    } else {
        var it = std.mem.splitSequence(u8, s, sep);
        while (it.next()) |part| {
            out.append(ev.aa, .{ .string = part }) catch |err| return ev.mapAllocErr(err, span);
        }
    }
    return .{ .vec = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(trim s)`, `(lower-case s)`, and `(upper-case s)`.
pub fn biStringUnary(ev: *Evaluator, args: []const Value, span: Span, kind: StringUnaryKind) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return ev.fail(error.TypeError, span, "string op expects 1 string", .{});
    const s = args[0].string;
    return switch (kind) {
        .trim => .{ .string = std.mem.trim(u8, s, " \t\r\n") },
        .lower => blk: {
            const out = ev.aa.alloc(u8, s.len) catch |err| return ev.mapAllocErr(err, span);
            for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
            break :blk .{ .string = out };
        },
        .upper => blk: {
            const out = ev.aa.alloc(u8, s.len) catch |err| return ev.mapAllocErr(err, span);
            for (s, 0..) |c, i| out[i] = std.ascii.toUpper(c);
            break :blk .{ .string = out };
        },
    };
}

/// Implements `(includes? s sub)`, `(starts-with? s pre)`, and `(ends-with? s suf)`.
pub fn biStringPred(ev: *Evaluator, args: []const Value, span: Span, kind: StringPredKind) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) {
        return ev.fail(error.TypeError, span, "string predicate expects 2 strings", .{});
    }
    return .{ .bool = switch (kind) {
        .includes => std.mem.find(u8, args[0].string, args[1].string) != null,
        .starts => std.mem.startsWith(u8, args[0].string, args[1].string),
        .ends => std.mem.endsWith(u8, args[0].string, args[1].string),
    } };
}

/// Implements `(replace s needle replacement)`.
pub fn biReplace(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 3 or args[0] != .string or args[1] != .string or args[2] != .string) {
        return ev.fail(error.ArityError, span, "replace expects (replace s needle replacement)", .{});
    }
    const s = args[0].string;
    const needle = args[1].string;
    const repl = args[2].string;
    if (needle.len == 0) return args[0];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ev.aa);
    var pos: usize = 0;
    while (std.mem.findPos(u8, s, pos, needle)) |idx| {
        out.appendSlice(ev.aa, s[pos..idx]) catch |err| return ev.mapAllocErr(err, span);
        out.appendSlice(ev.aa, repl) catch |err| return ev.mapAllocErr(err, span);
        pos = idx + needle.len;
    }
    out.appendSlice(ev.aa, s[pos..]) catch |err| return ev.mapAllocErr(err, span);
    return .{ .string = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

/// Implements `(re-find pattern s)` and `(re-matches pattern s)`.
pub fn biReFind(ev: *Evaluator, args: []const Value, span: Span, full: bool) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) {
        return ev.fail(error.ArityError, span, "re-find/re-matches expects (re-find pattern string)", .{});
    }
    const re = regex.Regex.compile(args[0].string) catch |err| {
        return ev.fail(error.InvalidRegex, span, "invalid regex '{s}': {t}", .{ args[0].string, err });
    };
    if (full) {
        return if (re.matches(args[1].string)) args[1] else .nil;
    }
    const m = re.find(args[1].string, 0) orelse return .nil;
    return .{ .string = args[1].string[m.start..m.end] };
}

/// Implements `(re-seq pattern s)`.
pub fn biReSeq(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) {
        return ev.fail(error.ArityError, span, "re-seq expects (re-seq pattern string)", .{});
    }
    const re = regex.Regex.compile(args[0].string) catch |err| {
        return ev.fail(error.InvalidRegex, span, "invalid regex '{s}': {t}", .{ args[0].string, err });
    };
    const ms = re.findAll(ev.aa, args[1].string, 4096) catch |err| return ev.mapAllocErr(err, span);
    const out = ev.aa.alloc(Value, ms.len) catch |err| return ev.mapAllocErr(err, span);
    for (ms, 0..) |m, i| out[i] = .{ .string = args[1].string[m.start..m.end] };
    return .{ .vec = out };
}

/// Implements `(json/parse s)`.
pub fn biJsonParse(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return ev.fail(error.TypeError, span, "json/parse expects 1 string", .{});
    return val.fromJson(ev.aa, args[0].string) catch |err| switch (err) {
        error.OutOfMemory => ev.mapAllocErr(error.OutOfMemory, span),
        error.InvalidJson => ev.fail(error.InvalidJson, span, "json/parse failed: malformed JSON", .{}),
    };
}

/// Implements `(json/encode x)`.
pub fn biJsonEncode(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "json/encode expects 1 arg", .{});
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ev.aa);
    val.toJson(ev.aa, args[0], &out) catch |err| return ev.mapAllocErr(err, span);
    return .{ .string = out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}
