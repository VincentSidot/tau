//! Session CRUD, branching, rollback, distillation, compaction, cancellation,
//! heard-boundary, and SSE event handlers for `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const store_mod = @import("store");
const tools = @import("tools");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const turn_routes = @import("turn_routes.zig");
const folder_routes = @import("folder_routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Handles `GET /sessions` with optional `project`, `archived`, `pinned`, `limit`, `before` filters (`#49`).
pub fn handleListSessions(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var proj_owned: ?[]u8 = null;
    defer if (proj_owned) |p| d.gpa.free(p);
    var filter: store_mod.meta.ListFilter = .{};
    if (routes.queryParam(query, "project")) |raw_p| {
        if (raw_p.len > 0) {
            proj_owned = try protocol.urlDecode(d.gpa, raw_p);
            filter.project = proj_owned;
        }
    }
    if (routes.queryParam(query, "archived")) |v| {
        if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) filter.archived = true else if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0")) filter.archived = false;
    }
    if (routes.queryParam(query, "pinned")) |v| {
        if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) filter.pinned = true else if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0")) filter.pinned = false;
    }
    if (routes.queryParam(query, "limit")) |v| {
        filter.limit = std.fmt.parseInt(usize, v, 10) catch null;
    }
    if (routes.queryParam(query, "before")) |v| {
        filter.before = std.fmt.parseInt(i64, v, 10) catch null;
    }

    const want_timeline = if (routes.queryParam(query, "timeline")) |v|
        std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true")
    else
        false;

    d.mu.lockUncancelable(d.io);
    var list = d.engine.store.listSessionsFiltered(filter) catch |err| {
        d.mu.unlock(d.io);
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    d.mu.unlock(d.io);
    defer list.deinit();

    var tl_arena = std.heap.ArenaAllocator.init(d.gpa);
    defer tl_arena.deinit();
    if (want_timeline) {
        for (list.items) |*s| {
            var branch = d.engine.store.linearizeHead(s.id) catch continue;
            defer branch.deinit();
            s.timeline = try core.step_kind.buildSessionTimeline(tl_arena.allocator(), branch.nodes);
        }
    }

    const payload: protocol.SessionsListResponse = .{ .sessions = list.items };
    try routes.respondJson(d.gpa, req, .ok, payload);
}

/// Handles `POST /sessions`.
pub fn handleCreateSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var parsed = daemon_mod.client_tools.parseCreateSessionPayload(d.gpa, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        },
    };
    defer parsed.deinit();

    var owned_mode: ?core.modes_mod.OwnedMode = null;
    defer if (owned_mode) |*om| om.deinit();
    if (parsed.mode) |mid| {
        owned_mode = core.modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, mid) catch |err| {
            const msg = if (err == error.NotFound) "mode not found" else "invalid mode";
            try routes.respondError(d.gpa, req, if (err == error.NotFound) .not_found else .bad_request, msg);
            return;
        };
    }

    const mode_cwd: ?[]const u8 = if (owned_mode) |om| om.mode.cwd else null;
    const resolved_cwd = folder_routes.resolveSessionCreateCwd(d, d.gpa, parsed.cwd, mode_cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try routes.respondError(d.gpa, req, .bad_request, folder_routes.dirErrorMessage(err));
            return;
        },
    };
    defer d.gpa.free(resolved_cwd);

    if (try d.engine.validateClientTools(d.gpa, resolved_cwd, parsed.client_tools)) |reason| {
        defer d.gpa.free(reason);
        try routes.respondError(d.gpa, req, .bad_request, reason);
        return;
    }

    var model_buf: [128]u8 = undefined;
    const mode_model: ?[]const u8 = if (owned_mode) |om| om.mode.model else null;
    const explicit_model: ?[]const u8 = if (parsed.model) |pm|
        (if (pm.len > 0) pm else mode_model)
    else
        mode_model;
    const model = d.resolveModelSlice(explicit_model, &model_buf);
    const resolved_persona: ?[]const u8 = if (parsed.persona) |p|
        protocol.prompts.get(p) orelse p
    else
        null;
    const mode_sys: ?[]const u8 = if (owned_mode) |om| (if (om.mode.system_prompt.len > 0) om.mode.system_prompt else null) else null;
    const base_system = parsed.system orelse resolved_persona orelse mode_sys orelse protocol.default_system_prompt;
    const eff_skills: []const []const u8 = if (parsed.skills.len > 0)
        parsed.skills
    else if (owned_mode) |om|
        om.mode.skills
    else
        &.{};
    const composed_system = try tools.skills.composeSystemWithSkills(
        d.gpa,
        d.io,
        d.config.global_config_dir,
        resolved_cwd,
        base_system,
        eff_skills,
    );
    defer if (composed_system) |cs| d.gpa.free(cs);
    const system_prompt = composed_system orelse base_system;

    const mode_opt: ?protocol.vault.SessionMode = if (parsed.private)
        .private
    else if (parsed.plain)
        .plain
    else
        null;

    d.mu.lockUncancelable(d.io);
    const sid = d.engine.store.createSessionWithMode(resolved_cwd, model, system_prompt, parsed.client_tools, mode_opt) catch |err| {
        d.mu.unlock(d.io);
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(sid);
    d.mu.unlock(d.io);

    // Profile precedence (`#73.3`, `#73.4`):
    // 1. Explicit `profile` in `POST /sessions` (`"x"` or explicit `null` for none on purpose).
    // 2. Mode's `profile` (if mode names one).
    // 3. Model's default profile (`_default.zon`).
    var owned_default_profile: ?[]u8 = null;
    defer if (owned_default_profile) |dp| d.gpa.free(dp);
    const eff_profile: ?[]const u8 = if (parsed.profile_specified)
        parsed.profile
    else if (owned_mode != null and owned_mode.?.mode.profile != null)
        owned_mode.?.mode.profile
    else blk: {
        owned_default_profile = try core.modes_mod.getDefaultProfile(d.gpa, d.io, d.config.global_config_dir, model);
        break :blk owned_default_profile;
    };
    const def_proj: ?[]const u8 = if (owned_mode) |om| om.mode.default_project else null;
    if (parsed.mode != null or eff_profile != null or def_proj != null) {
        d.engine.store.patchMetadata(sid, .{
            .mode = if (parsed.mode) |m| .{ .set = m } else .keep,
            .profile = if (eff_profile) |pr| .{ .set = pr } else .keep,
            .project = if (def_proj) |dp| .{ .set = dp } else .keep,
            .project_source = if (def_proj != null) .{ .set = "mode" } else .keep,
        }) catch |err| {
            log.debug("initial session mode/profile patch skipped: {t}", .{err});
        };
    }

    var refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();

    var sum_arena = std.heap.ArenaAllocator.init(d.gpa);
    defer sum_arena.deinit();
    const summary = try store_mod.meta.summaryFromRefs(
        sum_arena.allocator(),
        sid,
        refs.refs,
        d.engine.store.isSessionEncrypted(sid),
    );
    d.notify.emitSession("session_created", sid, refs.refs.title);
    try routes.respondJson(d.gpa, req, .created, summary);
}

/// Handles `GET /skills?cwd=...`.
pub fn handleListSkills(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const raw_cwd = routes.queryParam(query, "cwd") orelse "";
    const cwd = try protocol.urlDecode(d.gpa, raw_cwd);
    defer d.gpa.free(cwd);

    var listed = try tools.skills.discoverSkills(d.gpa, d.io, d.config.global_config_dir, if (cwd.len > 0) cwd else null);
    defer listed.deinit();
    const summaries = try tools.skills.toSummaries(listed.arena.allocator(), listed.items);
    try routes.respondJson(d.gpa, req, .ok, protocol.SkillsListResponse{ .skills = summaries });
}

/// Handles `GET /skills/:name?cwd=...`.
pub fn handleGetSkill(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    name: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const raw_cwd = routes.queryParam(query, "cwd") orelse "";
    const cwd = try protocol.urlDecode(d.gpa, raw_cwd);
    defer d.gpa.free(cwd);

    var found_opt = try tools.skills.findSkill(d.gpa, d.io, d.config.global_config_dir, if (cwd.len > 0) cwd else null, name);
    if (found_opt) |*found| {
        defer found.deinit();
        try routes.respondJson(d.gpa, req, .ok, protocol.SkillDetailResponse{
            .name = found.skill.name,
            .description = found.skill.description,
            .scope = found.skill.scope,
            .path = found.skill.path,
            .body = found.skill.body,
        });
        return;
    }
    try routes.respondError(d.gpa, req, .not_found, "skill not found");
}

/// Handles `POST /sessions/:id/skills` (append-only mid-session skill activation, zero KV invalidation).
pub fn handleInjectSessionSkill(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 16 * 1024)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.InjectSkillRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    var refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();

    const found_opt = try tools.skills.findSkill(d.gpa, d.io, d.config.global_config_dir, refs.refs.cwd, parsed.value.name);
    if (found_opt == null) {
        try routes.respondError(d.gpa, req, .not_found, "skill not found");
        return;
    }
    var found = found_opt.?;
    defer found.deinit();

    const content = try d.gpa.print(
        "[ACTIVATED SKILL: {s}]\nFollow these skill instructions for subsequent steps in this session:\n\n{s}",
        .{ found.skill.name, found.skill.body },
    );
    defer d.gpa.free(content);

    const nid = d.engine.store.appendNode(sid, .{
        .id = "",
        .kind = .user,
        .content = content,
    }) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(nid);

    try routes.respondJson(d.gpa, req, .ok, protocol.InjectSkillResponse{
        .node_id = nid,
        .name = found.skill.name,
    });
}

/// Handles `GET /sessions/:id` (pass `?summary=1` to omit conversation nodes).
pub fn handleGetSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const summary_only = if (routes.queryParam(query, "summary")) |v|
        std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true")
    else
        false;
    d.mu.lockUncancelable(d.io);
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        d.mu.unlock(d.io);
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    var nodes_opt: ?store_mod.OwnedNodes = null;
    if (!summary_only) {
        nodes_opt = d.engine.store.loadAllNodes(sid) catch |err| {
            d.mu.unlock(d.io);
            refs.deinit();
            try routes.respondStoreError(d.gpa, req, err);
            return;
        };
    }
    d.mu.unlock(d.io);
    defer refs.deinit();
    defer if (nodes_opt) |*n| n.deinit();

    var sum_arena = std.heap.ArenaAllocator.init(d.gpa);
    defer sum_arena.deinit();
    const payload: protocol.SessionDetailResponse = .{
        .summary = try store_mod.meta.summaryFromRefs(
            sum_arena.allocator(),
            sid,
            refs.refs,
            d.engine.store.isSessionEncrypted(sid),
        ),
        .branches = refs.refs.branches,
        .nodes = if (nodes_opt) |n| n.nodes else &.{},
    };
    try routes.respondJson(d.gpa, req, .ok, payload);
}

/// Handles `DELETE /sessions/:id`.
/// Cancels any active drawing/turn on `sid` before deleting so late writes fail with 404 (`#67`),
/// and forgets Neutrino cache + exclusive media for private sessions (`#91`).
pub fn handleDeleteSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    deleteSessionInternal(d, sid) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        else => |serr| {
            try routes.respondStoreError(d.gpa, req, serr);
            return;
        },
    };
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

/// Deletes `sid` completely (stopping any active turn/drawing, clearing RAM state & runs,
/// evicting Neutrino cache, and best-effort `DELETE /v1/media/:sha256` for exclusive media, `#91`).
pub fn deleteSessionInternal(
    d: *daemon_mod.Daemon,
    sid: []const u8,
) (store_mod.Error || error{SessionBusy})!void {
    d.cancelSession(sid);
    if (d.isSessionBusy(sid)) {
        const start_ns = std.Io.Clock.awake.now(d.io).nanoseconds;
        while (d.isSessionBusy(sid)) {
            if (std.Io.Clock.awake.now(d.io).nanoseconds - start_ns >= 1_500 * std.time.ns_per_ms) break;
            d.mu.lockUncancelable(d.io);
            d.turn_cond.waitTimeout(d.io, &d.mu, .{
                .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            d.mu.unlock(d.io);
        }
        if (d.isSessionBusy(sid)) return error.SessionBusy;
    }
    var refs = try d.engine.store.loadRefs(sid);
    defer refs.deinit();
    const old_ns = d.gpa.dupe(u8, refs.refs.neutrino_ns) catch return error.OutOfMemory;
    defer d.gpa.free(old_ns);

    const exclusive_shas = store_mod.media.collectExclusiveMediaSha256sAlloc(&d.engine.store, d.gpa, sid) catch &.{};
    defer {
        for (exclusive_shas) |h| d.gpa.free(h);
        if (exclusive_shas.len > 0) d.gpa.free(exclusive_shas);
    }

    try d.engine.store.deleteSession(sid);
    d.runs.removeSession(sid);
    d.engine.workspaces.remove(sid);
    d.engine.perms.remove(sid);
    d.engine.loops.removeSession(sid);
    d.engine.crons.deleteSession(sid);
    d.engine.ctx_tracker.remove(sid);
    _ = d.activeLlmClient().evictNamespace(d.gpa, old_ns);
    for (exclusive_shas) |sha| {
        if (!d.activeLlmClient().deleteMedia(d.gpa, sha)) {
            _ = d.http_llm.client().deleteMedia(d.gpa, sha);
        }
    }
    d.notify.emitSession("session_deleted", sid, null);
}

/// Handles `POST /sessions/:id/rollback`.
pub fn handleRollback(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (d.isSessionBusy(sid)) {
        try routes.respondError(d.gpa, req, .conflict, "session is busy");
        return;
    }
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.RollbackRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    d.engine.store.rollback(sid, parsed.value.node_id) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };

    try routes.respondJson(d.gpa, req, .ok, protocol.RollbackResponse{
        .id = sid,
        .head = parsed.value.node_id,
    });
}

/// Handles `POST /sessions/:id/steer` (queues a live user steering message into `/void/agents/main/inbox`).
pub fn handleSteer(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.SteerRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    const raw_msg = parsed.value.content orelse parsed.value.message orelse "";
    if (parsed.value.dictated) |ds| {
        if (protocol.dictated.validateSpans(raw_msg, ds)) |bad_msg| {
            try routes.respondError(d.gpa, req, .bad_request, bad_msg);
            return;
        }
    }
    const trimmed = std.mem.trim(u8, raw_msg, " \t\r\n");
    if (trimmed.len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "message must not be empty");
        return;
    }

    var shifted_dict: ?[]protocol.DictatedSpan = null;
    defer if (shifted_dict) |sd| d.gpa.free(sd);
    if (parsed.value.dictated) |ds| {
        if (ds.len > 0) {
            shifted_dict = try protocol.dictated.shiftSpansForTrim(d.gpa, raw_msg, trimmed, ds);
        }
    }

    // Ignore late-arriving steer requests once no turn is active so they never leak into the next turn.
    if (!d.isSessionBusy(sid)) {
        try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
        return;
    }

    const vfs = try d.engine.workspaces.getOrCreate(sid);
    vfs.pushAgentInboxFull("main", "user", trimmed, parsed.value.note, shifted_dict) catch |err| {
        log.warn("steer inbox write failed for {s}: {t}", .{ sid, err });
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to queue steer message");
        return;
    };
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

/// Handles `POST /sessions/:id/cancel` (with optional barge-in `heard_bytes` payload).
pub fn handleCancel(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    d.cancelSession(sid);
    if (d.engine.workspaces.getExisting(sid)) |vfs| {
        const dropped = vfs.drainAgentInbox(d.gpa, "main") catch null;
        if (dropped) |buf| d.gpa.free(buf);
    }
    // Optional body with `{ "heard_bytes": N, "node_id"?: "..." }` records voice barge-in boundary in one RTT.
    if (try routes.readBody(d.gpa, req)) |body| {
        defer d.gpa.free(body);
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 2 and std.mem.find(u8, trimmed, "heard_bytes") != null) {
            if (std.json.parseFromSlice(protocol.HeardRequest, d.gpa, trimmed, .{ .ignore_unknown_fields = true })) |parsed| {
                defer parsed.deinit();
                var rec = d.engine.store.recordHeard(sid, parsed.value.branch, parsed.value.node_id, parsed.value.heard_bytes) catch |err| {
                    log.warn("cancel heard_bytes ignored for {s}: {t}", .{ sid, err });
                    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
                    return;
                };
                defer rec.deinit(d.gpa);
            } else |err| {
                log.warn("cancel body ignored for {s}: {t}", .{ sid, err });
            }
        }
    }
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

/// Handles `PATCH /sessions/:id/heard`.
pub fn handleHeard(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.HeardRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    var rec = d.engine.store.recordHeard(sid, parsed.value.branch, parsed.value.node_id, parsed.value.heard_bytes) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer rec.deinit(d.gpa);

    try routes.respondJson(d.gpa, req, .ok, protocol.HeardResponse{
        .id = sid,
        .node_id = rec.node_id,
        .heard_bytes = rec.heard_bytes,
        .content_bytes = rec.content_bytes,
        .truncated = rec.truncated,
    });
}

/// Handles `GET /sessions/:id/events` (SSE stream of async task progress/completion events).
pub fn handleSessionEvents(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var check_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    check_refs.deinit();

    const sid_guard = try d.gpa.dupe(u8, sid);
    defer d.gpa.free(sid_guard);
    d.enterSessionEventStream(sid_guard);
    defer d.leaveSessionEventStream(sid_guard);

    var cursor: u64 = 0;
    if (routes.queryParam(query, "after")) |raw_after| {
        cursor = std.fmt.parseInt(u64, raw_after, 10) catch 0;
    }
    const wait_ms: u64 = if (routes.queryParam(query, "wait_ms")) |raw_w|
        @min(std.fmt.parseInt(u64, raw_w, 10) catch 5000, 60_000)
    else
        5000;

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &routes.sse_headers,
        },
    });
    var dummy_cancel = std.atomic.Value(bool).init(false);
    var emitter: turn_routes.SseEmitter = .{ .gpa = d.gpa, .io = d.io, .bw = &bw, .cancel_flag = &dummy_cancel };

    // `#100`: Mid-turn joiners on `GET /sessions/:id/events` receive the current
    // live progress snapshot (active run + running sub-agents) FIRST, never replayed one by one.
    var emitted_initial_progress = false;
    if (d.runs.activeForSession(sid)) |run| {
        defer run.release();
        if (try run.snapshotCurrentProgressAlloc(d.gpa)) |pjson| {
            defer d.gpa.free(pjson);
            if (writeRawSseData(&bw, pjson)) emitted_initial_progress = true;
        }
    }
    const task_progs = try d.engine.tasks.snapshotRunningProgressAlloc(d.gpa, sid);
    defer {
        for (task_progs) |tp| d.gpa.free(tp);
        d.gpa.free(task_progs);
    }
    for (task_progs) |tp| {
        if (writeRawSseData(&bw, tp)) emitted_initial_progress = true;
    }

    const deadline_ns = std.Io.Clock.awake.now(d.io).nanoseconds + @as(i96, @intCast(wait_ms)) * std.time.ns_per_ms;
    while (!emitter.failed and !d.stop_flag.load(.acquire)) {
        var batch = try d.engine.tasks.collectEvents(sid, cursor);
        defer batch.deinit();
        cursor = batch.last_seq;
        for (batch.events) |ev| {
            turn_routes.SseEmitter.emit(&emitter, ev);
        }
        const now_ns = std.Io.Clock.awake.now(d.io).nanoseconds;
        if (batch.events.len > 0 or emitted_initial_progress or now_ns >= deadline_ns) break;
        const rem_ms: i64 = @intCast(@min(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 250));
        d.notify.mu.lockUncancelable(d.io);
        d.notify.cond.waitTimeout(d.io, &d.notify.mu, .{
            .duration = .{ .raw = .fromMilliseconds(@max(rem_ms, 1)), .clock = .awake },
        }) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
        d.notify.mu.unlock(d.io);
    }

    if (!emitter.failed) {
        bw.end() catch |err| {
            log.warn("failed ending events SSE response: {t}", .{err});
        };
    }
}

fn writeRawSseData(bw: *std.http.BodyWriter, json: []const u8) bool {
    bw.writer.writeAll("data: ") catch return false;
    bw.writer.writeAll(json) catch return false;
    bw.writer.writeAll("\n\n") catch return false;
    bw.writer.flush() catch return false;
    bw.flush() catch return false;
    return true;
}

/// Handles `POST /sessions/:id/fork`.
pub fn handleFork(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var name_opt: ?[]const u8 = null;
    var parsed_opt: ?std.json.Parsed(protocol.ForkRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.ForkRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        parsed_opt = p;
        name_opt = p.value.name;
    }

    d.mu.lockUncancelable(d.io);
    const bname = d.engine.store.forkBranch(sid, name_opt) catch |err| {
        d.mu.unlock(d.io);
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(bname);
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        d.mu.unlock(d.io);
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    d.mu.unlock(d.io);
    defer refs.deinit();

    try routes.respondJson(d.gpa, req, .ok, protocol.ForkResponse{
        .id = sid,
        .branch = bname,
        .head = refs.refs.head,
    });
}

/// Handles `POST /sessions/:id/distill`.
pub fn handleDistill(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.DistillRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var outcome = d.engine.runDistill(d.gpa, sid, parsed.value, d.activeLlmClient(), &cancel_flag) catch |err| {
        switch (err) {
            error.SessionNotFound => try routes.respondError(d.gpa, req, .not_found, "session not found"),
            error.VaultLocked => try routes.respondError(d.gpa, req, .locked, "session vault is locked"),
            error.ConnectionFailed => try routes.respondError(d.gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
            error.OutOfMemory => return error.OutOfMemory,
            else => try routes.respondError(d.gpa, req, .internal_server_error, "distill failed"),
        }
        return;
    };
    defer outcome.deinit(d.gpa);

    try routes.respondJson(d.gpa, req, .ok, protocol.DistillResponse{
        .id = sid,
        .head = outcome.head,
        .steps = outcome.steps,
        .summary = outcome.summary,
    });
}

/// Handles `POST /sessions/:id/compact`.
pub fn handleCompact(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var req_val: protocol.CompactRequest = .{};
    var parsed_opt: ?std.json.Parsed(protocol.CompactRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.CompactRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        parsed_opt = p;
        req_val = p.value;
    }

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var outcome = d.engine.runCompact(d.gpa, sid, req_val, d.activeLlmClient(), &cancel_flag) catch |err| {
        switch (err) {
            error.SessionNotFound => try routes.respondError(d.gpa, req, .not_found, "session not found"),
            error.VaultLocked => try routes.respondError(d.gpa, req, .locked, "session vault is locked"),
            error.ConnectionFailed => try routes.respondError(d.gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
            error.OutOfMemory => return error.OutOfMemory,
            else => try routes.respondError(d.gpa, req, .internal_server_error, "compact failed"),
        }
        return;
    };
    defer outcome.deinit(d.gpa);

    try routes.respondJson(d.gpa, req, .ok, protocol.CompactResponse{
        .id = sid,
        .head = outcome.head,
        .old_namespace = outcome.old_namespace,
        .new_namespace = outcome.new_namespace,
        .evicted_cache = outcome.evicted_cache,
        .summary = outcome.summary,
    });
}

/// Handles `GET /sessions/:id/void`: returns `/void/` overview, scratch/scripts/groups
/// listings, and RAM/binding/staleness telemetry for `/void` and `/usage` (`#24`).
pub fn handleGetVoid(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var owned_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer owned_refs.deinit();

    const vfs = try d.engine.workspaces.getOrCreate(sid);
    try vfs.setScriptDirs(owned_refs.refs.cwd, d.config.global_config_dir);
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(d.io, .real).toNanoseconds(), std.time.ns_per_ms));

    const summary = vfs.readAlloc("main", "/void", null, null, now_ms) catch try d.gpa.dupe(u8, "");
    defer d.gpa.free(summary);
    const scratch = vfs.readAlloc("main", "/void/self/scratch", null, null, now_ms) catch try d.gpa.dupe(u8, "");
    defer d.gpa.free(scratch);
    const scripts_ls = vfs.readAlloc("main", "/void/scripts", null, null, now_ms) catch try d.gpa.dupe(u8, "");
    defer d.gpa.free(scripts_ls);
    const groups_ls = vfs.readAlloc("main", "/void/groups", null, null, now_ms) catch try d.gpa.dupe(u8, "");
    defer d.gpa.free(groups_ls);
    const st = vfs.statsSnapshot("main", now_ms);

    try routes.respondJson(d.gpa, req, .ok, .{
        .session_id = sid,
        .summary = summary,
        .scratch = scratch,
        .scripts = scripts_ls,
        .groups = groups_ls,
        .stats = .{
            .scratch_files = st.scratch_files,
            .scratch_bytes = st.scratch_bytes,
            .value_bindings = st.value_bindings,
            .value_bytes = st.value_bytes,
            .stale_bindings = st.stale_bindings,
            .media_blobs = st.media_blobs,
            .media_bytes = st.media_bytes,
            .agent_count = st.agent_count,
            .group_count = st.group_count,
        },
    });
}

/// Handles `POST /sessions/:id/void/promote`: persists a `/void/self/scratch/` script
/// into `<session_cwd>/.tau/scripts/<name>.clj` (`#24`).
pub fn handleVoidPromote(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const PromoteReq = struct {
        scratch_path: []const u8,
        name: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(PromoteReq, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload (expected scratch_path)");
        return;
    };
    defer parsed.deinit();

    var owned_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer owned_refs.deinit();

    const vfs = try d.engine.workspaces.getOrCreate(sid);
    try vfs.setScriptDirs(owned_refs.refs.cwd, d.config.global_config_dir);

    const raw_src = parsed.value.scratch_path;
    const base_name = parsed.value.name orelse blk: {
        const slash = std.mem.findScalarLast(u8, raw_src, '/');
        break :blk if (slash) |idx| raw_src[idx + 1 ..] else raw_src;
    };
    const dest = vfs.promoteScratch("main", raw_src, base_name) catch |err| {
        const msg = switch (err) {
            error.NotFound => "scratch file not found",
            error.InvalidPath => "invalid scratch or target script name",
            else => "failed to write promoted script",
        };
        try routes.respondError(d.gpa, req, .bad_request, msg);
        return;
    };
    defer d.gpa.free(dest);

    try routes.respondJson(d.gpa, req, .ok, .{
        .ok = true,
        .path = dest,
    });
}

/// Handles `POST /sessions/:id/approve`: resolves a pending `approval_required` elevation prompt (`#26`, `#44`).
pub fn handleApprove(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.ApproveRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload (expected approval_id & decision)");
        return;
    };
    defer parsed.deinit();

    const dec = core.judge_mod.ApprovalDecision.parse(parsed.value.decision) orelse {
        try routes.respondError(d.gpa, req, .bad_request, "invalid decision (expected allow_once|allow_session|allow_project|deny)");
        return;
    };
    const found = try d.engine.approvals.resolveForSession(sid, parsed.value.approval_id, dec, parsed.value.reason);
    if (!found) {
        try routes.respondError(d.gpa, req, .not_found, "approval request not found, wrong session, or already resolved");
        return;
    }
    const active_run = d.runs.latestForSession(sid);
    defer if (active_run) |r| r.release();
    const rid_opt: ?[]const u8 = if (active_run) |r| (if (r.status == .running) r.run_id else null) else null;
    d.notify.emitApproval("approval_resolved", sid, rid_opt, parsed.value.approval_id, null, parsed.value.decision);
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

/// Handles `GET /sessions/:id/approvals`: lists pending elevation approvals for `sid` (`#44`).
pub fn handleListApprovals(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var owned_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    owned_refs.deinit();

    const snaps = try d.engine.approvals.listForSession(d.gpa, sid);
    defer {
        for (snaps) |*s| s.deinit(d.gpa);
        d.gpa.free(snaps);
    }

    const items = try d.gpa.alloc(protocol.PendingApprovalItem, snaps.len);
    defer d.gpa.free(items);
    for (snaps, 0..) |s, i| {
        items[i] = .{
            .approval_id = s.approval_id,
            .session_id = s.session_id,
            .cmd = s.cmd,
            .needs = s.needs,
            .reason = s.reason,
            .judge_verdict = s.judge_verdict,
            .age_ms = s.age_ms,
            .timeout_ms = s.timeout_ms,
            .remaining_ms = s.remaining_ms,
        };
    }
    try routes.respondJson(d.gpa, req, .ok, protocol.ApprovalsListResponse{ .approvals = items });
}
