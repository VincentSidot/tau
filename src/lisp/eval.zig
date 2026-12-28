//! Step-bounded, memory-bounded, preemptible Clojure-EDN evaluator (`#21`).
//! Enforces 4 orthogonal budgets (`max_steps`, `timeout_ms`, `max_mem_bytes`, `max_calls`)
//! plus `max_depth` and per-step `cancel_flag` checks (`< 10 us` responsiveness).

const std = @import("std");
const parser = @import("parser.zig");
const val = @import("value.zig");
const builtins = @import("builtins.zig");
const macro_mod = @import("macro.zig");

const Allocator = std.mem.Allocator;
const Expr = parser.Expr;
const Span = parser.Span;
const Value = val.Value;
const EnvFrame = val.EnvFrame;

/// Daemon hard ceilings that no caller-requested budget may exceed.
pub const hard_max_steps: u64 = 500_000;
/// Hard ceiling for wall-clock execution timeout (milliseconds).
pub const hard_max_timeout_ms: u64 = 120_000;
/// Hard ceiling for eval arena memory (bytes).
pub const hard_max_mem_bytes: usize = 32 << 20;
/// Hard ceiling for external `HostBridge` calls per eval.
pub const hard_max_calls: u32 = 64;
/// Hard ceiling for Lisp call stack depth.
pub const hard_max_depth: u16 = 128;

/// Execution budget enforced during a single `eval` invocation.
pub const EvalBudget = struct {
    max_steps: u64 = 50_000,
    timeout_ms: u64 = 15_000,
    max_mem_bytes: usize = 8 << 20,
    max_calls: u32 = 16,
    max_depth: u16 = 64,

    /// Clamps requested limits against the daemon's hard ceilings.
    pub fn clamped(self: EvalBudget) EvalBudget {
        return .{
            .max_steps = @min(if (self.max_steps == 0) 1 else self.max_steps, hard_max_steps),
            .timeout_ms = @min(if (self.timeout_ms == 0) 1 else self.timeout_ms, hard_max_timeout_ms),
            .max_mem_bytes = @min(@max(self.max_mem_bytes, 4096), hard_max_mem_bytes),
            .max_calls = @min(self.max_calls, hard_max_calls),
            .max_depth = @min(@max(self.max_depth, 4), hard_max_depth),
        };
    }
};

/// Errors produced during evaluation.
pub const EvalError = error{
    OutOfMemory,
    SyntaxError,
    TypeError,
    ArityError,
    UnboundSymbol,
    MissingKey,
    DivisionByZero,
    NotCallable,
    NotPersistable,
    InvalidRegex,
    InvalidJson,
    ShapeMismatch,
    HostError,
    BudgetStepsExceeded,
    BudgetTimeExceeded,
    BudgetMemExceeded,
    BudgetCallsExceeded,
    BudgetDepthExceeded,
    Cancelled,
};

/// Returns true if `err` is a hard preemption/budget cut that `(try ...)` must never swallow.
pub fn isUnrecoverable(err: EvalError) bool {
    return switch (err) {
        error.Cancelled,
        error.BudgetStepsExceeded,
        error.BudgetTimeExceeded,
        error.BudgetMemExceeded,
        error.BudgetCallsExceeded,
        error.BudgetDepthExceeded,
        error.OutOfMemory,
        => true,
        else => false,
    };
}

/// Optional metadata passed to `(def name {:ttl-ms 60000} val)`.
pub const DefOptions = struct {
    ttl_ms: ?u64 = null,
    is_pure_fn: bool = false,
};

/// Host bridge connecting the pure Lisp runtime to `VoidFS`, `ValueStore`, `ToolGate`, and MCP.
pub const HostBridge = struct {
    ctx: *anyopaque,
    /// Invokes a host/namespaced function (`tool/call`, `mcp/call`, `void/*`, `agent/*`, `img/*`, `history/*`, `sys/status`, `help`, `env`, `meta`, `fresh?`).
    callHostFn: *const fn (
        ctx: *anyopaque,
        aa: Allocator,
        name: []const u8,
        args: []const Value,
        remaining_ms: u64,
        err_buf: *[256]u8,
        err_len: *usize,
    ) EvalError!Value,
    /// Looks up a persistent binding (`def`, `defn!`, `*1..*3`) in session `ValueStore`.
    lookupPersistentFn: ?*const fn (ctx: *anyopaque, aa: Allocator, name: []const u8) Allocator.Error!?Value = null,
    /// Commits a `(def ...)` or `(defn! ...)` immediately so partial work survives a later budget cut.
    commitDefFn: ?*const fn (ctx: *anyopaque, name: []const u8, value: Value, opts: DefOptions) EvalError!void = null,
    /// Removes a persistent binding via `(undef name)`.
    undefFn: ?*const fn (ctx: *anyopaque, name: []const u8) void = null,
    /// Loads source code for `(load "/void/...")` into `aa`.
    loadSourceFn: ?*const fn (ctx: *anyopaque, aa: Allocator, path: []const u8) EvalError![]const u8 = null,
};

/// Structured diagnostic message captured on the first failure.
pub const EvalDiag = struct {
    line: u32 = 1,
    col: u32 = 1,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,

    /// Returns the formatted diagnostic slice.
    pub fn message(self: *const EvalDiag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    /// Formats `fmt` with `args` into the inline diagnostic buffer.
    pub fn set(self: *EvalDiag, span: Span, comptime fmt: []const u8, args: anytype) void {
        self.line = span.line;
        self.col = span.col;
        const w = std.mem.print(&self.msg_buf, fmt, args) catch self.msg_buf[0..0];
        self.msg_len = w.len;
    }
};

const LocalBinding = struct {
    name: []const u8,
    value: Value,
};

/// Stateful evaluator executing a parsed program inside a bounded arena.
pub const Evaluator = struct {
    aa: Allocator,
    bounded: *val.BoundedAllocator,
    io: std.Io,
    budget: EvalBudget,
    start_ts: std.Io.Timestamp,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    bridge: ?HostBridge = null,
    blobs: []const val.BlobEntry = &.{},
    steps: u64 = 0,
    calls: u32 = 0,
    depth: u16 = 0,
    in_macro_expand: u16 = 0,
    gensym_seq: u64 = 0,
    local_defs: std.ArrayList(LocalBinding) = .empty,
    committed_defs: std.ArrayList([]const u8) = .empty,
    diag: EvalDiag = .{},

    /// Initializes an evaluator bound to arena allocator `aa` and `bounded` tracker.
    pub fn init(
        aa: Allocator,
        bounded: *val.BoundedAllocator,
        io: std.Io,
        budget: EvalBudget,
        cancel_flag: ?*const std.atomic.Value(bool),
        bridge: ?HostBridge,
        blobs: []const val.BlobEntry,
    ) Evaluator {
        return .{
            .aa = aa,
            .bounded = bounded,
            .io = io,
            .budget = budget.clamped(),
            .start_ts = std.Io.Timestamp.now(io, .awake),
            .cancel_flag = cancel_flag,
            .bridge = bridge,
            .blobs = blobs,
        };
    }

    /// Returns elapsed wall-clock milliseconds since evaluation started.
    pub fn elapsedMs(self: *const Evaluator) u64 {
        const now = std.Io.Timestamp.now(self.io, .awake);
        const ns = self.start_ts.durationTo(now).toNanoseconds();
        if (ns <= 0) return 0;
        return @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    /// Evaluates a sequence of top-level forms and returns the value of the last form (or `nil`).
    pub fn evalProgram(self: *Evaluator, forms: []const Expr) EvalError!Value {
        var last: Value = .nil;
        for (forms) |form| {
            last = try self.evalExpr(form, null);
        }
        return last;
    }

    /// Records a diagnostic error and returns `err`.
    pub fn fail(self: *Evaluator, err: EvalError, span: Span, comptime fmt: []const u8, args: anytype) EvalError {
        self.diag.set(span, fmt, args);
        return err;
    }

    /// Converts allocation failures into `BudgetMemExceeded` when the bounded ceiling was hit.
    pub fn mapAllocErr(self: *Evaluator, err: Allocator.Error, span: Span) EvalError {
        if (self.bounded.exceeded) {
            return self.fail(error.BudgetMemExceeded, span, "memory budget ({d} bytes) exceeded", .{self.budget.max_mem_bytes});
        }
        return err;
    }

    /// Enforces cancel_flag, step count, wall-clock timeout, and memory ceiling.
    pub fn stepCheck(self: *Evaluator, span: Span) EvalError!void {
        if (self.cancel_flag) |cf| {
            if (cf.load(.monotonic)) {
                return self.fail(error.Cancelled, span, "eval cancelled at line {d} col {d}", .{ span.line, span.col });
            }
        }
        if (self.bounded.exceeded) {
            return self.fail(error.BudgetMemExceeded, span, "memory budget ({d} bytes) exceeded", .{self.budget.max_mem_bytes});
        }
        self.steps += 1;
        if (self.steps > self.budget.max_steps) {
            return self.fail(error.BudgetStepsExceeded, span, "step budget ({d}) exceeded at line {d} col {d}", .{ self.budget.max_steps, span.line, span.col });
        }
        if ((self.steps & 63) == 0) {
            const elapsed = self.elapsedMs();
            if (elapsed >= self.budget.timeout_ms) {
                return self.fail(error.BudgetTimeExceeded, span, "timeout budget ({d}ms) exceeded at line {d} col {d}", .{ self.budget.timeout_ms, span.line, span.col });
            }
        }
    }

    /// Evaluates a single AST expression under lexical environment `env`.
    pub fn evalExpr(self: *Evaluator, expr: Expr, env: ?*const EnvFrame) EvalError!Value {
        try self.stepCheck(expr.span);
        return switch (expr.kind) {
            .nil => .nil,
            .bool => |b| .{ .bool = b },
            .int => |n| .{ .int = n },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = s },
            .keyword => |k| .{ .keyword = k },
            .symbol => |name| try self.resolveSymbol(name, env, expr.span),
            .vec => |items| {
                const out = self.aa.alloc(Value, items.len) catch |err| return self.mapAllocErr(err, expr.span);
                for (items, 0..) |it, i| out[i] = try self.evalExpr(it, env);
                return .{ .vec = out };
            },
            .map => |items| {
                var entries: []const val.MapEntry = &.{};
                var i: usize = 0;
                while (i + 1 < items.len) : (i += 2) {
                    const kv = try self.evalExpr(items[i], env);
                    const key = kv.asKey() orelse return self.fail(error.TypeError, items[i].span, "map key must be keyword or string, got {s}", .{kv.typeName()});
                    const vv = try self.evalExpr(items[i + 1], env);
                    entries = val.mapAssoc(self.aa, entries, key, vv) catch |err| return self.mapAllocErr(err, expr.span);
                }
                return .{ .map = entries };
            },
            .list => |items| try self.evalList(items, env, expr.span),
        };
    }

    fn resolveSymbol(self: *Evaluator, name: []const u8, env: ?*const EnvFrame, span: Span) EvalError!Value {
        var cur = env;
        while (cur) |frame| {
            if (std.mem.eql(u8, frame.name, name)) return frame.value;
            cur = frame.parent;
        }
        // Search eval-local defs in reverse so newer re-definitions shadow older ones.
        var idx = self.local_defs.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.eql(u8, self.local_defs.items[idx].name, name)) {
                return self.local_defs.items[idx].value;
            }
        }
        if (builtins.resolve(name)) |bid| return .{ .builtin = bid };
        if (self.bridge) |br| {
            if (br.lookupPersistentFn) |lookup| {
                const found = lookup(br.ctx, self.aa, name) catch |err| return self.mapAllocErr(err, span);
                if (found) |fv| return fv;
            }
        }
        return self.fail(error.UnboundSymbol, span, "unbound symbol '{s}' at line {d} col {d}", .{ name, span.line, span.col });
    }

    /// Resolves `name` to a `*const Macro` if bound as a macro (respecting lexical shadowing).
    pub fn lookupMacro(self: *Evaluator, name: []const u8, env: ?*const EnvFrame, span: Span) EvalError!?*const val.Macro {
        var cur = env;
        while (cur) |frame| {
            if (std.mem.eql(u8, frame.name, name)) {
                return if (frame.value == .macro) frame.value.macro else null;
            }
            cur = frame.parent;
        }
        var idx = self.local_defs.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.eql(u8, self.local_defs.items[idx].name, name)) {
                return if (self.local_defs.items[idx].value == .macro) self.local_defs.items[idx].value.macro else null;
            }
        }
        if (self.bridge) |br| {
            if (br.lookupPersistentFn) |lookup| {
                const found = lookup(br.ctx, self.aa, name) catch |err| return self.mapAllocErr(err, span);
                if (found) |fv| return if (fv == .macro) fv.macro else null;
            }
        }
        return null;
    }

    fn evalList(self: *Evaluator, items: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (items.len == 0) return .{ .list = &.{} };
        if (items[0].kind == .symbol) {
            const head = items[0].kind.symbol;
            if (std.mem.eql(u8, head, "quote")) return try self.evalQuote(items[1..], span);
            if (std.mem.eql(u8, head, "quasiquote")) {
                if (items.len != 2) return self.fail(error.ArityError, span, "quasiquote expects 1 argument", .{});
                return try macro_mod.evalQuasiquote(self, items[1], env, 0);
            }
            if (std.mem.eql(u8, head, "unquote") or std.mem.eql(u8, head, "unquote-splicing")) {
                return self.fail(error.SyntaxError, span, "'{s}' is only valid inside quasiquote (`)", .{head});
            }
            if (std.mem.eql(u8, head, "blob")) return try self.evalBlob(items[1..], env, span);
            if (std.mem.eql(u8, head, "def")) return try self.evalDef(items[1..], env, span);
            if (std.mem.eql(u8, head, "defn")) return try self.evalDefn(items[1..], env, span, false);
            if (std.mem.eql(u8, head, "defn!")) return try self.evalDefn(items[1..], env, span, true);
            if (std.mem.eql(u8, head, "defmacro")) return try macro_mod.evalDefmacro(self, items[1..], span, false);
            if (std.mem.eql(u8, head, "defmacro!")) return try macro_mod.evalDefmacro(self, items[1..], span, true);
            if (std.mem.eql(u8, head, "macroexpand-1")) return try macro_mod.evalMacroexpand(self, items[1..], env, span, false);
            if (std.mem.eql(u8, head, "macroexpand")) return try macro_mod.evalMacroexpand(self, items[1..], env, span, true);
            if (std.mem.eql(u8, head, "undef")) return try self.evalUndef(items[1..], span);
            if (std.mem.eql(u8, head, "let")) return try self.evalLet(items[1..], env, span);
            if (std.mem.eql(u8, head, "fn")) return try self.evalFn(items[1..], env, span);
            if (std.mem.eql(u8, head, "if")) return try self.evalIf(items[1..], env, span);
            if (std.mem.eql(u8, head, "when")) return try self.evalWhen(items[1..], env, span);
            if (std.mem.eql(u8, head, "cond")) return try self.evalCond(items[1..], env, span);
            if (std.mem.eql(u8, head, "do")) return try self.evalDo(items[1..], env);
            if (std.mem.eql(u8, head, "and")) return try self.evalAnd(items[1..], env);
            if (std.mem.eql(u8, head, "or")) return try self.evalOr(items[1..], env);
            if (std.mem.eql(u8, head, "->")) return try self.evalThread(items[1..], env, span, true);
            if (std.mem.eql(u8, head, "->>")) return try self.evalThread(items[1..], env, span, false);
            if (std.mem.eql(u8, head, "load")) return try self.evalLoad(items[1..], env, span);
            if (std.mem.eql(u8, head, "try")) return try self.evalTry(items[1..], env, span);
            if (isHostSymbol(head)) return try self.evalHostCall(head, items[1..], env, span);
            if (try self.lookupMacro(head, env, span)) |mc| {
                const expanded_val = try macro_mod.invokeMacro(self, mc, items[1..], span);
                const expanded_expr = try macro_mod.valueToExpr(self, expanded_val, span);
                return try self.evalExpr(expanded_expr, env);
            }
        }

        const callee = try self.evalExpr(items[0], env);
        const args = self.aa.alloc(Value, items.len - 1) catch |err| return self.mapAllocErr(err, span);
        for (items[1..], 0..) |arg_expr, i| {
            args[i] = try self.evalExpr(arg_expr, env);
        }
        return try self.callValue(callee, args, span);
    }

    fn evalBlob(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len != 1) return self.fail(error.ArityError, span, "blob expects 1 name string", .{});
        const nv = try self.evalExpr(rest[0], env);
        const name = nv.asKey() orelse return self.fail(error.TypeError, rest[0].span, "blob name must be string or keyword", .{});
        for (self.blobs) |b| {
            if (std.mem.eql(u8, b.name, name)) return .{ .string = b.content };
        }
        return self.fail(error.MissingKey, span, "unknown blob '${s}' ({d} blob(s) provided)", .{ name, self.blobs.len });
    }

    fn evalQuote(self: *Evaluator, rest: []const Expr, span: Span) EvalError!Value {
        if (rest.len != 1) return self.fail(error.ArityError, span, "quote expects 1 argument", .{});
        return try macro_mod.exprToValue(self, rest[0]);
    }

    fn evalDef(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len != 2 and rest.len != 3) return self.fail(error.ArityError, span, "def expects (def name val) or (def name {{:ttl-ms N}} val)", .{});
        if (rest[0].kind != .symbol) return self.fail(error.TypeError, rest[0].span, "def name must be a symbol", .{});
        const name = rest[0].kind.symbol;
        var opts: DefOptions = .{};
        const val_expr = if (rest.len == 3) blk: {
            const meta_v = try self.evalExpr(rest[1], env);
            if (meta_v != .map) return self.fail(error.TypeError, rest[1].span, "def metadata must be a map", .{});
            if (val.mapGet(meta_v.map, "ttl-ms")) |tv| {
                if (tv != .int or tv.int < 0) return self.fail(error.TypeError, rest[1].span, ":ttl-ms must be a non-negative int", .{});
                opts.ttl_ms = @intCast(tv.int);
            }
            break :blk rest[2];
        } else rest[1];

        const v = try self.evalExpr(val_expr, env);
        try self.putLocalDef(name, v, span);
        if (self.bridge) |br| {
            if (br.commitDefFn) |commit| {
                try commit(br.ctx, name, v, opts);
            }
        }
        try self.recordCommittedDef(name, span);
        return v;
    }

    fn evalDefn(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span, persistent: bool) EvalError!Value {
        if (rest.len < 3) return self.fail(error.ArityError, span, "defn expects (defn name [params...] body...)", .{});
        if (rest[0].kind != .symbol) return self.fail(error.TypeError, rest[0].span, "defn name must be a symbol", .{});
        const name = rest[0].kind.symbol;
        const spec = try self.parseParamSpec(rest[1]);
        const body = rest[2..];

        if (persistent) {
            const pf = self.aa.create(val.PureFn) catch |err| return self.mapAllocErr(err, span);
            pf.* = .{ .name = name, .params = spec.params, .rest_param = spec.rest_param, .body = body };
            const fv: Value = .{ .pure_fn = pf };
            try self.putLocalDef(name, fv, span);
            if (self.bridge) |br| {
                if (br.commitDefFn) |commit| {
                    try commit(br.ctx, name, fv, .{ .is_pure_fn = true });
                }
            }
            try self.recordCommittedDef(name, span);
            return fv;
        }
        const cl = self.aa.create(val.Closure) catch |err| return self.mapAllocErr(err, span);
        cl.* = .{ .name = name, .params = spec.params, .rest_param = spec.rest_param, .body = body, .env = env };
        const fv: Value = .{ .closure = cl };
        try self.putLocalDef(name, fv, span);
        return fv;
    }

    fn evalUndef(self: *Evaluator, rest: []const Expr, span: Span) EvalError!Value {
        if (rest.len != 1 or rest[0].kind != .symbol) {
            return self.fail(error.ArityError, span, "undef expects a single symbol", .{});
        }
        const name = rest[0].kind.symbol;
        var i: usize = 0;
        while (i < self.local_defs.items.len) {
            if (std.mem.eql(u8, self.local_defs.items[i].name, name)) {
                _ = self.local_defs.swapRemove(i);
            } else {
                i += 1;
            }
        }
        if (self.bridge) |br| {
            if (br.undefFn) |uf| uf(br.ctx, name);
        }
        return .nil;
    }

    fn evalLet(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len < 1 or rest[0].kind != .vec) {
            return self.fail(error.SyntaxError, span, "let expects binding vector [k1 v1 ...]", .{});
        }
        const bindings = rest[0].kind.vec;
        if ((bindings.len & 1) != 0) {
            return self.fail(error.SyntaxError, rest[0].span, "let binding vector must have even length", .{});
        }
        var cur_env = env;
        var i: usize = 0;
        while (i + 1 < bindings.len) : (i += 2) {
            if (bindings[i].kind != .symbol) {
                return self.fail(error.TypeError, bindings[i].span, "let binding name must be a symbol", .{});
            }
            const bv = try self.evalExpr(bindings[i + 1], cur_env);
            const frame = self.aa.create(EnvFrame) catch |err| return self.mapAllocErr(err, bindings[i].span);
            frame.* = .{ .name = bindings[i].kind.symbol, .value = bv, .parent = cur_env };
            cur_env = frame;
        }
        return try self.evalDo(rest[1..], cur_env);
    }

    fn evalFn(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len < 2) return self.fail(error.ArityError, span, "fn expects (fn [params...] body...)", .{});
        const spec = try self.parseParamSpec(rest[0]);
        const cl = self.aa.create(val.Closure) catch |err| return self.mapAllocErr(err, span);
        cl.* = .{ .params = spec.params, .rest_param = spec.rest_param, .body = rest[1..], .env = env };
        return .{ .closure = cl };
    }

    /// Parsed parameter vector with optional variadic `& rest` binding (`#34`).
    pub const ParamSpec = struct {
        params: []const []const u8,
        rest_param: ?[]const u8 = null,
    };

    /// Parses `[a b]` or variadic `[a b & rest]` parameter vectors.
    pub fn parseParamSpec(self: *Evaluator, param_expr: Expr) EvalError!ParamSpec {
        if (param_expr.kind != .vec) return self.fail(error.SyntaxError, param_expr.span, "parameter list must be a vector", .{});
        const xs = param_expr.kind.vec;
        var amp_idx: ?usize = null;
        for (xs, 0..) |p, i| {
            if (p.kind != .symbol) return self.fail(error.TypeError, p.span, "parameter must be a symbol", .{});
            if (std.mem.eql(u8, p.kind.symbol, "&")) {
                if (amp_idx != null or i + 2 != xs.len) {
                    return self.fail(error.SyntaxError, p.span, "variadic '&' must be followed by exactly one rest parameter", .{});
                }
                amp_idx = i;
            }
        }
        const fixed_len = amp_idx orelse xs.len;
        const out = self.aa.alloc([]const u8, fixed_len) catch |err| return self.mapAllocErr(err, param_expr.span);
        for (xs[0..fixed_len], 0..) |p, i| out[i] = p.kind.symbol;
        const rest_p: ?[]const u8 = if (amp_idx) |ai| xs[ai + 1].kind.symbol else null;
        return .{ .params = out, .rest_param = rest_p };
    }

    fn evalIf(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len != 2 and rest.len != 3) return self.fail(error.ArityError, span, "if expects 2 or 3 arguments", .{});
        const test_v = try self.evalExpr(rest[0], env);
        if (test_v.isTruthy()) return try self.evalExpr(rest[1], env);
        return if (rest.len == 3) try self.evalExpr(rest[2], env) else .nil;
    }

    fn evalWhen(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len < 1) return self.fail(error.ArityError, span, "when expects at least 1 argument", .{});
        const test_v = try self.evalExpr(rest[0], env);
        if (!test_v.isTruthy()) return .nil;
        return try self.evalDo(rest[1..], env);
    }

    fn evalCond(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if ((rest.len & 1) != 0) return self.fail(error.SyntaxError, span, "cond expects an even number of test/expr forms", .{});
        var i: usize = 0;
        while (i + 1 < rest.len) : (i += 2) {
            const tv = try self.evalExpr(rest[i], env);
            if (tv.isTruthy()) return try self.evalExpr(rest[i + 1], env);
        }
        return .nil;
    }

    /// Evaluates a sequence of forms under `env` and returns the last value (or `nil`).
    pub fn evalDo(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame) EvalError!Value {
        var last: Value = .nil;
        for (rest) |e| last = try self.evalExpr(e, env);
        return last;
    }

    fn evalAnd(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame) EvalError!Value {
        var last: Value = .{ .bool = true };
        for (rest) |e| {
            last = try self.evalExpr(e, env);
            if (!last.isTruthy()) return last;
        }
        return last;
    }

    fn evalOr(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame) EvalError!Value {
        var last: Value = .nil;
        for (rest) |e| {
            last = try self.evalExpr(e, env);
            if (last.isTruthy()) return last;
        }
        return last;
    }

    fn evalThread(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span, first_pos: bool) EvalError!Value {
        if (rest.len < 1) return self.fail(error.ArityError, span, "threading macro expects at least 1 expression", .{});
        var acc = try self.evalExpr(rest[0], env);
        for (rest[1..]) |step| {
            try self.stepCheck(step.span);
            if (step.kind == .list and step.kind.list.len > 0) {
                const list = step.kind.list;
                const args = self.aa.alloc(Value, list.len) catch |err| return self.mapAllocErr(err, step.span);
                const head_val = if (list[0].kind == .symbol and isHostSymbol(list[0].kind.symbol)) null else try self.evalExpr(list[0], env);
                if (first_pos) {
                    args[0] = acc;
                    for (list[1..], 0..) |ae, i| args[i + 1] = try self.evalExpr(ae, env);
                } else {
                    for (list[1..], 0..) |ae, i| args[i] = try self.evalExpr(ae, env);
                    args[list.len - 1] = acc;
                }
                if (head_val) |callee| {
                    acc = try self.callValue(callee, args, step.span);
                } else {
                    acc = try self.invokeHost(list[0].kind.symbol, args, step.span);
                }
            } else {
                const callee = try self.evalExpr(step, env);
                const single = [_]Value{acc};
                acc = try self.callValue(callee, &single, step.span);
            }
        }
        return acc;
    }

    fn evalLoad(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len != 1) return self.fail(error.ArityError, span, "load expects 1 path string", .{});
        const pv = try self.evalExpr(rest[0], env);
        if (pv != .string) return self.fail(error.TypeError, rest[0].span, "load path must be a string", .{});
        const br = self.bridge orelse return self.fail(error.HostError, span, "load requires an active host bridge", .{});
        const loader = br.loadSourceFn orelse return self.fail(error.HostError, span, "load is not configured on this host bridge", .{});
        if (self.depth >= self.budget.max_depth) {
            return self.fail(error.BudgetDepthExceeded, span, "call depth budget ({d}) exceeded in load", .{self.budget.max_depth});
        }
        const src = try loader(br.ctx, self.aa, pv.string);
        var pdiag: parser.ParseDiag = .{};
        const forms = parser.parseProgram(self.aa, src, &pdiag) catch |err| switch (err) {
            error.OutOfMemory => return self.mapAllocErr(error.OutOfMemory, span),
            else => return self.fail(error.SyntaxError, span, "load '{s}' syntax error: {s}", .{ pv.string, pdiag.message() }),
        };
        self.depth += 1;
        defer self.depth -= 1;
        return try self.evalProgram(forms);
    }

    fn evalTry(self: *Evaluator, rest: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        if (rest.len != 2) return self.fail(error.SyntaxError, span, "try expects (try expr (catch e handler))", .{});
        const catch_form = rest[1];
        if (catch_form.kind != .list or catch_form.kind.list.len < 3 or
            catch_form.kind.list[0].kind != .symbol or
            !std.mem.eql(u8, catch_form.kind.list[0].kind.symbol, "catch") or
            catch_form.kind.list[1].kind != .symbol)
        {
            return self.fail(error.SyntaxError, catch_form.span, "try second form must be (catch sym handler...)", .{});
        }
        const saved_diag = self.diag;
        return self.evalExpr(rest[0], env) catch |err| {
            if (isUnrecoverable(err)) return err;
            const err_msg = self.aa.dupe(u8, self.diag.message()) catch |aerr| return self.mapAllocErr(aerr, span);
            const entries = self.aa.alloc(val.MapEntry, 2) catch |aerr| return self.mapAllocErr(aerr, span);
            entries[0] = .{ .key = "error", .value = .{ .keyword = @errorName(err) } };
            entries[1] = .{ .key = "message", .value = .{ .string = err_msg } };
            self.diag = saved_diag;
            const frame = self.aa.create(EnvFrame) catch |aerr| return self.mapAllocErr(aerr, catch_form.span);
            frame.* = .{
                .name = catch_form.kind.list[1].kind.symbol,
                .value = .{ .map = entries },
                .parent = env,
            };
            return try self.evalDo(catch_form.kind.list[2..], frame);
        };
    }

    fn evalHostCall(self: *Evaluator, name: []const u8, arg_exprs: []const Expr, env: ?*const EnvFrame, span: Span) EvalError!Value {
        const args = self.aa.alloc(Value, arg_exprs.len) catch |err| return self.mapAllocErr(err, span);
        for (arg_exprs, 0..) |ae, i| {
            args[i] = try self.evalExpr(ae, env);
        }
        return try self.invokeHost(name, args, span);
    }

    fn invokeHost(self: *Evaluator, name: []const u8, args: []const Value, span: Span) EvalError!Value {
        if (self.in_macro_expand > 0) {
            return self.fail(error.HostError, span, "host call '{s}' is forbidden during pure macro expansion", .{name});
        }
        const br = self.bridge orelse return self.fail(error.UnboundSymbol, span, "host function '{s}' unavailable in standalone mode", .{name});
        if (countsTowardCallBudget(name)) {
            if (self.calls >= self.budget.max_calls) {
                return self.fail(error.BudgetCallsExceeded, span, "external call budget ({d}) exceeded calling '{s}'", .{ self.budget.max_calls, name });
            }
            self.calls += 1;
        }
        const elapsed = self.elapsedMs();
        if (elapsed >= self.budget.timeout_ms) {
            return self.fail(error.BudgetTimeExceeded, span, "timeout budget ({d}ms) exceeded before '{s}'", .{ self.budget.timeout_ms, name });
        }
        const remaining = self.budget.timeout_ms - elapsed;
        var err_buf: [256]u8 = undefined;
        var err_len: usize = 0;
        var final_args = args;
        var expanded_pmap: [2]Value = undefined;
        // Support `(agent/pmap items (fn [x] {:task ...}) opts?)` by evaluating the
        // mapper closure in-process before handing concrete spec maps to the host bridge.
        if (std.mem.eql(u8, name, "agent/pmap") and args.len >= 2 and args[0] == .vec and
            (args[1] == .closure or args[1] == .pure_fn or args[1] == .builtin))
        {
            const items = args[0].vec;
            const specs = self.aa.alloc(Value, items.len) catch |err| return self.mapAllocErr(err, span);
            for (items, 0..) |item, i| {
                specs[i] = try self.callValue(args[1], &.{item}, span);
            }
            expanded_pmap[0] = .{ .vec = specs };
            expanded_pmap[1] = if (args.len >= 3) args[2] else .{ .map = &.{} };
            final_args = expanded_pmap[0..2];
        }
        return br.callHostFn(br.ctx, self.aa, name, final_args, remaining, &err_buf, &err_len) catch |err| {
            if (err_len > 0) {
                self.diag.set(span, "{s}", .{err_buf[0..err_len]});
            }
            return err;
        };
    }

    /// Invokes any callable `Value` (builtin, closure, pure_fn, keyword, or map).
    pub fn callValue(self: *Evaluator, callee: Value, args: []const Value, span: Span) EvalError!Value {
        try self.stepCheck(span);
        switch (callee) {
            .builtin => |bid| return try builtins.call(self, bid, args, span),
            .keyword => |k| {
                if (args.len != 1 and args.len != 2) return self.fail(error.ArityError, span, "keyword lookup :{s} expects 1 or 2 args", .{k});
                const fallback: Value = if (args.len == 2) args[1] else .nil;
                if (args[0] == .nil) return fallback;
                if (args[0] == .image) return imageField(args[0].image, k) orelse fallback;
                if (args[0] != .map) return fallback;
                return val.mapGet(args[0].map, k) orelse fallback;
            },
            .map => |ms| {
                if (args.len != 1 and args.len != 2) return self.fail(error.ArityError, span, "map lookup expects 1 or 2 args", .{});
                const fallback: Value = if (args.len == 2) args[1] else .nil;
                const k = args[0].asKey() orelse return fallback;
                return val.mapGet(ms, k) orelse fallback;
            },
            .closure => |cl| return try self.invokeUserFn(cl.params, cl.rest_param, cl.body, cl.env, args, span),
            .pure_fn => |pf| return try self.invokeUserFn(pf.params, pf.rest_param, pf.body, null, args, span),
            else => return self.fail(error.NotCallable, span, "value of type {s} is not callable", .{callee.typeName()}),
        }
    }

    fn invokeUserFn(
        self: *Evaluator,
        params: []const []const u8,
        rest_param: ?[]const u8,
        body: []const Expr,
        base_env: ?*const EnvFrame,
        args: []const Value,
        span: Span,
    ) EvalError!Value {
        if (rest_param != null) {
            if (args.len < params.len) {
                return self.fail(error.ArityError, span, "expected at least {d} argument(s), got {d}", .{ params.len, args.len });
            }
        } else if (args.len != params.len) {
            return self.fail(error.ArityError, span, "expected {d} argument(s), got {d}", .{ params.len, args.len });
        }
        if (self.depth >= self.budget.max_depth) {
            return self.fail(error.BudgetDepthExceeded, span, "call depth budget ({d}) exceeded", .{self.budget.max_depth});
        }
        self.depth += 1;
        defer self.depth -= 1;

        var call_env = base_env;
        for (params, 0..) |pname, i| {
            const frame = self.aa.create(EnvFrame) catch |err| return self.mapAllocErr(err, span);
            frame.* = .{ .name = pname, .value = args[i], .parent = call_env };
            call_env = frame;
        }
        if (rest_param) |rname| {
            const extra = args[params.len..];
            const rest_slice = self.aa.dupe(Value, extra) catch |err| return self.mapAllocErr(err, span);
            const frame = self.aa.create(EnvFrame) catch |err| return self.mapAllocErr(err, span);
            frame.* = .{ .name = rname, .value = .{ .vec = rest_slice }, .parent = call_env };
            call_env = frame;
        }
        return try self.evalDo(body, call_env);
    }

    /// Inserts or updates a local top-level binding in `local_defs`.
    pub fn putLocalDef(self: *Evaluator, name: []const u8, value: Value, span: Span) EvalError!void {
        for (self.local_defs.items) |*item| {
            if (std.mem.eql(u8, item.name, name)) {
                item.value = value;
                return;
            }
        }
        self.local_defs.append(self.aa, .{ .name = name, .value = value }) catch |err| return self.mapAllocErr(err, span);
    }

    /// Records `name` in the committed persistent definitions list.
    pub fn recordCommittedDef(self: *Evaluator, name: []const u8, span: Span) EvalError!void {
        for (self.committed_defs.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        self.committed_defs.append(self.aa, name) catch |err| return self.mapAllocErr(err, span);
    }
};

/// Extracts read-only metadata fields from a first-class `ImageRef` via `:path`, `:id`, `:mime`, `:w`, `:h`, `:bytes`.
pub fn imageField(im: val.ImageRef, key: []const u8) ?Value {
    if (std.mem.eql(u8, key, "id")) return .{ .string = im.id };
    if (std.mem.eql(u8, key, "path")) return .{ .string = im.path };
    if (std.mem.eql(u8, key, "mime")) return .{ .string = im.mime };
    if (std.mem.eql(u8, key, "w") or std.mem.eql(u8, key, "width")) return .{ .int = @intCast(im.width) };
    if (std.mem.eql(u8, key, "h") or std.mem.eql(u8, key, "height")) return .{ .int = @intCast(im.height) };
    if (std.mem.eql(u8, key, "bytes")) return .{ .int = @intCast(im.bytes) };
    return null;
}

fn isHostSymbol(name: []const u8) bool {
    if (std.mem.eql(u8, name, "help") or std.mem.eql(u8, name, "env") or
        std.mem.eql(u8, name, "meta") or std.mem.eql(u8, name, "fresh?") or
        std.mem.eql(u8, name, "sh")) return true;
    const prefixes = [_][]const u8{
        "tool/",
        "mcp/",
        "void/",
        "fs/",
        "agent/",
        "img/",
        "history/",
        "sys/",
        "vram/",
        "loop/",
        "cron/",
        "ctx/",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    return false;
}

fn countsTowardCallBudget(name: []const u8) bool {
    return std.mem.eql(u8, name, "sh") or
        std.mem.startsWith(u8, name, "fs/") or
        std.mem.startsWith(u8, name, "tool/") or
        std.mem.startsWith(u8, name, "mcp/") or
        std.mem.startsWith(u8, name, "agent/") or
        std.mem.eql(u8, name, "img/generate") or
        std.mem.eql(u8, name, "img/edit") or
        std.mem.eql(u8, name, "img/score");
}
