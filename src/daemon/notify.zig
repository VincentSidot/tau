//! Daemon-wide SSE event hub (`GET /events?after=<seq>`) and user notification
//! manager (`GET /notifications`, `POST /notifications/:id/seen`,
//! `GET/PUT /notifications/settings`) (`#56`).
//!
//! `tau` decides *what* deserves a notification (long run, detached run, cron,
//! failure, or approval needed) with always-neutral `title` and vault-lock-aware
//! `private_title`; interfaces decide *how* to deliver it.

const std = @import("std");
const protocol = @import("protocol");
/// Atomic persistence, partial `PUT`, and pure-Zig TZif local time helpers (`#102`).
pub const store = @import("notify_store.zig");
const notify_http = @import("notify_http.zig");

const nw = protocol.notify;
const Allocator = std.mem.Allocator;

/// Bounded ring capacity for daemon-wide `/events` SSE replay.
pub const event_ring_cap: usize = 256;
/// Bounded ring capacity for retained notifications.
pub const max_notifications: usize = 128;
/// Bounded capacity for `approval_needed` alerts held during quiet hours (`#102`).
pub const max_held_approvals: usize = 64;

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

const HeldApproval = struct {
    session_id: []u8,
    run_id: ?[]u8 = null,
    approval_id: ?[]u8 = null,
    private_title: ?[]u8 = null,
    ts_ms: i64,

    fn deinit(self: *HeldApproval, gpa: Allocator) void {
        gpa.free(self.session_id);
        if (self.run_id) |r| gpa.free(r);
        if (self.approval_id) |a| gpa.free(a);
        if (self.private_title) |pt| gpa.free(pt);
    }
};

/// One replayed `/events` SSE frame carrying its own sequence ID (`#64`).
pub const ReplayFrame = struct {
    seq: u64,
    json: []u8,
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

/// Pure trigger decision predicate (`#56`, `#102`) evaluating quiet hours in local time
/// (`now_unix_sec + utc_offset_sec`).
pub fn shouldTriggerNotificationAtOffset(
    settings: nw.NotificationSettings,
    kind: nw.NotifyKind,
    duration_s: u32,
    is_detached_or_cron: bool,
    now_unix_sec: i64,
    utc_offset_sec: i32,
) bool {
    if (!settings.isKindEnabled(kind)) return false;
    const local_sec = now_unix_sec + @as(i64, utc_offset_sec);
    const hour: u8 = @intCast(@mod(@divFloor(local_sec, 3600), 24));
    if (settings.isQuietHour(hour)) return false;
    return switch (kind) {
        .answer_ready => is_detached_or_cron or duration_s >= settings.min_duration_s,
        .approval_needed, .run_failed, .agent_done, .cron_done => true,
    };
}

/// Pure trigger decision predicate at UTC offset 0 (kept for compatibility, `#56`).
pub fn shouldTriggerNotification(
    settings: nw.NotificationSettings,
    kind: nw.NotifyKind,
    duration_s: u32,
    is_detached_or_cron: bool,
    now_unix_sec: i64,
) bool {
    return shouldTriggerNotificationAtOffset(settings, kind, duration_s, is_detached_or_cron, now_unix_sec, 0);
}

/// Daemon-wide event hub & notification registry (`#56`, `#102`).
pub const NotificationManager = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    epoch: u64 = 1,
    next_seq: u64 = 1,
    next_notify_num: u64 = 1,
    stopping: bool = false,
    config_dir: ?[]u8 = null,
    tz: store.TimezoneSource = .system,
    settings: nw.NotificationSettings = .{},
    ring: [event_ring_cap]RingEvent = @splat(.{}),
    notifications: std.ArrayList(OwnedNotification) = .empty,
    held_approvals: std.ArrayList(HeldApproval) = .empty,
    pending_check_ctx: ?*anyopaque = null,
    isApprovalPendingFn: ?*const fn (ctx: *anyopaque, approval_id: []const u8) bool = null,

    /// Initializes a `NotificationManager` in memory (no disk persistence).
    pub fn init(gpa: Allocator, io: std.Io) NotificationManager {
        return initWithConfigDir(gpa, io, null);
    }

    /// Initializes a `NotificationManager`, loading persisted settings from
    /// `<global_config_dir>/notifications.json` when present (`#102`).
    pub fn initWithConfigDir(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8) NotificationManager {
        const now_ns = std.Io.Clock.real.now(io).nanoseconds;
        const ep: u64 = if (now_ns > 0) @intCast(@divTrunc(now_ns, std.time.ns_per_ms)) else 1;
        const dir_dup: ?[]u8 = if (global_config_dir) |d| gpa.dupe(u8, d) catch null else null;
        const loaded = store.loadSettings(io, gpa, dir_dup);
        return .{
            .gpa = gpa,
            .io = io,
            .epoch = ep,
            .config_dir = dir_dup,
            .settings = loaded,
        };
    }

    /// Installs an optional predicate checking whether an `approval_id` is still pending (`#102`).
    pub fn setApprovalPendingCheck(
        self: *NotificationManager,
        ctx: *anyopaque,
        checkFn: *const fn (ctx: *anyopaque, approval_id: []const u8) bool,
    ) void {
        self.mu.lockUncancelable(self.io);
        self.pending_check_ctx = ctx;
        self.isApprovalPendingFn = checkFn;
        self.mu.unlock(self.io);
    }

    /// Wakes all SSE listeners and releases all retained events, notifications, and held approvals.
    pub fn deinit(self: *NotificationManager) void {
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        for (&self.ring) |*slot| slot.deinit(self.gpa);
        for (self.notifications.items) |*n| n.deinit(self.gpa);
        self.notifications.deinit(self.gpa);
        for (self.held_approvals.items) |*h| h.deinit(self.gpa);
        self.held_approvals.deinit(self.gpa);
        if (self.config_dir) |d| {
            self.gpa.free(d);
            self.config_dir = null;
        }
        self.mu.unlock(self.io);
    }

    /// Returns a snapshot copy of the current notification settings.
    pub fn getSettings(self: *NotificationManager) nw.NotificationSettings {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.settings;
    }

    /// Replaces notification settings atomically in memory and persists to disk when configured (`#102`).
    pub fn updateSettings(self: *NotificationManager, next: nw.NotificationSettings) void {
        self.mu.lockUncancelable(self.io);
        self.settings = next;
        const dir_opt = if (self.config_dir) |d| self.gpa.dupe(u8, d) catch null else null;
        self.mu.unlock(self.io);
        defer if (dir_opt) |d| self.gpa.free(d);
        store.saveSettings(self.io, self.gpa, dir_opt, next);
    }

    /// Applies a partial JSON settings update onto current settings, persists atomically,
    /// and returns the merged settings (`#102`).
    pub fn applyPartialSettingsJson(self: *NotificationManager, json_body: []const u8) store.PatchError!nw.NotificationSettings {
        self.mu.lockUncancelable(self.io);
        const cur = self.settings;
        const dir_opt = if (self.config_dir) |d| self.gpa.dupe(u8, d) catch null else null;
        self.mu.unlock(self.io);
        defer if (dir_opt) |d| self.gpa.free(d);

        const next = try store.mergeSettingsPatch(self.gpa, cur, json_body);
        self.mu.lockUncancelable(self.io);
        self.settings = next;
        self.mu.unlock(self.io);
        store.saveSettings(self.io, self.gpa, dir_opt, next);
        return next;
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

    /// Publishes a `voice_started` or `voice_ended` event on `GET /events` (`#84`).
    pub fn emitVoiceState(self: *NotificationManager, session_id: []const u8, started: bool) void {
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{
            .ts_ms = ts_ms,
            .type = if (started) "voice_started" else "voice_ended",
            .session_id = session_id,
        }, null);
    }

    /// Publishes an `mcp_changed` event on `GET /events` (`#86`).
    pub fn emitMcpChanged(self: *NotificationManager, reason: []const u8, server_name: ?[]const u8) void {
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{
            .ts_ms = ts_ms,
            .type = "mcp_changed",
            .status = reason,
            .summary = server_name,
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
        if (std.mem.eql(u8, ev_type, "run_done") or std.mem.eql(u8, ev_type, "run_failed")) {
            self.clearHeldApprovals(session_id, run_id, null);
        }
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

    /// Publishes `approval_required | approval_resolved` (`#48`, `#64`, command redacted when locked).
    pub fn emitApproval(
        self: *NotificationManager,
        ev_type: []const u8,
        session_id: []const u8,
        run_id_opt: ?[]const u8,
        approval_id_opt: ?[]const u8,
        cmd_opt: ?[]const u8,
        status_opt: ?[]const u8,
    ) void {
        if (std.mem.eql(u8, ev_type, "approval_resolved")) {
            self.clearHeldApprovals(session_id, run_id_opt, approval_id_opt);
        }
        if (protocol.isPrivateSessionId(session_id)) return;
        const ts_ms = nowUnixMs(self.io);
        const ev_l: nw.DaemonEvent = .{
            .ts_ms = ts_ms,
            .type = ev_type,
            .session_id = session_id,
            .run_id = run_id_opt,
            .approval_id = approval_id_opt,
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

    /// Publishes `model_failed {model, error}` when `POST /models/load` fails (`#64`).
    pub fn emitModelFailed(self: *NotificationManager, model: []const u8, err_msg: []const u8) void {
        const ts_ms = nowUnixMs(self.io);
        self.publishEvent(.{ .ts_ms = ts_ms, .type = "model_failed", .model = model, .@"error" = err_msg }, null);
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
        const tz = self.tz;
        self.mu.unlock(self.io);
        const off_sec = store.resolveOffsetSec(self.io, self.gpa, tz, now_unix_sec);
        if (!shouldTriggerNotificationAtOffset(cfg, kind, duration_s, is_detached_or_cron, now_unix_sec, off_sec)) {
            return null;
        }
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.emitNotificationLocked(gpa, kind, session_id, run_id, private_title_opt, now_unix_sec, vault_locked);
    }

    /// Evaluates `approval_needed` at `now_unix_sec` (`#102`): emits immediately outside
    /// quiet hours; during quiet hours stays silent and holds the approval so it is emitted
    /// once when quiet hours end if still waiting and not seen.
    pub fn maybeEmitApprovalAt(
        self: *NotificationManager,
        gpa: Allocator,
        session_id: []const u8,
        run_id: ?[]const u8,
        approval_id: ?[]const u8,
        private_title_opt: ?[]const u8,
        now_unix_sec: i64,
        vault_locked: bool,
    ) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        const cfg = self.settings;
        const tz = self.tz;
        self.mu.unlock(self.io);
        if (!cfg.approval_needed) return null;

        const hour = store.localHourForSource(self.io, self.gpa, tz, now_unix_sec);
        if (!cfg.isQuietHour(hour)) {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            return self.emitNotificationLocked(gpa, .approval_needed, session_id, run_id, private_title_opt, now_unix_sec, vault_locked);
        }

        // Quiet hours active: stay silent, hold for emission once quiet hours end.
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.stopping) return null;
        for (self.held_approvals.items) |h| {
            if (approval_id != null and h.approval_id != null and std.mem.eql(u8, h.approval_id.?, approval_id.?)) return null;
            if (approval_id == null and run_id != null and h.run_id != null and std.mem.eql(u8, h.run_id.?, run_id.?)) return null;
        }
        if (self.held_approvals.items.len >= max_held_approvals) {
            var old = self.held_approvals.orderedRemove(0);
            old.deinit(self.gpa);
        }
        const sid_dup = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid_dup);
        const rid_dup: ?[]u8 = if (run_id) |r| try self.gpa.dupe(u8, r) else null;
        errdefer if (rid_dup) |r| self.gpa.free(r);
        const aid_dup: ?[]u8 = if (approval_id) |a| try self.gpa.dupe(u8, a) else null;
        errdefer if (aid_dup) |a| self.gpa.free(a);
        const priv_dup: ?[]u8 = if (!vault_locked) blk: {
            if (private_title_opt) |pt| {
                const tr = std.mem.trim(u8, pt, " \t\r\n");
                if (tr.len > 0) break :blk try self.gpa.dupe(u8, protocol.truncateUtf8(tr, 160));
            }
            break :blk null;
        } else null;
        errdefer if (priv_dup) |p| self.gpa.free(p);
        try self.held_approvals.append(self.gpa, .{
            .session_id = sid_dup,
            .run_id = rid_dup,
            .approval_id = aid_dup,
            .private_title = priv_dup,
            .ts_ms = now_unix_sec * 1000,
        });
        return null;
    }

    /// Wall-clock wrapper for `maybeEmitApprovalAt` (`#102`).
    pub fn maybeNotifyApproval(
        self: *NotificationManager,
        session_id: []const u8,
        run_id: ?[]const u8,
        approval_id: ?[]const u8,
        private_title_opt: ?[]const u8,
        vault_locked: bool,
    ) void {
        const now_sec = @divFloor(nowUnixMs(self.io), 1000);
        if (self.maybeEmitApprovalAt(self.gpa, session_id, run_id, approval_id, private_title_opt, now_sec, vault_locked) catch null) |id| {
            self.gpa.free(id);
        }
    }

    /// Emits any `approval_needed` alerts held during quiet hours once quiet hours are over
    /// at `now_unix_sec`, skipping any approval already resolved (`#102`). Returns count emitted.
    pub fn flushHeldApprovalsAt(self: *NotificationManager, now_unix_sec: i64, vault_locked: bool) usize {
        self.mu.lockUncancelable(self.io);
        if (self.held_approvals.items.len == 0 or self.stopping) {
            self.mu.unlock(self.io);
            return 0;
        }
        const cfg = self.settings;
        const tz = self.tz;
        const check_ctx = self.pending_check_ctx;
        const checkFn = self.isApprovalPendingFn;
        self.mu.unlock(self.io);

        if (!cfg.approval_needed) {
            self.mu.lockUncancelable(self.io);
            for (self.held_approvals.items) |*h| h.deinit(self.gpa);
            self.held_approvals.clearRetainingCapacity();
            self.mu.unlock(self.io);
            return 0;
        }
        const hour = store.localHourForSource(self.io, self.gpa, tz, now_unix_sec);
        if (cfg.isQuietHour(hour)) return 0;

        self.mu.lockUncancelable(self.io);
        const drained = self.held_approvals.toOwnedSlice(self.gpa) catch {
            self.mu.unlock(self.io);
            return 0;
        };
        self.mu.unlock(self.io);
        defer {
            for (drained) |*h| h.deinit(self.gpa);
            self.gpa.free(drained);
        }

        var emitted: usize = 0;
        for (drained) |h| {
            if (h.approval_id) |aid| {
                if (checkFn) |f| {
                    if (check_ctx) |c| {
                        if (!f(c, aid)) continue;
                    }
                }
            }
            self.mu.lockUncancelable(self.io);
            const id_opt = self.emitNotificationLocked(self.gpa, .approval_needed, h.session_id, h.run_id, h.private_title, now_unix_sec, vault_locked) catch null;
            self.mu.unlock(self.io);
            if (id_opt) |id| {
                self.gpa.free(id);
                emitted += 1;
            }
        }
        return emitted;
    }

    fn clearHeldApprovals(self: *NotificationManager, session_id: []const u8, run_id_opt: ?[]const u8, approval_id_opt: ?[]const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var i: usize = 0;
        while (i < self.held_approvals.items.len) {
            const h = self.held_approvals.items[i];
            const match_aid = if (approval_id_opt) |aid|
                (if (h.approval_id) |ha| std.mem.eql(u8, ha, aid) else false)
            else
                false;
            const match_run = if (run_id_opt) |rid|
                (if (h.run_id) |hr| std.mem.eql(u8, hr, rid) and std.mem.eql(u8, h.session_id, session_id) else false)
            else
                false;
            if (match_aid or (approval_id_opt == null and match_run)) {
                var old = self.held_approvals.orderedRemove(i);
                old.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
    }

    fn emitNotificationLocked(
        self: *NotificationManager,
        gpa: Allocator,
        kind: nw.NotifyKind,
        session_id: ?[]const u8,
        run_id: ?[]const u8,
        private_title_opt: ?[]const u8,
        now_unix_sec: i64,
        vault_locked: bool,
    ) Allocator.Error!?[]u8 {
        if (self.stopping) return null;
        // Deduplicate: at most one notification per `(kind, run_id)` (e.g. long run started on phone).
        if (run_id) |rid| {
            for (self.notifications.items) |n| {
                if (n.kind == kind) {
                    if (n.run_id) |existing_rid| {
                        if (std.mem.eql(u8, existing_rid, rid)) return null;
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
                if (tr.len > 0) break :blk try self.gpa.dupe(u8, protocol.truncateUtf8(tr, 160));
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
        for (self.held_approvals.items) |*h| {
            if (h.private_title) |pt| {
                std.crypto.secureZero(u8, pt);
                self.gpa.free(pt);
                h.private_title = null;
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

    /// Collects replayable event frames strictly after `after_seq` (skips already-seen
    /// notifications so reconnects never re-fire dismissed alerts). Sets `resync_needed`
    /// if `after_seq` fell behind the oldest slot in the ring OR exceeded `latest` (`#64`).
    pub fn collectReplay(
        self: *NotificationManager,
        gpa: Allocator,
        after_seq: u64,
        vault_locked: bool,
        resync_needed: *bool,
        last_seq_out: *u64,
    ) Allocator.Error![]ReplayFrame {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        resync_needed.* = false;

        const latest = self.next_seq - 1;
        last_seq_out.* = latest;
        if (after_seq > latest) {
            resync_needed.* = true;
            return &.{};
        }
        if (after_seq == latest) return &.{};

        const oldest: u64 = if (latest >= event_ring_cap) latest - event_ring_cap + 1 else 1;
        if (after_seq > 0 and after_seq + 1 < oldest) {
            resync_needed.* = true;
            return &.{};
        }

        const start_seq: u64 = if (after_seq == 0) oldest else after_seq + 1;
        var out: std.ArrayList(ReplayFrame) = .empty;
        errdefer {
            for (out.items) |f| gpa.free(f.json);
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
            try out.append(gpa, .{ .seq = seq, .json = try gpa.dupe(u8, raw) });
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
        if (self.stopping) {
            self.mu.unlock(self.io);
            return;
        }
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
        if (self.stopping) return;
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
pub const dispatch = notify_http.dispatch;

/// Returns current wall-clock Unix timestamp in milliseconds.
pub fn nowUnixMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

test {
    _ = @import("notify_test.zig");
    _ = @import("notify_102_test.zig");
}
