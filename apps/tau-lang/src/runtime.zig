//! Standalone `tau-lang` runtime backed directly by `src/lisp/` and `src/voidfs/`
//! with zero LLM/daemon dependencies and zero duplicated language logic.

const std = @import("std");
const lisp = @import("lisp");
const voidfs = @import("voidfs");

const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;

/// Output representation requested by `tau-lang` CLI / REPL.
pub const OutputFormat = enum {
    edn,
    json,
    shape,
};

/// Result of one standalone `tau-lang` evaluation (owned by `gpa`; call `deinit`).
pub const RunResult = struct {
    ok: bool,
    output: []u8,
    error_kind: ?EvalError = null,
    stats: lisp.EvalStats = .{},

    /// Releases owned output string and committed definition names.
    pub fn deinit(self: *RunResult, gpa: Allocator) void {
        gpa.free(self.output);
    }
};

/// Persistent standalone `tau-lang` session (reuses `VoidFS` + `ValueStore` directly).
pub const StandaloneRuntime = struct {
    gpa: Allocator,
    io: std.Io,
    vfs: voidfs.VoidFS,
    turn_num: u32 = 0,

    /// Initializes a standalone in-RAM `VoidFS` runtime (`def`, `defn!`, `defmacro!`, `*1..*3`, `void/*`).
    pub fn init(gpa: Allocator, io: std.Io, cwd: ?[]const u8) Allocator.Error!StandaloneRuntime {
        var vfs = try voidfs.VoidFS.init(gpa, io, null);
        errdefer vfs.deinit();
        if (cwd) |dir| {
            try vfs.setScriptDirs(dir, null);
        }
        return .{ .gpa = gpa, .io = io, .vfs = vfs };
    }

    /// Releases all in-RAM bindings, scratch files, and `VoidFS` arenas.
    pub fn deinit(self: *StandaloneRuntime) void {
        self.vfs.deinit();
    }

    /// Returns all currently bound user symbols (`def`, `defn!`, `defmacro!`, `*1..*3`) in `aa`.
    pub fn listBindingNames(self: *StandaloneRuntime, aa: Allocator) Allocator.Error![]const []const u8 {
        return voidfs.bridge.listBindingNamesAlloc(&self.vfs, "main", aa);
    }

    /// Evaluates `code` using the exact same `lisp.run` + `voidfs.bridge` engine as `tau daemon`.
    pub fn eval(
        self: *StandaloneRuntime,
        code: []const u8,
        blobs: []const lisp.BlobEntry,
        budget: lisp.EvalBudget,
        format: OutputFormat,
    ) Allocator.Error!RunResult {
        self.turn_num += 1;
        const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_ms));

        var ctx: BridgeCtx = .{
            .rt = self,
            .now_ms = now_ms,
        };
        var outcome = try lisp.run(self.gpa, self.io, code, .{
            .budget = budget,
            .bridge = ctx.hostBridge(),
            .blobs = blobs,
        });
        defer outcome.deinit();

        if (!outcome.ok) {
            const msg = try self.gpa.print("error ({s}): {s}", .{
                if (outcome.error_kind) |ek| @errorName(ek) else "unknown",
                outcome.error_message,
            });
            return .{
                .ok = false,
                .output = msg,
                .error_kind = outcome.error_kind,
                .stats = .{
                    .steps = outcome.stats.steps,
                    .elapsed_ms = outcome.stats.elapsed_ms,
                    .calls = outcome.stats.calls,
                    .peak_mem_bytes = outcome.stats.peak_mem_bytes,
                },
            };
        }

        if (outcome.value != .nil) {
            self.vfs.pushAgentHistory("main", outcome.value, self.turn_num, now_ms, .literal) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotPersistable, error.QuotaExceeded => {},
            };
        }

        const formatted: []u8 = switch (format) {
            .edn => try self.gpa.dupe(u8, outcome.edn),
            .shape => try self.gpa.dupe(u8, outcome.shape),
            .json => blk: {
                var jbuf: std.ArrayList(u8) = .empty;
                errdefer jbuf.deinit(self.gpa);
                try lisp.value.toJson(self.gpa, outcome.value, &jbuf);
                break :blk try jbuf.toOwnedSlice(self.gpa);
            },
        };

        return .{
            .ok = true,
            .output = formatted,
            .stats = .{
                .steps = outcome.stats.steps,
                .elapsed_ms = outcome.stats.elapsed_ms,
                .calls = outcome.stats.calls,
                .peak_mem_bytes = outcome.stats.peak_mem_bytes,
            },
        };
    }

    const BridgeCtx = struct {
        rt: *StandaloneRuntime,
        now_ms: i64,

        fn hostBridge(self: *BridgeCtx) lisp.HostBridge {
            return .{
                .ctx = self,
                .callHostFn = callHostErased,
                .lookupPersistentFn = lookupPersistentErased,
                .commitDefFn = commitDefErased,
                .undefFn = undefErased,
                .loadSourceFn = loadSourceErased,
            };
        }

        fn lookupPersistentErased(raw: *anyopaque, aa: Allocator, name: []const u8) Allocator.Error!?Value {
            const self: *BridgeCtx = @ptrCast(@alignCast(raw));
            const hit = try self.rt.vfs.getAgentValueClone(aa, "main", name, self.now_ms) orelse return null;
            return hit.value;
        }

        fn commitDefErased(raw: *anyopaque, name: []const u8, v: Value, opts: lisp.DefOptions) EvalError!void {
            const self: *BridgeCtx = @ptrCast(@alignCast(raw));
            self.rt.vfs.putAgentValue("main", name, v, self.rt.turn_num, self.now_ms, opts.ttl_ms, .literal) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.NotPersistable => error.NotPersistable,
                error.QuotaExceeded => error.BudgetMemExceeded,
            };
        }

        fn undefErased(raw: *anyopaque, name: []const u8) void {
            const self: *BridgeCtx = @ptrCast(@alignCast(raw));
            self.rt.vfs.removeAgentValue("main", name);
        }

        fn loadSourceErased(raw: *anyopaque, aa: Allocator, path: []const u8) EvalError![]const u8 {
            const self: *BridgeCtx = @ptrCast(@alignCast(raw));
            if (voidfs.isVoidPath(path)) {
                const txt = self.rt.vfs.readAlloc("main", path, null, null, self.now_ms) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.HostError,
                };
                defer self.rt.gpa.free(txt);
                return try aa.dupe(u8, txt);
            }
            const data = std.Io.Dir.cwd().readFileAlloc(self.rt.io, path, self.rt.gpa, .limited(2 * 1024 * 1024)) catch return error.HostError;
            defer self.rt.gpa.free(data);
            return try aa.dupe(u8, data);
        }

        fn callHostErased(
            raw: *anyopaque,
            aa: Allocator,
            name: []const u8,
            args: []const Value,
            _: u64,
            err_buf: *[256]u8,
            err_len: *usize,
        ) EvalError!Value {
            const self: *BridgeCtx = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, name, "help")) return try voidfs.bridge.handleHelp(aa, args);
            if (std.mem.eql(u8, name, "env")) return try voidfs.bridge.handleEnv(&self.rt.vfs, self.rt.gpa, "main", self.now_ms, aa);
            if (std.mem.eql(u8, name, "meta")) return try voidfs.bridge.handleMeta(&self.rt.vfs, "main", self.now_ms, aa, args);
            if (std.mem.eql(u8, name, "fresh?")) return try voidfs.bridge.handleFresh(&self.rt.vfs, self.rt.gpa, "main", self.now_ms, args);
            if (std.mem.startsWith(u8, name, "void/")) {
                return try voidfs.bridge.handleVoid(&self.rt.vfs, self.rt.gpa, "main", self.now_ms, aa, name, args);
            }
            const w = std.mem.print(err_buf, "'{s}' requires tau daemon (not available in standalone tau-lang)", .{name}) catch err_buf[0..0];
            err_len.* = w.len;
            return error.UnboundSymbol;
        }
    };
};

test "StandaloneRuntime persists defs, defn!, defmacro!, *1 history, void/*, blobs, and JSON output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rt = try StandaloneRuntime.init(gpa, io, null);
    defer rt.deinit();

    var r1 = try rt.eval("(defmacro! double-val [x] `(let [v# ~x] (+ v# v#))) (def base 21)", &.{}, .{}, .edn);
    defer r1.deinit(gpa);
    try std.testing.expect(r1.ok);
    try std.testing.expectEqualStrings("21", r1.output);

    const blobs = [_]lisp.BlobEntry{.{ .name = "tag", .content = "ok" }};
    var r2 = try rt.eval("{\"tag\": $tag, \"val\": (double-val *1), \"raw\": #[a\"b]#}", &blobs, .{}, .json);
    defer r2.deinit(gpa);
    try std.testing.expect(r2.ok);
    try std.testing.expect(std.mem.find(u8, r2.output, "\"tag\":\"ok\"") != null);
    try std.testing.expect(std.mem.find(u8, r2.output, "\"val\":42") != null);
    try std.testing.expect(std.mem.find(u8, r2.output, "\"raw\":\"a\\\"b\"") != null);

    var r3 = try rt.eval("(do (void/write \"scratch/m.tau\" \"(defn! inc2 [x] (+ x 2))\") (load \"/void/self/scratch/m.tau\") (inc2 40))", &.{}, .{}, .edn);
    defer r3.deinit(gpa);
    try std.testing.expect(r3.ok);
    try std.testing.expectEqualStrings("42", r3.output);
}
