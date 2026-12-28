//! Daemon-wide SSE event hub (`GET /events?after=<seq>`) and user notification
//! manager (`GET /notifications`, `POST /notifications/:id/seen`,
//! `GET/PUT /notifications/settings`) (`#56`).
//!
//! `tau` decides *what* deserves a notification (long run, detached run, cron,
//! failure, or approval needed) with always-neutral `title` and vault-lock-aware
//! `private_title`; interfaces decide *how* to deliver it.

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const grants = @import("grants.zig");

const nw = protocol.notify;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.daemon);

/// Bounded ring capacity for daemon-wide `/events` SSE replay.
pub const event_ring_cap: usize = 256;
/// Bounded ring capacity for retained notifications.
pub const max_notifications: usize = 128;
/// SSE heartbeat ping cadence on `/events` (15 s).
const ping_interval_ns: i96 = 15_000 * std.time.ns_per_ms;

const OwnedNotification = struct {
    id: []u8,
    kind: nw.NotifyKind,
    session_id: ?[]u8 = null,
    run_id: ?[]u8 = null,
    severity: nw.NotifySeverity,
    title: []u8,
    private_title: ?[]u8 = null,
    ts_ms: i64,
    seen: bool = false,

    fn deinit(self: *OwnedNotification, gpa: Allocator) void {
        gpa.free(self.id);
        if (self.session_id) |s| gpa.free(s);
        if (self.run_id) |r| gpa.free(r);
        gpa.free(self.title);
        if (self.private_title) |pt| gpa.free(pt);
    }

    fn toPayload(self: *const OwnedNotification, vault_locked: bool) nw.NotifyPayload {
        return .{
            .id = self.id,
            .kind = self.kind,
            .session_id = self.session_id,
            .run_id = self.run_id,
            .severity = self.severity,
            .title = self.title,
            .private_title = if (vault_locked) null else self.private_title,
            .ts_ms = self.ts_ms,
            .seen = self.seen,
        };
    }
};

const RingEvent = struct {
    seq: u64 = 0,
    /// Optional notification ID if this event is a `"notify"` frame (used to skip seen notifications on replay).
    notify_id: ?[]u8 = null,
    /// Pre-serialized JSON payload with private_title (when unlocked).
    json_unlocked: []u8 = &.{},
    /// Pre-serialized JSON payload without private_title (safe when vault locked).
    json_locked: []u8 = &.{},

    fn deinit(self: *RingEvent, gpa: Allocator) void {
        if (self.notify_id) |nid| gpa.free(nid);
        if (self.json_unlocked.len > 0) gpa.free(self.json_unlocked);
        if (self.json_locked.len > 0) gpa.free(self.json_locked);
        self.* = .{};
    }
};

/// Pure trigger decision predicate (`#56`) — injectable `now_unix_sec` for deterministic fake-clock tests.
pub fn shouldTriggerNotification(
    settings: nw.NotificationSettings,
    kind: nw.NotifyKind,
    duration_s: u32,
    is_detached_or_cron: bool,
    now_unix_sec: i64,
) bool {
    if (!settings.isKindEnabled(kind)) return false;
    const hour: u8 = @intCast(@mod(@divFloor(now_unix_sec, 3600), 24));
    if (settings.isQuietHour(hour)) return false;
    return switch (kind) {
        .answer_ready => is_detached_or_cron or duration_s >= settings.min_duration_s,
        .approval_needed, .run_failed, .agent_done, .cron_done => true,
    };
}

/// Daemon-wide event hub & notification registry (`#56`).
pub const NotificationManager = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    epoch: u64 = 1,
    next_seq: u64 = 1,
    next_notify_num: u64 = 1,
    stopping: bool = false,
    settings: nw.NotificationSettings = .{},
    ring: [event_ring_cap]RingEvent = @splat(.{}),
    notifications: std.ArrayList(OwnedNotification) = .empty,

    /// Initializes a `NotificationManager` with a boot-unique `epoch`.
    pub fn init(gpa: Allocator, io: std.Io) NotificationManager {
        const now_ns = std.Io.Clock.real.now(io).nanoseconds;
        const ep: u64 = if (now_ns > 0) @intCast(@divTrunc(now_ns, std.time.ns_per_ms)) else 1;
        return .{ .gpa = gpa, .io = io, .epoch = ep };
    }

    /// Wakes all SSE listeners and releases all retained events and notifications.
    pub fn deinit(self: *NotificationManager) void {
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        for (&self.ring) |*slot| slot.deinit(self.gpa);
        for (self.notifications.items) |*n| n.deinit(self.gpa);
        self.notifications.deinit(self.gpa);
        self.mu.unlock(self.io);
    }

    /// Returns a snapshot copy of the current notification settings.
    pub fn getSettings(self: *NotificationManager) nw.NotificationSettings {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.settings;
    }

    /// Updates notification settings atomically.
    pub fn updateSettings(self: *NotificationManager, next: nw.NotificationSettings) void {
        self.mu.lockUncancelable(self.io);
        self.settings = next;
        self.mu.unlock(self.io);
    }

    /// Publishes a `cron_fired` event on `/events`.
    pub fn emitCronFired(self: *NotificationManager, session_id: []const u8, job_id: []const u8) void {
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{
            .ts_ms = ts_ms,
            .type = "cron_fired",
            .session_id = session_id,
            .job_id = job_id,
        }, null);
    }

    /// Publishes a `cron_done` event on `/events` (summary redacted when vault locked).
    pub fn emitCronDone(
        self: *NotificationManager,
        session_id: []const u8,
        job_id: []const u8,
        ok: bool,
        duration_ms: u64,
        summary: []const u8,
        vault_locked: bool,
    ) void {
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        const ev_locked: nw.DaemonEvent = .{
            .ts_ms = ts_ms,
            .type = "cron_done",
            .session_id = session_id,
            .job_id = job_id,
            .ok = ok,
            .duration_ms = duration_ms,
        };
        var ev_unlocked = ev_locked;
        if (!vault_locked and summary.len > 0) ev_unlocked.summary = summary;
        self.publishDualEvent(ev_unlocked, ev_locked, null);
    }

    /// Publishes `session_created | session_updated | session_deleted` (`#48`).
    /// Never announces `--private` (`p-*`) sessions; redacts `title` when vault locked.
    pub fn emitSession(self: *NotificationManager, ev_type: []const u8, session_id: []const u8, title_opt: ?[]const u8) void {
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        const ev_l: nw.DaemonEvent = .{ .ts_ms = ts_ms, .type = ev_type, .session_id = session_id };
        var ev_u = ev_l;
        ev_u.title = title_opt;
        self.publishDualEvent(ev_u, ev_l, null);
    }

    /// Publishes `run_started | run_phase | run_done | run_failed` (`#48`).
    pub fn emitRun(
        self: *NotificationManager,
        ev_type: []const u8,
        session_id: []const u8,
        run_id: []const u8,
        phase_opt: ?[]const u8,
        status_opt: ?[]const u8,
    ) void {
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{
            .ts_ms = ts_ms,
            .type = ev_type,
            .session_id = session_id,
            .run_id = run_id,
            .phase = phase_opt,
            .status = status_opt,
        }, null);
    }

    /// Publishes `approval_required | approval_resolved` (`#48`, command redacted when locked).
    pub fn emitApproval(
        self: *NotificationManager,
        ev_type: []const u8,
        session_id: []const u8,
        run_id_opt: ?[]const u8,
        cmd_opt: ?[]const u8,
        status_opt: ?[]const u8,
    ) void {
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        const ev_l: nw.DaemonEvent = .{
            .ts_ms = ts_ms,
            .type = ev_type,
            .session_id = session_id,
            .run_id = run_id_opt,
            .status = status_opt,
        };
        var ev_u = ev_l;
        ev_u.command = cmd_opt;
        self.publishDualEvent(ev_u, ev_l, null);
    }

    /// Publishes `task_started | task_progress | task_done` (`#48`, goal redacted when locked).
    pub fn emitTask(
        self: *NotificationManager,
        ev_type: []const u8,
        session_id: []const u8,
        task_id: []const u8,
        goal_opt: ?[]const u8,
        status_opt: ?[]const u8,
    ) void {
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        const ev_l: nw.DaemonEvent = .{
            .ts_ms = ts_ms,
            .type = ev_type,
            .session_id = session_id,
            .task_id = task_id,
            .status = status_opt,
        };
        var ev_u = ev_l;
        ev_u.goal = goal_opt;
        self.publishDualEvent(ev_u, ev_l, null);
    }

    /// Publishes `model_loading | model_ready | model_unloaded` (`#48`).
    pub fn emitModel(self: *NotificationManager, ev_type: []const u8, model: []const u8) void {
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{ .ts_ms = ts_ms, .type = ev_type, .model = model }, null);
    }

    /// Publishes `vram_changed` (`#48`).
    pub fn emitVramChanged(self: *NotificationManager) void {
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{ .ts_ms = ts_ms, .type = "vram_changed" }, null);
    }

    /// Wakes `/events` and `/sessions/:id/events` condition waiters (`#48`).
    pub fn wakeWaiters(self: *NotificationManager) void {
        self.mu.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Evaluates trigger policy at `now_unix_sec` (fake-clock injectable) and emits a
    /// deduplicated `notify` event if warranted. Returns the created notification ID
    /// (owned by caller) or `null` if suppressed or already emitted for `(kind, run_id)`.
    pub fn maybeEmitAt(
        self: *NotificationManager,
        gpa: Allocator,
        kind: nw.NotifyKind,
        session_id: ?[]const u8,
        run_id: ?[]const u8,
        private_title_opt: ?[]const u8,
        duration_s: u32,
        is_detached_or_cron: bool,
        now_unix_sec: i64,
        vault_locked: bool,
    ) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        const cfg = self.settings;
        if (!shouldTriggerNotification(cfg, kind, duration_s, is_detached_or_cron, now_unix_sec)) {
            self.mu.unlock(self.io);
            return null;
        }
        // Deduplicate: at most one notification per `(kind, run_id)` (e.g. long run started on phone).
        if (run_id) |rid| {
            for (self.notifications.items) |n| {
                if (n.kind == kind) {
                    if (n.run_id) |existing_rid| {
                        if (std.mem.eql(u8, existing_rid, rid)) {
                            self.mu.unlock(self.io);
                            return null;
                        }
                    }
                }
            }
        }

        const n_num = self.next_notify_num;
        self.next_notify_num += 1;
        const id_owned = try self.gpa.print("ntf-{d}", .{n_num});
        errdefer self.gpa.free(id_owned);
        const sid_dup: ?[]u8 = if (session_id) |s| try self.gpa.dupe(u8, s) else null;
        errdefer if (sid_dup) |s| self.gpa.free(s);
        const rid_dup: ?[]u8 = if (run_id) |r| try self.gpa.dupe(u8, r) else null;
        errdefer if (rid_dup) |r| self.gpa.free(r);
        const title_dup = try self.gpa.dupe(u8, kind.neutralTitle());
        errdefer self.gpa.free(title_dup);
        const priv_dup: ?[]u8 = if (!vault_locked) blk: {
            if (private_title_opt) |pt| {
                const tr = std.mem.trim(u8, pt, " \t\r\n");
                if (tr.len > 0) break :blk try self.gpa.dupe(u8, tr[0..@min(tr.len, 160)]);
            }
            break :blk null;
        } else null;
        errdefer if (priv_dup) |p| self.gpa.free(p);

        if (self.notifications.items.len >= max_notifications) {
            var old = self.notifications.orderedRemove(0);
            old.deinit(self.gpa);
        }
        const ts_ms = now_unix_sec * 1000;
        const item: OwnedNotification = .{
            .id = id_owned,
            .kind = kind,
            .session_id = sid_dup,
            .run_id = rid_dup,
            .severity = kind.defaultSeverity(),
            .title = title_dup,
            .private_title = priv_dup,
            .ts_ms = ts_ms,
            .seen = false,
        };
        try self.notifications.append(self.gpa, item);

        const payload_unlocked = item.toPayload(false);
        const payload_locked = item.toPayload(true);
        const id_ret = try gpa.dupe(u8, item.id);
        self.publishNotifyLocked(payload_unlocked, payload_locked, item.id, ts_ms);
        self.mu.unlock(self.io);
        return id_ret;
    }

    /// Convenience wrapper using real wall clock and ignoring return ID.
    pub fn maybeNotify(
        self: *NotificationManager,
        kind: nw.NotifyKind,
        session_id: ?[]const u8,
        run_id: ?[]const u8,
        private_title_opt: ?[]const u8,
        duration_s: u32,
        is_detached_or_cron: bool,
        vault_locked: bool,
    ) void {
        const now_sec = @divFloor(nowUnixMs(self.io), 1000);
        if (self.maybeEmitAt(
            self.gpa,
            kind,
            session_id,
            run_id,
            private_title_opt,
            duration_s,
            is_detached_or_cron,
            now_sec,
            vault_locked,
        ) catch null) |id| {
            self.gpa.free(id);
        }
    }

    /// Marks notification `id` as seen and broadcasts `notification_seen` to all clients (`#56`).
    pub fn markSeen(self: *NotificationManager, id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var found = false;
        for (self.notifications.items) |*n| {
            if (std.mem.eql(u8, n.id, id)) {
                n.seen = true;
                found = true;
                break;
            }
        }
        if (!found) return false;
        const ts_ms = nowUnixMs(self.io);
        self.publishEventLocked(.{
            .ts_ms = ts_ms,
            .type = "notification_seen",
            .notification_id = id,
        }, null);
        return true;
    }

    /// Scrubs all `private_title` strings from RAM notifications and event ring on vault lock (`#56`).
    pub fn scrubOnVaultLock(self: *NotificationManager) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.notifications.items) |*n| {
            if (n.private_title) |pt| {
                std.crypto.secureZero(u8, pt);
                self.gpa.free(pt);
                n.private_title = null;
            }
        }
        for (&self.ring) |*slot| {
            if (slot.json_unlocked.len > 0) {
                std.crypto.secureZero(u8, slot.json_unlocked);
                self.gpa.free(slot.json_unlocked);
                slot.json_unlocked = &.{};
            }
        }
    }

    /// Collects replayable event JSON frames strictly after `after_seq` (skips already-seen
    /// notifications so reconnects never re-fire dismissed alerts). Sets `resync_needed`
    /// if `after_seq` fell behind the oldest slot in the ring.
    pub fn collectReplay(
        self: *NotificationManager,
        gpa: Allocator,
        after_seq: u64,
        vault_locked: bool,
        resync_needed: *bool,
        last_seq_out: *u64,
    ) Allocator.Error![][]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        resync_needed.* = false;

        const latest = self.next_seq - 1;
        last_seq_out.* = latest;
        if (after_seq >= latest) return &.{};

        const oldest: u64 = if (latest >= event_ring_cap) latest - event_ring_cap + 1 else 1;
        if (after_seq > 0 and after_seq + 1 < oldest) {
            resync_needed.* = true;
            return &.{};
        }

        const start_seq: u64 = if (after_seq == 0) oldest else after_seq + 1;
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| gpa.free(s);
            out.deinit(gpa);
        }
        var seq = start_seq;
        while (seq <= latest) : (seq += 1) {
            const slot = &self.ring[seq % event_ring_cap];
            if (slot.seq != seq) continue;
            if (slot.notify_id) |nid| {
                if (self.isNotificationSeenLocked(nid)) continue;
            }
            const raw = if (!vault_locked and slot.json_unlocked.len > 0) slot.json_unlocked else slot.json_locked;
            if (raw.len == 0) continue;
            try out.append(gpa, try gpa.dupe(u8, raw));
        }
        return out.toOwnedSlice(gpa);
    }

    /// Arena-owned list of retained notifications for `GET /notifications`.
    pub fn listNotifications(self: *NotificationManager, gpa: Allocator, vault_locked: bool) Allocator.Error!OwnedNotifications {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(nw.NotifyPayload) = .empty;
        errdefer list.deinit(a);
        for (self.notifications.items) |*n| {
            var p = n.toPayload(vault_locked);
            p.id = try a.dupe(u8, p.id);
            if (p.session_id) |s| p.session_id = try a.dupe(u8, s);
            if (p.run_id) |r| p.run_id = try a.dupe(u8, r);
            p.title = try a.dupe(u8, p.title);
            if (p.private_title) |pt| p.private_title = try a.dupe(u8, pt);
            try list.append(a, p);
        }
        return .{ .arena = arena, .items = try list.toOwnedSlice(a) };
    }

    fn isNotificationSeenLocked(self: *const NotificationManager, id: []const u8) bool {
        for (self.notifications.items) |n| {
            if (std.mem.eql(u8, n.id, id)) return n.seen;
        }
        return false;
    }

    fn publishEvent(self: *NotificationManager, ev: nw.DaemonEvent, notify_id_opt: ?[]const u8) void {
        self.mu.lockUncancelable(self.io);
        self.publishEventLocked(ev, notify_id_opt);
        self.mu.unlock(self.io);
    }

    fn publishDualEvent(self: *NotificationManager, ev_unlocked: nw.DaemonEvent, ev_locked: nw.DaemonEvent, notify_id_opt: ?[]const u8) void {
        self.mu.lockUncancelable(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        var eu = ev_unlocked;
        eu.seq = seq;
        eu.epoch = self.epoch;
        var el = ev_locked;
        el.seq = seq;
        el.epoch = self.epoch;
        const j_l = std.json.Stringify.valueAlloc(self.gpa, el, .{ .emit_null_optional_fields = false }) catch {
            self.mu.unlock(self.io);
            return;
        };
        const j_u = std.json.Stringify.valueAlloc(self.gpa, eu, .{ .emit_null_optional_fields = false }) catch {
            self.gpa.free(j_l);
            self.mu.unlock(self.io);
            return;
        };
        const slot = &self.ring[seq % event_ring_cap];
        slot.deinit(self.gpa);
        slot.seq = seq;
        slot.notify_id = if (notify_id_opt) |nid| (self.gpa.dupe(u8, nid) catch null) else null;
        slot.json_locked = j_l;
        slot.json_unlocked = j_u;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    fn publishEventLocked(self: *NotificationManager, ev_in: nw.DaemonEvent, notify_id_opt: ?[]const u8) void {
        const seq = self.next_seq;
        self.next_seq += 1;
        var ev = ev_in;
        ev.seq = seq;
        ev.epoch = self.epoch;
        const encoded = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch return;
        const slot = &self.ring[seq % event_ring_cap];
        slot.deinit(self.gpa);
        slot.seq = seq;
        slot.notify_id = if (notify_id_opt) |nid| (self.gpa.dupe(u8, nid) catch null) else null;
        slot.json_locked = encoded;
        self.cond.broadcast(self.io);
    }

    fn publishNotifyLocked(
        self: *NotificationManager,
        payload_unlocked: nw.NotifyPayload,
        payload_locked: nw.NotifyPayload,
        notify_id: []const u8,
        ts_ms: i64,
    ) void {
        const seq = self.next_seq;
        self.next_seq += 1;
        const ev_u: nw.DaemonEvent = .{
            .seq = seq,
            .epoch = self.epoch,
            .ts_ms = ts_ms,
            .type = "notify",
            .session_id = payload_unlocked.session_id,
            .run_id = payload_unlocked.run_id,
            .notification = payload_unlocked,
        };
        const ev_l: nw.DaemonEvent = .{
            .seq = seq,
            .epoch = self.epoch,
            .ts_ms = ts_ms,
            .type = "notify",
            .session_id = payload_locked.session_id,
            .run_id = payload_locked.run_id,
            .notification = payload_locked,
        };
        const j_l = std.json.Stringify.valueAlloc(self.gpa, ev_l, .{ .emit_null_optional_fields = false }) catch return;
        const j_u = std.json.Stringify.valueAlloc(self.gpa, ev_u, .{ .emit_null_optional_fields = false }) catch {
            self.gpa.free(j_l);
            return;
        };
        const slot = &self.ring[seq % event_ring_cap];
        slot.deinit(self.gpa);
        slot.seq = seq;
        slot.notify_id = self.gpa.dupe(u8, notify_id) catch null;
        slot.json_locked = j_l;
        slot.json_unlocked = j_u;
        self.cond.broadcast(self.io);
    }
};

/// Arena-owned list of `NotifyPayload` snapshots.
pub const OwnedNotifications = struct {
    arena: std.heap.ArenaAllocator,
    items: []const nw.NotifyPayload,

    /// Releases all cloned strings.
    pub fn deinit(self: *OwnedNotifications) void {
        self.arena.deinit();
    }
};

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
            try routes.respondJson(d.gpa, req, .ok, d.notify.getSettings());
            return true;
        }
        if (method == .PUT) {
            const body = (try routes.readBody(d.gpa, req)) orelse {
                try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
                return true;
            };
            defer d.gpa.free(body);
            const parsed = std.json.parseFromSlice(nw.NotificationSettings, d.gpa, body, .{
                .ignore_unknown_fields = true,
            }) catch {
                try routes.respondError(d.gpa, req, .bad_request, "invalid notification settings JSON");
                return true;
            };
            defer parsed.deinit();
            d.notify.updateSettings(parsed.value);
            try routes.respondJson(d.gpa, req, .ok, d.notify.getSettings());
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
    const after_seq = parseQueryU64(query, "after");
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
            .ts_ms = nowUnixMs(d.io),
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
            for (frames) |f| d.gpa.free(f);
            if (frames.len > 0) d.gpa.free(frames);
        }

        if (resync) {
            const ev_json = try std.json.Stringify.valueAlloc(d.gpa, nw.DaemonEvent{
                .seq = latest,
                .epoch = d.notify.epoch,
                .ts_ms = nowUnixMs(d.io),
                .type = "resync",
            }, .{ .emit_null_optional_fields = false });
            defer d.gpa.free(ev_json);
            if (!writeSseFrame(&bw, latest, ev_json)) return;
            cursor = latest;
            continue;
        }

        if (frames.len > 0) {
            for (frames) |f| {
                if (!writeSseFrame(&bw, latest, f)) return;
            }
            cursor = latest;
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

fn nowUnixMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

test "notify #56: fake-clock thresholds, quiet hours, dedup on reconnect, neutral locked text, seen broadcast, deleted session crons" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mgr = NotificationManager.init(gpa, io);
    defer mgr.deinit();

    // Configure quiet hours 22:00..07:00 UTC and min_duration_s = 60.
    mgr.updateSettings(.{
        .quiet_start_hour = 22,
        .quiet_end_hour = 7,
        .min_duration_s = 60,
    });

    const noon_utc: i64 = 12 * 3600;
    const midnight_utc: i64 = 23 * 3600;

    // 1. Short attached run (10s < 60s) -> suppressed.
    try std.testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-1", "Secret prompt", 10, false, noon_utc, false));

    // 2. Quiet hours (23:00 UTC) -> suppressed even for long 120s run.
    try std.testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-2", "Secret prompt", 120, true, midnight_utc, false));

    // 3. Long 120s run at noon (unlocked) -> emits exactly ONE notification; duplicate for same run_id is ignored!
    const id1 = (try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-3", "Quarterly financial analysis", 120, true, noon_utc, false)).?;
    defer gpa.free(id1);
    try std.testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-3", "Quarterly financial analysis", 120, true, noon_utc, false));

    // 4. Locked vault -> neutral title only, private_title MUST be absent!
    const id2 = (try mgr.maybeEmitAt(gpa, .approval_needed, "s-2", "run-4", "rm -rf /tmp/foo", 1, false, noon_utc, true)).?;
    defer gpa.free(id2);
    var list_locked = try mgr.listNotifications(gpa, true);
    defer list_locked.deinit();
    try std.testing.expectEqual(@as(usize, 2), list_locked.items.len);
    try std.testing.expectEqualStrings("tau has finished", list_locked.items[0].title);
    try std.testing.expectEqual(@as(?[]const u8, null), list_locked.items[0].private_title);
    try std.testing.expectEqualStrings("tau needs your approval", list_locked.items[1].title);
    try std.testing.expectEqual(@as(?[]const u8, null), list_locked.items[1].private_title);

    // 5. Mark id1 seen -> broadcasts notification_seen AND reconnect replay from after=0 does NOT duplicate id1!
    try std.testing.expect(mgr.markSeen(id1));
    var resync = false;
    var last_seq: u64 = 0;
    const replay = try mgr.collectReplay(gpa, 0, false, &resync, &last_seq);
    defer {
        for (replay) |r| gpa.free(r);
        gpa.free(replay);
    }
    try std.testing.expect(!resync);
    var saw_id1_notify = false;
    var saw_id1_seen = false;
    var saw_id2_notify = false;
    for (replay) |f| {
        if (std.mem.find(u8, f, "\"type\":\"notify\"") != null and std.mem.find(u8, f, id1) != null) saw_id1_notify = true;
        if (std.mem.find(u8, f, "\"type\":\"notification_seen\"") != null and std.mem.find(u8, f, id1) != null) saw_id1_seen = true;
        if (std.mem.find(u8, f, "\"type\":\"notify\"") != null and std.mem.find(u8, f, id2) != null) saw_id2_notify = true;
    }
    try std.testing.expect(!saw_id1_notify);
    try std.testing.expect(saw_id1_seen);
    try std.testing.expect(saw_id2_notify);

    // 6. Vault lock scrubs private_title from RAM completely.
    mgr.scrubOnVaultLock();
    var list_after_scrub = try mgr.listNotifications(gpa, false);
    defer list_after_scrub.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), list_after_scrub.items[0].private_title);

    // 7. Jobs of a deleted session disappear from CronScheduler.listAllJobs.
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const sdir = try std.Io.Dir.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp_dir.sub_path });
    defer gpa.free(sdir);
    var sched = try core.scheduler_mod.CronScheduler.init(gpa, io, sdir);
    defer sched.deinit();
    var j1 = try sched.createJob(gpa, "s-keep", .{ .id = "job-keep", .every_sec = 60, .mode = .eval, .code = "1" });
    j1.deinit();
    var j2 = try sched.createJob(gpa, "s-del", .{ .id = "job-del", .every_sec = 60, .mode = .eval, .code = "2" });
    j2.deinit();
    sched.deleteSession("s-del");
    var all = try sched.listAllJobs(gpa);
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 1), all.jobs.len);
    try std.testing.expectEqualStrings("job-keep", all.jobs[0].id);
}

test "daemon events #48: replay, ring resync, epoch change, locked redaction, private suppression & grant refusal" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_http = @import("test_http.zig");

    var mgr = NotificationManager.init(gpa, io);
    defer mgr.deinit();

    // 1. Private sessions (`p-*`) are never announced on `/events`.
    mgr.emitSession("session_created", "p-secret-1", "Private title");
    mgr.emitSession("session_created", "s-pub-1", "Public title");
    mgr.emitApproval("approval_required", "s-pub-1", "r-1", "rm -rf /secret", "pending");

    var resync = false;
    var last: u64 = 0;
    const locked_frames = try mgr.collectReplay(gpa, 0, true, &resync, &last);
    defer {
        for (locked_frames) |f| gpa.free(f);
        gpa.free(locked_frames);
    }
    try std.testing.expect(!resync);
    try std.testing.expectEqual(@as(usize, 2), locked_frames.len);
    for (locked_frames) |f| {
        try std.testing.expect(std.mem.find(u8, f, "p-secret-1") == null);
        try std.testing.expect(std.mem.find(u8, f, "Public title") == null);
        try std.testing.expect(std.mem.find(u8, f, "rm -rf /secret") == null);
    }

    // 2. Overflow ring past `event_ring_cap` -> stale cursor triggers `resync`.
    for (0..(event_ring_cap + 10)) |_| mgr.emitVramChanged();
    const wrapped = try mgr.collectReplay(gpa, 1, false, &resync, &last);
    defer {
        for (wrapped) |f| gpa.free(f);
        gpa.free(wrapped);
    }
    try std.testing.expect(resync);

    // 3. Live daemon `/events`: epoch mismatch emits `resync`, and share grant is refused with 403.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const Ctx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..2) |_| _ = self.d.serveOne();
        }
    };
    const th = try std.Thread.spawn(.{}, Ctx.run, .{Ctx{ .d = &d }});
    defer th.join();

    const r_grant = try test_http.get(gpa, io, ua, "/events?token=tau_share_0123456789abcdef0123456789abcdef");
    defer gpa.free(r_grant);
    try std.testing.expect(std.mem.find(u8, r_grant, "403 Forbidden") != null);

    const r_epoch = try test_http.get(gpa, io, ua, "/events?after=0&epoch=1&wait_ms=10");
    defer gpa.free(r_epoch);
    try std.testing.expect(std.mem.find(u8, r_epoch, "\"type\":\"resync\"") != null);
}
