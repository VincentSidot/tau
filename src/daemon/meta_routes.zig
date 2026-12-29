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

    switch (patch.mode) {
        .set => |mid| {
            var om = core.modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, mid) catch |err| {
                const msg = if (err == error.NotFound) "mode not found" else "invalid mode";
                try routes.respondError(d.gpa, req, .bad_request, msg);
                return;
            };
            om.deinit();
        },
        .keep, .clear => {},
    }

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

const TitleExchange = struct {
    user: []const u8,
    assistant: []const u8 = "",
};

fn isAsyncTaskNode(n: protocol.SessionNode) bool {
    if (n.source) |src| {
        if (std.mem.eql(u8, src, "task")) return true;
    }
    return false;
}

fn collectHumanExchanges(a: Allocator, nodes: []const protocol.SessionNode) Allocator.Error![]TitleExchange {
    var list: std.ArrayList(TitleExchange) = .empty;
    errdefer list.deinit(a);
    var in_task_turn = false;
    for (nodes) |n| {
        if (n.kind == .user) {
            if (isAsyncTaskNode(n)) {
                in_task_turn = true;
                continue;
            }
            in_task_turn = false;
            const txt = std.mem.trim(u8, n.content orelse "", " \t\r\n");
            if (txt.len > 0) {
                try list.append(a, .{ .user = txt });
            }
        } else if (n.kind == .assistant and !in_task_turn and list.items.len > 0) {
            const txt = std.mem.trim(u8, n.content orelse "", " \t\r\n");
            if (txt.len > 0) {
                list.items[list.items.len - 1].assistant = txt;
            }
        }
    }
    return list.toOwnedSlice(a);
}

fn buildTitlePromptAlloc(
    gpa: Allocator,
    exchanges: []const TitleExchange,
    current_title: ?[]const u8,
    whole_thread: bool,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    if (!whole_thread or exchanges.len <= 1) {
        const ex = exchanges[0];
        const u_clip = protocol.truncateUtf8(ex.user, 300);
        const a_clip = protocol.truncateUtf8(ex.assistant, 300);
        try buf.print(gpa, "User: {s}\nAssistant: {s}\n", .{ u_clip, a_clip });
    } else {
        // First message + last exchanges on the open branch, clipped to ~1500 chars total (`#96`).
        const max_context_bytes: usize = 1500;
        var used: usize = 0;

        const first_u = protocol.truncateUtf8(exchanges[0].user, 280);
        const first_a = protocol.truncateUtf8(exchanges[0].assistant, 180);
        try buf.print(gpa, "First message — User: {s}\n", .{first_u});
        used += first_u.len + 24;
        if (first_a.len > 0) {
            try buf.print(gpa, "Assistant: {s}\n", .{first_a});
            used += first_a.len + 12;
        }

        const tail_start: usize = if (exchanges.len > 5) exchanges.len - 4 else 1;
        const tail_count: usize = exchanges.len - tail_start;
        if (tail_count > 0 and used < max_context_bytes) {
            const rem = max_context_bytes - used;
            const per_ex = @max(@as(usize, 120), rem / tail_count);
            const u_cap = (per_ex * 3) / 5;
            const a_cap = per_ex - u_cap;
            try buf.appendSlice(gpa, "\nRecent exchanges:\n");
            for (exchanges[tail_start..]) |ex| {
                if (buf.items.len >= max_context_bytes) break;
                const uc = protocol.truncateUtf8(ex.user, u_cap);
                try buf.print(gpa, "User: {s}\n", .{uc});
                if (ex.assistant.len > 0 and buf.items.len < max_context_bytes) {
                    const ac = protocol.truncateUtf8(ex.assistant, a_cap);
                    try buf.print(gpa, "Assistant: {s}\n", .{ac});
                }
            }
        }
    }

    if (current_title) |cur| {
        if (cur.len > 0) {
            try buf.print(gpa, "\nCurrent title: \"{s}\"\nWrite a better, concise 3-6 word session title reflecting the actual topic of the thread, in the same language. Reply with the title ONLY.", .{cur});
            return buf.toOwnedSlice(gpa);
        }
    }
    try buf.appendSlice(gpa, "\nWrite a concise 3-6 word session title in the same language. Reply with the title ONLY.");
    return buf.toOwnedSlice(gpa);
}

/// Stateless low-priority auto-title generator (never touches session KV prefix, `#49`, `#96`).
/// - Initial automatic title runs after the 1st human turn when `title == null`.
/// - Automatic second look runs ONCE after the 3rd human turn when `title_source` is still `"auto"`.
/// - `force == true` always reads the active branch (first message + last exchanges) and improves on the present title.
pub fn generateAndSaveAutoTitle(d: *daemon_mod.Daemon, sid: []const u8, force: bool) bool {
    var refs = d.engine.store.loadRefs(sid) catch return false;
    defer refs.deinit();

    const already_refined = refs.refs.title_auto_refined orelse false;
    if (!force) {
        if (refs.refs.title_source) |ts| if (std.mem.eql(u8, ts, "manual")) return false;
        if (refs.refs.title != null and already_refined) return false;
    }

    var branch = d.engine.store.linearizeHead(sid) catch return false;
    defer branch.deinit();

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const exchanges = collectHumanExchanges(arena.allocator(), branch.nodes) catch return false;
    if (exchanges.len == 0) return false;

    const is_second_look = !force and refs.refs.title != null;
    if (is_second_look and exchanges.len < 3) return false;

    const mark_refined = is_second_look or exchanges.len >= 3;
    const whole_thread = force or is_second_look;
    const prompt = buildTitlePromptAlloc(d.gpa, exchanges, if (whole_thread) refs.refs.title else null, whole_thread) catch return false;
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
    const saved = d.engine.store.setAutoTitleRefined(sid, cleaned, force, mark_refined) catch false;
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
