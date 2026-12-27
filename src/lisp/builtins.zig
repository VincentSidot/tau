//! Pure Clojure-standard builtins dispatcher plus map, math, logic, and introspection ops (`#21`).
//! Collection, string, regex, and JSON builtins live in `builtins_seq.zig`.

const std = @import("std");
const parser = @import("parser.zig");
const val = @import("value.zig");
const eval_mod = @import("eval.zig");
const seq_mod = @import("builtins_seq.zig");

const Span = parser.Span;
const Value = val.Value;
const BuiltinId = val.BuiltinId;
const Evaluator = eval_mod.Evaluator;
const EvalError = eval_mod.EvalError;

const builtin_map = std.StaticStringMap(BuiltinId).initComptime(.{
    .{ "get", .get },
    .{ "get!", .get_strict },
    .{ "get-in", .get_in },
    .{ "get-in!", .get_in_strict },
    .{ "assoc", .assoc },
    .{ "assoc-in", .assoc_in },
    .{ "dissoc", .dissoc },
    .{ "merge", .merge },
    .{ "select-keys", .select_keys },
    .{ "keys", .keys },
    .{ "vals", .vals },
    .{ "contains?", .contains_q },
    .{ "update", .update },
    .{ "map", .map },
    .{ "filter", .filter },
    .{ "remove", .remove },
    .{ "reduce", .reduce },
    .{ "keep", .keep },
    .{ "mapcat", .mapcat },
    .{ "flatten", .flatten },
    .{ "distinct", .distinct },
    .{ "take", .take },
    .{ "drop", .drop },
    .{ "first", .first },
    .{ "rest", .rest },
    .{ "last", .last },
    .{ "nth", .nth },
    .{ "count", .count },
    .{ "empty?", .empty_q },
    .{ "conj", .conj },
    .{ "concat", .concat },
    .{ "sort-by", .sort_by },
    .{ "group-by", .group_by },
    .{ "frequencies", .frequencies },
    .{ "partition", .partition },
    .{ "zipmap", .zipmap },
    .{ "some", .some },
    .{ "every?", .every_q },
    .{ "into", .into },
    .{ "range", .range },
    .{ "reverse", .reverse },
    .{ "vec", .vec },
    .{ "hash-map", .hash_map },
    .{ "str", .str },
    .{ "pr-str", .str },
    .{ "print", .str },
    .{ "println", .str },
    .{ "prn", .str },
    .{ "subs", .subs },
    .{ "join", .join },
    .{ "split", .split },
    .{ "trim", .trim },
    .{ "lower-case", .lower_case },
    .{ "upper-case", .upper_case },
    .{ "includes?", .includes_q },
    .{ "starts-with?", .starts_with_q },
    .{ "ends-with?", .ends_with_q },
    .{ "replace", .replace },
    .{ "re-find", .re_find },
    .{ "re-seq", .re_seq },
    .{ "re-matches", .re_matches },
    .{ "json/parse", .json_parse },
    .{ "json/encode", .json_encode },
    .{ "=", .eq },
    .{ "not=", .not_eq },
    .{ "<", .lt },
    .{ "<=", .lte },
    .{ ">", .gt },
    .{ ">=", .gte },
    .{ "+", .add },
    .{ "-", .sub },
    .{ "*", .mul },
    .{ "/", .div },
    .{ "mod", .mod },
    .{ "min", .min },
    .{ "max", .max },
    .{ "not", .not_op },
    .{ "nil?", .nil_q },
    .{ "some?", .some_q },
    .{ "int", .to_int },
    .{ "float", .to_float },
    .{ "type", .type_of },
    .{ "shape", .shape },
    .{ "bytes", .bytes },
    .{ "assert-shape", .assert_shape },
    .{ "list", .list },
    .{ "cons", .cons },
    .{ "apply", .apply },
    .{ "symbol", .symbol_fn },
    .{ "keyword", .keyword_fn },
    .{ "gensym", .gensym },
    .{ "list?", .list_q },
    .{ "vec?", .vec_q },
    .{ "vector?", .vec_q },
    .{ "map?", .map_q },
    .{ "symbol?", .symbol_q },
    .{ "keyword?", .keyword_q },
    .{ "string?", .string_q },
    .{ "number?", .number_q },
    .{ "fn?", .fn_q },
});

/// Resolves a Clojure builtin symbol name to its `BuiltinId`, or `null`.
pub fn resolve(name: []const u8) ?BuiltinId {
    return builtin_map.get(name);
}

/// Returns all registered builtin symbol names (comptime slice from `builtin_map`).
pub fn allNames() []const []const u8 {
    return builtin_map.keys();
}

/// Dispatches builtin function `id` with evaluated `args`.
pub fn call(ev: *Evaluator, id: BuiltinId, args: []const Value, span: Span) EvalError!Value {
    return switch (id) {
        .get => try biGet(ev, args, span, false),
        .get_strict => try biGet(ev, args, span, true),
        .get_in => try biGetIn(ev, args, span, false),
        .get_in_strict => try biGetIn(ev, args, span, true),
        .assoc => try biAssoc(ev, args, span),
        .assoc_in => try biAssocIn(ev, args, span),
        .dissoc => try biDissoc(ev, args, span),
        .merge => try biMerge(ev, args, span),
        .select_keys => try biSelectKeys(ev, args, span),
        .keys => try biKeysVals(ev, args, span, true),
        .vals => try biKeysVals(ev, args, span, false),
        .contains_q => try biContains(ev, args, span),
        .update => try biUpdate(ev, args, span),
        .map => try seq_mod.biMap(ev, args, span),
        .filter => try seq_mod.biFilter(ev, args, span, false),
        .remove => try seq_mod.biFilter(ev, args, span, true),
        .reduce => try seq_mod.biReduce(ev, args, span),
        .keep => try seq_mod.biKeep(ev, args, span),
        .mapcat => try seq_mod.biMapcat(ev, args, span),
        .flatten => try seq_mod.biFlatten(ev, args, span),
        .distinct => try seq_mod.biDistinct(ev, args, span),
        .take => try seq_mod.biTakeDrop(ev, args, span, true),
        .drop => try seq_mod.biTakeDrop(ev, args, span, false),
        .first => try seq_mod.biFirstLast(ev, args, span, true),
        .last => try seq_mod.biFirstLast(ev, args, span, false),
        .rest => try seq_mod.biRest(ev, args, span),
        .nth => try seq_mod.biNth(ev, args, span),
        .count => try seq_mod.biCount(ev, args, span),
        .empty_q => try seq_mod.biEmpty(ev, args, span),
        .conj => try seq_mod.biConj(ev, args, span),
        .concat => try seq_mod.biConcat(ev, args, span),
        .sort_by => try seq_mod.biSortBy(ev, args, span),
        .group_by => try seq_mod.biGroupBy(ev, args, span),
        .frequencies => try seq_mod.biFrequencies(ev, args, span),
        .partition => try seq_mod.biPartition(ev, args, span),
        .zipmap => try seq_mod.biZipmap(ev, args, span),
        .some => try seq_mod.biSomeEvery(ev, args, span, false),
        .every_q => try seq_mod.biSomeEvery(ev, args, span, true),
        .into => try seq_mod.biInto(ev, args, span),
        .range => try seq_mod.biRange(ev, args, span),
        .reverse => try seq_mod.biReverse(ev, args, span),
        .vec => try seq_mod.biVec(ev, args, span),
        .hash_map => try biHashMap(ev, args, span),
        .str => try seq_mod.biStr(ev, args, span),
        .subs => try seq_mod.biSubs(ev, args, span),
        .join => try seq_mod.biJoin(ev, args, span),
        .split => try seq_mod.biSplit(ev, args, span),
        .trim => try seq_mod.biStringUnary(ev, args, span, .trim),
        .lower_case => try seq_mod.biStringUnary(ev, args, span, .lower),
        .upper_case => try seq_mod.biStringUnary(ev, args, span, .upper),
        .includes_q => try seq_mod.biStringPred(ev, args, span, .includes),
        .starts_with_q => try seq_mod.biStringPred(ev, args, span, .starts),
        .ends_with_q => try seq_mod.biStringPred(ev, args, span, .ends),
        .replace => try seq_mod.biReplace(ev, args, span),
        .re_find => try seq_mod.biReFind(ev, args, span, false),
        .re_matches => try seq_mod.biReFind(ev, args, span, true),
        .re_seq => try seq_mod.biReSeq(ev, args, span),
        .json_parse => try seq_mod.biJsonParse(ev, args, span),
        .json_encode => try seq_mod.biJsonEncode(ev, args, span),
        .eq => try biEq(ev, args, span, false),
        .not_eq => try biEq(ev, args, span, true),
        .lt => try biCmp(ev, args, span, .lt),
        .lte => try biCmp(ev, args, span, .lte),
        .gt => try biCmp(ev, args, span, .gt),
        .gte => try biCmp(ev, args, span, .gte),
        .add => try biArith(ev, args, span, .add),
        .sub => try biArith(ev, args, span, .sub),
        .mul => try biArith(ev, args, span, .mul),
        .div => try biArith(ev, args, span, .div),
        .mod => try biMod(ev, args, span),
        .min => try biMinMax(ev, args, span, true),
        .max => try biMinMax(ev, args, span, false),
        .not_op => {
            if (args.len != 1) return ev.fail(error.ArityError, span, "not expects 1 arg", .{});
            return .{ .bool = !args[0].isTruthy() };
        },
        .nil_q => {
            if (args.len != 1) return ev.fail(error.ArityError, span, "nil? expects 1 arg", .{});
            return .{ .bool = args[0] == .nil };
        },
        .some_q => {
            if (args.len != 1) return ev.fail(error.ArityError, span, "some? expects 1 arg", .{});
            return .{ .bool = args[0] != .nil };
        },
        .to_int => try biToInt(ev, args, span),
        .to_float => try biToFloat(ev, args, span),
        .type_of => {
            if (args.len != 1) return ev.fail(error.ArityError, span, "type expects 1 arg", .{});
            return .{ .keyword = args[0].typeName() };
        },
        .shape => try biShape(ev, args, span),
        .bytes => {
            if (args.len != 1) return ev.fail(error.ArityError, span, "bytes expects 1 arg", .{});
            return .{ .int = @intCast(args[0].approxBytes()) };
        },
        .assert_shape => try biAssertShape(ev, args, span),
        .list => .{ .list = ev.aa.dupe(Value, args) catch |err| return ev.mapAllocErr(err, span) },
        .cons => try biCons(ev, args, span),
        .apply => try biApply(ev, args, span),
        .symbol_fn => try biSymbolKeyword(ev, args, span, true),
        .keyword_fn => try biSymbolKeyword(ev, args, span, false),
        .gensym => try biGensym(ev, args, span),
        .list_q => try biPred(ev, args, span, .list),
        .vec_q => try biPred(ev, args, span, .vec),
        .map_q => try biPred(ev, args, span, .map),
        .symbol_q => try biPred(ev, args, span, .symbol),
        .keyword_q => try biPred(ev, args, span, .keyword),
        .string_q => try biPred(ev, args, span, .string),
        .number_q => try biPred(ev, args, span, .number),
        .fn_q => try biPred(ev, args, span, .func),
    };
}

/// Converts a numeric `Value` (`int` or `float`) to `f64`, or returns `null`.
pub fn asNumber(v: Value) ?f64 {
    return switch (v) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn biGet(ev: *Evaluator, args: []const Value, span: Span, strict: bool) EvalError!Value {
    if (args.len != 2 and args.len != 3) return ev.fail(error.ArityError, span, "get expects 2 or 3 args", .{});
    const fallback: Value = if (args.len == 3) args[2] else .nil;
    switch (args[0]) {
        .nil => {
            if (strict) return ev.fail(error.MissingKey, span, "get! on nil", .{});
            return fallback;
        },
        .map => |ms| {
            const k = args[1].asKey() orelse return ev.fail(error.TypeError, span, "map key must be keyword or string, got {s}", .{args[1].typeName()});
            if (val.mapGet(ms, k)) |found| return found;
            if (strict) return ev.fail(error.MissingKey, span, "missing required key ':{s}'", .{k});
            return fallback;
        },
        .image => |im| {
            const k = args[1].asKey() orelse return ev.fail(error.TypeError, span, "image key must be keyword or string", .{});
            if (eval_mod.imageField(im, k)) |found| return found;
            if (strict) return ev.fail(error.MissingKey, span, "missing image field ':{s}'", .{k});
            return fallback;
        },
        .vec => |vs| {
            if (args[1] != .int) return if (strict) ev.fail(error.TypeError, span, "vec index must be int", .{}) else fallback;
            const idx = args[1].int;
            if (idx < 0 or @as(usize, @intCast(idx)) >= vs.len) {
                if (strict) return ev.fail(error.MissingKey, span, "index {d} out of bounds (len {d})", .{ idx, vs.len });
                return fallback;
            }
            return vs[@intCast(idx)];
        },
        else => {
            if (strict) return ev.fail(error.TypeError, span, "get! expected map/vec, got {s}", .{args[0].typeName()});
            return fallback;
        },
    }
}

fn biGetIn(ev: *Evaluator, args: []const Value, span: Span, strict: bool) EvalError!Value {
    if (args.len != 2 and args.len != 3) return ev.fail(error.ArityError, span, "get-in expects 2 or 3 args", .{});
    if (args[1] != .vec) return ev.fail(error.TypeError, span, "get-in path must be a vector", .{});
    const fallback: Value = if (args.len == 3) args[2] else .nil;
    var cur = args[0];
    for (args[1].vec) |seg| {
        const pair = [_]Value{ cur, seg };
        cur = biGet(ev, &pair, span, strict) catch |err| {
            if (!strict) return fallback;
            return err;
        };
        if (cur == .nil and !strict) return fallback;
    }
    return cur;
}

fn biAssoc(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len < 3 or ((args.len - 1) & 1) != 0) return ev.fail(error.ArityError, span, "assoc expects (assoc map k v ...)", .{});
    var entries: []const val.MapEntry = switch (args[0]) {
        .nil => &.{},
        .map => |ms| ms,
        else => return ev.fail(error.TypeError, span, "assoc expected map or nil, got {s}", .{args[0].typeName()}),
    };
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        const k = args[i].asKey() orelse return ev.fail(error.TypeError, span, "assoc key must be keyword or string", .{});
        entries = val.mapAssoc(ev.aa, entries, k, args[i + 1]) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .map = entries };
}

fn biAssocIn(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 3 or args[1] != .vec or args[1].vec.len == 0) {
        return ev.fail(error.ArityError, span, "assoc-in expects (assoc-in map [k...] val)", .{});
    }
    return try assocInRec(ev, args[0], args[1].vec, args[2], span);
}

fn assocInRec(ev: *Evaluator, target: Value, path: []const Value, v: Value, span: Span) EvalError!Value {
    const entries: []const val.MapEntry = switch (target) {
        .nil => &.{},
        .map => |ms| ms,
        else => return ev.fail(error.TypeError, span, "assoc-in encountered non-map {s}", .{target.typeName()}),
    };
    const k = path[0].asKey() orelse return ev.fail(error.TypeError, span, "assoc-in key must be keyword or string", .{});
    const child_val = if (path.len == 1) v else blk: {
        const existing = val.mapGet(entries, k) orelse .nil;
        break :blk try assocInRec(ev, existing, path[1..], v, span);
    };
    const next = val.mapAssoc(ev.aa, entries, k, child_val) catch |err| return ev.mapAllocErr(err, span);
    return .{ .map = next };
}

fn biDissoc(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len < 1) return ev.fail(error.ArityError, span, "dissoc expects at least 1 arg", .{});
    if (args[0] == .nil) return .nil;
    if (args[0] != .map) return ev.fail(error.TypeError, span, "dissoc expected map, got {s}", .{args[0].typeName()});
    var entries = args[0].map;
    for (args[1..]) |kv| {
        const k = kv.asKey() orelse return ev.fail(error.TypeError, span, "dissoc key must be keyword or string", .{});
        entries = val.mapDissoc(ev.aa, entries, k) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .map = entries };
}

fn biMerge(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    var entries: []const val.MapEntry = &.{};
    for (args) |m| {
        if (m == .nil) continue;
        if (m != .map) return ev.fail(error.TypeError, span, "merge expected map or nil, got {s}", .{m.typeName()});
        for (m.map) |e| {
            entries = val.mapAssoc(ev.aa, entries, e.key, e.value) catch |err| return ev.mapAllocErr(err, span);
        }
    }
    return .{ .map = entries };
}

fn biSelectKeys(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[1] != .vec) return ev.fail(error.ArityError, span, "select-keys expects (select-keys map [keys...])", .{});
    if (args[0] == .nil) return .{ .map = &.{} };
    if (args[0] != .map) return ev.fail(error.TypeError, span, "select-keys expected map, got {s}", .{args[0].typeName()});
    var entries: []const val.MapEntry = &.{};
    for (args[1].vec) |kv| {
        const k = kv.asKey() orelse return ev.fail(error.TypeError, span, "select-keys key must be keyword or string", .{});
        if (val.mapGet(args[0].map, k)) |found| {
            entries = val.mapAssoc(ev.aa, entries, k, found) catch |err| return ev.mapAllocErr(err, span);
        }
    }
    return .{ .map = entries };
}

fn biKeysVals(ev: *Evaluator, args: []const Value, span: Span, is_keys: bool) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "keys/vals expects 1 arg", .{});
    if (args[0] == .nil) return .{ .vec = &.{} };
    if (args[0] != .map) return ev.fail(error.TypeError, span, "keys/vals expected map, got {s}", .{args[0].typeName()});
    const ms = args[0].map;
    const out = ev.aa.alloc(Value, ms.len) catch |err| return ev.mapAllocErr(err, span);
    for (ms, 0..) |e, i| {
        out[i] = if (is_keys) .{ .keyword = e.key } else e.value;
    }
    return .{ .vec = out };
}

fn biContains(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "contains? expects 2 args", .{});
    return switch (args[0]) {
        .nil => .{ .bool = false },
        .map => |ms| {
            const k = args[1].asKey() orelse return .{ .bool = false };
            return .{ .bool = val.mapGet(ms, k) != null };
        },
        .vec => |vs| {
            if (args[1] != .int) return .{ .bool = false };
            return .{ .bool = args[1].int >= 0 and @as(usize, @intCast(args[1].int)) < vs.len };
        },
        else => .{ .bool = false },
    };
}

fn biUpdate(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len < 3) return ev.fail(error.ArityError, span, "update expects (update map k f extra...)", .{});
    const entries: []const val.MapEntry = switch (args[0]) {
        .nil => &.{},
        .map => |ms| ms,
        else => return ev.fail(error.TypeError, span, "update expected map, got {s}", .{args[0].typeName()}),
    };
    const k = args[1].asKey() orelse return ev.fail(error.TypeError, span, "update key must be keyword or string", .{});
    const old_v = val.mapGet(entries, k) orelse .nil;
    const f_args = ev.aa.alloc(Value, 1 + (args.len - 3)) catch |err| return ev.mapAllocErr(err, span);
    f_args[0] = old_v;
    @memcpy(f_args[1..], args[3..]);
    const new_v = try ev.callValue(args[2], f_args, span);
    const out = val.mapAssoc(ev.aa, entries, k, new_v) catch |err| return ev.mapAllocErr(err, span);
    return .{ .map = out };
}

fn biHashMap(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if ((args.len & 1) != 0) return ev.fail(error.ArityError, span, "hash-map expects even number of args", .{});
    var entries: []const val.MapEntry = &.{};
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 2) {
        const k = args[i].asKey() orelse return ev.fail(error.TypeError, span, "hash-map key must be keyword/string", .{});
        entries = val.mapAssoc(ev.aa, entries, k, args[i + 1]) catch |err| return ev.mapAllocErr(err, span);
    }
    return .{ .map = entries };
}

fn biEq(ev: *Evaluator, args: []const Value, span: Span, negate: bool) EvalError!Value {
    if (args.len < 2) return ev.fail(error.ArityError, span, "=/not= expects at least 2 args", .{});
    var all_eq = true;
    for (args[1..]) |a| {
        if (!args[0].eql(a)) {
            all_eq = false;
            break;
        }
    }
    return .{ .bool = if (negate) !all_eq else all_eq };
}

fn biCmp(ev: *Evaluator, args: []const Value, span: Span, kind: enum { lt, lte, gt, gte }) EvalError!Value {
    if (args.len < 2) return ev.fail(error.ArityError, span, "comparison expects at least 2 numbers", .{});
    var prev = asNumber(args[0]) orelse return ev.fail(error.TypeError, span, "comparison expected number, got {s}", .{args[0].typeName()});
    for (args[1..]) |a| {
        const cur = asNumber(a) orelse return ev.fail(error.TypeError, span, "comparison expected number, got {s}", .{a.typeName()});
        const ok = switch (kind) {
            .lt => prev < cur,
            .lte => prev <= cur,
            .gt => prev > cur,
            .gte => prev >= cur,
        };
        if (!ok) return .{ .bool = false };
        prev = cur;
    }
    return .{ .bool = true };
}

fn biArith(ev: *Evaluator, args: []const Value, span: Span, op: enum { add, sub, mul, div }) EvalError!Value {
    if (args.len == 0) {
        return switch (op) {
            .add => .{ .int = 0 },
            .mul => .{ .int = 1 },
            .sub, .div => ev.fail(error.ArityError, span, "-// expects at least 1 number", .{}),
        };
    }
    var has_float = false;
    for (args) |a| {
        if (a == .float) has_float = true else if (a != .int) {
            return ev.fail(error.TypeError, span, "arithmetic expected number, got {s}", .{a.typeName()});
        }
    }
    if (!has_float and op != .div) {
        if (op == .sub and args.len == 1) return .{ .int = -args[0].int };
        var acc: i64 = args[0].int;
        for (args[1..]) |a| {
            acc = switch (op) {
                .add => acc +% a.int,
                .sub => acc -% a.int,
                .mul => acc *% a.int,
                .div => acc,
            };
        }
        return .{ .int = acc };
    }
    if (op == .sub and args.len == 1) return .{ .float = -(asNumber(args[0]) orelse 0) };
    if (op == .div and args.len == 1) {
        const d = asNumber(args[0]) orelse 0;
        if (d == 0.0) return ev.fail(error.DivisionByZero, span, "division by zero", .{});
        return .{ .float = 1.0 / d };
    }
    var acc: f64 = asNumber(args[0]) orelse 0;
    for (args[1..]) |a| {
        const rhs = asNumber(a) orelse 0;
        switch (op) {
            .add => acc += rhs,
            .sub => acc -= rhs,
            .mul => acc *= rhs,
            .div => {
                if (rhs == 0.0) return ev.fail(error.DivisionByZero, span, "division by zero", .{});
                acc /= rhs;
            },
        }
    }
    return .{ .float = acc };
}

fn biMod(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[0] != .int or args[1] != .int) {
        return ev.fail(error.TypeError, span, "mod expects 2 ints", .{});
    }
    if (args[1].int == 0) return ev.fail(error.DivisionByZero, span, "mod by zero", .{});
    return .{ .int = @mod(args[0].int, args[1].int) };
}

fn biMinMax(ev: *Evaluator, args: []const Value, span: Span, is_min: bool) EvalError!Value {
    if (args.len < 1) return ev.fail(error.ArityError, span, "min/max expects at least 1 number", .{});
    var best = args[0];
    var best_n = asNumber(best) orelse return ev.fail(error.TypeError, span, "min/max expected number, got {s}", .{best.typeName()});
    for (args[1..]) |a| {
        const cur_n = asNumber(a) orelse return ev.fail(error.TypeError, span, "min/max expected number, got {s}", .{a.typeName()});
        if ((is_min and cur_n < best_n) or (!is_min and cur_n > best_n)) {
            best = a;
            best_n = cur_n;
        }
    }
    return best;
}

fn biToInt(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "int expects 1 arg", .{});
    return switch (args[0]) {
        .int => args[0],
        .float => |f| .{ .int = @intFromFloat(f) },
        .string => |s| .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t"), 10) catch return ev.fail(error.TypeError, span, "cannot parse int '{s}'", .{s}) },
        else => ev.fail(error.TypeError, span, "cannot convert {s} to int", .{args[0].typeName()}),
    };
}

fn biToFloat(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "float expects 1 arg", .{});
    return switch (args[0]) {
        .float => args[0],
        .int => |n| .{ .float = @floatFromInt(n) },
        .string => |s| .{ .float = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t")) catch return ev.fail(error.TypeError, span, "cannot parse float '{s}'", .{s}) },
        else => ev.fail(error.TypeError, span, "cannot convert {s} to float", .{args[0].typeName()}),
    };
}

fn biShape(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "shape expects 1 arg", .{});
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(ev.aa);
    val.formatShape(ev.aa, args[0], &buf, 0) catch |err| return ev.mapAllocErr(err, span);
    return .{ .string = buf.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span) };
}

fn biAssertShape(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2 or args[1] != .map) {
        return ev.fail(error.ArityError, span, "assert-shape expects (assert-shape val {{:field :type ...}})", .{});
    }
    if (args[0] != .map) return ev.fail(error.ShapeMismatch, span, "assert-shape expected map, got {s}", .{args[0].typeName()});
    for (args[1].map) |spec| {
        const expected = spec.value.asKey() orelse return ev.fail(error.TypeError, span, "assert-shape type must be keyword", .{});
        const actual = val.mapGet(args[0].map, spec.key) orelse {
            return ev.fail(error.ShapeMismatch, span, "assert-shape missing required key ':{s}'", .{spec.key});
        };
        if (!matchesSpecType(actual, expected)) {
            return ev.fail(error.ShapeMismatch, span, "assert-shape key ':{s}' expected {s}, got {s}", .{ spec.key, expected, actual.typeName() });
        }
    }
    return args[0];
}

fn matchesSpecType(actual: Value, spec: []const u8) bool {
    if (std.mem.eql(u8, spec, "any")) return true;
    if (std.mem.eql(u8, spec, "str") or std.mem.eql(u8, spec, "string")) return actual == .string;
    if (std.mem.eql(u8, spec, "int")) return actual == .int;
    if (std.mem.eql(u8, spec, "float")) return actual == .float;
    if (std.mem.eql(u8, spec, "num") or std.mem.eql(u8, spec, "number")) return actual == .int or actual == .float;
    if (std.mem.eql(u8, spec, "bool")) return actual == .bool;
    if (std.mem.eql(u8, spec, "vec")) return actual == .vec;
    if (std.mem.eql(u8, spec, "list")) return actual == .list;
    if (std.mem.eql(u8, spec, "map")) return actual == .map;
    if (std.mem.eql(u8, spec, "image")) return actual == .image;
    return std.mem.eql(u8, actual.typeName(), spec);
}

const PredKind = enum { list, vec, map, symbol, keyword, string, number, func };

fn biPred(ev: *Evaluator, args: []const Value, span: Span, kind: PredKind) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "predicate expects 1 arg", .{});
    const ok = switch (kind) {
        .list => args[0] == .list,
        .vec => args[0] == .vec,
        .map => args[0] == .map,
        .symbol => args[0] == .symbol,
        .keyword => args[0] == .keyword,
        .string => args[0] == .string,
        .number => args[0] == .int or args[0] == .float,
        .func => args[0] == .builtin or args[0] == .closure or args[0] == .pure_fn,
    };
    return .{ .bool = ok };
}

fn biCons(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len != 2) return ev.fail(error.ArityError, span, "cons expects (cons x coll)", .{});
    const tail: []const Value = switch (args[1]) {
        .nil => &.{},
        .list => |ls| ls,
        .vec => |vs| vs,
        else => return ev.fail(error.TypeError, span, "cons second arg must be list, vec, or nil, got {s}", .{args[1].typeName()}),
    };
    const out = ev.aa.alloc(Value, tail.len + 1) catch |err| return ev.mapAllocErr(err, span);
    out[0] = args[0];
    @memcpy(out[1..], tail);
    return .{ .list = out };
}

fn biApply(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len < 2) return ev.fail(error.ArityError, span, "apply expects (apply f arg... coll)", .{});
    const last = args[args.len - 1];
    const tail: []const Value = switch (last) {
        .nil => &.{},
        .list => |ls| ls,
        .vec => |vs| vs,
        else => return ev.fail(error.TypeError, span, "apply last arg must be list, vec, or nil, got {s}", .{last.typeName()}),
    };
    const prefix = args[1 .. args.len - 1];
    const flat = ev.aa.alloc(Value, prefix.len + tail.len) catch |err| return ev.mapAllocErr(err, span);
    @memcpy(flat[0..prefix.len], prefix);
    @memcpy(flat[prefix.len..], tail);
    return try ev.callValue(args[0], flat, span);
}

fn biSymbolKeyword(ev: *Evaluator, args: []const Value, span: Span, is_sym: bool) EvalError!Value {
    if (args.len != 1) return ev.fail(error.ArityError, span, "symbol/keyword expects 1 arg", .{});
    const name: []const u8 = switch (args[0]) {
        .string => |s| s,
        .symbol => |s| s,
        .keyword => |k| k,
        else => return ev.fail(error.TypeError, span, "symbol/keyword expects string, symbol, or keyword, got {s}", .{args[0].typeName()}),
    };
    if (name.len == 0) return ev.fail(error.TypeError, span, "symbol/keyword name cannot be empty", .{});
    const dup = ev.aa.dupe(u8, name) catch |err| return ev.mapAllocErr(err, span);
    return if (is_sym) .{ .symbol = dup } else .{ .keyword = dup };
}

fn biGensym(ev: *Evaluator, args: []const Value, span: Span) EvalError!Value {
    if (args.len > 1) return ev.fail(error.ArityError, span, "gensym expects 0 or 1 prefix string", .{});
    const prefix: []const u8 = if (args.len == 1) switch (args[0]) {
        .string => |s| s,
        .symbol => |s| s,
        else => return ev.fail(error.TypeError, span, "gensym prefix must be string or symbol", .{}),
    } else "G";
    ev.gensym_seq += 1;
    const name = ev.aa.print("{s}__{d}", .{ prefix, ev.gensym_seq }) catch |err| return ev.mapAllocErr(err, span);
    return .{ .symbol = name };
}
