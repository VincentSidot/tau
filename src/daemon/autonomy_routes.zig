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
    });
    d.engine.crons.loadAllFromDisk();
    d.engine.crons.startWorker();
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
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(autonomy.LoopStartRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid /loop JSON payload");
        return;
    };
    defer parsed.deinit();

    if (std.mem.trim(u8, parsed.value.goal, " \t\r\n").len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "goal must not be empty");
        return;
    }

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session already has an active turn or loop");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var write_buf: [4096]u8 = undefined;
    var bw = req.respondStreaming(&write_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "connection", .value = "close" },
            },
        },
    }) catch return;

    var emitter: turn_routes.SseEmitter = .{
        .gpa = d.gpa,
        .io = d.io,
        .bw = &bw,
        .cancel_flag = &cancel_flag,
        .client_fd = client_fd,
    };
    const sink: core.EventSink = .{ .ctx = &emitter, .emitFn = turn_routes.SseEmitter.emit };

    var outcome = d.engine.loops.runLoop(&d.engine, d.gpa, sid, parsed.value, d.activeLlmClient(), sink, &cancel_flag) catch |err| {
        if (err != error.Cancelled) {
            var ebuf: [160]u8 = undefined;
            const emsg = std.mem.print(&ebuf, "loop error: {t}", .{err}) catch "loop error";
            turn_routes.SseEmitter.emit(&emitter, .{ .type = .@"error", .message = emsg });
        }
        bw.end() catch |end_err| {
            log.debug("SSE loop error end ignored: {t}", .{end_err});
        };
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
    turn_routes.SseEmitter.emit(&emitter, .{ .type = .task_done, .task_id = "loop", .status = outcome.info.status.label(), .message = done_msg });
    bw.end() catch |end_err| {
        log.debug("SSE loop end ignored: {t}", .{end_err});
    };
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

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(session_id, &cancel_flag) catch |err| switch (err) {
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
    defer d.unregisterActiveTurn(session_id);

    var outcome = d.engine.runTurn(gpa, session_id, .{
        .content = tagged,
        .reasoning_effort = reasoning_effort,
        .source = "cron",
    }, d.activeLlmClient(), null, &cancel_flag) catch |err| {
        log.warn("cron turn failed ({s}): {t}", .{ job_id, err });
        return .{ .ok = false, .summary = gpa.print("turn failed: {t}", .{err}) catch null };
    };
    defer outcome.deinit(gpa);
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
