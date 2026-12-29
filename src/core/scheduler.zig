//! Programmable, self-modifying `cron/*` scheduler (`#29`) for `tau daemon`:
//! supports interval (`:every`), one-shot (`:in`), 5-field cron (`:cron`), and
//! turn-based (`:every-turns`) triggers, zero-LLM `:eval` mode and `:turn` mode,
//! atomic `<sessions_dir>/<sid>.crons.json` persistence (RAM-only for `--private`),
//! and a single `std.Io.Condition`-driven worker thread (0% idle CPU).

const std = @import("std");
const protocol = @import("protocol");
const cron_expr = @import("cron_expr.zig");
const scheduler_store = @import("scheduler_store.zig");

const autonomy = protocol.autonomy;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.core);

/// Hard cap on active+retained cron jobs per session.
pub const max_jobs_per_session: usize = 16;
/// Minimum allowed interval in seconds for recurring `:every` triggers.
pub const min_interval_sec: u32 = 5;
/// Default max iterations when omitted on job creation.
pub const default_max_iters: u32 = 50;
/// Hard ceiling on `max_iters` per job.
pub const hard_max_iters: u32 = 10_000;
/// Consecutive error threshold before auto-pausing a job.
pub const max_consecutive_errors: u32 = 3;
/// Bounded per-job execution history ring capacity (`#56`: last 20 runs).
pub const max_history_per_job: usize = 20;

/// Result returned by a daemon-provided cron job executor (`:eval` or `:turn`).
pub const ExecOutcome = struct {
    ok: bool = true,
    woke: bool = false,
    wake_msg: ?[]u8 = null,
    summary: ?[]u8 = null,
    error_msg: ?[]u8 = null,

    /// Releases owned outcome strings.
    pub fn deinit(self: *ExecOutcome, gpa: Allocator) void {
        if (self.wake_msg) |m| gpa.free(m);
        if (self.summary) |s| gpa.free(s);
        if (self.error_msg) |e| gpa.free(e);
    }
};

/// Transport/engine callbacks installed by `tau daemon` (or mock tests) to run due jobs.
pub const ExecutorBridge = struct {
    ctx: *anyopaque,
    execEvalFn: *const fn (ctx: *anyopaque, gpa: Allocator, session_id: []const u8, job_id: []const u8, code: []const u8) ExecOutcome,
    execTurnFn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        session_id: []const u8,
        job_id: []const u8,
        target: autonomy.CronTarget,
        on_busy: autonomy.CronBusyPolicy,
        prompt: []const u8,
        reasoning_effort: ?[]const u8,
    ) ExecOutcome,
    onWakeFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, job_id: []const u8, msg: []const u8) void = null,
    onVoidSyncFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, view_text: []const u8) void = null,
    onFiredFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, job_id: []const u8) void = null,
    onDoneFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, job_id: []const u8, ok: bool, duration_ms: u64, summary: []const u8) void = null,
};

/// Errors returned by `CronScheduler` mutation APIs.
pub const CronError = error{
    OutOfMemory,
    JobNotFound,
    TooManyJobs,
    InvalidSchedule,
    InvalidJobId,
    MissingAction,
};

/// Arena-owned list of `CronJobView` snapshots.
pub const OwnedCronList = struct {
    arena: std.heap.ArenaAllocator,
    jobs: []const autonomy.CronJobView,

    /// Releases all cloned job views.
    pub fn deinit(self: *OwnedCronList) void {
        self.arena.deinit();
    }
};

/// Arena-owned single `CronJobView` snapshot.
pub const OwnedCronView = struct {
    arena: std.heap.ArenaAllocator,
    job: autonomy.CronJobView,

    /// Releases all cloned strings and history records.
    pub fn deinit(self: *OwnedCronView) void {
        self.arena.deinit();
    }
};

/// Owned run history record inside `CronJob`.
pub const RunRecordOwned = struct {
    iter: u32,
    ts: i64,
    duration_ms: u64 = 0,
    ok: bool,
    woke: bool,
    summary: []u8,
    error_msg: ?[]u8 = null,

    /// Releases the owned summary and optional error strings.
    pub fn deinit(self: *RunRecordOwned, gpa: Allocator) void {
        gpa.free(self.summary);
        if (self.error_msg) |e| gpa.free(e);
    }
};

/// Internal mutable cron job state managed by `CronScheduler`.
pub const CronJob = struct {
    id: []u8,
    session_id: []u8,
    status: autonomy.CronJobStatus = .active,
    trigger_kind: autonomy.CronTriggerKind = .interval,
    every_sec: u32 = 0,
    in_sec: u32 = 0,
    cron_str: []u8,
    every_turns: u32 = 0,
    mode: autonomy.CronMode = .eval,
    target: autonomy.CronTarget = .main,
    on_busy: autonomy.CronBusyPolicy = .skip,
    max_iters: u32 = default_max_iters,
    iter: u32 = 0,
    consecutive_errors: u32 = 0,
    next_run_ms: i64 = 0,
    last_run_ms: i64 = 0,
    turns_since_run: u32 = 0,
    code: []u8,
    prompt: []u8,
    reasoning_effort: ?[]u8 = null,
    state_edn: []u8,
    created_ts: i64 = 0,
    in_flight: bool = false,
    history: std.ArrayList(RunRecordOwned) = .empty,

    /// Releases all owned buffers and history entries.
    pub fn deinit(self: *CronJob, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.session_id);
        gpa.free(self.cron_str);
        gpa.free(self.code);
        gpa.free(self.prompt);
        if (self.reasoning_effort) |r| gpa.free(r);
        gpa.free(self.state_edn);
        for (self.history.items) |*h| h.deinit(gpa);
        self.history.deinit(gpa);
    }

    fn toView(self: *const CronJob, a: Allocator) Allocator.Error!autonomy.CronJobView {
        const hist = try a.alloc(autonomy.CronRunRecord, self.history.items.len);
        for (self.history.items, 0..) |h, i| {
            hist[i] = .{
                .iter = h.iter,
                .ts = h.ts,
                .duration_ms = h.duration_ms,
                .ok = h.ok,
                .woke = h.woke,
                .summary = try a.dupe(u8, h.summary),
                .@"error" = if (h.error_msg) |e| try a.dupe(u8, e) else null,
            };
        }
        return .{
            .id = try a.dupe(u8, self.id),
            .session_id = try a.dupe(u8, self.session_id),
            .status = self.status,
            .trigger_kind = self.trigger_kind,
            .every_sec = self.every_sec,
            .in_sec = self.in_sec,
            .cron_expr = try a.dupe(u8, self.cron_str),
            .every_turns = self.every_turns,
            .mode = self.mode,
            .target = self.target,
            .on_busy = self.on_busy,
            .max_iters = self.max_iters,
            .iter = self.iter,
            .consecutive_errors = self.consecutive_errors,
            .next_run_ms = self.next_run_ms,
            .last_run_ms = self.last_run_ms,
            .turns_since_run = self.turns_since_run,
            .code = try a.dupe(u8, self.code),
            .prompt = try a.dupe(u8, self.prompt),
            .reasoning_effort = if (self.reasoning_effort) |r| try a.dupe(u8, r) else null,
            .state_edn = try a.dupe(u8, self.state_edn),
            .created_ts = self.created_ts,
            .history = hist,
        };
    }

    /// Computes the next scheduled Unix epoch timestamp (ms) after `now_ms`.
    pub fn computeNextRunMs(self: *const CronJob, now_ms: i64) i64 {
        return switch (self.trigger_kind) {
            .interval => now_ms +| @as(i64, @max(self.every_sec, min_interval_sec)) * 1000,
            .oneshot => now_ms +| @as(i64, @max(self.in_sec, 1)) * 1000,
            .cron => blk: {
                const expr = cron_expr.CronExpr.parse(self.cron_str) catch break :blk 0;
                const next_sec = expr.nextAfter(@divFloor(now_ms, 1000)) orelse break :blk 0;
                break :blk next_sec * 1000;
            },
            .turns => 0,
        };
    }
};

const DueDispatch = struct {
    session_id: []u8,
    job_id: []u8,
    mode: autonomy.CronMode,
    target: autonomy.CronTarget,
    on_busy: autonomy.CronBusyPolicy,
    code: []u8,
    prompt: []u8,
    reasoning_effort: ?[]u8,

    fn deinit(self: *DueDispatch, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.job_id);
        gpa.free(self.code);
        gpa.free(self.prompt);
        if (self.reasoning_effort) |r| gpa.free(r);
    }
};

/// Daemon-lifetime persistent scheduler managing all `cron/*` jobs (`#29`).
pub const CronScheduler = struct {
    gpa: Allocator,
    io: std.Io,
    sessions_dir: []u8,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    jobs: std.ArrayList(CronJob) = .empty,
    next_seq: u32 = 1,
    bridge: ?ExecutorBridge = null,
    stopping: bool = false,
    worker: ?std.Thread = null,

    /// Initializes the scheduler bound to `sessions_dir` (for `<sid>.crons.json` persistence).
    pub fn init(gpa: Allocator, io: std.Io, sessions_dir: []const u8) Allocator.Error!CronScheduler {
        return .{
            .gpa = gpa,
            .io = io,
            .sessions_dir = try gpa.dupe(u8, sessions_dir),
        };
    }

    /// Stops and joins the background worker thread and frees all job records.
    pub fn deinit(self: *CronScheduler) void {
        self.stopWorker();
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.jobs.items) |*j| j.deinit(self.gpa);
        self.jobs.deinit(self.gpa);
        self.gpa.free(self.sessions_dir);
    }

    /// Attaches daemon execution callbacks (`:eval`, `:turn`, wake, `/void/self/cron` sync).
    pub fn setBridge(self: *CronScheduler, bridge: ExecutorBridge) void {
        self.mu.lockUncancelable(self.io);
        self.bridge = bridge;
        self.mu.unlock(self.io);
        self.cond.signal(self.io);
    }

    /// Spawns the single `std.Io.Condition`-driven scheduler thread (idempotent).
    pub fn startWorker(self: *CronScheduler) void {
        self.mu.lockUncancelable(self.io);
        if (self.worker != null) {
            self.mu.unlock(self.io);
            return;
        }
        self.stopping = false;
        self.mu.unlock(self.io);
        self.worker = std.Thread.spawn(.{}, workerLoop, .{self}) catch |err| {
            log.warn("failed to start CronScheduler worker: {t}", .{err});
            return;
        };
    }

    /// Stops and joins the background scheduler thread cleanly.
    pub fn stopWorker(self: *CronScheduler) void {
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        const thr = self.worker;
        self.worker = null;
        self.mu.unlock(self.io);
        self.cond.broadcast(self.io);
        if (thr) |t| t.join();
    }

    /// Loads persisted `<sid>.crons.json` files from `sessions_dir` on daemon startup.
    pub fn loadAllFromDisk(self: *CronScheduler) void {
        scheduler_store.loadAllFromDisk(self);
    }

    /// Creates a new cron job on `session_id`, persists it, and wakes the scheduler thread.
    pub fn createJob(
        self: *CronScheduler,
        gpa: Allocator,
        session_id: []const u8,
        req: autonomy.CronCreateRequest,
    ) CronError!OwnedCronView {
        const now_ms = nowUnixMs(self.io);
        const mode: autonomy.CronMode = req.mode orelse if (req.code != null and req.code.?.len > 0) .eval else .turn;
        const code = req.code orelse "";
        const prompt = req.prompt orelse "";
        if (mode == .eval and std.mem.trim(u8, code, " \t\r\n").len == 0) return error.MissingAction;
        if (mode == .turn and std.mem.trim(u8, prompt, " \t\r\n").len == 0) return error.MissingAction;

        const trig = try resolveTrigger(req.every_sec, req.in_sec, req.cron_expr, req.every_turns);

        self.mu.lockUncancelable(self.io);
        var unlocked = false;
        errdefer if (!unlocked) self.mu.unlock(self.io);

        if (self.sessionJobCountLocked(session_id) >= max_jobs_per_session) return error.TooManyJobs;

        const id_owned = if (req.id) |raw_id| blk: {
            const clean = std.mem.trim(u8, raw_id, " \t\r\n");
            if (clean.len == 0 or clean.len > 48) return error.InvalidJobId;
            if (self.findJobIndexLocked(session_id, clean) != null) return error.InvalidJobId;
            break :blk try self.gpa.dupe(u8, clean);
        } else blk: {
            const seq = self.next_seq;
            self.next_seq += 1;
            break :blk try self.gpa.print("cron-{d}", .{seq});
        };
        errdefer self.gpa.free(id_owned);

        const sid_dup = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid_dup);
        const cron_dup = try self.gpa.dupe(u8, trig.cron_expr);
        errdefer self.gpa.free(cron_dup);
        const code_dup = try self.gpa.dupe(u8, code);
        errdefer self.gpa.free(code_dup);
        const prompt_dup = try self.gpa.dupe(u8, prompt);
        errdefer self.gpa.free(prompt_dup);
        const re_dup = if (req.reasoning_effort) |r| try self.gpa.dupe(u8, r) else null;
        errdefer if (re_dup) |r| self.gpa.free(r);
        const state_dup = try self.gpa.dupe(u8, req.state_edn orelse "{}");
        errdefer self.gpa.free(state_dup);

        const max_iters: u32 = if (trig.kind == .oneshot)
            @min(req.max_iters orelse 1, hard_max_iters)
        else
            @max(@as(u32, 1), @min(req.max_iters orelse default_max_iters, hard_max_iters));

        var job: CronJob = .{
            .id = id_owned,
            .session_id = sid_dup,
            .status = .active,
            .trigger_kind = trig.kind,
            .every_sec = trig.every_sec,
            .in_sec = trig.in_sec,
            .cron_str = cron_dup,
            .every_turns = trig.every_turns,
            .mode = mode,
            .target = req.target orelse .main,
            .on_busy = req.on_busy orelse .skip,
            .max_iters = max_iters,
            .code = code_dup,
            .prompt = prompt_dup,
            .reasoning_effort = re_dup,
            .state_edn = state_dup,
            .created_ts = @divFloor(now_ms, 1000),
        };
        job.next_run_ms = job.computeNextRunMs(now_ms);
        try self.jobs.append(self.gpa, job);

        var view = try self.makeOwnedViewLocked(gpa, &self.jobs.items[self.jobs.items.len - 1]);
        errdefer view.deinit();
        const persist_json = self.serializeSessionLocked(session_id) catch null;
        const void_text = self.formatVoidSummaryLocked(session_id) catch null;
        const bridge_copy = self.bridge;
        self.mu.unlock(self.io);
        unlocked = true;

        self.writePersistAndSync(session_id, persist_json, void_text, bridge_copy);
        self.cond.signal(self.io);
        return view;
    }

    /// Dynamically updates an existing job's schedule, iterations, code/prompt, state, or status.
    pub fn updateJob(
        self: *CronScheduler,
        gpa: Allocator,
        session_id: []const u8,
        job_id: []const u8,
        patch: autonomy.CronPatchRequest,
    ) CronError!OwnedCronView {
        const now_ms = nowUnixMs(self.io);

        self.mu.lockUncancelable(self.io);
        var unlocked = false;
        errdefer if (!unlocked) self.mu.unlock(self.io);

        const idx = self.findJobIndexLocked(session_id, job_id) orelse return error.JobNotFound;
        const job = &self.jobs.items[idx];

        var sched_changed = false;
        if (patch.every_sec != null or patch.in_sec != null or patch.cron_expr != null or patch.every_turns != null) {
            const trig = try resolveTrigger(patch.every_sec, patch.in_sec, patch.cron_expr, patch.every_turns);
            const cron_dup = try self.gpa.dupe(u8, trig.cron_expr);
            self.gpa.free(job.cron_str);
            job.cron_str = cron_dup;
            job.trigger_kind = trig.kind;
            job.every_sec = trig.every_sec;
            job.in_sec = trig.in_sec;
            job.every_turns = trig.every_turns;
            job.turns_since_run = 0;
            sched_changed = true;
        }
        if (patch.mode) |m| job.mode = m;
        if (patch.target) |t| job.target = t;
        if (patch.on_busy) |b| job.on_busy = b;
        if (patch.max_iters) |mi| job.max_iters = @max(@as(u32, 1), @min(mi, hard_max_iters));
        if (patch.add_iters) |ai| job.max_iters = @min(job.max_iters +| ai, hard_max_iters);
        if (patch.code) |c| {
            const dup = try self.gpa.dupe(u8, c);
            self.gpa.free(job.code);
            job.code = dup;
        }
        if (patch.prompt) |p| {
            const dup = try self.gpa.dupe(u8, p);
            self.gpa.free(job.prompt);
            job.prompt = dup;
        }
        if (patch.reasoning_effort) |r| {
            const dup = try self.gpa.dupe(u8, r);
            if (job.reasoning_effort) |old| self.gpa.free(old);
            job.reasoning_effort = dup;
        }
        if (patch.state_edn) |s| {
            const dup = try self.gpa.dupe(u8, s);
            self.gpa.free(job.state_edn);
            job.state_edn = dup;
        }
        if (patch.status) |st| {
            job.status = st;
            if (st == .active) {
                job.consecutive_errors = 0;
                sched_changed = true;
            }
        }
        if (sched_changed and job.status == .active) {
            job.next_run_ms = job.computeNextRunMs(now_ms);
        }

        var view = try self.makeOwnedViewLocked(gpa, job);
        errdefer view.deinit();
        const persist_json = self.serializeSessionLocked(session_id) catch null;
        const void_text = self.formatVoidSummaryLocked(session_id) catch null;
        const bridge_copy = self.bridge;
        self.mu.unlock(self.io);
        unlocked = true;

        self.writePersistAndSync(session_id, persist_json, void_text, bridge_copy);
        self.cond.signal(self.io);
        return view;
    }

    /// Cancels and removes `job_id` from `session_id` (returns `false` if not found).
    pub fn cancelJob(self: *CronScheduler, session_id: []const u8, job_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        const idx = self.findJobIndexLocked(session_id, job_id) orelse {
            self.mu.unlock(self.io);
            return false;
        };
        var removed = self.jobs.swapRemove(idx);
        removed.deinit(self.gpa);
        const persist_json = self.serializeSessionLocked(session_id) catch null;
        const void_text = self.formatVoidSummaryLocked(session_id) catch null;
        const bridge_copy = self.bridge;
        self.mu.unlock(self.io);

        self.writePersistAndSync(session_id, persist_json, void_text, bridge_copy);
        self.cond.signal(self.io);
        return true;
    }

    /// Removes all jobs for `session_id` and deletes `<sid>.crons.json` (called on `DELETE /sessions/:id`).
    pub fn deleteSession(self: *CronScheduler, session_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            if (std.mem.eql(u8, self.jobs.items[i].session_id, session_id)) {
                var removed = self.jobs.swapRemove(i);
                removed.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
        self.mu.unlock(self.io);
        scheduler_store.deleteSessionCronsFile(self.gpa, self.io, self.sessions_dir, session_id);
    }

    /// Lists all jobs owned by `session_id`.
    pub fn listJobs(self: *CronScheduler, gpa: Allocator, session_id: []const u8) Allocator.Error!OwnedCronList {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var out: std.ArrayList(autonomy.CronJobView) = .empty;
        errdefer out.deinit(a);
        for (self.jobs.items) |*j| {
            if (std.mem.eql(u8, j.session_id, session_id)) {
                try out.append(a, try j.toView(a));
            }
        }
        return .{ .arena = arena, .jobs = try out.toOwnedSlice(a) };
    }

    /// Lists all scheduled jobs across every session (`GET /crons`, `#56`).
    pub fn listAllJobs(self: *CronScheduler, gpa: Allocator) Allocator.Error!OwnedCronList {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var out: std.ArrayList(autonomy.CronJobView) = .empty;
        errdefer out.deinit(a);
        for (self.jobs.items) |*j| {
            try out.append(a, try j.toView(a));
        }
        return .{ .arena = arena, .jobs = try out.toOwnedSlice(a) };
    }

    /// Finds the owning `session_id` for a global `job_id` (caller frees returned slice, `#56`).
    pub fn findSessionForJob(self: *CronScheduler, gpa: Allocator, job_id: []const u8) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.jobs.items) |j| {
            if (std.mem.eql(u8, j.id, job_id)) {
                return try gpa.dupe(u8, j.session_id);
            }
        }
        return null;
    }

    /// Returns one job snapshot by ID, or `null` if absent.
    pub fn getJob(self: *CronScheduler, gpa: Allocator, session_id: []const u8, job_id: []const u8) Allocator.Error!?OwnedCronView {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findJobIndexLocked(session_id, job_id) orelse return null;
        return try self.makeOwnedViewLocked(gpa, &self.jobs.items[idx]);
    }

    /// Returns count of `.active` jobs for `session_id` (used for status bar badges).
    pub fn activeCount(self: *CronScheduler, session_id: []const u8) u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var count: u32 = 0;
        for (self.jobs.items) |j| {
            if (j.status == .active and std.mem.eql(u8, j.session_id, session_id)) count += 1;
        }
        return count;
    }

    /// Returns `true` when `session_id` has any scheduled job (active, paused, or finished, `#104`).
    pub fn hasAnyJob(self: *CronScheduler, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.jobs.items) |j| {
            if (std.mem.eql(u8, j.session_id, session_id)) return true;
        }
        return false;
    }

    /// Advances turn counters for `:every-turns` jobs on `session_id` and schedules any that reached their cadence.
    pub fn onSessionTurnCompleted(self: *CronScheduler, session_id: []const u8) void {
        const now_ms = nowUnixMs(self.io);
        var any_due = false;
        self.mu.lockUncancelable(self.io);
        for (self.jobs.items) |*j| {
            if (j.status != .active or j.in_flight or j.trigger_kind != .turns) continue;
            if (!std.mem.eql(u8, j.session_id, session_id)) continue;
            j.turns_since_run += 1;
            if (j.turns_since_run >= @max(j.every_turns, 1)) {
                j.turns_since_run = 0;
                j.next_run_ms = now_ms;
                any_due = true;
            }
        }
        self.mu.unlock(self.io);
        if (any_due) self.cond.signal(self.io);
    }

    /// Synchronously executes all jobs due at or before `now_ms` (used by worker thread and deterministic unit tests).
    pub fn tickDueAt(self: *CronScheduler, now_ms: i64) u32 {
        var executed: u32 = 0;
        while (self.claimNextDueJob(now_ms)) |disp_val| {
            var disp = disp_val;
            defer disp.deinit(self.gpa);
            self.executeClaimed(&disp, now_ms);
            executed += 1;
        }
        return executed;
    }

    fn workerLoop(self: *CronScheduler) void {
        while (true) {
            const now_ms = nowUnixMs(self.io);
            _ = self.tickDueAt(now_ms);

            self.mu.lockUncancelable(self.io);
            if (self.stopping) {
                self.mu.unlock(self.io);
                return;
            }
            const next_ms = self.earliestNextRunMsLocked();
            if (next_ms) |target| {
                const now2 = nowUnixMs(self.io);
                if (target <= now2) {
                    self.mu.unlock(self.io);
                    continue;
                }
                const wait_ms: i64 = @min(target - now2, 30_000);
                self.cond.waitTimeout(self.io, &self.mu, .{
                    .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake },
                }) catch |err| {
                    log.debug("scheduler waitTimeout woke: {t}", .{err});
                };
            } else {
                self.cond.waitUncancelable(self.io, &self.mu);
            }
            self.mu.unlock(self.io);
        }
    }

    fn claimNextDueJob(self: *CronScheduler, now_ms: i64) ?DueDispatch {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.bridge == null) return null;
        for (self.jobs.items) |*j| {
            if (j.status != .active or j.in_flight) continue;
            if (j.next_run_ms <= 0 or j.next_run_ms > now_ms) continue;
            j.in_flight = true;
            return .{
                .session_id = self.gpa.dupe(u8, j.session_id) catch {
                    j.in_flight = false;
                    return null;
                },
                .job_id = self.gpa.dupe(u8, j.id) catch {
                    j.in_flight = false;
                    return null;
                },
                .mode = j.mode,
                .target = j.target,
                .on_busy = j.on_busy,
                .code = self.gpa.dupe(u8, j.code) catch {
                    j.in_flight = false;
                    return null;
                },
                .prompt = self.gpa.dupe(u8, j.prompt) catch {
                    j.in_flight = false;
                    return null;
                },
                .reasoning_effort = if (j.reasoning_effort) |r| (self.gpa.dupe(u8, r) catch null) else null,
            };
        }
        return null;
    }

    fn executeClaimed(self: *CronScheduler, disp: *const DueDispatch, now_ms: i64) void {
        self.mu.lockUncancelable(self.io);
        const bridge = self.bridge;
        self.mu.unlock(self.io);
        const br = bridge orelse return;

        if (br.onFiredFn) |fired_fn| {
            fired_fn(br.ctx, disp.session_id, disp.job_id);
        }
        const t0_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        var outcome: ExecOutcome = switch (disp.mode) {
            .eval => br.execEvalFn(br.ctx, self.gpa, disp.session_id, disp.job_id, disp.code),
            .turn => br.execTurnFn(br.ctx, self.gpa, disp.session_id, disp.job_id, disp.target, disp.on_busy, disp.prompt, disp.reasoning_effort),
        };
        defer outcome.deinit(self.gpa);
        const elapsed_ns = std.Io.Clock.awake.now(self.io).nanoseconds - t0_ns;
        const dur_ms: u64 = if (elapsed_ns > 0) @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms)) else 0;
        const summary_str: []const u8 = outcome.summary orelse if (outcome.ok) "ok" else "error";

        self.mu.lockUncancelable(self.io);
        if (self.findJobIndexLocked(disp.session_id, disp.job_id)) |idx| {
            const j = &self.jobs.items[idx];
            j.in_flight = false;
            j.iter += 1;
            j.last_run_ms = now_ms;
            if (outcome.ok) {
                j.consecutive_errors = 0;
            } else {
                j.consecutive_errors += 1;
            }
            if (j.history.items.len >= max_history_per_job) {
                var dropped = j.history.orderedRemove(0);
                dropped.deinit(self.gpa);
            }
            const sum_dup = self.gpa.dupe(u8, summary_str) catch null;
            const err_dup: ?[]u8 = if (outcome.error_msg) |em|
                (self.gpa.dupe(u8, em) catch null)
            else if (!outcome.ok)
                (self.gpa.dupe(u8, summary_str) catch null)
            else
                null;
            if (sum_dup) |s| {
                j.history.append(self.gpa, .{
                    .iter = j.iter,
                    .ts = @divFloor(now_ms, 1000),
                    .duration_ms = dur_ms,
                    .ok = outcome.ok,
                    .woke = outcome.woke,
                    .summary = s,
                    .error_msg = err_dup,
                }) catch {
                    self.gpa.free(s);
                    if (err_dup) |ed| self.gpa.free(ed);
                };
            } else if (err_dup) |ed| {
                self.gpa.free(ed);
            }
            // Note: job may have self-cancelled, self-paused, or self-updated during execution!
            if (j.status == .active) {
                if (j.consecutive_errors >= max_consecutive_errors) {
                    j.status = .errored;
                    j.next_run_ms = 0;
                } else if (j.iter >= j.max_iters or j.trigger_kind == .oneshot) {
                    j.status = .done;
                    j.next_run_ms = 0;
                } else {
                    j.next_run_ms = j.computeNextRunMs(now_ms);
                }
            }
        }
        const persist_json = self.serializeSessionLocked(disp.session_id) catch null;
        const void_text = self.formatVoidSummaryLocked(disp.session_id) catch null;
        self.mu.unlock(self.io);

        self.writePersistAndSync(disp.session_id, persist_json, void_text, br);
        if (br.onDoneFn) |done_fn| {
            done_fn(br.ctx, disp.session_id, disp.job_id, outcome.ok, dur_ms, summary_str);
        }
        if (outcome.woke) {
            if (br.onWakeFn) |wake_fn| {
                wake_fn(br.ctx, disp.session_id, disp.job_id, outcome.wake_msg orelse "cron wake");
            }
        }
    }

    fn earliestNextRunMsLocked(self: *const CronScheduler) ?i64 {
        var best: ?i64 = null;
        for (self.jobs.items) |j| {
            if (j.status != .active or j.in_flight or j.next_run_ms <= 0) continue;
            if (best == null or j.next_run_ms < best.?) best = j.next_run_ms;
        }
        return best;
    }

    fn sessionJobCountLocked(self: *const CronScheduler, session_id: []const u8) usize {
        var n: usize = 0;
        for (self.jobs.items) |j| {
            if (std.mem.eql(u8, j.session_id, session_id)) n += 1;
        }
        return n;
    }

    /// Returns `true` when `(session_id, job_id)` exists (caller must hold `self.mu`).
    pub fn hasJobLocked(self: *const CronScheduler, session_id: []const u8, job_id: []const u8) bool {
        return self.findJobIndexLocked(session_id, job_id) != null;
    }

    fn findJobIndexLocked(self: *const CronScheduler, session_id: []const u8, job_id: []const u8) ?usize {
        for (self.jobs.items, 0..) |j, i| {
            if (std.mem.eql(u8, j.session_id, session_id) and std.mem.eql(u8, j.id, job_id)) return i;
        }
        return null;
    }

    fn makeOwnedViewLocked(_: *CronScheduler, gpa: Allocator, job: *const CronJob) Allocator.Error!OwnedCronView {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const view = try job.toView(arena.allocator());
        return .{ .arena = arena, .job = view };
    }

    fn serializeSessionLocked(self: *const CronScheduler, session_id: []const u8) Allocator.Error!?[]u8 {
        if (protocol.isPrivateSessionId(session_id)) return null;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(autonomy.CronJobView) = .empty;
        errdefer list.deinit(a);
        for (self.jobs.items) |*j| {
            if (std.mem.eql(u8, j.session_id, session_id)) {
                try list.append(a, try j.toView(a));
            }
        }
        const body = try std.json.Stringify.valueAlloc(self.gpa, autonomy.CronListResponse{
            .jobs = list.items,
        }, .{ .emit_null_optional_fields = false });
        return body;
    }

    fn formatVoidSummaryLocked(self: *const CronScheduler, session_id: []const u8) Allocator.Error![]u8 {
        return scheduler_store.formatVoidSummary(self.gpa, self.jobs.items, session_id);
    }

    fn writePersistAndSync(
        self: *CronScheduler,
        session_id: []const u8,
        persist_json: ?[]u8,
        void_text: ?[]u8,
        bridge_opt: ?ExecutorBridge,
    ) void {
        if (persist_json) |body| {
            defer self.gpa.free(body);
            scheduler_store.writeSessionCronsAtomic(self.gpa, self.io, self.sessions_dir, session_id, body);
        }
        if (void_text) |vt| {
            defer self.gpa.free(vt);
            if (bridge_opt) |br| {
                if (br.onVoidSyncFn) |sync_fn| sync_fn(br.ctx, session_id, vt);
            }
        }
    }
};

const ResolvedTrigger = struct {
    kind: autonomy.CronTriggerKind,
    every_sec: u32 = 0,
    in_sec: u32 = 0,
    cron_expr: []const u8 = "",
    every_turns: u32 = 0,
};

fn resolveTrigger(every_sec: ?u32, in_sec: ?u32, expr: ?[]const u8, every_turns: ?u32) CronError!ResolvedTrigger {
    if (expr) |ce| {
        const trimmed = std.mem.trim(u8, ce, " \t\r\n");
        if (trimmed.len > 0) {
            _ = cron_expr.CronExpr.parse(trimmed) catch return error.InvalidSchedule;
            return .{ .kind = .cron, .cron_expr = trimmed };
        }
    }
    if (every_turns) |et| {
        if (et == 0) return error.InvalidSchedule;
        return .{ .kind = .turns, .every_turns = et };
    }
    if (in_sec) |is| {
        if (is == 0) return error.InvalidSchedule;
        return .{ .kind = .oneshot, .in_sec = is };
    }
    if (every_sec) |es| {
        if (es < min_interval_sec) return error.InvalidSchedule;
        return .{ .kind = .interval, .every_sec = es };
    }
    return error.InvalidSchedule;
}

fn nowUnixMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}
