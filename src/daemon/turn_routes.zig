//! SSE streaming turn execution, daemon-owned detached runs (`#47`), and
//! `client_tools` callback handlers (`POST /sessions/:id/turns`, `GET /sessions/:id/run`,
//! `GET /sessions/:id/run/events`, `POST /sessions/:id/tool_result`).

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const runs_mod = @import("runs.zig");
const mcp_routes = @import("mcp_routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Direct SSE JSON event writer used by legacy `GET /sessions/:id/events` streaming.
pub const SseEmitter = struct {
    gpa: Allocator,
    io: std.Io,
    bw: *std.http.BodyWriter,
    cancel_flag: *std.atomic.Value(bool),
    client_fd: ?std.posix.fd_t = null,
    mu: std.Io.Mutex = .init,
    failed: bool = false,

    /// Emits one `TurnEvent` as an SSE `data: <json>\n\n` frame and flushes immediately.
    pub fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *SseEmitter = @ptrCast(@alignCast(ctx));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.failed) return;
        const json = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch {
            self.abort();
            return;
        };
        defer self.gpa.free(json);
        self.bw.writer.writeAll("data: ") catch {
            self.abort();
            return;
        };
        self.bw.writer.writeAll(json) catch {
            self.abort();
            return;
        };
        self.bw.writer.writeAll("\n\n") catch {
            self.abort();
            return;
        };
        self.bw.writer.flush() catch {
            self.abort();
            return;
        };
        self.bw.flush() catch {
            self.abort();
            return;
        };
    }

    fn abort(self: *SseEmitter) void {
        self.failed = true;
        self.cancel_flag.store(true, .release);
    }
};

/// Bridges `core.AgentLoop` `client_tools` calls to `daemon.pending_calls` with
/// subscriber-aware grace timeout (`#47`).
pub const RunClientBridge = struct {
    daemon: *daemon_mod.Daemon,
    run: *runs_mod.SessionRun,
    no_sub_grace_ms: u32 = runs_mod.default_no_sub_grace_ms,

    fn register(ctx: *anyopaque, call_id: []const u8, _: u32) Allocator.Error!void {
        const self: *RunClientBridge = @ptrCast(@alignCast(ctx));
        try self.daemon.pending_calls.register(self.daemon.gpa, self.daemon.io, self.run.session_id, call_id);
    }

    fn awaitCall(
        ctx: *anyopaque,
        gpa: Allocator,
        call_id: []const u8,
        timeout_ms: u32,
        cancel_flag: *const std.atomic.Value(bool),
    ) Allocator.Error!core.ClientToolOutput {
        const self: *RunClientBridge = @ptrCast(@alignCast(ctx));
        var res = try self.daemon.pending_calls.awaitResultWithGrace(
            gpa,
            self.daemon.io,
            self.run.session_id,
            call_id,
            timeout_ms,
            cancel_flag,
            null,
            &self.run.subscribers,
            self.no_sub_grace_ms,
        );
        errdefer res.deinit(gpa);

        // Preserve any pictures already finished via `image_done` as a partial result when
        // the drawing was stopped/cancelled before the tool posted its final `tool_result` (`#89`).
        const completed = try self.run.takeCompletedImagesAlloc(gpa, call_id);
        if (completed.len > 0) {
            if (res.images.len == 0) {
                const msg = try gpa.print("partial result: drawing stopped after {d} completed image(s)", .{completed.len});
                gpa.free(res.output);
                res.output = msg;
                res.images = completed;
            } else {
                for (completed) |m| gpa.free(m);
                gpa.free(completed);
            }
        }
        return res;
    }

    /// Returns the generic `core.ClientToolBridge` vtable backed by this bridge.
    pub fn asBridge(self: *RunClientBridge) core.ClientToolBridge {
        return .{
            .ctx = self,
            .registerFn = register,
            .awaitFn = awaitCall,
        };
    }
};

fn flushBodyWriter(raw: *anyopaque) anyerror!void {
    const bw: *std.http.BodyWriter = @ptrCast(@alignCast(raw));
    try bw.flush();
}

/// Attaches an HTTP SSE response stream to a `SessionRun` starting after `after_seq`.
pub fn attachRunStream(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    run: *runs_mod.SessionRun,
    after_seq: u64,
    cancel_on_disconnect: bool,
    client_fd: ?std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &routes.sse_headers,
        },
    });
    run.streamToWriter(
        d.gpa,
        &bw.writer,
        flushBodyWriter,
        &bw,
        client_fd,
        after_seq,
        cancel_on_disconnect,
        &d.pending_calls,
    );
    bw.end() catch |err| {
        log.debug("SSE run stream end ignored: {t}", .{err});
    };
}

/// Handles `POST /sessions/:id/tool_result` (delivers a frontend `client_tool` callback result).
pub fn handleToolResult(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.ToolResultRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    if (parsed.value.call_id.len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "missing call_id");
        return;
    }

    switch (d.pending_calls.submit(d.gpa, d.io, sid, parsed.value)) {
        .delivered => try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{}),
        .not_found => try routes.respondError(d.gpa, req, .not_found, "pending client tool call not found"),
        .already_resolved => try routes.respondError(d.gpa, req, .conflict, "client tool call already resolved"),
        .out_of_memory => return error.OutOfMemory,
    }
}

/// Handles `GET /sessions/:id/run`: returns metadata for the active or most recent run (`#47`).
pub fn handleGetRun(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const run = d.runs.latestForSession(sid) orelse {
        try routes.respondError(d.gpa, req, .not_found, "no active or recent run for session");
        return;
    };
    defer run.release();

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const info = try run.snapshotInfo(arena.allocator());
    try routes.respondJson(d.gpa, req, .ok, info);
}

/// Handles `GET /sessions/:id/run/events?after=<seq>`: replays buffered events then streams live (`#47`).
pub fn handleRunEvents(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    query: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const run = d.runs.latestForSession(sid) orelse {
        try routes.respondError(d.gpa, req, .not_found, "no active or recent run for session");
        return;
    };
    defer run.release();

    const after_seq = parseAfterQuery(query);
    try attachRunStream(d, req, run, after_seq, false, client_fd);
}

fn parseAfterQuery(query: []const u8) u64 {
    if (query.len == 0) return 0;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "after=")) {
            return std.fmt.parseInt(u64, kv["after=".len..], 10) catch 0;
        }
    }
    return 0;
}

const TurnJob = struct {
    daemon: *daemon_mod.Daemon,
    run: *runs_mod.SessionRun,
    parsed: ?std.json.Parsed(protocol.TurnRequest) = null,
    raw_body: ?[]u8 = null,
    /// Optional owned `TurnRequest` + strings when started in-process (e.g. voice WS `#77`).
    owned_arena: ?std.heap.ArenaAllocator = null,
    owned_req: ?protocol.TurnRequest = null,
    /// Optional secondary event sink mirroring events live (e.g. voice TTS tap, `#77`).
    tap_sink: ?core.EventSink = null,
    /// Optional cleanup/completion hook invoked once the turn worker finishes (`#77`).
    tap_ctx: ?*anyopaque = null,
    tapDoneFn: ?*const fn (ctx: *anyopaque) void = null,

    fn requestValue(self: *const TurnJob) protocol.TurnRequest {
        if (self.parsed) |p| return p.value;
        return self.owned_req.?;
    }

    fn deinit(self: *TurnJob) void {
        const gpa = self.daemon.gpa;
        if (self.tapDoneFn) |done_fn| {
            if (self.tap_ctx) |tc| done_fn(tc);
        }
        if (self.parsed) |p| p.deinit();
        if (self.raw_body) |b| gpa.free(b);
        if (self.owned_arena) |*a| a.deinit();
        self.run.release();
        gpa.destroy(self);
    }
};

const TeeEventSink = struct {
    primary: core.EventSink,
    secondary: core.EventSink,

    fn emit(raw: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.primary.emit(ev);
        self.secondary.emit(ev);
    }

    fn asSink(self: *@This()) core.EventSink {
        return .{ .ctx = self, .emitFn = emit };
    }
};

fn turnRunWorker(job: *TurnJob) void {
    defer job.deinit();
    const d = job.daemon;
    const run = job.run;
    d.preemptWarm();

    defer d.pending_calls.clearSession(d.gpa, d.io, run.session_id);
    var ct_bridge: RunClientBridge = .{
        .daemon = d,
        .run = run,
    };

    wireRunCallbacks(d, run);
    d.notify.emitRun("run_started", run.session_id, run.run_id, "running", "running");

    var tee: TeeEventSink = .{
        .primary = run.asEventSink(),
        .secondary = job.tap_sink orelse run.asEventSink(),
    };
    const sink: core.EventSink = if (job.tap_sink != null) tee.asSink() else run.asEventSink();

    const client = d.activeLlmClient();
    const res = d.engine.runTurnWithClientBridge(
        d.gpa,
        run.session_id,
        job.requestValue(),
        client,
        sink,
        &run.cancel_flag,
        ct_bridge.asBridge(),
    );
    const now_s: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(d.io).nanoseconds, std.time.ns_per_s));
    const dur_s: u32 = if (now_s > run.started_ts) @intCast(@min(now_s - run.started_ts, std.math.maxInt(u32))) else 0;
    if (res) |*outcome_const| {
        var outcome = outcome_const.*;
        const cached_toks = outcome.cached_tokens;
        outcome.deinit(d.gpa);
        d.runs.completeRun(run, .done);
        d.notify.emitRun("run_done", run.session_id, run.run_id, null, "done");
        d.notify.maybeNotify(.answer_ready, run.session_id, run.run_id, run.prompt, dur_s, run.detach, d.isVaultLocked());
        // Emit `session_updated` at end of every completed turn (`#64`), and clear stale warm
        // tracking if a real turn observed zero cached tokens (`#125`).
        if (d.engine.store.loadRefs(run.session_id)) |refs_val| {
            var refs = refs_val;
            defer refs.deinit();
            if (cached_toks == 0) d.warmer.noteCacheMiss(d.io, refs.refs.mode);
            d.notify.emitSession("session_updated", run.session_id, refs.refs.title);
        } else |_| {
            d.notify.emitSession("session_updated", run.session_id, null);
        }
        // Stateless low-priority auto-title after first complete turn (`#49`).
        if (d.isAutoTitleEnabled()) {
            _ = @import("meta_routes.zig").generateAndSaveAutoTitle(d, run.session_id, false);
        }
    } else |err| {
        var dynamic_msg: ?[]u8 = null;
        defer if (dynamic_msg) |m| d.gpa.free(m);
        var sess_title: ?[]u8 = null;
        defer if (sess_title) |t| d.gpa.free(t);
        const msg: []const u8 = switch (err) {
            error.VisionVramExceeded, error.InsufficientVram => blk: {
                var model_name: []const u8 = d.config.default_model;
                var owned_refs = d.engine.store.loadRefs(run.session_id) catch null;
                defer if (owned_refs) |*r| r.deinit();
                if (owned_refs) |r| {
                    if (r.refs.model.len > 0) model_name = r.refs.model;
                    if (r.refs.title) |t| sess_title = d.gpa.dupe(u8, t) catch null;
                }
                dynamic_msg = if (err == error.VisionVramExceeded)
                    d.gpa.print("{s} could not look at the picture: not enough room on the card", .{model_name}) catch null
                else
                    d.gpa.print("{s} could not answer: not enough room on the card", .{model_name}) catch null;
                break :blk dynamic_msg orelse if (err == error.VisionVramExceeded)
                    "could not look at the picture: not enough room on the card"
                else
                    "not enough room on the card";
            },
            error.Cancelled => "turn cancelled",
            error.ConnectionFailed => "cannot connect to upstream neutrino-serve",
            error.ModelUnloaded => "no model loaded on neutrino (503) — run /model <id> or tau models use <id>",
            error.ModelBusy => "model swap blocked by an active request (409) — wait or retry with --force",
            error.ModelNotFound => "model preset not found on neutrino (404) — run /model to list presets",
            error.HttpError => "upstream LLM returned an HTTP error",
            error.InvalidUrl => "invalid upstream neutrino URL",
            error.SessionNotFound => "session not found",
            else => "turn execution failed",
        };
        run.pushEvent(.{
            .type = .@"error",
            .message = msg,
            .reason = if (err == error.Cancelled) "cancelled" else null,
        });
        const st: protocol.RunStatus = if (err == error.Cancelled) .cancelled else .failed;
        d.runs.completeRun(run, st);
        d.notify.emitRun("run_failed", run.session_id, run.run_id, null, @tagName(st));
        if (err == error.VisionVramExceeded or err == error.InsufficientVram) {
            d.notify.emitSession("session_updated", run.session_id, sess_title);
        }
        if (st == .failed) {
            d.notify.maybeNotify(.run_failed, run.session_id, run.run_id, msg, dur_s, run.detach, d.isVaultLocked());
        }
    }
}

/// Wires daemon-wide `run_phase`, `approval_required`, and non-user `approval_resolved`
/// callbacks onto `run` (shared by turns, `/loop`, and cron runs, `#64`).
pub fn wireRunCallbacks(d: *daemon_mod.Daemon, run: *runs_mod.SessionRun) void {
    run.on_event_ctx = d;
    run.onPhaseFn = onRunPhase;
    run.onApprovalFn = onRunApproval;
    run.onApprovalResolvedFn = onRunApprovalResolved;
}

fn onRunPhase(raw: *anyopaque, session_id: []const u8, run_id: []const u8, phase: []const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    d.notify.emitRun("run_phase", session_id, run_id, phase, "running");
}

fn onRunApproval(raw: *anyopaque, session_id: []const u8, run_id: []const u8, approval_id_opt: ?[]const u8, cmd_opt: ?[]const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    d.notify.emitApproval("approval_required", session_id, run_id, approval_id_opt, cmd_opt, "pending");
    d.notify.maybeNotifyApproval(session_id, run_id, approval_id_opt, cmd_opt, d.isVaultLocked());
}

fn onRunApprovalResolved(raw: *anyopaque, session_id: []const u8, run_id: []const u8, approval_id_opt: ?[]const u8, status_opt: ?[]const u8) void {
    const d: *daemon_mod.Daemon = @ptrCast(@alignCast(raw));
    d.notify.emitApproval("approval_resolved", session_id, run_id, approval_id_opt, null, status_opt);
}

/// Handles `POST /sessions/:id/turns`: starts a daemon-owned run and attaches SSE (`#47`).
pub fn handleTurn(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    d.preemptWarm();
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    var body_owned = true;
    defer if (body_owned) d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.TurnRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    var parsed_owned = true;
    defer if (parsed_owned) parsed.deinit();

    if (parsed.value.dictated) |ds| {
        if (protocol.dictated.validateSpans(parsed.value.content, ds)) |bad_msg| {
            try routes.respondError(d.gpa, req, .bad_request, bad_msg);
            return;
        }
    }

    // Verify the session exists before committing to a 200 SSE response.
    var check_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer check_refs.deinit();

    if (try mcp_routes.validateAllowedMcpForCwd(d, d.gpa, check_refs.refs.cwd, parsed.value.allowed_tools)) |bad_msg| {
        defer d.gpa.free(bad_msg);
        try routes.respondError(d.gpa, req, .bad_request, bad_msg);
        return;
    }

    const is_enc_or_priv = protocol.isPrivateSessionId(sid) or d.engine.store.vaultFlags().initialized;
    const detach = parsed.value.detach;

    const run = d.runs.beginRun(sid, .turn, parsed.value.content, detach, is_enc_or_priv) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer run.release();
    if (parsed.value.source) |src| {
        if (std.mem.eql(u8, src, "task")) {
            try run.setSource("task", parsed.value.task_id);
        }
    }

    const job = try d.gpa.create(TurnJob);
    run.retain(); // worker thread ref
    job.* = .{
        .daemon = d,
        .run = run,
        .parsed = parsed,
        .raw_body = body,
    };
    body_owned = false;
    parsed_owned = false;

    const th = std.Thread.spawn(.{}, turnRunWorker, .{job}) catch {
        d.runs.completeRun(run, .failed);
        job.deinit();
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to spawn turn worker");
        return;
    };
    run.mu.lockUncancelable(d.io);
    run.thread = th;
    run.mu.unlock(d.io);

    try attachRunStream(d, req, run, 0, !detach, client_fd);
}

/// Starts a detached daemon `SessionRun` from an in-process caller (e.g. `voice_ws`, `#77`),
/// mirroring live `TurnEvent`s to `tap_sink` while persisting every event in `run`'s ring
/// for `/sessions/:id/run/events`. Caller receives a retained `*SessionRun` (`run.release()`).
pub fn startDetachedVoiceTurnRun(
    d: *daemon_mod.Daemon,
    sid: []const u8,
    req_in: protocol.TurnRequest,
    tap_sink: core.EventSink,
    tap_ctx: *anyopaque,
    tapDoneFn: *const fn (ctx: *anyopaque) void,
) error{ OutOfMemory, SessionBusy, ThreadSpawnFailed }!*runs_mod.SessionRun {
    const is_enc_or_priv = protocol.isPrivateSessionId(sid) or d.engine.store.vaultFlags().initialized;
    const run = try d.runs.beginRun(sid, .turn, req_in.content, true, is_enc_or_priv);
    errdefer run.release();
    if (req_in.source) |src| {
        if (std.mem.eql(u8, src, "task")) {
            try run.setSource("task", req_in.task_id);
        }
    }

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var copied = req_in;
    copied.content = try a.dupe(u8, req_in.content);
    if (req_in.note) |nt| copied.note = try a.dupe(u8, nt);
    if (req_in.dictated) |ds| {
        if (ds.len > 0) copied.dictated = try a.dupe(protocol.DictatedSpan, ds);
    }
    if (req_in.branch) |br| copied.branch = try a.dupe(u8, br);
    if (req_in.tool_mode) |tm| copied.tool_mode = try a.dupe(u8, tm);
    if (req_in.allowed_tools) |at| {
        const list = try a.alloc([]const u8, at.len);
        for (at, 0..) |name, i| list[i] = try a.dupe(u8, name);
        copied.allowed_tools = list;
    }
    if (req_in.reasoning_effort) |re| copied.reasoning_effort = try a.dupe(u8, re);
    if (req_in.approvals) |ap| copied.approvals = try a.dupe(u8, ap);
    if (req_in.source) |so| copied.source = try a.dupe(u8, so);
    if (req_in.task_id) |ti| copied.task_id = try a.dupe(u8, ti);
    if (req_in.images.len > 0) {
        const imgs = try a.alloc([]const u8, req_in.images.len);
        for (req_in.images, 0..) |im, i| imgs[i] = try a.dupe(u8, im);
        copied.images = imgs;
    } else {
        copied.images = &.{};
    }
    copied.detach = true;

    const job = try d.gpa.create(TurnJob);
    run.retain(); // worker thread ref
    job.* = .{
        .daemon = d,
        .run = run,
        .owned_arena = arena,
        .owned_req = copied,
        .tap_sink = tap_sink,
        .tap_ctx = tap_ctx,
        .tapDoneFn = tapDoneFn,
    };

    const th = std.Thread.spawn(.{}, turnRunWorker, .{job}) catch {
        // Prevent double-calling tapDoneFn on spawn failure (caller still owns tap).
        job.tapDoneFn = null;
        d.runs.completeRun(run, .failed);
        job.deinit();
        return error.ThreadSpawnFailed;
    };
    run.mu.lockUncancelable(d.io);
    run.thread = th;
    run.mu.unlock(d.io);

    return run;
}
