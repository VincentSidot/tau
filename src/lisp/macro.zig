//! Pure, budget-bounded Lisp macro engine (`#34`): homoiconic `Expr <-> Value`,
//! quasiquote / unquote / unquote-splicing (`` ` `` / `~` / `~@`), `defmacro` /
//! `defmacro!`, and `macroexpand-1` / `macroexpand`.
//!
//! All macro expansions run under the evaluator's existing step/time/mem/depth
//! budgets and forbid `HostBridge` side-effects (`ev.in_macro_expand > 0`).

const std = @import("std");
const parser = @import("parser.zig");
const val = @import("value.zig");
const eval_mod = @import("eval.zig");

const Expr = parser.Expr;
const Span = parser.Span;
const Value = val.Value;
const EnvFrame = val.EnvFrame;
const Evaluator = eval_mod.Evaluator;
const EvalError = eval_mod.EvalError;

/// Converts a parsed AST `Expr` into a homoiconic `Value` (preserving lists vs vectors).
pub fn exprToValue(ev: *Evaluator, expr: Expr) EvalError!Value {
    try ev.stepCheck(expr.span);
    return switch (expr.kind) {
        .nil => .nil,
        .bool => |b| .{ .bool = b },
        .int => |n| .{ .int = n },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        .keyword => |k| .{ .keyword = k },
        .symbol => |s| .{ .symbol = s },
        .list => |xs| blk: {
            const out = ev.aa.alloc(Value, xs.len) catch |err| return ev.mapAllocErr(err, expr.span);
            for (xs, 0..) |c, i| out[i] = try exprToValue(ev, c);
            break :blk .{ .list = out };
        },
        .vec => |xs| blk: {
            const out = ev.aa.alloc(Value, xs.len) catch |err| return ev.mapAllocErr(err, expr.span);
            for (xs, 0..) |c, i| out[i] = try exprToValue(ev, c);
            break :blk .{ .vec = out };
        },
        .map => |xs| blk: {
            var entries: []const val.MapEntry = &.{};
            var i: usize = 0;
            while (i + 1 < xs.len) : (i += 2) {
                const kv = try exprToValue(ev, xs[i]);
                const k = kv.asKey() orelse return ev.fail(error.TypeError, xs[i].span, "quoted map key must be keyword or string", .{});
                const vv = try exprToValue(ev, xs[i + 1]);
                entries = val.mapAssoc(ev.aa, entries, k, vv) catch |err| return ev.mapAllocErr(err, expr.span);
            }
            break :blk .{ .map = entries };
        },
    };
}

/// Converts a macro-expanded `Value` back into an executable AST `Expr`.
pub fn valueToExpr(ev: *Evaluator, v: Value, span: Span) EvalError!Expr {
    try ev.stepCheck(span);
    return switch (v) {
        .nil => .{ .span = span, .kind = .nil },
        .bool => |b| .{ .span = span, .kind = .{ .bool = b } },
        .int => |n| .{ .span = span, .kind = .{ .int = n } },
        .float => |f| .{ .span = span, .kind = .{ .float = f } },
        .string => |s| .{ .span = span, .kind = .{ .string = s } },
        .keyword => |k| .{ .span = span, .kind = .{ .keyword = k } },
        .symbol => |s| .{ .span = span, .kind = .{ .symbol = s } },
        .list => |ls| blk: {
            const out = ev.aa.alloc(Expr, ls.len) catch |err| return ev.mapAllocErr(err, span);
            for (ls, 0..) |it, i| out[i] = try valueToExpr(ev, it, span);
            break :blk .{ .span = span, .kind = .{ .list = out } };
        },
        .vec => |vs| blk: {
            const out = ev.aa.alloc(Expr, vs.len) catch |err| return ev.mapAllocErr(err, span);
            for (vs, 0..) |it, i| out[i] = try valueToExpr(ev, it, span);
            break :blk .{ .span = span, .kind = .{ .vec = out } };
        },
        .map => |ms| blk: {
            const out = ev.aa.alloc(Expr, ms.len * 2) catch |err| return ev.mapAllocErr(err, span);
            for (ms, 0..) |e, i| {
                out[i * 2] = .{ .span = span, .kind = .{ .keyword = e.key } };
                out[i * 2 + 1] = try valueToExpr(ev, e.value, span);
            }
            break :blk .{ .span = span, .kind = .{ .map = out } };
        },
        .image, .builtin, .closure, .pure_fn, .macro => ev.fail(
            error.TypeError,
            span,
            "macro expansion cannot emit non-code value of type {s}",
            .{v.typeName()},
        ),
    };
}

/// Evaluates `(quasiquote expr)` supporting nested `` ` ``, `~`, and `~@`.
pub fn evalQuasiquote(ev: *Evaluator, expr: Expr, env: ?*const EnvFrame, qq_depth: usize) EvalError!Value {
    try ev.stepCheck(expr.span);
    switch (expr.kind) {
        .list => |items| {
            if (items.len > 0 and items[0].kind == .symbol) {
                const head = items[0].kind.symbol;
                if (std.mem.eql(u8, head, "unquote")) {
                    if (items.len != 2) return ev.fail(error.ArityError, expr.span, "unquote (~) expects 1 form", .{});
                    if (qq_depth == 0) return try ev.evalExpr(items[1], env);
                    const inner = try evalQuasiquote(ev, items[1], env, qq_depth - 1);
                    return try makePairList(ev, "unquote", inner, expr.span);
                }
                if (std.mem.eql(u8, head, "unquote-splicing")) {
                    if (items.len != 2) return ev.fail(error.ArityError, expr.span, "unquote-splicing (~@) expects 1 form", .{});
                    if (qq_depth == 0) return ev.fail(error.SyntaxError, expr.span, "unquote-splicing (~@) is only valid inside a list or vector", .{});
                    const inner = try evalQuasiquote(ev, items[1], env, qq_depth - 1);
                    return try makePairList(ev, "unquote-splicing", inner, expr.span);
                }
                if (std.mem.eql(u8, head, "quasiquote")) {
                    if (items.len != 2) return ev.fail(error.ArityError, expr.span, "quasiquote (`) expects 1 form", .{});
                    const inner = try evalQuasiquote(ev, items[1], env, qq_depth + 1);
                    return try makePairList(ev, "quasiquote", inner, expr.span);
                }
            }
            const slice = try evalQuasiquoteSeq(ev, items, env, qq_depth, expr.span);
            return .{ .list = slice };
        },
        .vec => |items| {
            const slice = try evalQuasiquoteSeq(ev, items, env, qq_depth, expr.span);
            return .{ .vec = slice };
        },
        .map => |items| {
            var entries: []const val.MapEntry = &.{};
            var i: usize = 0;
            while (i + 1 < items.len) : (i += 2) {
                const kv = try evalQuasiquote(ev, items[i], env, qq_depth);
                const k = kv.asKey() orelse return ev.fail(error.TypeError, items[i].span, "quasiquoted map key must be keyword or string", .{});
                const vv = try evalQuasiquote(ev, items[i + 1], env, qq_depth);
                entries = val.mapAssoc(ev.aa, entries, k, vv) catch |err| return ev.mapAllocErr(err, expr.span);
            }
            return .{ .map = entries };
        },
        else => return try exprToValue(ev, expr),
    }
}

fn evalQuasiquoteSeq(
    ev: *Evaluator,
    items: []const Expr,
    env: ?*const EnvFrame,
    qq_depth: usize,
    span: Span,
) EvalError![]const Value {
    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(ev.aa);
    for (items) |child| {
        if (qq_depth == 0 and child.kind == .list and child.kind.list.len > 0 and
            child.kind.list[0].kind == .symbol and std.mem.eql(u8, child.kind.list[0].kind.symbol, "unquote-splicing"))
        {
            if (child.kind.list.len != 2) {
                return ev.fail(error.ArityError, child.span, "unquote-splicing (~@) expects 1 form", .{});
            }
            const sv = try ev.evalExpr(child.kind.list[1], env);
            switch (sv) {
                .nil => {},
                .list => |ls| out.appendSlice(ev.aa, ls) catch |err| return ev.mapAllocErr(err, child.span),
                .vec => |vs| out.appendSlice(ev.aa, vs) catch |err| return ev.mapAllocErr(err, child.span),
                else => return ev.fail(error.TypeError, child.span, "unquote-splicing (~@) expects list, vec, or nil, got {s}", .{sv.typeName()}),
            }
        } else {
            const v = try evalQuasiquote(ev, child, env, qq_depth);
            out.append(ev.aa, v) catch |err| return ev.mapAllocErr(err, span);
        }
    }
    return out.toOwnedSlice(ev.aa) catch |err| return ev.mapAllocErr(err, span);
}

fn makePairList(ev: *Evaluator, head_sym: []const u8, arg: Value, span: Span) EvalError!Value {
    const out = ev.aa.alloc(Value, 2) catch |err| return ev.mapAllocErr(err, span);
    out[0] = .{ .symbol = head_sym };
    out[1] = arg;
    return .{ .list = out };
}

/// Evaluates `(defmacro name [params...] body...)` or `(defmacro! ...)`.
pub fn evalDefmacro(ev: *Evaluator, rest: []const Expr, span: Span, persistent: bool) EvalError!Value {
    if (rest.len < 3) {
        return ev.fail(error.ArityError, span, "defmacro expects (defmacro name [params...] body...)", .{});
    }
    if (rest[0].kind != .symbol) {
        return ev.fail(error.TypeError, rest[0].span, "defmacro name must be a symbol", .{});
    }
    const name = rest[0].kind.symbol;
    const spec = try ev.parseParamSpec(rest[1]);
    const mc = ev.aa.create(val.Macro) catch |err| return ev.mapAllocErr(err, span);
    mc.* = .{
        .name = name,
        .params = spec.params,
        .rest_param = spec.rest_param,
        .body = rest[2..],
        .persistent = persistent,
    };
    const mv: Value = .{ .macro = mc };
    try ev.putLocalDef(name, mv, span);
    if (persistent) {
        if (ev.bridge) |br| {
            if (br.commitDefFn) |commit| {
                try commit(br.ctx, name, mv, .{ .is_pure_fn = true });
            }
        }
        try ev.recordCommittedDef(name, span);
    }
    return mv;
}

/// Expands a single macro invocation under pure mode and strict step/depth/memory budgets.
pub fn invokeMacro(ev: *Evaluator, mc: *const val.Macro, raw_args: []const Expr, span: Span) EvalError!Value {
    if (mc.rest_param != null) {
        if (raw_args.len < mc.params.len) {
            return ev.fail(error.ArityError, span, "macro '{s}' expects at least {d} argument(s), got {d}", .{ mc.name, mc.params.len, raw_args.len });
        }
    } else if (raw_args.len != mc.params.len) {
        return ev.fail(error.ArityError, span, "macro '{s}' expects {d} argument(s), got {d}", .{ mc.name, mc.params.len, raw_args.len });
    }
    if (ev.depth >= ev.budget.max_depth) {
        return ev.fail(error.BudgetDepthExceeded, span, "macro expansion depth budget ({d}) exceeded in '{s}'", .{ ev.budget.max_depth, mc.name });
    }

    ev.depth += 1;
    defer ev.depth -= 1;
    ev.in_macro_expand += 1;
    defer ev.in_macro_expand -= 1;

    var call_env: ?*const EnvFrame = null;
    for (mc.params, 0..) |pname, i| {
        const aval = try exprToValue(ev, raw_args[i]);
        const frame = ev.aa.create(EnvFrame) catch |err| return ev.mapAllocErr(err, span);
        frame.* = .{ .name = pname, .value = aval, .parent = call_env };
        call_env = frame;
    }
    if (mc.rest_param) |rname| {
        const extra = raw_args[mc.params.len..];
        const rest_vals = ev.aa.alloc(Value, extra.len) catch |err| return ev.mapAllocErr(err, span);
        for (extra, 0..) |e, i| rest_vals[i] = try exprToValue(ev, e);
        const frame = ev.aa.create(EnvFrame) catch |err| return ev.mapAllocErr(err, span);
        frame.* = .{ .name = rname, .value = .{ .list = rest_vals }, .parent = call_env };
        call_env = frame;
    }
    return try ev.evalDo(mc.body, call_env);
}

/// Evaluates `(macroexpand-1 form)` or `(macroexpand form)` without evaluating the final result.
pub fn evalMacroexpand(
    ev: *Evaluator,
    rest: []const Expr,
    env: ?*const EnvFrame,
    span: Span,
    recursive: bool,
) EvalError!Value {
    if (rest.len != 1) {
        return ev.fail(error.ArityError, span, "macroexpand expects 1 quoted form argument", .{});
    }
    var cur = try ev.evalExpr(rest[0], env);
    while (true) {
        try ev.stepCheck(span);
        if (cur != .list or cur.list.len == 0 or cur.list[0] != .symbol) return cur;
        const mc = (try ev.lookupMacro(cur.list[0].symbol, env, span)) orelse return cur;
        const arg_exprs = ev.aa.alloc(Expr, cur.list.len - 1) catch |err| return ev.mapAllocErr(err, span);
        for (cur.list[1..], 0..) |item, i| {
            arg_exprs[i] = try valueToExpr(ev, item, span);
        }
        cur = try invokeMacro(ev, mc, arg_exprs, span);
        if (!recursive) return cur;
    }
}

test "tau-lang v2 supports raw strings, first-class JSON literals, and $blob sigils" {
    const root = @import("root.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Raw strings with level delimiters and leading newline stripping.
    var r_raw = try root.run(gpa, io,
        \\{:a #[hello "world" \d+\n]#
        \\ :b #=[contains ]# inside]=#
        \\ :c #[
        \\line1
        \\line2]#}
    , .{});
    defer r_raw.deinit();
    try std.testing.expect(r_raw.ok);
    try std.testing.expectEqualStrings("hello \"world\" \\d+\\n", (val.mapGet(r_raw.value.map, "a") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("contains ]# inside", (val.mapGet(r_raw.value.map, "b") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("line1\nline2", (val.mapGet(r_raw.value.map, "c") orelse return error.TestUnexpectedResult).string);

    // 2. First-class JSON literals (colons, null, \uXXXX + surrogate pair) alongside EDN keywords.
    var r_json = try root.run(gpa, io,
        \\(let [obj {"paths": ["a.glb", "b.png"], "scene": true, "empty": null, "nested": {"n": 42}, "u": "\u00e9\uD83D\uDE80"}
        \\      edn {:kw :val "k" :kwval}]
        \\  {:p (first (:paths obj)) :s (:scene obj) :e (nil? (:empty obj)) :n (get-in obj [:nested :n]) :u (:u obj) :kw (:kw edn) :kv (get edn "k")})
    , .{});
    defer r_json.deinit();
    try std.testing.expect(r_json.ok);
    try std.testing.expectEqualStrings("a.glb", (val.mapGet(r_json.value.map, "p") orelse return error.TestUnexpectedResult).string);
    try std.testing.expect((val.mapGet(r_json.value.map, "s") orelse return error.TestUnexpectedResult).bool);
    try std.testing.expect((val.mapGet(r_json.value.map, "e") orelse return error.TestUnexpectedResult).bool);
    try std.testing.expectEqual(@as(i64, 42), (val.mapGet(r_json.value.map, "n") orelse return error.TestUnexpectedResult).int);
    try std.testing.expectEqualStrings("é🚀", (val.mapGet(r_json.value.map, "u") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("val", (val.mapGet(r_json.value.map, "kw") orelse return error.TestUnexpectedResult).keyword);
    try std.testing.expectEqualStrings("kwval", (val.mapGet(r_json.value.map, "kv") orelse return error.TestUnexpectedResult).keyword);

    // 3. $blob sigil lookup & missing blob diagnostic.
    const blobs = [_]val.BlobEntry{
        .{ .name = "old", .content = "const x = \"a\";" },
        .{ .name = "new", .content = "const x = \"b\";" },
    };
    var r_blob = try root.run(gpa, io, "(str $old \" -> \" $new)", .{ .blobs = &blobs });
    defer r_blob.deinit();
    try std.testing.expect(r_blob.ok);
    try std.testing.expectEqualStrings("const x = \"a\"; -> const x = \"b\";", r_blob.value.string);

    var r_missing = try root.run(gpa, io, "$nope", .{ .blobs = &blobs });
    defer r_missing.deinit();
    try std.testing.expect(!r_missing.ok);
    try std.testing.expectEqual(EvalError.MissingKey, r_missing.error_kind.?);
}

test "tau-lang v2 macros support quasiquote, splicing, gensym hygiene, macroexpand, pure guard, and budget cuts" {
    const root = @import("root.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. when-let, hygienic swap/double via gensym, variadic & body, and macroexpand-1.
    const code =
        \\(defmacro when-let [binding & body]
        \\  (let [sym (first binding) expr (nth binding 1)]
        \\    `(let [~sym ~expr] (when ~sym ~@body))))
        \\(defmacro with-fallback [fb & body]
        \\  `(try (do ~@body) (catch _ ~fb)))
        \\(defmacro add-twice [expr]
        \\  (let [tmp (gensym "v")]
        \\    `(let [~tmp ~expr] (+ ~tmp ~tmp))))
        \\(let [v 100]
        \\  {:wl (when-let [x (+ 20 1)] (* x 2))
        \\   :wl-nil (when-let [x nil] (/ 1 0))
        \\   :fb (with-fallback :recovered (/ 1 0))
        \\   :hyg (+ v (add-twice 5))
        \\   :exp (first (macroexpand-1 '(with-fallback 0 (+ 1 2))))})
    ;
    var r = try root.run(gpa, io, code, .{});
    defer r.deinit();
    try std.testing.expect(r.ok);
    try std.testing.expectEqual(@as(i64, 42), (val.mapGet(r.value.map, "wl") orelse return error.TestUnexpectedResult).int);
    try std.testing.expect((val.mapGet(r.value.map, "wl-nil") orelse return error.TestUnexpectedResult) == .nil);
    try std.testing.expectEqualStrings("recovered", (val.mapGet(r.value.map, "fb") orelse return error.TestUnexpectedResult).keyword);
    try std.testing.expectEqual(@as(i64, 110), (val.mapGet(r.value.map, "hyg") orelse return error.TestUnexpectedResult).int);
    try std.testing.expectEqualStrings("try", (val.mapGet(r.value.map, "exp") orelse return error.TestUnexpectedResult).symbol);

    // 2. Variadic functions `[a & rest]` + `apply`.
    var r_var = try root.run(gpa, io,
        \\(defn sum-from [base & xs] (reduce + base xs))
        \\{:v (sum-from 10 1 2 3) :a (apply + 1 [2 3 4])}
    , .{});
    defer r_var.deinit();
    try std.testing.expect(r_var.ok);
    try std.testing.expectEqual(@as(i64, 16), (val.mapGet(r_var.value.map, "v") orelse return error.TestUnexpectedResult).int);
    try std.testing.expectEqual(@as(i64, 10), (val.mapGet(r_var.value.map, "a") orelse return error.TestUnexpectedResult).int);

    // 3. Macro-bomb is preempted cleanly by step/depth budgets.
    var r_bomb = try root.run(gpa, io, "(defmacro bomb [x] `(bomb ~x)) (bomb 1)", .{
        .budget = .{ .max_steps = 500, .max_depth = 16 },
    });
    defer r_bomb.deinit();
    try std.testing.expect(!r_bomb.ok);
    try std.testing.expect(r_bomb.error_kind.? == error.BudgetDepthExceeded or r_bomb.error_kind.? == error.BudgetStepsExceeded);

    // 4. Host side-effects are strictly forbidden during macro expansion.
    const dummy_host = struct {
        fn callHost(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const Value, _: u64, _: *[256]u8, _: *usize) EvalError!Value {
            return .{ .int = 1 };
        }
    };
    var dummy: u8 = 0;
    var r_pure = try root.run(gpa, io, "(defmacro bad [] (mcp/call \"s\" \"t\" {}) 1) (bad)", .{
        .bridge = .{ .ctx = &dummy, .callHostFn = dummy_host.callHost },
    });
    defer r_pure.deinit();
    try std.testing.expect(!r_pure.ok);
    try std.testing.expectEqual(EvalError.HostError, r_pure.error_kind.?);
}
