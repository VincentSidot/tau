//! Daemon HTTP routes and `CronScheduler` execution bridge for `/loop` (`#28`)
//! and programmable persistent `cron/*` jobs (`#29`).

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const turn_routes = @import("turn_routes.zig");

const autonomy = protocol.autonomy;
const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Installs the daemon's `CronScheduler` callbacks, loads persisted `<sid>.crons.json`
/// files from disk, and starts the single `std.Io.Condition` worker thread.
pub fn startScheduler(d: *daemon_mod.Daemon) void {
    d.engine.crons.setBridge(.{
        .ctx = d,
        .execEvalFn = execCronEval,
        .execTurnFn = execCronTurn,
        .onWakeFn = onCronWake,
        .onVoidSyncFn = onCronVoidSync,
        .onFiredFn = onCronFired,
        .onDoneFn = onCronDone,
    });
    d.engine.crons.loadAllFromDisk();
    d.engine.crons.startWorker();
}

/// Dispatches global scheduled-job endpoints: `GET /crons` and `GET/PATCH/DELETE /crons/:job_id` (`#56`).
pub fn dispatchGlobalCrons(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (std.mem.eql(u8, path, "/crons")) {
        if (method != .GET) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        var list = try d.engine.crons.listAllJobs(d.gpa);
        defer list.deinit();

        var arena = std.heap.ArenaAllocator.init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const locked = d.isVaultLocked();
        const enriched = try a.alloc(autonomy.CronJobView, list.jobs.len);
        for (list.jobs, 0..) |job, i| {
            enriched[i] = job;
            if (!locked) {
                if (d.engine.store.loadRefs(job.session_id) catch null) |refs_val| {
                    var refs = refs_val;
                    defer refs.deinit();
                    if (refs.refs.title) |t| {
                        enriched[i].session_title = try a.dupe(u8, t);
                    }
                }
            }
        }
        try routes.respondJson(d.gpa, req, .ok, autonomy.CronListResponse{ .jobs = enriched });
        return true;
    }

    if (!std.mem.startsWith(u8, path, "/crons/")) return false;
    const job_id = path["/crons/".len..];
    if (job_id.len == 0 or std.mem.findScalar(u8, job_id, '/') != null) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid cron job id");
        return true;
    }
    const sid = (try d.engine.crons.findSessionForJob(d.gpa, job_id)) orelse {
        try routes.respondError(d.gpa, req, .not_found, "cron job not found");
        return true;
    };
    defer d.gpa.free(sid);

    const action = try d.gpa.print("crons/{s}", .{job_id});
    defer d.gpa.free(action);
    try handleCrons(d, req, method, sid, action);
    return true;
}

/// Handles `POST /sessions/:id/loop`, `GET /sessions/:id/loop`, and `DELETE /sessions/:id/loop`.
pub fn handleLoop(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    sid: []const u8,
    client_fd: ?std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (method == .GET) {
        var snap = try d.engine.loops.snapshot(d.gpa, sid);
        defer snap.deinit();
        try routes.respondJson(d.gpa, req, .ok, snap.info);
        return;
    }
    if (method == .DELETE) {
        const stopped = d.engine.loops.requestStop(sid);
        if (stopped) {
            _ = d.cancelSession(sid);
        }
        try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{ .ok = stopped });
        return;
    }
    if (method != .POST) {
        try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
        return;
    }

    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    var body_owned = true;
    defer if (body_owned) d.gpa.free(body);

    const parsed = std.json.parseFromSlice(autonomy.LoopStartRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid /loop JSON payload");
        return;
    };
    var parsed_owned = true;
    defer if (parsed_owned) parsed.deinit();

    if (std.mem.trim(u8, parsed.value.goal, " \t\r\n").len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "goal must not be empty");
        return;
    }

    const detach = parsed.value.detach;
    const is_enc_or_priv = protocol.isPrivateSessionId(sid) or d.engine.store.vaultFlags().initialized;
    const run = d.runs.beginRun(sid, .loop, parsed.value.goal, detach, is_enc_or_priv) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session already has an active turn or loop");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer run.release();

    const LoopJob = struct {
        daemon: *daemon_mod.Daemon,
        run: *daemon_mod.runs_mod.SessionRun,
        parsed: std.json.Parsed(autonomy.LoopStartRequest),
        raw_body: []u8,

        fn runWorker(job: *@This()) void {
            defer {
                const gpa = job.daemon.gpa;
                job.parsed.deinit();
                gpa.free(job.raw_body);
                job.run.release();
                gpa.destroy(job);
            }
            const dd = job.daemon;
            const r = job.run;
            turn_routes.wireRunCallbacks(dd, r);
            dd.notify.emitRun("run_started", r.session_id, r.run_id, "running", "running");
            var outcome = dd.engine.loops.runLoop(&dd.engine, dd.gpa, r.session_id, job.parsed.value, dd.activeLlmClient(), r.asEventSink(), &r.cancel_flag) catch |err| {
                if (err != error.Cancelled) {
                    var ebuf: [160]u8 = undefined;
                    const emsg = std.mem.print(&ebuf, "loop error: {t}", .{err}) catch "loop error";
                    r.pushEvent(.{ .type = .@"error", .message = emsg });
                }
                const st: protocol.RunStatus = if (err == error.Cancelled) .cancelled else .failed;
                dd.runs.completeRun(r, st);
                dd.notify.emitRun("run_failed", r.session_id, r.run_id, null, @tagName(st));
                if (st == .failed) {
                    const dur_s = elapsedRunSec(dd.io, r.started_ts);
                    dd.notify.maybeNotify(.run_failed, r.session_id, r.run_id, r.prompt, dur_s, r.detach, dd.isVaultLocked());
                }
                return;
            };
            defer outcome.deinit();
            var sbuf: [256]u8 = undefined;
            const done_msg = std.mem.print(&sbuf, "[loop {s} after {d}/{d} iter(s)]{s}{s}", .{
                outcome.info.status.label(),
                outcome.info.iter,
                outcome.info.max_iters,
                if (outcome.info.summary != null) ": " else "",
                outcome.info.summary orelse "",
            }) catch "[loop finished]";
            r.pushEvent(.{ .type = .task_done, .task_id = "loop", .status = outcome.info.status.label(), .message = done_msg });
            dd.runs.completeRun(r, .done);
            dd.notify.emitRun("run_done", r.session_id, r.run_id, null, "done");
            dd.notify.emitSession("session_updated", r.session_id, null);
            const dur_s = elapsedRunSec(dd.io, r.started_ts);
            dd.notify.maybeNotify(.answer_ready, r.session_id, r.run_id, outcome.info.summary orelse r.prompt, dur_s, r.detach, dd.isVaultLocked());
        }
    };

    const job = try d.gpa.create(LoopJob);
    run.retain();
    job.* = .{ .daemon = d, .run = run, .parsed = parsed, .raw_body = body };
    body_owned = false;
    parsed_owned = false;

    const th = std.Thread.spawn(.{}, LoopJob.runWorker, .{job}) catch {
        d.runs.completeRun(run, .failed);
        job.parsed.deinit();
        d.gpa.free(job.raw_body);
        run.release();
        d.gpa.destroy(job);
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to spawn loop worker");
        return;
    };
    run.mu.lockUncancelable(d.io);
    run.thread = th;
    run.mu.unlock(d.io);

    try turn_routes.attachRunStream(d, req, run, 0, !detach, client_fd);
}

/// Handles `GET/POST /sessions/:id/crons` and `GET/PATCH/DELETE /sessions/:id/crons/:job_id`.
pub fn handleCrons(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    sid: []const u8,
    action: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (std.mem.eql(u8, action, "crons")) {
        if (method == .GET) {
            var list = try d.engine.crons.listJobs(d.gpa, sid);
            defer list.deinit();
            try routes.respondJson(d.gpa, req, .ok, autonomy.CronListResponse{ .jobs = list.jobs });
            return;
        }
        if (method == .POST) {
            const body = (try routes.readBody(d.gpa, req)) orelse {
                try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
                return;
            };
            defer d.gpa.free(body);
            const parsed = std.json.parseFromSlice(autonomy.CronCreateRequest, d.gpa, body, .{
                .ignore_unknown_fields = true,
            }) catch {
                try routes.respondError(d.gpa, req, .bad_request, "invalid cron JSON payload");
                return;
            };
            defer parsed.deinit();
            var view = d.engine.crons.createJob(d.gpa, sid, parsed.value) catch |err| {
                try respondCronErr(d.gpa, req, err);
                return;
            };
            defer view.deinit();
            try routes.respondJson(d.gpa, req, .created, view.job);
            return;
        }
        try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
        return;
    }

    if (std.mem.startsWith(u8, action, "crons/")) {
        const job_id = action["crons/".len..];
        if (job_id.len == 0) {
            try routes.respondError(d.gpa, req, .bad_request, "missing job_id");
            return;
        }
        if (method == .GET) {
            var view_opt = try d.engine.crons.getJob(d.gpa, sid, job_id);
            if (view_opt) |*v| {
                defer v.deinit();
                try routes.respondJson(d.gpa, req, .ok, v.job);
            } else {
                try routes.respondError(d.gpa, req, .not_found, "cron job not found");
            }
            return;
        }
        if (method == .PATCH) {
            const body = (try routes.readBody(d.gpa, req)) orelse {
                try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
                return;
            };
            defer d.gpa.free(body);
            const parsed = std.json.parseFromSlice(autonomy.CronPatchRequest, d.gpa, body, .{
                .ignore_unknown_fields = true,
            }) catch {
                try routes.respondError(d.gpa, req, .bad_request, "invalid cron patch JSON");
                return;
            };
            defer parsed.deinit();
            var view = d.engine.crons.updateJob(d.gpa, sid, job_id, parsed.value) catch |err| {
                try respondCronErr(d.gpa, req, err);
                return;
            };
            defer view.deinit();
            try routes.respondJson(d.gpa, req, .ok, view.job);
            return;
        }
        if (method == .DELETE) {
            if (!d.engine.crons.cancelJob(sid, job_id)) {
                try routes.respondError(d.gpa, req, .not_found, "cron job not found");
                return;
            }
            try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
            return;
        }
    }
    try routes.respondError(d.gpa, req, .not_found, "not found");
}

fn respondCronErr(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: core.scheduler_mod.CronError,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.JobNotFound => try routes.respondError(gpa, req, .not_found, "cron job not found"),
        error.TooManyJobs => try routes.respondError(gpa, req, .conflict, "max 16 cron jobs per session reached"),
        error.InvalidSchedule => try routes.respondError(gpa, req, .bad_request, "invalid cron schedule"),
        error.InvalidJobId => try routes.respondError(gpa, req, .bad_request, "invalid or duplicate cron job id"),
        error.MissingAction => try routes.respondError(gpa, req, .bad_request, "missing code or prompt"),
    }
}

fn execCronEval(raw: *anyopaque, gpa: Allocator, session_id: []const u8, job_id: []const u8, code: []const u8) core.scheduler_mod.ExecOutcome {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    return core.eval_autonomy_mod.runCronEvalJob(&d.engine, gpa, session_id, job_id, code, d.activeLlmClient());
}

fn execCronTurn(
    raw: *anyopaque,
    gpa: Allocator,
    session_id: []const u8,
    job_id: []const u8,
    target: autonomy.CronTarget,
    on_busy: autonomy.CronBusyPolicy,
    prompt: []const u8,
    reasoning_effort: ?[]const u8,
) core.scheduler_mod.ExecOutcome {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    const tagged = gpa.print("[cron:{s}] {s}", .{ job_id, prompt }) catch return .{ .ok = false };
    defer gpa.free(tagged);

    if (target == .subagent) {
        const tid = d.engine.tasks.spawn(&d.engine, session_id, tagged, null, reasoning_effort, 8, d.activeLlmClient()) catch |err| {
            log.warn("cron subagent spawn failed ({s}): {t}", .{ job_id, err });
            return .{ .ok = false, .summary = gpa.dupe(u8, "subagent spawn failed") catch null };
        };
        defer gpa.free(tid);
        return .{ .ok = true, .summary = gpa.print("spawned {s}", .{tid}) catch null };
    }

    const is_enc_or_priv = protocol.isPrivateSessionId(session_id) or d.engine.store.vaultFlags().initialized;
    const run = d.runs.beginRun(session_id, .cron, tagged, true, is_enc_or_priv) catch |err| switch (err) {
        error.SessionBusy => {
            if (on_busy == .steer or on_busy == .queue) {
                if (d.engine.workspaces.getOrCreate(session_id)) |vfs| {
                    var wr = vfs.editAlloc("cron", "/void/agents/main/inbox", "", tagged) catch return .{ .ok = true, .summary = gpa.dupe(u8, "busy-inbox-err") catch null };
                    wr.deinit(gpa);
                    return .{ .ok = true, .summary = gpa.dupe(u8, "steered active turn") catch null };
                } else |ws_err| {
                    log.debug("cron steer workspace lookup failed: {t}", .{ws_err});
                }
            }
            return .{ .ok = true, .summary = gpa.dupe(u8, "skipped (session busy)") catch null };
        },
        error.OutOfMemory => return .{ .ok = false },
    };
    defer run.release();

    // `#47`, `#64`: cron turns on main session emit `run_*` & get a real sink so subscribers can follow & approve.
    turn_routes.wireRunCallbacks(d, run);
    d.notify.emitRun("run_started", session_id, run.run_id, "running", "running");
    var outcome = d.engine.runTurn(gpa, session_id, .{
        .content = tagged,
        .reasoning_effort = reasoning_effort,
        .source = "cron",
    }, d.activeLlmClient(), run.asEventSink(), &run.cancel_flag) catch |err| {
        log.warn("cron turn failed ({s}): {t}", .{ job_id, err });
        const st: protocol.RunStatus = if (err == error.Cancelled) .cancelled else .failed;
        d.runs.completeRun(run, st);
        d.notify.emitRun("run_failed", session_id, run.run_id, null, @tagName(st));
        return .{ .ok = false, .summary = gpa.print("turn failed: {t}", .{err}) catch null };
    };
    defer outcome.deinit(gpa);
    d.runs.completeRun(run, .done);
    d.notify.emitRun("run_done", session_id, run.run_id, null, "done");
    d.notify.emitSession("session_updated", session_id, null);
    return .{ .ok = true, .summary = gpa.print("head={s} steps={d}", .{ outcome.head, outcome.steps }) catch null };
}

fn onCronWake(raw: *anyopaque, session_id: []const u8, job_id: []const u8, msg: []const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    _ = execCronTurn(d, d.gpa, session_id, job_id, .main, .steer, msg, null);
}

fn onCronVoidSync(raw: *anyopaque, session_id: []const u8, view_text: []const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    if (d.engine.workspaces.getExisting(session_id)) |vfs| {
        vfs.setAgentAutonomyView("main", true, view_text) catch |err| {
            log.debug("cron void sync skipped: {t}", .{err});
        };
    }
}

fn onCronFired(raw: *anyopaque, session_id: []const u8, job_id: []const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    d.notify.emitCronFired(session_id, job_id);
}

fn onCronDone(raw: *anyopaque, session_id: []const u8, job_id: []const u8, ok: bool, duration_ms: u64, summary: []const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    const locked = d.isVaultLocked();
    d.notify.emitCronDone(session_id, job_id, ok, duration_ms, summary, locked);
    const kind: protocol.notify.NotifyKind = if (ok) .cron_done else .run_failed;
    const dur_s: u32 = @intCast(@min(duration_ms / 1000, std.math.maxInt(u32)));
    d.notify.maybeNotify(kind, session_id, job_id, summary, dur_s, true, locked);
}

fn elapsedRunSec(io: std.Io, started_ts: i64) u32 {
    const now_s: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    if (now_s <= started_ts) return 0;
    return @intCast(@min(now_s - started_ts, std.math.maxInt(u32)));
}
