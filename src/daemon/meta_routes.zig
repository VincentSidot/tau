//! Session metadata PATCH (`PATCH /sessions/:id`) and stateless low-priority
//! auto-title (`POST /sessions/:id/title`) handlers (`#49`, `#52`).

const std = @import("std");
const protocol = @import("protocol");
const store_mod = @import("store");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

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

    const patch = store_mod.meta.parsePatchJson(a, body) catch |err| switch (err) {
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

    d.engine.store.patchMetadata(sid, patch) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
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
