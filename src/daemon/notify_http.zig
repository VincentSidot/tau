//! HTTP & SSE endpoints for daemon-wide events (`/events`) and user
//! notifications (`/notifications`, `/notifications/settings`, `/notifications/:id/seen`) (`#56`, `#102`).

const std = @import("std");
const protocol = @import("protocol");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const grants = @import("grants.zig");
const notify_mod = @import("notify.zig");

const nw = protocol.notify;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.daemon);

/// SSE heartbeat ping cadence on `/events` (15 s).
const ping_interval_ns: i96 = 15_000 * std.time.ns_per_ms;

/// Dispatches `/events`, `/notifications`, `/notifications/settings`, and `/notifications/:id/seen`.
pub fn dispatch(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
    query: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (std.mem.eql(u8, path, "/events")) {
        if (method != .GET) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        if (grants.isShareGrantRequest(req, query)) {
            try routes.respondError(d.gpa, req, .forbidden, "share grant not permitted on /events");
            return true;
        }
        try handleEventStream(d, req, query, client_fd);
        return true;
    }
    if (std.mem.eql(u8, path, "/notifications")) {
        if (method != .GET) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        const flags = d.engine.store.vaultFlags();
        const locked = flags.initialized and !flags.unlocked;
        var owned = try d.notify.listNotifications(d.gpa, locked);
        defer owned.deinit();
        try routes.respondJson(d.gpa, req, .ok, nw.NotificationsListResponse{ .notifications = owned.items });
        return true;
    }
    if (std.mem.eql(u8, path, "/notifications/settings")) {
        if (method == .GET) {
            try respondSettingsJson(d.gpa, req, .ok, d.notify.getSettings());
            return true;
        }
        if (method == .PUT) {
            const body = (try routes.readBody(d.gpa, req)) orelse {
                try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
                return true;
            };
            defer d.gpa.free(body);
            const updated = d.notify.applyPartialSettingsJson(body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidJson => {
                    try routes.respondError(d.gpa, req, .bad_request, "invalid notification settings JSON");
                    return true;
                },
                error.InvalidField => {
                    try routes.respondError(d.gpa, req, .bad_request, "invalid notification settings field value");
                    return true;
                },
            };
            d.flushHeldApprovals();
            try respondSettingsJson(d.gpa, req, .ok, updated);
            return true;
        }
        try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
        return true;
    }
    if (std.mem.startsWith(u8, path, "/notifications/") and std.mem.endsWith(u8, path, "/seen")) {
        if (method != .POST) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        const nid = path["/notifications/".len .. path.len - "/seen".len];
        if (nid.len == 0 or std.mem.findScalar(u8, nid, '/') != null) {
            try routes.respondError(d.gpa, req, .bad_request, "invalid notification id");
            return true;
        }
        if (!d.notify.markSeen(nid)) {
            try routes.respondError(d.gpa, req, .not_found, "notification not found");
            return true;
        }
        try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
        return true;
    }
    return false;
}

fn handleEventStream(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const query_after = parseQueryU64(query, "after");
    const header_after = parseLastEventIdHeader(req);
    const after_seq: u64 = header_after orelse query_after;
    const req_epoch = parseQueryU64(query, "epoch");
    const wait_ms = parseQueryU64(query, "wait_ms");
    const deadline_ns: ?i96 = if (wait_ms > 0)
        std.Io.Clock.awake.now(d.io).nanoseconds + @as(i96, @intCast(wait_ms)) * std.time.ns_per_ms
    else
        null;

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &routes.sse_headers,
        },
    });
    defer bw.end() catch |err| log.debug("/events SSE end: {t}", .{err});

    var cursor: u64 = after_seq;
    var last_ping_ns = std.Io.Clock.awake.now(d.io).nanoseconds;

    // If caller supplied a prior `epoch` from before a daemon restart, emit `resync` immediately (`#48`).
    if (req_epoch > 0 and req_epoch != d.notify.epoch) {
        d.notify.mu.lockUncancelable(d.io);
        const latest_now = d.notify.next_seq - 1;
        d.notify.mu.unlock(d.io);
        const ev_json = try std.json.Stringify.valueAlloc(d.gpa, nw.DaemonEvent{
            .seq = latest_now,
            .epoch = d.notify.epoch,
            .ts_ms = notify_mod.nowUnixMs(d.io),
            .type = "resync",
        }, .{ .emit_null_optional_fields = false });
        defer d.gpa.free(ev_json);
        if (!writeSseFrame(&bw, latest_now, ev_json)) return;
        cursor = latest_now;
    }

    while (!d.stop_flag.load(.acquire)) {
        const flags = d.engine.store.vaultFlags();
        const locked = flags.initialized and !flags.unlocked;

        var resync = false;
        var latest: u64 = cursor;
        const frames = try d.notify.collectReplay(d.gpa, cursor, locked, &resync, &latest);
        defer {
            for (frames) |f| d.gpa.free(f.json);
            if (frames.len > 0) d.gpa.free(frames);
        }

        if (resync) {
            const ev_json = try std.json.Stringify.valueAlloc(d.gpa, nw.DaemonEvent{
                .seq = latest,
                .epoch = d.notify.epoch,
                .ts_ms = notify_mod.nowUnixMs(d.io),
                .type = "resync",
            }, .{ .emit_null_optional_fields = false });
            defer d.gpa.free(ev_json);
            if (!writeSseFrame(&bw, latest, ev_json)) return;
            cursor = latest;
            continue;
        }

        if (frames.len > 0) {
            for (frames) |f| {
                if (!writeSseFrame(&bw, f.seq, f.json)) return;
                cursor = f.seq;
            }
            if (latest > cursor) cursor = latest;
            last_ping_ns = std.Io.Clock.awake.now(d.io).nanoseconds;
            continue;
        }

        if (deadline_ns) |dl| {
            if (std.Io.Clock.awake.now(d.io).nanoseconds >= dl) return;
        }
        if (clientDisconnected(client_fd)) return;

        d.notify.mu.lockUncancelable(d.io);
        if (!d.notify.stopping and d.notify.next_seq - 1 <= cursor) {
            d.notify.cond.waitTimeout(d.io, &d.notify.mu, .{
                .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
        const stopped = d.notify.stopping;
        d.notify.mu.unlock(d.io);
        if (stopped) return;

        const now_ns = std.Io.Clock.awake.now(d.io).nanoseconds;
        if (now_ns - last_ping_ns >= ping_interval_ns) {
            bw.writer.writeAll(": ping\n\n") catch return;
            bw.writer.flush() catch return;
            bw.flush() catch return;
            last_ping_ns = now_ns;
        }
    }
}

fn writeSseFrame(bw: *std.http.BodyWriter, seq: u64, json: []const u8) bool {
    bw.writer.print("id: {d}\ndata: {s}\n\n", .{ seq, json }) catch return false;
    bw.writer.flush() catch return false;
    bw.flush() catch return false;
    return true;
}

fn clientDisconnected(fd: std.posix.fd_t) bool {
    if (fd < 0) return false;
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.HUP | std.posix.POLL.ERR,
        .revents = 0,
    }};
    const rc = std.posix.poll(&pfd, 0) catch return false;
    return rc > 0 and (pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0;
}

fn parseLastEventIdHeader(req: *const std.http.Server.Request) ?u64 {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "last-event-id")) {
            const trimmed = std.mem.trim(u8, h.value, " \t");
            return std.fmt.parseInt(u64, trimmed, 10) catch null;
        }
    }
    return null;
}

fn parseQueryU64(query: []const u8, key: []const u8) u64 {
    if (query.len == 0) return 0;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, key) and kv.len > key.len and kv[key.len] == '=') {
            return std.fmt.parseInt(u64, kv[key.len + 1 ..], 10) catch 0;
        }
    }
    return 0;
}

fn respondSettingsJson(
    gpa: Allocator,
    req: *std.http.Server.Request,
    status: std.http.Status,
    settings: nw.NotificationSettings,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var stack_buf: [512]u8 = undefined;
    var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, gpa);
    const a = bfa.allocator();
    const body = try std.json.Stringify.valueAlloc(a, settings, .{ .emit_null_optional_fields = true });
    defer a.free(body);
    try req.respond(body, .{ .status = status, .extra_headers = &routes.json_headers });
}
