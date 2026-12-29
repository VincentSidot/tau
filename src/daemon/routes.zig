//! HTTP/1.1 + SSE request router and shared response helpers for `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const daemon_mod = @import("root.zig");
const audio_routes = @import("audio_routes.zig");
const media_routes = @import("media_routes.zig");
const session_routes = @import("session_routes.zig");
const meta_routes = @import("meta_routes.zig");
const mode_routes = @import("mode_routes.zig");
const image_loras = @import("image_loras.zig");
const turn_routes = @import("turn_routes.zig");
const model_routes = @import("model_routes.zig");
const autonomy_routes = @import("autonomy_routes.zig");
const vault_routes = @import("vault_routes.zig");
const notify_mod = @import("notify.zig");
const grants = @import("grants.zig");
const voice_ws = @import("voice_ws.zig");
const mcp_routes = @import("mcp_routes.zig");
const folder_routes = @import("folder_routes.zig");

const Allocator = std.mem.Allocator;

/// Standard JSON response headers shared by daemon route handlers.
pub const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

/// Standard `text/event-stream` response headers shared by turn and session event streams.
pub const sse_headers = [_]std.http.Header{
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

    if (method == .GET and std.mem.eql(u8, path, "/voices")) {
        try voice_ws.handleListVoices(d, req);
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

    if (method == .GET and std.mem.eql(u8, path, "/mcp")) {
        try mcp_routes.handleListMcp(d, req, query);
        return;
    }

    if (method == .POST and std.mem.startsWith(u8, path, "/mcp/")) {
        const rest = path["/mcp/".len..];
        if (std.mem.endsWith(u8, rest, "/reload")) {
            const raw_name = rest[0 .. rest.len - "/reload".len];
            if (raw_name.len == 0 or std.mem.findScalar(u8, raw_name, '/') != null) {
                try respondError(ra, req, .bad_request, "invalid mcp server name");
                return;
            }
            const name = try protocol.urlDecode(ra, raw_name);
            try mcp_routes.handleReloadMcp(d, req, name);
            return;
        }
    }

    if (method == .GET and std.mem.eql(u8, path, "/search")) {
        if (grants.isShareGrantRequest(req, query)) {
            try respondError(ra, req, .forbidden, "share grant not permitted on /search");
            return;
        }
        const raw_q = queryParam(query, "q") orelse "";
        const q = try protocol.urlDecode(ra, raw_q);
        const proj: ?[]const u8 = if (queryParam(query, "project")) |rp|
            (if (rp.len > 0) try protocol.urlDecode(ra, rp) else null)
        else
            null;
        const kind_p: ?[]const u8 = if (queryParam(query, "kind")) |rk| (if (rk.len > 0) rk else null) else null;
        const from_ts: ?i64 = if (queryParam(query, "from")) |rf| std.fmt.parseInt(i64, rf, 10) catch null else null;
        const to_ts: ?i64 = if (queryParam(query, "to")) |rt| std.fmt.parseInt(i64, rt, 10) catch null else null;
        const lim: usize = if (queryParam(query, "limit")) |rl| std.fmt.parseInt(usize, rl, 10) catch 25 else 25;
        const cur: ?[]const u8 = if (queryParam(query, "cursor")) |rc|
            (if (rc.len > 0) try protocol.urlDecode(ra, rc) else null)
        else
            null;
        const use_rx = if (queryParam(query, "regex")) |rr|
            std.mem.eql(u8, rr, "1") or std.mem.eql(u8, rr, "true")
        else
            false;

        var fd_copy = client_fd;
        const peer_check = struct {
            fn isCancelled(ctx: *anyopaque) bool {
                const fdp: *const std.posix.fd_t = @ptrCast(@alignCast(ctx));
                return daemon_mod.client_tools.isPeerDisconnected(fdp.*);
            }
        };
        var res = @import("core").search.searchSessions(&d.engine.store, d.gpa, .{
            .q = q,
            .project = proj,
            .kind = kind_p,
            .from_ts = from_ts,
            .to_ts = to_ts,
            .limit = lim,
            .cursor = cur,
            .use_regex = use_rx,
        }, .{ .ctx = &fd_copy, .isCancelledFn = peer_check.isCancelled }) catch |err| switch (err) {
            error.InvalidQuery => {
                try respondError(ra, req, .bad_request, "missing search query parameter 'q'");
                return;
            },
            error.InvalidRegex => {
                try respondError(ra, req, .bad_request, "invalid regex query");
                return;
            },
            error.InvalidKind => {
                try respondError(ra, req, .bad_request, "invalid search kind (expected user|assistant|tool|title)");
                return;
            },
            else => |serr| {
                try respondStoreError(ra, req, serr);
                return;
            },
        };
        defer res.deinit();
        try respondJson(d.gpa, req, .ok, protocol.timeline.SearchResponse{
            .hits = res.hits,
            .next_cursor = res.next_cursor,
        });
        return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/skills")) {
        try session_routes.handleListSkills(d, req, query);
        return;
    }

    if (method == .GET and std.mem.startsWith(u8, path, "/skills/")) {
        const sname = path["/skills/".len..];
        if (sname.len > 0) {
            try session_routes.handleGetSkill(d, req, sname, query);
            return;
        }
    }

    if (std.mem.eql(u8, path, "/vram") and (method == .GET or method == .POST)) {
        try media_routes.handleVram(d, req, method);
        return;
    }
    if (method == .GET and std.mem.eql(u8, path, "/vram/status")) {
        try media_routes.handleVramArbiter(d, req, .GET, "/v1/vram/status", false, query);
        return;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vram/policy")) {
        try media_routes.handleVramArbiter(d, req, .POST, "/v1/vram/policy", true, query);
        return;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vram/workflows")) {
        try media_routes.handleVramArbiter(d, req, .POST, "/v1/vram/workflows", false, query);
        return;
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
                _ = d.activeLlmClient().cancelUpstream();
                try respondJson(d.gpa, req, .ok, protocol.OkResponse{});
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "message")) {
                const body = (try readBody(ra, req)) orelse {
                    try respondError(ra, req, .payload_too_large, "request body too large");
                    return;
                };
                const parsed = std.json.parseFromSliceLeaky(protocol.MessageTaskRequest, ra, body, .{ .ignore_unknown_fields = true }) catch {
                    try respondError(ra, req, .bad_request, "invalid message payload");
                    return;
                };
                switch (try d.engine.tasks.sendMessage(tid, parsed.message)) {
                    .delivered => try respondJson(ra, req, .ok, protocol.OkResponse{}),
                    .not_found => try respondError(ra, req, .not_found, "task not found"),
                    .not_running => try respondError(ra, req, .conflict, "task is no longer running"),
                }
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "extend")) {
                const body = (try readBody(ra, req)) orelse {
                    try respondError(ra, req, .payload_too_large, "request body too large");
                    return;
                };
                var steps: u32 = 4;
                if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
                    const parsed = std.json.parseFromSliceLeaky(protocol.timeline.ExtendTaskRequest, ra, body, .{ .ignore_unknown_fields = true }) catch {
                        try respondError(ra, req, .bad_request, "invalid extend payload");
                        return;
                    };
                    steps = parsed.steps;
                }
                switch (try d.engine.tasks.extend(&d.engine, tid, steps, d.activeLlmClient())) {
                    .extended => {
                        var owned_opt = try d.engine.tasks.get(tid);
                        if (owned_opt) |*owned| {
                            defer owned.deinit();
                            try respondJson(ra, req, .ok, owned.info);
                        } else {
                            try respondJson(ra, req, .ok, protocol.OkResponse{});
                        }
                    },
                    .not_found => try respondError(ra, req, .not_found, "task not found"),
                    .already_running => try respondError(ra, req, .conflict, "task is still running"),
                    .cannot_extend => try respondError(ra, req, .conflict, "cancelled task cannot be extended"),
                    .too_many_active => try respondError(ra, req, .too_many_requests, "maximum concurrent tasks active"),
                }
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

    if (std.mem.startsWith(u8, path, "/vault/")) {
        if (try vault_routes.dispatch(d, req, method, path)) return;
    }

    if (method == .GET and std.mem.startsWith(u8, path, "/share/")) {
        if (try grants.dispatchShare(d, req, path, query)) return;
    }

    if (std.mem.eql(u8, path, "/folders") or std.mem.eql(u8, path, "/folders/default")) {
        if (try folder_routes.dispatch(d, req, method, path, query)) return;
    }

    if (std.mem.eql(u8, path, "/modes") or std.mem.startsWith(u8, path, "/modes/")) {
        if (try mode_routes.dispatchModes(d, req, method, path)) return;
    }

    if (std.mem.startsWith(u8, path, "/profiles/")) {
        if (try mode_routes.dispatchProfiles(d, req, method, path)) return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/models")) {
        try model_routes.handleListModels(d, req);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/models/load")) {
        try model_routes.handleLoadModel(d, req);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/models/unload")) {
        try model_routes.handleUnloadModel(d, req);
        return;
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

    if (method == .POST and std.mem.eql(u8, path, "/complete")) {
        try media_routes.handleComplete(d, req);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/images/generations")) {
        try media_routes.handleImageProxy(d, req, false);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/images/edits")) {
        try media_routes.handleImageProxy(d, req, true);
        return;
    }

    if (std.mem.eql(u8, path, "/image-loras") or std.mem.startsWith(u8, path, "/image-loras/")) {
        if (try image_loras.dispatch(d, req, method, path, query)) return;
    }

    if (method == .GET and (std.mem.eql(u8, path, "/v1/images/loras") or std.mem.startsWith(u8, path, "/v1/images/loras/"))) {
        try media_routes.handleImageLorasProxy(d, req, path, query);
        return;
    }

    if (method == .POST and std.mem.eql(u8, path, "/v1/vision/score")) {
        try media_routes.handleVisionScore(d, req);
        return;
    }

    if (try autonomy_routes.dispatchGlobalCrons(d, req, method, path)) return;
    if (try notify_mod.dispatch(d, req, method, path, query, client_fd)) return;

    if (std.mem.eql(u8, path, "/sessions")) {
        if (method == .GET) {
            try session_routes.handleListSessions(d, req, query);
            return;
        }
        if (method == .POST) {
            try session_routes.handleCreateSession(d, req);
            return;
        }
    }

    if (std.mem.startsWith(u8, path, "/sessions/")) {
        const rest = path["/sessions/".len..];
        if (std.mem.findScalar(u8, rest, '/')) |slash| {
            const sid = rest[0..slash];
            const action = rest[slash + 1 ..];
            if (method == .POST and std.mem.eql(u8, action, "turns")) {
                try turn_routes.handleTurn(d, req, sid, client_fd);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "run")) {
                try turn_routes.handleGetRun(d, req, sid);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "run/events")) {
                try turn_routes.handleRunEvents(d, req, sid, query, client_fd);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "tool_result")) {
                try turn_routes.handleToolResult(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "title")) {
                try meta_routes.handleAutoTitle(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "fork")) {
                try session_routes.handleFork(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "skills")) {
                try session_routes.handleInjectSessionSkill(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "distill")) {
                try session_routes.handleDistill(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "compact")) {
                try session_routes.handleCompact(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "rollback")) {
                try session_routes.handleRollback(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "cancel")) {
                try session_routes.handleCancel(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "steer")) {
                try session_routes.handleSteer(d, req, sid);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "void")) {
                try session_routes.handleGetVoid(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "void/promote")) {
                try session_routes.handleVoidPromote(d, req, sid);
                return;
            }
            if (method == .POST and std.mem.eql(u8, action, "approve")) {
                try session_routes.handleApprove(d, req, sid);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "approvals")) {
                try session_routes.handleListApprovals(d, req, sid);
                return;
            }
            if (std.mem.eql(u8, action, "permissions") and (method == .GET or method == .POST)) {
                try meta_routes.handlePermissions(d, req, sid, method);
                return;
            }
            if (method == .PATCH and std.mem.eql(u8, action, "heard")) {
                try session_routes.handleHeard(d, req, sid);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "voice")) {
                try voice_ws.handleVoiceWs(d, req, sid, client_fd);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "events")) {
                try session_routes.handleSessionEvents(d, req, sid, query);
                return;
            }
            if (method == .GET and std.mem.startsWith(u8, action, "media/")) {
                try media_routes.handleSessionMedia(d, req, sid, action["media/".len..]);
                return;
            }
            if (method == .GET and std.mem.eql(u8, action, "plan")) {
                try media_routes.handleArtifacts(d, req, .GET, sid, "artifacts/plan.json", query);
                return;
            }
            if (std.mem.eql(u8, action, "artifacts") or std.mem.startsWith(u8, action, "artifacts/")) {
                try media_routes.handleArtifacts(d, req, method, sid, action, query);
                return;
            }
            if (std.mem.eql(u8, action, "loop")) {
                try autonomy_routes.handleLoop(d, req, method, sid, client_fd);
                return;
            }
            if (std.mem.eql(u8, action, "crons") or std.mem.startsWith(u8, action, "crons/")) {
                try autonomy_routes.handleCrons(d, req, method, sid, action);
                return;
            }
        } else if (rest.len > 0) {
            if (method == .GET) {
                try session_routes.handleGetSession(d, req, rest);
                return;
            }
            if (method == .PATCH) {
                try meta_routes.handlePatchSession(d, req, rest);
                return;
            }
            if (method == .DELETE) {
                try session_routes.handleDeleteSession(d, req, rest);
                return;
            }
        }
    }

    try respondError(d.gpa, req, .not_found, "not found");
}

/// Reads an HTTP request body up to 32 MiB, returning `null` if the limit is exceeded.
pub fn readBody(
    gpa: Allocator,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!?[]u8 {
    return readBodyLimited(gpa, req, 32 << 20);
}

/// Reads an HTTP request body up to `max_bytes`, returning `null` if the limit is exceeded.
pub fn readBodyLimited(
    gpa: Allocator,
    req: *std.http.Server.Request,
    max_bytes: usize,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!?[]u8 {
    var transfer_buf: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&transfer_buf);
    const data = reader.allocRemaining(gpa, .limited(max_bytes)) catch |err| switch (err) {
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

/// Maps a `store.Error` into an HTTP JSON error response.
pub fn respondStoreError(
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
        error.VaultLocked => try respondError(gpa, req, .locked, "session vault is locked"),
        error.VaultNotInitialized => try respondError(gpa, req, .bad_request, "session vault is not initialized"),
        error.VaultAlreadyInitialized => try respondError(gpa, req, .conflict, "session vault is already initialized"),
        error.InvalidPassphrase => try respondError(gpa, req, .unauthorized, "invalid vault passphrase or key"),
        error.SlotNotFound => try respondError(gpa, req, .not_found, "vault key slot not found"),
        error.LastSlotCannotDelete => try respondError(gpa, req, .conflict, "cannot delete the last vault key slot"),
        error.ArtifactQuotaExceeded => try respondError(gpa, req, .payload_too_large, "private session artifact RAM limit exceeded"),
        error.OutOfMemory => return error.OutOfMemory,
    }
}

/// Extracts the value for `key` from a `&`-delimited URL query string.
pub fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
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
