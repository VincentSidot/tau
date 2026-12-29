//! Shared wire types for daemon-wide events (`GET /events`) and user
//! notifications (`GET /notifications`, `POST /notifications/:id/seen`,
//! `GET/PUT /notifications/settings`) (`#56`).

const std = @import("std");

/// Category of user-facing notification emitted by `tau daemon`.
pub const NotifyKind = enum {
    answer_ready,
    approval_needed,
    run_failed,
    agent_done,
    cron_done,

    /// Returns the always-neutral, non-sensitive title safe for lock screens and locked vaults.
    pub fn neutralTitle(self: NotifyKind) []const u8 {
        return switch (self) {
            .answer_ready => "tau has finished",
            .approval_needed => "tau needs your approval",
            .run_failed => "tau run failed",
            .agent_done => "tau background agent finished",
            .cron_done => "tau scheduled job finished",
        };
    }

    /// Default severity level for this notification kind.
    pub fn defaultSeverity(self: NotifyKind) NotifySeverity {
        return switch (self) {
            .answer_ready, .agent_done, .cron_done => .info,
            .approval_needed => .action,
            .run_failed => .@"error",
        };
    }
};

/// Visual urgency tier for interface delivery (web push, desktop toast, bell, voice).
pub const NotifySeverity = enum {
    info,
    action,
    @"error",
};

/// One user-facing notification delivered on `/events` and `GET /notifications` (`#56`).
pub const NotifyPayload = struct {
    id: []const u8,
    kind: NotifyKind,
    session_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    severity: NotifySeverity = .info,
    /// Always-neutral title (safe even when the vault is locked or on a lock screen).
    title: []const u8,
    /// Optional content-bearing title; omitted (`null`) whenever the vault is locked.
    private_title: ?[]const u8 = null,
    ts_ms: i64 = 0,
    seen: bool = false,
};

/// User-configurable notification policy (`GET/PUT /notifications/settings`, `#56`).
pub const NotificationSettings = struct {
    answer_ready: bool = true,
    approval_needed: bool = true,
    run_failed: bool = true,
    agent_done: bool = true,
    cron_done: bool = true,
    /// Optional quiet-hours start hour in local time (0..23; `null` disables quiet hours, `#102`).
    quiet_start_hour: ?u8 = null,
    /// Optional quiet-hours end hour in local time (0..23; supports wrapping midnight e.g. 22..8, `#102`).
    quiet_end_hour: ?u8 = null,
    /// Minimum run duration in seconds before an attached turn triggers `answer_ready` (default 30 s).
    min_duration_s: u32 = 30,

    /// Returns `true` if notifications of `kind` are enabled.
    pub fn isKindEnabled(self: NotificationSettings, kind: NotifyKind) bool {
        return switch (kind) {
            .answer_ready => self.answer_ready,
            .approval_needed => self.approval_needed,
            .run_failed => self.run_failed,
            .agent_done => self.agent_done,
            .cron_done => self.cron_done,
        };
    }

    /// Returns `true` if `hour` (0..23 local time) falls within configured quiet hours (`#102`).
    pub fn isQuietHour(self: NotificationSettings, hour: u8) bool {
        const start = self.quiet_start_hour orelse return false;
        const end = self.quiet_end_hour orelse return false;
        if (start >= 24 or end >= 24) return false;
        if (start == end) return false;
        if (start < end) {
            return hour >= start and hour < end;
        }
        return hour >= start or hour < end;
    }
};

/// Envelope published on `GET /events` (`#48` / `#56`).
/// Carries lightweight daemon-wide state transitions (never raw LLM tokens or tool output).
/// Policy: `--private` (`p-*`) sessions are never announced on `/events`; when the vault
/// is locked, sensitive strings (`title`, `goal`, `command`, `summary`, `private_title`) are omitted.
pub const DaemonEvent = struct {
    seq: u64 = 0,
    epoch: u64 = 0,
    ts_ms: i64 = 0,
    /// Event kind (`session_*`, `run_*`, `approval_*`, `task_*`, `cron_*`, `model_*`, `vram_changed`, `notify`, `notification_seen`, `resync`).
    type: []const u8,
    session_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    approval_id: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
    job_id: ?[]const u8 = null,
    phase: ?[]const u8 = null,
    model: ?[]const u8 = null,
    status: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    ok: ?bool = null,
    duration_ms: ?u64 = null,
    title: ?[]const u8 = null,
    goal: ?[]const u8 = null,
    command: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    notification: ?NotifyPayload = null,
    notification_id: ?[]const u8 = null,
};

/// Response body for `GET /notifications`.
pub const NotificationsListResponse = struct {
    notifications: []const NotifyPayload = &.{},
};

test "notify settings quiet-hours check handles daytime and overnight ranges" {
    const day: NotificationSettings = .{ .quiet_start_hour = 13, .quiet_end_hour = 15 };
    try std.testing.expect(!day.isQuietHour(12));
    try std.testing.expect(day.isQuietHour(13));
    try std.testing.expect(day.isQuietHour(14));
    try std.testing.expect(!day.isQuietHour(15));

    const night: NotificationSettings = .{ .quiet_start_hour = 22, .quiet_end_hour = 7 };
    try std.testing.expect(!night.isQuietHour(21));
    try std.testing.expect(night.isQuietHour(22));
    try std.testing.expect(night.isQuietHour(2));
    try std.testing.expect(!night.isQuietHour(7));
}
