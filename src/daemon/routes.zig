//! HTTP/1.1 + SSE request handlers for `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const core = @import("core");
const daemon_mod = @import("root.zig");
const audio_routes = @import("audio_routes.zig");
const imagine_routes = @import("imagine_routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

const sse_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/event-stream" },
    .{ .name = "cache-control", .value = "no-cache" },
};

/// Dispatches one HTTP request received by `daemon_mod.Daemon`.
pub fn dispatch(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    var req_arena = std.heap.ArenaAllocator.init(d.gpa);
    defer req_arena.deinit();
    var req_stack: [2048]u8 = undefined;
    var req_bfa = std.heap.BufferFirstAllocator.init(&req_stack, req_arena.allocator());
    const ra = req_bfa.allocator();

    const raw_target = req.head.target;
    const q_idx = std.mem.findScalar(u8, raw_target, '?');
    const raw_path = if (q_idx) |q| raw_target[0..q] else raw_target;
    const raw_query = if (q_idx) |q| raw_target[q + 1 ..] else "";
    // Duplicate path & query into request-scoped stack/arena memory before any
    // `readerExpectContinue` call, which reuses the HTTP server's read buffer.
    const path = try ra.dupe(u8, raw_path);
    const query = try ra.dupe(u8, raw_query);
    const method = req.head.method;

    if (method == .GET and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/imagine"))) {
        try imagine_routes.handleUi(req);
        return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/health")) {
        d.mu.lockUncancelable(d.io);
        const sc = d.engine.sessionCount();
        d.mu.unlock(d.io);
        const payload: protocol.HealthResponse = .{
            .status = "ok",
            .version = protocol.version,
            .neutrino_url = d.config.neutrino_url,
            .sessions = sc,
            .tools = d.engine.toolCount(),
        };
        try respondJson(ra, req, .ok, payload);
        return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/llm/telemetry")) {
        try audio_routes.handleLlmTelemetry(d, req);
        return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/capabilities")) {
        try audio_routes.handleCapabilities(d, req);
        return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/tools")) {
        const raw_cwd = queryParam(query, "cwd") orelse "";
        const cwd = try protocol.urlDecode(ra, raw_cwd);
        var listed = try d.engine.listToolsForCwd(d.gpa, cwd);
        defer listed.arena.deinit();
        const payload: protocol.ToolsResponse = .{ .tools = listed.items };
        try respondJson(ra, req, .ok, payload);
        return;
    }

    if (std.mem.eql(u8, path, "/vram")) {
        if (method == .GET) {
            const raw_json = d.http_llm.proxyVramBudget(d.gpa, null) catch |err| {
                try respondVramError(d.gpa, req, err);
                return;
            };
            defer d.gpa.free(raw_json);
            try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
            return;
        }
        if (method == .POST) {
            const body = (try readBody(d.gpa, req)) orelse {
                try respondError(d.gpa, req, .payload_too_large, "request body too large");
                return;
            };
            defer d.gpa.free(body);
            const raw_json = d.http_llm.proxyVramBudget(d.gpa, body) catch |err| {
                try respondVramError(d.gpa, req, err);
                return;
            };
            defer d.gpa.free(raw_json);
            try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
            return;
        }
    }

    if (method == .GET and std.mem.eql(u8, path, "/tasks")) {
        const sid_filter = queryParam(query, "session_id");
        var listed = try d.engine.tasks.list(sid_filter);
        defer listed.deinit();
        try respondJson(d.gpa, req, .ok, protocol.TasksListResponse{ .tasks = listed.items });
        return;
    }

    if (std.mem.startsWith(u8, path, "/tasks/")) {
        const rest = path["/tasks/".len..];
        if (std.mem.findScalar(u8, rest, '/')) |slash| {
            const tid = rest[0..slash];
            const action = rest[slash + 1 ..];
            if (method == .POST and std.mem.eql(u8, action, "cancel")) {
                if (!d.engine.tasks.cancel(tid)) {
                    try respondError(d.gpa, req, .not_found, "task not found");
                    return;
                }
                try respondJson(d.gpa, req, .ok, protocol.OkResponse{});
                return;
            }
        } else if (rest.len > 0 and method == .GET) {
            var owned_opt = try d.engine.tasks.get(rest);
            if (owned_opt) |*owned| {
                defer owned.deinit();
                try respondJson(d.gpa, req, .ok, owned.info);
                return;
            }
            try respondError(d.gpa, req, .not_found, "task not found");
            return;
        }
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/audio/transcriptions")) {
        try audio_routes.handleAudioTranscriptions(d, req, query);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/audio/decide")) {
        try audio_routes.handleAudioDecide(d, req, query);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/audio/speech")) {
        try audio_routes.handleAudioSpeech(d, req);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/audio/speech/stream")) {
        try audio_routes.handleAudioSpeechStreamUpgrade(d, req, query, client_fd);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/audio/warm")) {
        try audio_routes.handleAudioWarm(d, req);
        return;
    }

    if (std.mem.eql(u8, path, "/sessions")) {
        if (method == .GET) {
            try handleListSessions(d, req);
            return;
        }
        if (method == .POST) {
            try handleCreateSession(d, req);
            return;
        }
    }

    if (std.mem.startsWith(u8, path, "/sessions/")) {
        const rest = path["/sessions/".len..];
        if (std.mem.findScalar(u8, rest, '/')) |slash| {
            const sid = rest[0..slash];
            const action = rest[slash + 1 ..];
            if (method == .POST and std.mem.eql(u8, action, "turns")) {
                try handleTurn(d, req, sid, client_fd);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "tool_result")) {
                try handleToolResult(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "fork")) {
                try handleFork(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "distill")) {
                try handleDistill(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "compact")) {
                try handleCompact(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "rollback")) {
                try handleRollback(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "cancel")) {
                try handleCancel(d, req, sid);
                return;
            }
            if (method == .PATCH and std.mem.eql(u8, action, "heard")) {
                try handleHeard(d, req, sid);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "events")) {
                try handleSessionEvents(d, req, sid, query);
                return;
            }
            if (std.mem.eql(u8, action, "artifacts") or std.mem.startsWith(u8, action, "artifacts/")) {
                try imagine_routes.handleArtifacts(d, req, method, sid, action, query);
                return;
            }
        } else if (rest.len > 0) {
            if (method == .GET) {
                try handleGetSession(d, req, rest);
                return;
            }
            if (method == .DELETE) {
                try handleDeleteSession(d, req, rest);
                return;
            }
        }
    }

    try respondError(d.gpa, req, .not_found, "not found");
}

fn handleListSessions(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    d.mu.lockUncancelable(d.io);
    var list = d.engine.store.listSessions() catch |err| {
        d.mu.unlock(d.io);
        try respondStoreError(d.gpa, req, err);
        return;
    };
    d.mu.unlock(d.io);
    defer list.deinit();

    const payload: protocol.SessionsListResponse = .{ .sessions = list.items };
    try respondJson(d.gpa, req, .ok, payload);
}

fn handleCreateSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var parsed = daemon_mod.client_tools.parseCreateSessionPayload(d.gpa, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => {
            try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        },
    };
    defer parsed.deinit();

    if (try d.engine.validateClientTools(d.gpa, parsed.cwd, parsed.client_tools)) |reason| {
        defer d.gpa.free(reason);
        try respondError(d.gpa, req, .bad_request, reason);
        return;
    }

    const model = parsed.model orelse d.config.default_model;
    const system_prompt = parsed.system orelse parsed.persona orelse protocol.default_system_prompt;

    d.mu.lockUncancelable(d.io);
    const sid = d.engine.store.createSessionWithClientTools(parsed.cwd, model, system_prompt, parsed.client_tools) catch |err| {
        d.mu.unlock(d.io);
        try respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(sid);
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        d.mu.unlock(d.io);
        try respondStoreError(d.gpa, req, err);
        return;
    };
    d.mu.unlock(d.io);
    defer refs.deinit();

    const summary: protocol.SessionSummary = .{
        .id = sid,
        .cwd = refs.refs.cwd,
        .model = refs.refs.model,
        .head = refs.refs.head,
        .branch = refs.refs.active_branch,
        .node_count = refs.refs.next_seq,
        .created_ts = refs.refs.created_ts,
    };
    try respondJson(d.gpa, req, .created, summary);
}

fn handleGetSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    d.mu.lockUncancelable(d.io);
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        d.mu.unlock(d.io);
        try respondStoreError(d.gpa, req, err);
        return;
    };
    var nodes = d.engine.store.loadAllNodes(sid) catch |err| {
        d.mu.unlock(d.io);
        refs.deinit();
        try respondStoreError(d.gpa, req, err);
        return;
    };
    d.mu.unlock(d.io);
    defer refs.deinit();
    defer nodes.deinit();

    const payload: protocol.SessionDetailResponse = .{
        .summary = .{
            .id = sid,
            .cwd = refs.refs.cwd,
            .model = refs.refs.model,
            .head = refs.refs.head,
            .branch = refs.refs.active_branch,
            .node_count = refs.refs.next_seq,
            .created_ts = refs.refs.created_ts,
        },
        .branches = refs.refs.branches,
        .nodes = nodes.nodes,
    };
    try respondJson(d.gpa, req, .ok, payload);
}

fn handleDeleteSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (d.isSessionBusy(sid)) {
        try respondError(d.gpa, req, .conflict, "session is busy");
        return;
    }
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        try respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();
    const old_ns = try d.gpa.dupe(u8, refs.refs.neutrino_ns);
    defer d.gpa.free(old_ns);

    d.engine.store.deleteSession(sid) catch |err| {
        try respondStoreError(d.gpa, req, err);
        return;
    };
    _ = d.activeLlmClient().evictNamespace(d.gpa, old_ns);
    try respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

fn handleRollback(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (d.isSessionBusy(sid)) {
        try respondError(d.gpa, req, .conflict, "session is busy");
        return;
    }
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.RollbackRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    d.engine.store.rollback(sid, parsed.value.node_id) catch |err| {
        try respondStoreError(d.gpa, req, err);
        return;
    };

    try respondJson(d.gpa, req, .ok, protocol.RollbackResponse{
        .id = sid,
        .head = parsed.value.node_id,
    });
}

fn handleCancel(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    d.cancelSession(sid);
    // Optional body with `{ "heard_bytes": N, "node_id"?: "..." }` records voice barge-in boundary in one RTT.
    if (try readBody(d.gpa, req)) |body| {
        defer d.gpa.free(body);
        if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
            if (std.json.parseFromSlice(protocol.HeardRequest, d.gpa, body, .{ .ignore_unknown_fields = true })) |parsed| {
                defer parsed.deinit();
                var rec = d.engine.store.recordHeard(sid, parsed.value.branch, parsed.value.node_id, parsed.value.heard_bytes) catch |err| {
                    log.warn("cancel heard_bytes ignored for {s}: {t}", .{ sid, err });
                    try respondJson(d.gpa, req, .ok, protocol.OkResponse{});
                    return;
                };
                defer rec.deinit(d.gpa);
            } else |err| {
                log.warn("cancel body ignored for {s}: {t}", .{ sid, err });
            }
        }
    }
    try respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

fn handleHeard(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.HeardRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    var rec = d.engine.store.recordHeard(sid, parsed.value.branch, parsed.value.node_id, parsed.value.heard_bytes) catch |err| {
        try respondStoreError(d.gpa, req, err);
        return;
    };
    defer rec.deinit(d.gpa);

    try respondJson(d.gpa, req, .ok, protocol.HeardResponse{
        .id = sid,
        .node_id = rec.node_id,
        .heard_bytes = rec.heard_bytes,
        .content_bytes = rec.content_bytes,
        .truncated = rec.truncated,
    });
}

fn handleSessionEvents(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var check_refs = d.engine.store.loadRefs(sid) catch |err| {
        try respondStoreError(d.gpa, req, err);
        return;
    };
    check_refs.deinit();

    var cursor: u64 = 0;
    if (queryParam(query, "after")) |raw_after| {
        cursor = std.fmt.parseInt(u64, raw_after, 10) catch 0;
    }
    const wait_ms: u64 = if (queryParam(query, "wait_ms")) |raw_w|
        @min(std.fmt.parseInt(u64, raw_w, 10) catch 5000, 60_000)
    else
        5000;

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &sse_headers,
        },
    });
    var dummy_cancel = std.atomic.Value(bool).init(false);
    var emitter: SseEmitter = .{ .gpa = d.gpa, .bw = &bw, .cancel_flag = &dummy_cancel };

    var waited: u64 = 0;
    while (!emitter.failed) {
        var batch = try d.engine.tasks.collectEvents(sid, cursor);
        defer batch.deinit();
        cursor = batch.last_seq;
        for (batch.events) |ev| {
            SseEmitter.emit(&emitter, ev);
        }
        if (batch.events.len > 0 or waited >= wait_ms) break;
        const step = @min(@as(u64, 15), wait_ms - waited);
        d.io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch break;
        waited += step;
    }

    if (!emitter.failed) {
        bw.end() catch |err| {
            log.warn("failed ending events SSE response: {t}", .{err});
        };
    }
}

fn handleFork(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var name_opt: ?[]const u8 = null;
    var parsed_opt: ?std.json.Parsed(protocol.ForkRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.ForkRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
            try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        parsed_opt = p;
        name_opt = p.value.name;
    }

    d.mu.lockUncancelable(d.io);
    const bname = d.engine.store.forkBranch(sid, name_opt) catch |err| {
        d.mu.unlock(d.io);
        try respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(bname);
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        d.mu.unlock(d.io);
        try respondStoreError(d.gpa, req, err);
        return;
    };
    d.mu.unlock(d.io);
    defer refs.deinit();

    try respondJson(d.gpa, req, .ok, protocol.ForkResponse{
        .id = sid,
        .branch = bname,
        .head = refs.refs.head,
    });
}

fn handleDistill(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.DistillRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
        try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var outcome = d.engine.runDistill(d.gpa, sid, parsed.value, d.activeLlmClient(), &cancel_flag) catch |err| {
        switch (err) {
            error.SessionNotFound => try respondError(d.gpa, req, .not_found, "session not found"),
            error.ConnectionFailed => try respondError(d.gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
            error.OutOfMemory => return error.OutOfMemory,
            else => try respondError(d.gpa, req, .internal_server_error, "distill failed"),
        }
        return;
    };
    defer outcome.deinit(d.gpa);

    try respondJson(d.gpa, req, .ok, protocol.DistillResponse{
        .id = sid,
        .head = outcome.head,
        .steps = outcome.steps,
        .summary = outcome.summary,
    });
}

fn handleCompact(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var req_val: protocol.CompactRequest = .{};
    var parsed_opt: ?std.json.Parsed(protocol.CompactRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.CompactRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
            try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        parsed_opt = p;
        req_val = p.value;
    }

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var outcome = d.engine.runCompact(d.gpa, sid, req_val, d.activeLlmClient(), &cancel_flag) catch |err| {
        switch (err) {
            error.SessionNotFound => try respondError(d.gpa, req, .not_found, "session not found"),
            error.ConnectionFailed => try respondError(d.gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
            error.OutOfMemory => return error.OutOfMemory,
            else => try respondError(d.gpa, req, .internal_server_error, "compact failed"),
        }
        return;
    };
    defer outcome.deinit(d.gpa);

    try respondJson(d.gpa, req, .ok, protocol.CompactResponse{
        .id = sid,
        .head = outcome.head,
        .old_namespace = outcome.old_namespace,
        .new_namespace = outcome.new_namespace,
        .evicted_cache = outcome.evicted_cache,
        .summary = outcome.summary,
    });
}

const SseEmitter = struct {
    gpa: Allocator,
    bw: *std.http.BodyWriter,
    cancel_flag: *std.atomic.Value(bool),
    client_fd: ?std.posix.fd_t = null,
    failed: bool = false,

    fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *SseEmitter = @ptrCast(@alignCast(ctx));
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
        // Zig 0.17 `BodyWriter.flush()` only flushes `http_protocol_output`, not
        // `bw.writer`'s 4 KiB buffer; drain `bw.writer` first for live token streaming.
        self.bw.writer.flush() catch {
            self.abort();
            return;
        };
        self.bw.flush() catch {
            self.abort();
            return;
        };
    }

    fn sendPing(ctx: *anyopaque) void {
        const self: *SseEmitter = @ptrCast(@alignCast(ctx));
        if (self.failed) return;
        if (self.client_fd) |fd| {
            if (daemon_mod.client_tools.isPeerDisconnected(fd)) {
                self.abort();
                return;
            }
        }
        self.bw.writer.writeAll(": ping\n\n") catch {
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
        // Propagate client disconnect immediately to cancel LLM streaming & tools.
        self.cancel_flag.store(true, .release);
    }
};

const DaemonClientBridge = struct {
    daemon: *daemon_mod.Daemon,
    session_id: []const u8,
    emitter: *SseEmitter,

    fn register(ctx: *anyopaque, call_id: []const u8, _: u32) Allocator.Error!void {
        const self: *DaemonClientBridge = @ptrCast(@alignCast(ctx));
        try self.daemon.pending_calls.register(self.daemon.gpa, self.daemon.io, self.session_id, call_id);
    }

    fn awaitCall(
        ctx: *anyopaque,
        gpa: Allocator,
        call_id: []const u8,
        timeout_ms: u32,
        cancel_flag: *const std.atomic.Value(bool),
    ) Allocator.Error!core.ClientToolOutput {
        const self: *DaemonClientBridge = @ptrCast(@alignCast(ctx));
        const hb: daemon_mod.client_tools.Heartbeat = .{
            .ctx = self.emitter,
            .pingFn = SseEmitter.sendPing,
        };
        return self.daemon.pending_calls.awaitResult(
            gpa,
            self.daemon.io,
            self.session_id,
            call_id,
            timeout_ms,
            cancel_flag,
            hb,
        );
    }

    fn asBridge(self: *DaemonClientBridge) core.ClientToolBridge {
        return .{
            .ctx = self,
            .registerFn = register,
            .awaitFn = awaitCall,
        };
    }
};

fn handleToolResult(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.ToolResultRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    if (parsed.value.call_id.len == 0) {
        try respondError(d.gpa, req, .bad_request, "missing call_id");
        return;
    }

    switch (d.pending_calls.submit(d.gpa, d.io, sid, parsed.value)) {
        .delivered => try respondJson(d.gpa, req, .ok, protocol.OkResponse{}),
        .not_found => try respondError(d.gpa, req, .not_found, "pending client tool call not found"),
        .already_resolved => try respondError(d.gpa, req, .conflict, "client tool call already resolved"),
        .out_of_memory => return error.OutOfMemory,
    }
}

fn handleTurn(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(d.gpa, req)) orelse {
        try respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.TurnRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    // Verify the session exists before committing to a 200 SSE response.
    var check_refs = d.engine.store.loadRefs(sid) catch |err| {
        try respondStoreError(d.gpa, req, err);
        return;
    };
    check_refs.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &sse_headers,
        },
    });
    var emitter: SseEmitter = .{ .gpa = d.gpa, .bw = &bw, .cancel_flag = &cancel_flag, .client_fd = client_fd };
    const sink: core.EventSink = .{ .ctx = &emitter, .emitFn = SseEmitter.emit };

    defer d.pending_calls.clearSession(d.gpa, d.io, sid);
    var ct_bridge: DaemonClientBridge = .{
        .daemon = d,
        .session_id = sid,
        .emitter = &emitter,
    };

    const client = d.activeLlmClient();
    const res = d.engine.runTurnWithClientBridge(
        d.gpa,
        sid,
        parsed.value,
        client,
        sink,
        &cancel_flag,
        ct_bridge.asBridge(),
    );
    if (res) |*outcome_const| {
        var outcome = outcome_const.*;
        outcome.deinit(d.gpa);
    } else |err| {
        const msg = switch (err) {
            error.Cancelled => "turn cancelled",
            error.ConnectionFailed => "cannot connect to upstream neutrino-serve",
            error.HttpError => "upstream LLM returned an HTTP error",
            error.InvalidUrl => "invalid upstream neutrino URL",
            error.SessionNotFound => "session not found",
            else => "turn execution failed",
        };
        SseEmitter.emit(&emitter, .{ .type = .@"error", .message = msg });
    }

    if (!emitter.failed) {
        bw.end() catch |err| {
            log.warn("failed ending SSE response: {t}", .{err});
        };
    }
}

/// Reads an HTTP request body up to 32 MiB, returning `null` if the limit is exceeded.
pub fn readBody(
    gpa: Allocator,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!?[]u8 {
    var transfer_buf: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&transfer_buf);
    const data = reader.allocRemaining(gpa, .limited(32 << 20)) catch |err| switch (err) {
        error.StreamTooLong => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    return data;
}

/// Serializes `payload` as JSON (using a 2 KiB stack buffer before spilling to `gpa`) and responds.
pub fn respondJson(
    gpa: Allocator,
    req: *std.http.Server.Request,
    status: std.http.Status,
    payload: anytype,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    // Format small JSON responses (`/health`, errors, task snapshots) directly on the
    // stack with zero heap allocations, spilling to `gpa` only past 2 KiB.
    var stack_buf: [2048]u8 = undefined;
    var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, gpa);
    const a = bfa.allocator();
    const body = try std.json.Stringify.valueAlloc(a, payload, .{ .emit_null_optional_fields = false });
    defer a.free(body);
    try req.respond(body, .{ .status = status, .extra_headers = &json_headers });
}

/// Responds with a structured JSON `ErrorResponse` and HTTP `status`.
pub fn respondError(
    gpa: Allocator,
    req: *std.http.Server.Request,
    status: std.http.Status,
    message: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    try respondJson(gpa, req, status, protocol.ErrorResponse{ .@"error" = message });
}

fn respondStoreError(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: store.Error,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.SessionNotFound => try respondError(gpa, req, .not_found, "session not found"),
        error.NodeNotFound => try respondError(gpa, req, .not_found, "node not found"),
        error.BranchNotFound => try respondError(gpa, req, .not_found, "branch not found"),
        error.BranchExists => try respondError(gpa, req, .conflict, "branch already exists"),
        error.InvalidBranchName => try respondError(gpa, req, .bad_request, "invalid branch name"),
        error.InvalidSessionId => try respondError(gpa, req, .bad_request, "invalid session id"),
        error.CorruptSession => try respondError(gpa, req, .internal_server_error, "corrupt session file"),
        error.IoFailed => try respondError(gpa, req, .internal_server_error, "session store I/O error"),
        error.OutOfMemory => return error.OutOfMemory,
    }
}

fn respondVramError(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: anytype,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ConnectionFailed => try respondError(gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
        else => try respondError(gpa, req, .bad_gateway, "upstream neutrino /v1/vram/budget request failed"),
    }
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    if (query.len == 0) return null;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

test "queryParam extracts keys cleanly from query strings" {
    try std.testing.expect(queryParam("", "cwd") == null);
    try std.testing.expectEqualStrings("/tmp", queryParam("cwd=/tmp&lang=fr", "cwd").?);
    try std.testing.expectEqualStrings("fr", queryParam("cwd=/tmp&lang=fr", "lang").?);
    try std.testing.expect(queryParam("cwd=/tmp&flag_only", "flag_only") == null);
    try std.testing.expect(queryParam("a=1&b=2", "c") == null);
}

test "routes dispatch handles /health, /tools, /tasks, /sessions 404/400 & unknown routes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var emb = try daemon_mod.Embedded.start(gpa, io, tmp_path, null, "http://127.0.0.1:1", null);
    defer emb.deinit();

    const ua = try std.Io.net.UnixAddress.init(emb.sock_path);
    const send_raw = struct {
        fn call(alloc: Allocator, io_: std.Io, a: std.Io.net.UnixAddress, raw_req: []const u8) ![]u8 {
            const s = try a.connect(io_);
            defer s.close(io_);
            var wbuf: [1024]u8 = undefined;
            var sw = s.writer(io_, &wbuf);
            try sw.interface.writeAll(raw_req);
            try sw.interface.flush();
            var rbuf: [4096]u8 = undefined;
            var sr = s.reader(io_, &rbuf);
            return try sr.interface.allocRemaining(alloc, .limited(1 << 20));
        }
    }.call;

    // GET /health -> 200 OK JSON
    const r_health = try send_raw(gpa, io, ua, "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_health);
    try std.testing.expect(std.mem.find(u8, r_health, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_health, "\"status\":\"ok\"") != null);

    // GET /tools?cwd=%2Ftmp -> 200 OK JSON with builtin tools
    const r_tools = try send_raw(gpa, io, ua, "GET /tools?cwd=%2Ftmp HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_tools);
    try std.testing.expect(std.mem.find(u8, r_tools, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_tools, "\"bash\"") != null);

    // GET /tasks -> 200 OK empty task list
    const r_tasks = try send_raw(gpa, io, ua, "GET /tasks HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_tasks);
    try std.testing.expect(std.mem.find(u8, r_tasks, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_tasks, "\"tasks\":[]") != null);

    // POST /tasks/t-999/cancel -> 404 Not Found
    const r_tcancel = try send_raw(gpa, io, ua, "POST /tasks/t-999/cancel HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_tcancel);
    try std.testing.expect(std.mem.find(u8, r_tcancel, "404") != null);

    // GET /sessions/s-missing -> 404 Not Found
    const r_missing = try send_raw(gpa, io, ua, "GET /sessions/s-missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_missing);
    try std.testing.expect(std.mem.find(u8, r_missing, "404") != null);

    // POST /sessions with malformed JSON -> 400 Bad Request
    const r_bad = try send_raw(gpa, io, ua, "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nConnection: close\r\n\r\n{bad!");
    defer gpa.free(r_bad);
    try std.testing.expect(std.mem.find(u8, r_bad, "400") != null);

    // Unknown route -> 404 Not Found
    const r_unk = try send_raw(gpa, io, ua, "GET /nope HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_unk);
    try std.testing.expect(std.mem.find(u8, r_unk, "404") != null);
}
