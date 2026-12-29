//! Session metadata PATCH (`PATCH /sessions/:id`) and stateless low-priority
//! auto-title (`POST /sessions/:id/title`) handlers (`#49`, `#52`).

const std = @import("std");
const protocol = @import("protocol");
const store_mod = @import("store");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const folder_routes = @import("folder_routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Handles `PATCH /sessions/:id`: updates `{title, project, pinned, archived, kind, mode, profile}` (`#49`, `#52`).
pub fn handlePatchSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var patch = store_mod.meta.parsePatchJson(a, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => {
            try routes.respondError(d.gpa, req, .bad_request, "invalid UTF-8 in metadata field");
            return;
        },
        error.FieldTooLong => {
            try routes.respondError(d.gpa, req, .bad_request, "metadata field exceeds length limit");
            return;
        },
        error.InvalidJson, error.InvalidType => {
            try routes.respondError(d.gpa, req, .bad_request, "invalid PATCH /sessions/:id JSON payload");
            return;
        },
    };

    var cwd_changed = false;
    switch (patch.cwd) {
        .set => |raw_cwd| {
            if (d.isSessionBusy(sid)) {
                try routes.respondError(d.gpa, req, .conflict, "cannot change working folder while a turn is running");
                return;
            }
            const canon = folder_routes.resolveAndValidateDir(d, a, raw_cwd) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try routes.respondError(d.gpa, req, .bad_request, folder_routes.dirErrorMessage(err));
                    return;
                },
            };
            var cur_refs = d.engine.store.loadRefs(sid) catch |err| {
                try routes.respondStoreError(d.gpa, req, err);
                return;
            };
            defer cur_refs.deinit();
            patch.cwd = .{ .set = canon };
            if (!std.mem.eql(u8, cur_refs.refs.cwd, canon)) {
                patch.cwd_notice_pending = .{ .set = true };
                cwd_changed = true;
            }
        },
        .keep, .clear => {},
    }

    d.engine.store.patchMetadata(sid, patch) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    if (cwd_changed) d.engine.perms.resetSession(sid);
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();
    var summary = try store_mod.meta.summaryFromRefs(a, sid, refs.refs, d.engine.store.isSessionEncrypted(sid));
    if (patch.mode != .keep) {
        summary.mode_note = "position-0 system prompt is immutable; mode change updates tools, skills, and profile only";
    }
    d.notify.emitSession("session_updated", sid, refs.refs.title);
    try routes.respondJson(d.gpa, req, .ok, summary);
}

/// Handles `POST /sessions/:id/title`: generates or refreshes a stateless auto-title (`#49`).
pub fn handleAutoTitle(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var force = false;
    if (body.len > 0) {
        const Opts = struct { force: bool = false };
        if (std.json.parseFromSlice(Opts, d.gpa, body, .{ .ignore_unknown_fields = true })) |p| {
            defer p.deinit();
            force = p.value.force;
        } else |err| {
            log.debug("auto-title optional body parse ignored: {t}", .{err});
        }
    }

    const updated = generateAndSaveAutoTitle(d, sid, force);

    var refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const summary = try store_mod.meta.summaryFromRefs(arena.allocator(), sid, refs.refs, d.engine.store.isSessionEncrypted(sid));
    if (!updated) d.notify.emitSession("session_updated", sid, refs.refs.title);
    try routes.respondJson(d.gpa, req, .ok, summary);
}

/// Stateless low-priority auto-title generator (never touches session KV prefix, `#49`).
pub fn generateAndSaveAutoTitle(d: *daemon_mod.Daemon, sid: []const u8, force: bool) bool {
    var refs = d.engine.store.loadRefs(sid) catch return false;
    defer refs.deinit();
    if (!force) {
        if (refs.refs.title_source) |ts| if (std.mem.eql(u8, ts, "manual")) return false;
        if (refs.refs.title != null) return false;
    }

    var all = d.engine.store.loadAllNodes(sid) catch return false;
    defer all.deinit();

    var user_msg: []const u8 = "";
    var asst_msg: []const u8 = "";
    for (all.nodes) |n| {
        if (n.kind == .user and user_msg.len == 0) user_msg = n.content orelse "";
        if (n.kind == .assistant and asst_msg.len == 0) asst_msg = n.content orelse "";
        if (user_msg.len > 0 and asst_msg.len > 0) break;
    }
    if (user_msg.len == 0) return false;

    const u_clip = protocol.truncateUtf8(user_msg, 300);
    const a_clip = protocol.truncateUtf8(asst_msg, 300);
    const prompt = d.gpa.print("User: {s}\nAssistant: {s}\n\nWrite a concise 3-6 word session title in the same language. Reply with the title ONLY.", .{ u_clip, a_clip }) catch return false;
    defer d.gpa.free(prompt);

    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "Generate a concise 3-6 word title. Output plain title text only, no quotes." },
        .{ .id = "n2", .parent = "n1", .kind = .user, .content = prompt },
    };
    const model = refs.refs.model;
    var dummy_cancel = std.atomic.Value(bool).init(false);
    var res = d.activeLlmClient().completeStream(d.gpa, .{
        .model = model,
        .nodes = &nodes,
        .max_tokens = 24,
        .reasoning_effort = "off",
        .cache_namespace = null,
        .no_disk_cache = true,
    }, null, &dummy_cancel) catch return false;
    defer res.deinit(d.gpa);

    const cleaned = (store_mod.meta.sanitizeAutoTitle(d.gpa, res.content) catch return false) orelse return false;
    defer d.gpa.free(cleaned);
    const saved = d.engine.store.setAutoTitleIfNotManual(sid, cleaned, force) catch false;
    if (saved) d.notify.emitSession("session_updated", sid, cleaned);
    return saved;
}

/// Handles `GET /sessions/:id/permissions` and `POST /sessions/:id/permissions` (`#26`):
/// inspects or updates AFK mode, guard policy (`ask|auto|strict`), or revokes a RAM session grant.
pub fn handlePermissions(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    method: std.http.Method,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    var owned_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer owned_refs.deinit();

    if (method == .POST) {
        const body = (try routes.readBody(d.gpa, req)) orelse {
            try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
            return;
        };
        defer d.gpa.free(body);
        const parsed = std.json.parseFromSlice(protocol.PermissionsUpdateRequest, d.gpa, body, .{ .ignore_unknown_fields = true }) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        defer parsed.deinit();
        var guard_opt: ?@import("tools").permissions.GuardMode = null;
        if (parsed.value.guard) |gs| {
            guard_opt = @import("tools").permissions.GuardMode.parse(gs) orelse {
                try routes.respondError(d.gpa, req, .bad_request, "invalid guard mode (expected ask|auto|strict|disabled)");
                return;
            };
        }
        try d.engine.perms.updateSettings(
            sid,
            owned_refs.refs.cwd,
            parsed.value.afk,
            guard_opt,
            parsed.value.revoke,
            parsed.value.grant,
            parsed.value.grant_project,
        );
    }

    // Apply the session's active profile guard (if any) before reading effective status (`#57.2`).
    var owned_profile: ?core.modes_mod.OwnedProfile = if (owned_refs.refs.profile) |pid|
        core.modes_mod.getProfile(d.gpa, d.io, d.config.global_config_dir, owned_refs.refs.model, pid) catch null
    else
        null;
    defer if (owned_profile) |*op| op.deinit();
    try d.engine.perms.setProfileGuard(
        sid,
        owned_refs.refs.cwd,
        if (owned_profile) |op| op.profile.guard else null,
    );

    try core.judge_mod.syncVoidPermissions(&d.engine, d.gpa, sid, owned_refs.refs.cwd);
    const flags = try d.engine.perms.statusFlags(sid, owned_refs.refs.cwd);
    const text = try d.engine.perms.formatPermissionsAlloc(d.gpa, sid, owned_refs.refs.cwd);
    defer d.gpa.free(text);

    const PermsResp = struct {
        session_id: []const u8,
        profile: []const u8,
        guard: []const u8,
        guard_source: []const u8,
        guard_ignored: ?[]const u8 = null,
        afk: bool,
        text: []const u8,
    };
    try routes.respondJson(d.gpa, req, .ok, PermsResp{
        .session_id = sid,
        .profile = flags.profile.name(),
        .guard = flags.guard.label(),
        .guard_source = flags.guard_source.label(),
        .guard_ignored = if (flags.guard_ignored) |ig| ig.label() else null,
        .afk = flags.afk,
        .text = text,
    });
}
