//! Pure-Zig Clojure-EDN data-oriented runtime (`#21`).
//! Zero external dependencies, step/time/memory/call-bounded evaluation,
//! `< 10 us` preemption via `cancel_flag`, first-class `ImageRef`, linear NFA regex,
//! and strict runtime typing with `(shape x)` introspection.

const std = @import("std");

/// Lexer and parser for the Clojure-EDN subset.
pub const parser = @import("parser.zig");
/// Immutable `Value`, `ImageRef`, `BoundedAllocator`, and JSON/EDN/shape codecs.
pub const value = @import("value.zig");
/// Linear-time Thompson NFA regular expression engine.
pub const regex = @import("regex.zig");
/// Step/time/memory/call-bounded preemptible evaluator.
pub const eval = @import("eval.zig");
/// Pure, budget-bounded Lisp macro engine (`#34`).
pub const macro = @import("macro.zig");
/// Standard pure-Clojure builtin functions.
pub const builtins = @import("builtins.zig");
/// Collection, string, regex, and JSON builtin functions.
pub const builtins_seq = @import("builtins_seq.zig");

/// Immutable Lisp value type.
pub const Value = value.Value;
/// Named raw text blob passed alongside `code` (`#34`).
pub const BlobEntry = value.BlobEntry;
/// First-class multimodal image handle.
pub const ImageRef = value.ImageRef;
/// Four-dimensional execution budget (`steps`, `timeout_ms`, `mem`, `calls`, `depth`).
pub const EvalBudget = eval.EvalBudget;
/// Errors produced during evaluation.
pub const EvalError = eval.EvalError;
/// Host integration vtable (`tool/call`, `mcp/*`, `void/*`, `agent/*`, `img/*`, `ValueStore`).
pub const HostBridge = eval.HostBridge;
/// Metadata options passed to `(def ...)` / `(defn! ...)`.
pub const DefOptions = eval.DefOptions;

const Allocator = std.mem.Allocator;

/// Options controlling a single `run` invocation.
pub const EvalOptions = struct {
    budget: EvalBudget = .{},
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    bridge: ?HostBridge = null,
    /// Optional named raw text blobs referenced in code as `$name` (`#34`).
    blobs: []const value.BlobEntry = &.{},
    /// Soft byte ceiling when rendering the final result to compact EDN.
    max_edn_bytes: usize = 64 * 1024,
};

/// Resource counters reported on both successful and cut evaluations.
pub const EvalStats = struct {
    steps: u64 = 0,
    elapsed_ms: u64 = 0,
    calls: u32 = 0,
    peak_mem_bytes: usize = 0,
    committed_defs: []const []const u8 = &.{},
};

/// Self-contained result of `run`, backed by an owned arena (call `deinit`).
pub const EvalOutcome = struct {
    arena: std.heap.ArenaAllocator,
    ok: bool = false,
    value: Value = .nil,
    edn: []const u8 = "",
    shape: []const u8 = "",
    error_kind: ?EvalError = null,
    error_message: []const u8 = "",
    stats: EvalStats = .{},

    /// Releases all memory allocated for the evaluation result.
    pub fn deinit(self: *EvalOutcome) void {
        self.arena.deinit();
    }
};

/// Parses and evaluates `code` inside a bounded arena under `opts`.
/// Never leaks on syntax, runtime, OOM, budget, or cancellation failures.
pub fn run(gpa: Allocator, io: std.Io, code: []const u8, opts: EvalOptions) Allocator.Error!EvalOutcome {
    const budget = opts.budget.clamped();
    var out_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer out_arena.deinit();
    const out_aa = out_arena.allocator();

    var bounded = value.BoundedAllocator.init(gpa, budget.max_mem_bytes);
    var eval_arena = std.heap.ArenaAllocator.init(bounded.allocator());
    defer eval_arena.deinit();
    const ea = eval_arena.allocator();

    var pdiag: parser.ParseDiag = .{};
    const forms = parser.parseProgram(ea, code, &pdiag) catch |err| {
        const mapped: EvalError = switch (err) {
            error.OutOfMemory => if (bounded.exceeded) error.BudgetMemExceeded else error.OutOfMemory,
            else => error.SyntaxError,
        };
        const msg = if (mapped == error.BudgetMemExceeded)
            try out_aa.print("memory budget ({d} bytes) exceeded during parse", .{budget.max_mem_bytes})
        else
            try out_aa.dupe(u8, pdiag.message());
        return .{
            .arena = out_arena,
            .ok = false,
            .error_kind = mapped,
            .error_message = msg,
            .stats = .{ .peak_mem_bytes = bounded.peak_bytes },
        };
    };

    var ev = eval.Evaluator.init(ea, &bounded, io, budget, opts.cancel_flag, opts.bridge, opts.blobs);
    const result = ev.evalProgram(forms) catch |err| {
        const committed = try cloneNames(out_aa, ev.committed_defs.items);
        const msg = if (ev.diag.message().len > 0)
            try out_aa.dupe(u8, ev.diag.message())
        else
            try out_aa.print("{t}", .{err});
        return .{
            .arena = out_arena,
            .ok = false,
            .error_kind = err,
            .error_message = msg,
            .stats = .{
                .steps = ev.steps,
                .elapsed_ms = ev.elapsedMs(),
                .calls = ev.calls,
                .peak_mem_bytes = bounded.peak_bytes,
                .committed_defs = committed,
            },
        };
    };

    const committed = try cloneNames(out_aa, ev.committed_defs.items);
    var edn_buf: std.ArrayList(u8) = .empty;
    errdefer edn_buf.deinit(out_aa);
    try value.formatEdn(out_aa, result, &edn_buf, opts.max_edn_bytes);
    var shape_buf: std.ArrayList(u8) = .empty;
    errdefer shape_buf.deinit(out_aa);
    try value.formatShape(out_aa, result, &shape_buf, 0);

    // Clone pure values into the outcome arena; non-persistable ephemeral closures degrade to nil value with EDN preserved.
    const cloned_val = value.deepClone(out_aa, result) catch |err| switch (err) {
        error.NotPersistable => Value.nil,
        error.OutOfMemory => return error.OutOfMemory,
    };

    return .{
        .arena = out_arena,
        .ok = true,
        .value = cloned_val,
        .edn = try edn_buf.toOwnedSlice(out_aa),
        .shape = try shape_buf.toOwnedSlice(out_aa),
        .stats = .{
            .steps = ev.steps,
            .elapsed_ms = ev.elapsedMs(),
            .calls = ev.calls,
            .peak_mem_bytes = bounded.peak_bytes,
            .committed_defs = committed,
        },
    };
}

fn cloneNames(aa: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try aa.alloc([]const u8, names.len);
    for (names, 0..) |n, i| out[i] = try aa.dupe(u8, n);
    return out;
}

test "lisp pipeline shapes data with ->>, #(), select-keys, sort-by, group-by, and shape" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const code =
        \\(let [issues (json/parse "[{\"id\":3,\"state\":\"open\",\"title\":\"c\"},{\"id\":1,\"state\":\"open\",\"title\":\"a\"},{\"id\":2,\"state\":\"closed\",\"title\":\"b\"}]")]
        \\  {:top (->> issues
        \\             (filter #(= (:state %) "open"))
        \\             (sort-by :id)
        \\             (map #(select-keys % [:id :title])))
        \\   :counts (frequencies (map :state issues))
        \\   :schema (shape issues)})
    ;
    var res = try run(gpa, io, code, .{});
    defer res.deinit();
    try std.testing.expect(res.ok);
    const top = value.mapGet(res.value.map, "top") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), top.vec.len);
    try std.testing.expectEqual(@as(i64, 1), (value.mapGet(top.vec[0].map, "id") orelse return error.TestUnexpectedResult).int);
    const counts = value.mapGet(res.value.map, "counts") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 2), (value.mapGet(counts.map, "open") orelse return error.TestUnexpectedResult).int);
    const schema = value.mapGet(res.value.map, "schema") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, schema.string, "vec[3] of {") != null);
}

test "lisp enforces strict typing, nil-safe get vs strict get!, and assert-shape" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r_type = try run(gpa, io, "(+ \"1\" 1)", .{});
    defer r_type.deinit();
    try std.testing.expect(!r_type.ok);
    try std.testing.expectEqual(EvalError.TypeError, r_type.error_kind.?);

    var r_nil = try run(gpa, io, "(get-in {:a nil} [:a :b :c])", .{});
    defer r_nil.deinit();
    try std.testing.expect(r_nil.ok);
    try std.testing.expect(r_nil.value == .nil);

    var r_strict = try run(gpa, io, "(get! {:a 1} :missing)", .{});
    defer r_strict.deinit();
    try std.testing.expect(!r_strict.ok);
    try std.testing.expectEqual(EvalError.MissingKey, r_strict.error_kind.?);

    var r_shape = try run(gpa, io, "(assert-shape {:id \"wrong\"} {:id :int})", .{});
    defer r_shape.deinit();
    try std.testing.expect(!r_shape.ok);
    try std.testing.expectEqual(EvalError.ShapeMismatch, r_shape.error_kind.?);
}

test "lisp supports regex builtins, try/catch, and refuses to catch budget cuts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r_re = try run(gpa, io, "(re-seq \"[a-z]+_[0-9]+\" \"x foo_12 y bar_99\")", .{});
    defer r_re.deinit();
    try std.testing.expect(r_re.ok);
    try std.testing.expectEqual(@as(usize, 2), r_re.value.vec.len);
    try std.testing.expectEqualStrings("bar_99", r_re.value.vec[1].string);

    var r_try = try run(gpa, io, "(try (/ 1 0) (catch e (:error e)))", .{});
    defer r_try.deinit();
    try std.testing.expect(r_try.ok);
    try std.testing.expectEqualStrings("DivisionByZero", r_try.value.keyword);

    // Budget cuts MUST escape `(try ...)`!
    var r_cut = try run(gpa, io, "(try (range 0 1000) (catch e :swallowed))", .{
        .budget = .{ .max_steps = 50 },
    });
    defer r_cut.deinit();
    try std.testing.expect(!r_cut.ok);
    try std.testing.expectEqual(EvalError.BudgetStepsExceeded, r_cut.error_kind.?);
}

test "lisp preempts on cancel_flag, enforces mem/depth/call budgets, and preserves committed defs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Pre-set cancel flag stops immediately.
    var cancel = std.atomic.Value(bool).init(true);
    var r_cancel = try run(gpa, io, "(+ 1 2)", .{ .cancel_flag = &cancel });
    defer r_cancel.deinit();
    try std.testing.expect(!r_cancel.ok);
    try std.testing.expectEqual(EvalError.Cancelled, r_cancel.error_kind.?);

    // 2. Partial def survives a later step budget cut.
    var r_partial = try run(gpa, io, "(def saved [1 2 3]) (range 0 1000)", .{
        .budget = .{ .max_steps = 40 },
    });
    defer r_partial.deinit();
    try std.testing.expect(!r_partial.ok);
    try std.testing.expectEqual(EvalError.BudgetStepsExceeded, r_partial.error_kind.?);
    try std.testing.expectEqual(@as(usize, 1), r_partial.stats.committed_defs.len);
    try std.testing.expectEqualStrings("saved", r_partial.stats.committed_defs[0]);

    // 3. Memory budget cuts cleanly without leaking.
    var r_mem = try run(gpa, io, "(reduce (fn [a _] (str a a)) \"xxxxxxxx\" (range 20))", .{
        .budget = .{ .max_mem_bytes = 16 * 1024, .max_steps = 5000 },
    });
    defer r_mem.deinit();
    try std.testing.expect(!r_mem.ok);
    try std.testing.expectEqual(EvalError.BudgetMemExceeded, r_mem.error_kind.?);

    // 4. Recursion depth budget cuts cleanly.
    var r_depth = try run(gpa, io, "(defn boom [n] (boom (+ n 1))) (boom 0)", .{
        .budget = .{ .max_depth = 8, .max_steps = 5000 },
    });
    defer r_depth.deinit();
    try std.testing.expect(!r_depth.ok);
    try std.testing.expectEqual(EvalError.BudgetDepthExceeded, r_depth.error_kind.?);
}

test "lisp supports HostBridge, call budgets, ImageRef fields, and pure defn! persistence" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const MockHost = struct {
        calls: u32 = 0,
        committed_pure: bool = false,

        fn callHost(
            ctx: *anyopaque,
            aa: Allocator,
            name: []const u8,
            _: []const Value,
            _: u64,
            _: *[256]u8,
            _: *usize,
        ) EvalError!Value {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (std.mem.eql(u8, name, "img/load")) {
                return .{ .image = .{
                    .id = try aa.dupe(u8, "m-1"),
                    .path = try aa.dupe(u8, "/void/self/media/m-1.png"),
                    .mime = try aa.dupe(u8, "image/png"),
                    .width = 512,
                    .height = 512,
                    .bytes = 4096,
                } };
            }
            return .{ .int = @intCast(self.calls) };
        }

        fn commitDef(ctx: *anyopaque, _: []const u8, v: Value, opts: DefOptions) EvalError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (opts.is_pure_fn and v == .pure_fn) self.committed_pure = true;
        }
    };

    var host: MockHost = .{};
    const bridge: HostBridge = .{
        .ctx = &host,
        .callHostFn = MockHost.callHost,
        .commitDefFn = MockHost.commitDef,
    };

    var r1 = try run(gpa, io,
        \\(defn! double [x] (* x 2))
        \\(let [im (img/load "a.png")]
        \\  {:w (:w im) :d (double 21) :c (mcp/call "s" "t" {})})
    , .{ .bridge = bridge });
    defer r1.deinit();
    try std.testing.expect(r1.ok);
    try std.testing.expect(host.committed_pure);
    try std.testing.expectEqual(@as(i64, 512), (value.mapGet(r1.value.map, "w") orelse return error.TestUnexpectedResult).int);
    try std.testing.expectEqual(@as(i64, 42), (value.mapGet(r1.value.map, "d") orelse return error.TestUnexpectedResult).int);

    // Call budget enforcement.
    var r2 = try run(gpa, io, "(do (mcp/call \"a\" \"b\" {}) (mcp/call \"a\" \"b\" {}) (mcp/call \"a\" \"b\" {}))", .{
        .bridge = bridge,
        .budget = .{ .max_calls = 2 },
    });
    defer r2.deinit();
    try std.testing.expect(!r2.ok);
    try std.testing.expectEqual(EvalError.BudgetCallsExceeded, r2.error_kind.?);
}

test "lisp handles fuzz corpus of malformed inputs without crashing or leaking" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const corpus = [_][]const u8{
        "",
        "   ; comment only",
        "(",
        ")",
        "[1 2",
        "{:a}",
        "\"unterminated",
        "\"bad\\qescape\"",
        "#",
        "#(#(+ % 1))",
        "(((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((())))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))",
        "(let [a] a)",
        "(cond true)",
        "(try 1 (not-catch e 2))",
        "(re-find \"[z-a]\" \"abc\")",
        "(json/parse \"{bad\")",
    };
    for (corpus) |src| {
        var r = try run(gpa, io, src, .{ .budget = .{ .max_steps = 1000, .max_mem_bytes = 64 * 1024 } });
        defer r.deinit();
    }
}

test {
    _ = parser;
    _ = value;
    _ = regex;
    _ = eval;
    _ = macro;
    _ = builtins;
    _ = builtins_seq;
}
