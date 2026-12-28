//! Lisp `eval` host bindings for `/loop` (`loop/*`, `#28`) and programmable
//! self-modifying `cron/*` jobs (`#29`), plus `runCronEvalJob` for zero-LLM `:eval` ticks.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const lisp = @import("lisp");
const core = @import("root.zig");
const eval_bridge = @import("eval_bridge.zig");
const scheduler_mod = @import("scheduler.zig");

const autonomy = protocol.autonomy;
const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;
const EvalContext = eval_bridge.EvalContext;

/// Dispatches `loop/*` host calls (`loop/status`, `loop/done`, `loop/continue`).
pub fn handleLoop(ctx: EvalContext, aa: Allocator, name: []const u8, args: []const Value) EvalError!Value {
    if (std.mem.eql(u8, name, "loop/status")) {
        var snap = try ctx.engine.loops.snapshot(ctx.gpa, ctx.session_id);
        defer snap.deinit();
        return try loopInfoToValue(aa, snap.info);
    }
    if (std.mem.eql(u8, name, "loop/done")) {
        var summary: ?[]const u8 = null;
        var evidence: ?[]const u8 = null;
        if (args.len >= 1) {
            switch (args[0]) {
                .string => |s| summary = s,
                .map => |m| {
                    if (lisp.value.mapGet(m, "summary")) |v| {
                        if (v == .string) summary = v.string;
                    }
                    if (lisp.value.mapGet(m, "evidence")) |v| {
                        if (v == .string) evidence = v.string;
                    }
                },
                else => return makeErr(aa, "loop/done expects {:summary \"...\" :evidence \"...\"} or a summary string"),
            }
        }
        const ok = try ctx.engine.loops.markDone(ctx.session_id, summary, evidence);
        ctx.engine.loops.syncVoidView(ctx.engine, ctx.session_id);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = ok });
        if (!ok) m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = "no active /loop on this session" });
        return .{ .map = m };
    }
    if (std.mem.eql(u8, name, "loop/continue")) {
        var note: []const u8 = "";
        if (args.len >= 1) {
            switch (args[0]) {
                .string => |s| note = s,
                .map => |m| {
                    if (lisp.value.mapGet(m, "note")) |v| {
                        if (v == .string) note = v.string;
                    }
                },
                else => return makeErr(aa, "loop/continue expects {:note \"...\"} or a string"),
            }
        }
        if (note.len == 0) return makeErr(aa, "loop/continue requires a non-empty :note");
        const ok = try ctx.engine.loops.recordNote(ctx.session_id, note);
        ctx.engine.loops.syncVoidView(ctx.engine, ctx.session_id);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = ok });
        if (!ok) m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = "no active /loop on this session" });
        return .{ .map = m };
    }
    return makeErr(aa, "unknown loop/* function; see (help :loop)");
}

/// Dispatches `cron/*` host calls (`create`, `update`, `self`, `pause`, `resume`, `cancel`, `list`, `get`, `history`, `wake`).
pub fn handleCron(ctx: EvalContext, aa: Allocator, name: []const u8, args: []const Value) EvalError!Value {
    if (std.mem.eql(u8, name, "cron/create")) return try handleCronCreate(ctx, aa, args);
    if (std.mem.eql(u8, name, "cron/update")) return try handleCronUpdate(ctx, aa, args);
    if (std.mem.eql(u8, name, "cron/self")) return try handleCronSelf(ctx, aa);
    if (std.mem.eql(u8, name, "cron/list")) return try handleCronList(ctx, aa);
    if (std.mem.eql(u8, name, "cron/get")) return try handleCronGet(ctx, aa, args);
    if (std.mem.eql(u8, name, "cron/history")) return try handleCronHistory(ctx, aa, args);
    if (std.mem.eql(u8, name, "cron/pause")) return try handleCronSetStatus(ctx, aa, args, .paused);
    if (std.mem.eql(u8, name, "cron/resume")) return try handleCronSetStatus(ctx, aa, args, .active);
    if (std.mem.eql(u8, name, "cron/cancel")) return try handleCronCancel(ctx, aa, args);
    if (std.mem.eql(u8, name, "cron/wake")) return try handleCronWake(ctx, aa, args);
    return makeErr(aa, "unknown cron/* function; see (help :cron)");
}

/// Executes one `:mode :eval` cron tick directly in `VoidFS` + `eval_bridge` with zero LLM cost.
pub fn runCronEvalJob(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    job_id: []const u8,
    code: []const u8,
    client: llm.Client,
) scheduler_mod.ExecOutcome {
    var owned_refs = engine.store.loadRefs(session_id) catch return .{
        .ok = false,
        .summary = gpa.dupe(u8, "session not found") catch null,
    };
    defer owned_refs.deinit();

    var cfg = engine.tools_reg.loadConfig(gpa, owned_refs.refs.cwd) catch return .{
        .ok = false,
        .summary = gpa.dupe(u8, "config load failed") catch null,
    };
    defer cfg.deinit();

    var mcp_bridge = core.mcp_bridge_mod.McpBridge.fromPoolWithContext(gpa, &engine.mcp_pool, cfg.mcp_servers, owned_refs.refs.cwd, .{
        .session_id = session_id,
        .model = owned_refs.refs.model,
        .allow_reload = false,
    }) catch return .{
        .ok = false,
        .summary = gpa.dupe(u8, "mcp bridge failed") catch null,
    };
    defer mcp_bridge.deinit(gpa);

    const vfs = engine.workspaces.getOrCreate(session_id) catch return .{
        .ok = false,
        .summary = gpa.dupe(u8, "voidfs unavailable") catch null,
    };
    vfs.setScriptDirs(owned_refs.refs.cwd, engine.tools_reg.global_config_dir) catch |err| {
        std.log.scoped(.core).debug("cron eval setScriptDirs skipped: {t}", .{err});
    };

    var wake_buf: std.ArrayList(u8) = .empty;
    defer wake_buf.deinit(gpa);
    const cancel = std.atomic.Value(bool).init(false);

    const Payload = struct { code: []const u8 };
    const args_json = std.json.Stringify.valueAlloc(gpa, Payload{ .code = code }, .{}) catch return .{ .ok = false };
    defer gpa.free(args_json);

    var tr = eval_bridge.execEval(.{
        .engine = engine,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &mcp_bridge,
        .vfs = vfs,
        .session_id = session_id,
        .session_cwd = owned_refs.refs.cwd,
        .agent_id = "main",
        .turn_num = 1,
        .client = client,
        .cancel_flag = &cancel,
        .cron_job_id = job_id,
        .cron_wake_out = &wake_buf,
    }, args_json) catch return .{
        .ok = false,
        .summary = gpa.dupe(u8, "eval OOM") catch null,
    };
    defer tr.deinit(gpa);

    var woke = wake_buf.items.len > 0;
    var wake_msg: ?[]u8 = if (woke) (gpa.dupe(u8, wake_buf.items) catch null) else null;

    // Also detect `{:wake true :msg "..."}` returned directly as the eval expression value.
    if (!woke and tr.exit_code == 0 and std.mem.find(u8, tr.output, ":wake true") != null) {
        woke = true;
        wake_msg = gpa.dupe(u8, tr.output) catch null;
    }

    const clip_len = @min(tr.output.len, 200);
    return .{
        .ok = tr.exit_code == 0,
        .woke = woke,
        .wake_msg = wake_msg,
        .summary = gpa.dupe(u8, tr.output[0..clip_len]) catch null,
    };
}

fn handleCronCreate(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .map) {
        return makeErr(aa, "cron/create expects a spec map {:every 30 :mode :eval :code \"...\" ...}");
    }
    const m = args[0].map;
    var state_buf: std.ArrayList(u8) = .empty;
    errdefer state_buf.deinit(aa);
    var state_str: ?[]const u8 = null;
    if (lisp.value.mapGet(m, "state")) |sv| {
        try lisp.value.formatEdn(aa, sv, &state_buf, 16 * 1024);
        state_str = state_buf.items;
    }
    const req: autonomy.CronCreateRequest = .{
        .id = optStr(m, "id"),
        .every_sec = optU32(m, "every") orelse optU32(m, "every-sec"),
        .in_sec = optU32(m, "in") orelse optU32(m, "in-sec"),
        .cron_expr = optStr(m, "cron"),
        .every_turns = optU32(m, "every-turns"),
        .mode = parseMode(m),
        .target = parseTarget(m),
        .on_busy = parseOnBusy(m),
        .max_iters = optU32(m, "max-iters"),
        .code = optStr(m, "code"),
        .prompt = optStr(m, "prompt"),
        .reasoning_effort = optKeyOrStr(m, "reasoning"),
        .state_edn = state_str,
    };
    var view = ctx.engine.crons.createJob(ctx.gpa, ctx.session_id, req) catch |err| return mapCronErr(aa, err);
    defer view.deinit();
    return try cronViewToValue(ctx, aa, view.job, true);
}

fn handleCronUpdate(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .map) {
        return makeErr(aa, "cron/update expects (cron/update \"id\" {:every ... :max-iters ... :state ...})");
    }
    const m = args[1].map;
    var state_buf: std.ArrayList(u8) = .empty;
    errdefer state_buf.deinit(aa);
    var state_str: ?[]const u8 = null;
    if (lisp.value.mapGet(m, "state")) |sv| {
        try lisp.value.formatEdn(aa, sv, &state_buf, 16 * 1024);
        state_str = state_buf.items;
    }
    const patch: autonomy.CronPatchRequest = .{
        .status = parseStatus(m),
        .every_sec = optU32(m, "every") orelse optU32(m, "every-sec"),
        .in_sec = optU32(m, "in") orelse optU32(m, "in-sec"),
        .cron_expr = optStr(m, "cron"),
        .every_turns = optU32(m, "every-turns"),
        .mode = parseMode(m),
        .target = parseTarget(m),
        .on_busy = parseOnBusy(m),
        .max_iters = optU32(m, "max-iters"),
        .add_iters = optU32(m, "add-iters"),
        .code = optStr(m, "code"),
        .prompt = optStr(m, "prompt"),
        .reasoning_effort = optKeyOrStr(m, "reasoning"),
        .state_edn = state_str,
    };
    var view = ctx.engine.crons.updateJob(ctx.gpa, ctx.session_id, args[0].string, patch) catch |err| return mapCronErr(aa, err);
    defer view.deinit();
    return try cronViewToValue(ctx, aa, view.job, true);
}

fn handleCronSelf(ctx: EvalContext, aa: Allocator) EvalError!Value {
    const jid = ctx.cron_job_id orelse return .nil;
    var view = (try ctx.engine.crons.getJob(ctx.gpa, ctx.session_id, jid)) orelse return .nil;
    defer view.deinit();
    return try cronViewToValue(ctx, aa, view.job, false);
}

fn handleCronList(ctx: EvalContext, aa: Allocator) EvalError!Value {
    var list = try ctx.engine.crons.listJobs(ctx.gpa, ctx.session_id);
    defer list.deinit();
    const out = try aa.alloc(Value, list.jobs.len);
    for (list.jobs, 0..) |j, i| {
        out[i] = try cronViewToValue(ctx, aa, j, false);
    }
    return .{ .vec = out };
}

fn handleCronGet(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "cron/get expects (cron/get \"id\")");
    var view = (try ctx.engine.crons.getJob(ctx.gpa, ctx.session_id, args[0].string)) orelse return .nil;
    defer view.deinit();
    return try cronViewToValue(ctx, aa, view.job, false);
}

fn handleCronHistory(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "cron/history expects (cron/history \"id\")");
    var view = (try ctx.engine.crons.getJob(ctx.gpa, ctx.session_id, args[0].string)) orelse return .{ .vec = &.{} };
    defer view.deinit();
    const out = try aa.alloc(Value, view.job.history.len);
    for (view.job.history, 0..) |h, i| {
        var e: []const lisp.value.MapEntry = &.{};
        e = try lisp.value.mapAssoc(aa, e, "iter", .{ .int = @intCast(h.iter) });
        e = try lisp.value.mapAssoc(aa, e, "ts", .{ .int = h.ts });
        e = try lisp.value.mapAssoc(aa, e, "ok", .{ .bool = h.ok });
        e = try lisp.value.mapAssoc(aa, e, "woke", .{ .bool = h.woke });
        e = try lisp.value.mapAssoc(aa, e, "summary", .{ .string = try aa.dupe(u8, h.summary) });
        out[i] = .{ .map = e };
    }
    return .{ .vec = out };
}

fn handleCronSetStatus(ctx: EvalContext, aa: Allocator, args: []const Value, status: autonomy.CronJobStatus) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "expected job id string");
    var view = ctx.engine.crons.updateJob(ctx.gpa, ctx.session_id, args[0].string, .{ .status = status }) catch |err| return mapCronErr(aa, err);
    defer view.deinit();
    return try cronViewToValue(ctx, aa, view.job, true);
}

fn handleCronCancel(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "cron/cancel expects (cron/cancel \"id\")");
    const removed = ctx.engine.crons.cancelJob(ctx.session_id, args[0].string);
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = removed });
    if (!removed) m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = "job not found" });
    return .{ .map = m };
}

fn handleCronWake(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "cron/wake expects (cron/wake \"message\")");
    if (ctx.cron_wake_out) |buf| {
        if (buf.items.len > 0) try buf.append(ctx.gpa, '\n');
        try buf.appendSlice(ctx.gpa, args[0].string);
    }
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "wake", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "msg", .{ .string = try aa.dupe(u8, args[0].string) });
    return .{ .map = m };
}

fn loopInfoToValue(aa: Allocator, info: autonomy.LoopStateResponse) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "active", .{ .bool = info.status == .running });
    m = try lisp.value.mapAssoc(aa, m, "status", .{ .keyword = info.status.label() });
    m = try lisp.value.mapAssoc(aa, m, "iter", .{ .int = @intCast(info.iter) });
    m = try lisp.value.mapAssoc(aa, m, "max-iters", .{ .int = @intCast(info.max_iters) });
    m = try lisp.value.mapAssoc(aa, m, "goal", .{ .string = try aa.dupe(u8, info.goal) });
    if (info.verify_cmd) |vc| m = try lisp.value.mapAssoc(aa, m, "verify-cmd", .{ .string = try aa.dupe(u8, vc) });
    if (info.summary) |s| m = try lisp.value.mapAssoc(aa, m, "summary", .{ .string = try aa.dupe(u8, s) });
    const notes = try aa.alloc(Value, info.notes.len);
    for (info.notes, 0..) |n, i| notes[i] = .{ .string = try aa.dupe(u8, n) };
    m = try lisp.value.mapAssoc(aa, m, "notes", .{ .vec = notes });
    return .{ .map = m };
}

fn cronViewToValue(ctx: EvalContext, aa: Allocator, j: autonomy.CronJobView, include_ok: bool) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    if (include_ok) m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = try aa.dupe(u8, j.id) });
    m = try lisp.value.mapAssoc(aa, m, "status", .{ .keyword = j.status.label() });
    m = try lisp.value.mapAssoc(aa, m, "trigger", .{ .keyword = j.trigger_kind.label() });
    m = try lisp.value.mapAssoc(aa, m, "mode", .{ .keyword = j.mode.label() });
    m = try lisp.value.mapAssoc(aa, m, "target", .{ .keyword = j.target.label() });
    m = try lisp.value.mapAssoc(aa, m, "on-busy", .{ .keyword = j.on_busy.label() });
    m = try lisp.value.mapAssoc(aa, m, "every", .{ .int = @intCast(j.every_sec) });
    m = try lisp.value.mapAssoc(aa, m, "every-turns", .{ .int = @intCast(j.every_turns) });
    if (j.cron_expr.len > 0) m = try lisp.value.mapAssoc(aa, m, "cron", .{ .string = try aa.dupe(u8, j.cron_expr) });
    m = try lisp.value.mapAssoc(aa, m, "iter", .{ .int = @intCast(j.iter) });
    m = try lisp.value.mapAssoc(aa, m, "max-iters", .{ .int = @intCast(j.max_iters) });
    m = try lisp.value.mapAssoc(aa, m, "remaining", .{ .int = @intCast(j.max_iters -| j.iter) });
    m = try lisp.value.mapAssoc(aa, m, "next-run-ms", .{ .int = j.next_run_ms });
    m = try lisp.value.mapAssoc(aa, m, "last-run-ms", .{ .int = j.last_run_ms });
    m = try lisp.value.mapAssoc(aa, m, "state", parseEdnState(ctx, aa, j.state_edn));
    return .{ .map = m };
}

fn parseEdnState(ctx: EvalContext, aa: Allocator, edn: []const u8) Value {
    if (edn.len == 0) return .{ .map = &.{} };
    var out = lisp.run(ctx.gpa, ctx.engine.store.io, edn, .{
        .budget = .{ .max_steps = 512, .timeout_ms = 50, .max_mem_bytes = 256 * 1024, .max_calls = 0 },
    }) catch return .{ .map = &.{} };
    defer out.deinit();
    if (!out.ok) return .{ .map = &.{} };
    return lisp.value.deepClone(aa, out.value) catch .{ .map = &.{} };
}

fn optStr(m: []const lisp.value.MapEntry, k: []const u8) ?[]const u8 {
    const v = lisp.value.mapGet(m, k) orelse return null;
    return if (v == .string) v.string else null;
}

fn optKeyOrStr(m: []const lisp.value.MapEntry, k: []const u8) ?[]const u8 {
    const v = lisp.value.mapGet(m, k) orelse return null;
    return v.asKey();
}

fn optU32(m: []const lisp.value.MapEntry, k: []const u8) ?u32 {
    const v = lisp.value.mapGet(m, k) orelse return null;
    return switch (v) {
        .int => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn parseMode(m: []const lisp.value.MapEntry) ?autonomy.CronMode {
    const k = optKeyOrStr(m, "mode") orelse return null;
    if (std.mem.eql(u8, k, "eval")) return .eval;
    if (std.mem.eql(u8, k, "turn")) return .turn;
    return null;
}

fn parseTarget(m: []const lisp.value.MapEntry) ?autonomy.CronTarget {
    const k = optKeyOrStr(m, "target") orelse return null;
    if (std.mem.eql(u8, k, "subagent")) return .subagent;
    if (std.mem.eql(u8, k, "main")) return .main;
    return null;
}

fn parseOnBusy(m: []const lisp.value.MapEntry) ?autonomy.CronBusyPolicy {
    const k = optKeyOrStr(m, "on-busy") orelse return null;
    if (std.mem.eql(u8, k, "queue")) return .queue;
    if (std.mem.eql(u8, k, "steer")) return .steer;
    if (std.mem.eql(u8, k, "skip")) return .skip;
    return null;
}

fn parseStatus(m: []const lisp.value.MapEntry) ?autonomy.CronJobStatus {
    const k = optKeyOrStr(m, "status") orelse return null;
    if (std.mem.eql(u8, k, "active")) return .active;
    if (std.mem.eql(u8, k, "paused")) return .paused;
    if (std.mem.eql(u8, k, "done")) return .done;
    if (std.mem.eql(u8, k, "cancelled")) return .cancelled;
    return null;
}

fn mapCronErr(aa: Allocator, err: scheduler_mod.CronError) EvalError!Value {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return makeErr(aa, switch (err) {
        error.JobNotFound => "cron job not found",
        error.TooManyJobs => "too many cron jobs on this session (limit 16)",
        error.InvalidSchedule => "invalid cron schedule (provide :every >=5, :in >0, :cron \"5-fields\", or :every-turns >0)",
        error.InvalidJobId => "invalid or duplicate cron job id",
        error.MissingAction => "missing :code (for :eval) or :prompt (for :turn)",
        error.OutOfMemory => unreachable,
    });
}

fn makeErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}
