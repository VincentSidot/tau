//! Shared wire types for user-triggered `/loop` (`#28`) and programmable
//! self-modifying `cron/*` scheduler jobs (`#29`).

const std = @import("std");

/// Lifecycle state of an autonomous `/loop` run on a session (`#28`).
pub const LoopStatus = enum {
    idle,
    running,
    done,
    stopped,
    stalled,
    max_iters,
    failed,

    /// Lowercase wire label.
    pub fn label(self: LoopStatus) []const u8 {
        return @tagName(self);
    }
};

/// Request body for `POST /sessions/:id/loop` (`#28`).
pub const LoopStartRequest = struct {
    goal: []const u8,
    images: []const []const u8 = &.{},
    max_iters: ?u32 = null,
    delay_sec: ?u32 = null,
    verify_cmd: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    max_tokens: ?u32 = null,
    /// Interactive approval policy (`"wait"`, `"timeout"`, or `"deny"`, `#44`).
    approvals: ?[]const u8 = null,
    /// Custom approval wait deadline in milliseconds when `approvals == "timeout"` (`#44`).
    approval_timeout_ms: ?u32 = null,
    /// When `true`, client disconnect detaches without cancelling the loop run (`#47`).
    detach: bool = false,
};

/// JSON status snapshot returned by `GET /sessions/:id/loop` (`#28`).
pub const LoopStateResponse = struct {
    session_id: []const u8,
    status: LoopStatus = .idle,
    goal: []const u8 = "",
    iter: u32 = 0,
    max_iters: u32 = 25,
    delay_sec: u32 = 0,
    verify_cmd: ?[]const u8 = null,
    last_verify_output: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    evidence: ?[]const u8 = null,
    notes: []const []const u8 = &.{},
    started_ts: i64 = 0,
    updated_ts: i64 = 0,
};

/// Trigger mechanism for one programmable `cron/*` job (`#29`).
pub const CronTriggerKind = enum {
    interval,
    oneshot,
    cron,
    turns,

    /// Lowercase wire label.
    pub fn label(self: CronTriggerKind) []const u8 {
        return @tagName(self);
    }
};

/// Execution mode for a `cron/*` job (`:eval` zero-LLM Lisp or `:turn` LLM turn).
pub const CronMode = enum {
    eval,
    turn,

    /// Lowercase wire label.
    pub fn label(self: CronMode) []const u8 {
        return @tagName(self);
    }
};

/// Target agent context when `CronMode == .turn`.
pub const CronTarget = enum {
    main,
    subagent,

    /// Lowercase wire label.
    pub fn label(self: CronTarget) []const u8 {
        return @tagName(self);
    }
};

/// Collision policy when a `:turn` cron fires while the main session turn is busy.
pub const CronBusyPolicy = enum {
    skip,
    queue,
    steer,

    /// Lowercase wire label.
    pub fn label(self: CronBusyPolicy) []const u8 {
        return @tagName(self);
    }
};

/// Lifecycle state of a `cron/*` job (`#29`).
pub const CronJobStatus = enum {
    active,
    paused,
    done,
    cancelled,
    errored,

    /// Lowercase wire label.
    pub fn label(self: CronJobStatus) []const u8 {
        return @tagName(self);
    }
};

/// One bounded execution history entry recorded per cron tick (last 20 per job, `#56`).
pub const CronRunRecord = struct {
    iter: u32 = 0,
    ts: i64 = 0,
    duration_ms: u64 = 0,
    ok: bool = true,
    woke: bool = false,
    summary: []const u8 = "",
    @"error": ?[]const u8 = null,
};

/// Full serialized/wire view of one `cron/*` job (persisted in `<sid>.crons.json` and returned by HTTP).
pub const CronJobView = struct {
    id: []const u8,
    session_id: []const u8,
    /// Optional human session title joined by `GET /crons` (omitted when vault is locked).
    session_title: ?[]const u8 = null,
    status: CronJobStatus = .active,
    trigger_kind: CronTriggerKind = .interval,
    every_sec: u32 = 0,
    in_sec: u32 = 0,
    cron_expr: []const u8 = "",
    every_turns: u32 = 0,
    mode: CronMode = .eval,
    target: CronTarget = .main,
    on_busy: CronBusyPolicy = .skip,
    max_iters: u32 = 50,
    iter: u32 = 0,
    consecutive_errors: u32 = 0,
    next_run_ms: i64 = 0,
    last_run_ms: i64 = 0,
    turns_since_run: u32 = 0,
    code: []const u8 = "",
    prompt: []const u8 = "",
    reasoning_effort: ?[]const u8 = null,
    /// Persistent EDN string stored by the job and mutated across runs.
    state_edn: []const u8 = "{}",
    created_ts: i64 = 0,
    history: []const CronRunRecord = &.{},
};

/// Request body for `POST /sessions/:id/crons` (`#29`).
pub const CronCreateRequest = struct {
    id: ?[]const u8 = null,
    every_sec: ?u32 = null,
    in_sec: ?u32 = null,
    cron_expr: ?[]const u8 = null,
    every_turns: ?u32 = null,
    mode: ?CronMode = null,
    target: ?CronTarget = null,
    on_busy: ?CronBusyPolicy = null,
    max_iters: ?u32 = null,
    code: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    state_edn: ?[]const u8 = null,
};

/// Request body for `PATCH /sessions/:id/crons/:job_id` (`#29`).
pub const CronPatchRequest = struct {
    status: ?CronJobStatus = null,
    every_sec: ?u32 = null,
    in_sec: ?u32 = null,
    cron_expr: ?[]const u8 = null,
    every_turns: ?u32 = null,
    mode: ?CronMode = null,
    target: ?CronTarget = null,
    on_busy: ?CronBusyPolicy = null,
    max_iters: ?u32 = null,
    add_iters: ?u32 = null,
    code: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    state_edn: ?[]const u8 = null,
};

/// Response body for `GET /sessions/:id/crons` (`#29`).
pub const CronListResponse = struct {
    jobs: []const CronJobView = &.{},
};

test "autonomy wire types serialize cleanly" {
    const gpa = std.testing.allocator;
    const job: CronJobView = .{
        .id = "watch-1",
        .session_id = "s-1",
        .trigger_kind = .interval,
        .every_sec = 30,
        .mode = .eval,
        .code = "(cron/self)",
        .state_edn = "{:step 1}",
    };
    const body = try std.json.Stringify.valueAlloc(gpa, job, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);
    const parsed = try std.json.parseFromSlice(CronJobView, gpa, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("watch-1", parsed.value.id);
    try std.testing.expectEqual(@as(u32, 30), parsed.value.every_sec);
    try std.testing.expectEqual(CronMode.eval, parsed.value.mode);
}
