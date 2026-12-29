//! Thread-safe background sub-agent task manager for `delegate_async`,
//! `task_status`, `cancel_task`, and `task_done` SSE event delivery.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");
const te = @import("task_entry.zig");
const task_tools = @import("task_tools.zig");

const log = std.log.scoped(.tasks);
const Allocator = std.mem.Allocator;

/// Default maximum number of completed tasks retained in memory.
/// Running tasks are never evicted.
pub const default_max_completed: usize = 256;

/// Default maximum number of `task_done` events retained in the event ring.
pub const default_max_events: usize = 256;

/// Hard cap on nested multi-agent spawn depth (`main -> 1 -> 2`).
pub const max_agent_depth: u8 = 2;

/// Default hard cap on concurrently active sub-agents (`#23`).
pub const max_active_agents: u32 = 4;

/// Re-exported arena-owned list of task snapshots.
pub const OwnedTaskList = te.OwnedTaskList;
/// Re-exported arena-owned single task snapshot.
pub const OwnedTaskInfo = te.OwnedTaskInfo;
/// Re-exported arena-owned batch of `task_done` / `task_progress` events.
pub const OwnedTaskEvents = te.OwnedTaskEvents;
/// Re-exported errors returned while spawning a delegated background task.
pub const SpawnError = te.SpawnError;
/// Re-exported delivery outcome for `TaskManager.sendMessage`.
pub const SendMessageOutcome = te.SendMessageOutcome;
/// Re-exported multi-agent spawn configuration (`#23`).
pub const AgentSpawnConfig = te.AgentSpawnConfig;
/// Re-exported per-agent telemetry metadata (`#23`).
pub const AgentMeta = te.AgentMeta;

/// Outcome returned by `TaskManager.extend` (`#50`).
pub const ExtendOutcome = enum {
    extended,
    not_found,
    already_running,
    cannot_extend,
    too_many_active,
};

const TaskEntry = te.TaskEntry;
const EventRing = te.EventRing;
const parseTaskId = te.parseTaskId;
const cloneEntryInfo = te.cloneEntryInfo;

const max_recent_actions: usize = 8;
const max_preliminary_reports: usize = 8;
const max_inbox_messages: usize = 8;

const WorkerArgs = struct {
    manager: *TaskManager,
    engine: *core.Engine,
    entry: *TaskEntry,
    client: llm.Client,
    max_steps: u32,
};

/// Owns and coordinates background `thinking=high` sub-agent explorations spawned
/// via `delegate_async` so real-time voice turns (`thinking=off`) never block.
pub const TaskManager = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    next_id: u64 = 0,
    next_event_seq: u64 = 1,
    max_completed: usize = default_max_completed,
    completed_count: usize = 0,
    pending_reap: std.atomic.Value(usize) = .init(0),
    entries_by_id: std.AutoHashMapUnmanaged(u64, *TaskEntry) = .empty,
    entry_order: std.ArrayList(*TaskEntry) = .empty,
    events: EventRing = .{ .cap = default_max_events },
    event_hook: ?te.TaskEventHook = null,
    progress_hook: ?te.TaskProgressHook = null,

    /// Installs an optional daemon event callback for `task_started|task_progress|task_done` (`#64`).
    pub fn setEventHook(self: *TaskManager, hook: te.TaskEventHook) void {
        self.mu.lockUncancelable(self.io);
        self.event_hook = hook;
        self.mu.unlock(self.io);
    }

    /// Installs an optional daemon live-progress callback for sub-agent `.progress` events (`#100`).
    pub fn setProgressHook(self: *TaskManager, hook: te.TaskProgressHook) void {
        self.mu.lockUncancelable(self.io);
        self.progress_hook = hook;
        self.mu.unlock(self.io);
    }

    /// Records the latest live `.progress` snapshot on `entry` and notifies any daemon listener (`#100`).
    pub fn recordLiveProgressEntry(self: *TaskManager, entry: *TaskEntry, raw: protocol.LiveProgress) void {
        var p = raw.normalized();
        p.task_id = entry.id;
        const ev = protocol.progressTurnEvent(p);
        const json = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch return;
        self.mu.lockUncancelable(self.io);
        if (entry.current_progress_json) |old| self.gpa.free(old);
        entry.current_progress_json = json;
        entry.progress_gen += 1;
        const phook = self.progress_hook;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        if (phook) |h| h.onProgressFn(h.ctx, entry.session_id, ev);
    }

    /// Snapshots serialized `.progress` JSON of all running sub-agents for `session_id` (`#100`).
    pub fn snapshotRunningProgressAlloc(self: *TaskManager, gpa: Allocator, session_id: []const u8) Allocator.Error![][]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return te.snapshotSessionProgressAlloc(gpa, self.entry_order.items, session_id);
    }

    fn emitTaskHook(self: *TaskManager, ev_type: []const u8, session_id: []const u8, task_id: []const u8, goal_opt: ?[]const u8, status_opt: ?[]const u8) void {
        self.mu.lockUncancelable(self.io);
        const hook = self.event_hook;
        self.mu.unlock(self.io);
        if (hook) |h| h.onEventFn(h.ctx, ev_type, session_id, task_id, goal_opt, status_opt);
    }

    /// Initializes an empty `TaskManager` with default retention limits.
    pub fn init(gpa: Allocator, io: std.Io) TaskManager {
        return initWithLimits(gpa, io, default_max_completed, default_max_events);
    }

    /// Initializes an empty `TaskManager` with custom retention limits for
    /// completed tasks and `task_done` events.
    pub fn initWithLimits(
        gpa: Allocator,
        io: std.Io,
        max_completed: usize,
        max_events: usize,
    ) TaskManager {
        return .{
            .gpa = gpa,
            .io = io,
            .max_completed = max_completed,
            .events = .{ .cap = max_events },
        };
    }

    /// Cancels all running background workers, joins their threads, and frees all memory.
    pub fn deinit(self: *TaskManager) void {
        while (true) {
            var batch: [32]std.Thread = undefined;
            var count: usize = 0;

            self.mu.lockUncancelable(self.io);
            for (self.entry_order.items) |entry| {
                entry.cancel_flag.store(true, .release);
                if (entry.thread) |th| {
                    batch[count] = th;
                    count += 1;
                    entry.thread = null;
                    if (count == batch.len) break;
                }
            }
            self.mu.unlock(self.io);

            for (batch[0..count]) |th| th.join();
            if (count == 0) break;
        }

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.events.deinit(self.gpa);
        for (self.entry_order.items) |entry| entry.release(self.gpa);
        self.entry_order.deinit(self.gpa);
        self.entries_by_id.deinit(self.gpa);
        self.completed_count = 0;
        self.pending_reap.store(0, .release);
    }

    /// Joins any worker threads whose tasks have reached a terminal state, then
    /// evicts excess completed entries beyond `max_completed`. Safe to call from
    /// any non-worker thread; returns the number of threads reaped.
    pub fn reapFinished(self: *TaskManager) usize {
        if (self.pending_reap.load(.acquire) == 0) return 0;

        var total_reaped: usize = 0;
        while (true) {
            var batch: [32]std.Thread = undefined;
            var count: usize = 0;

            self.mu.lockUncancelable(self.io);
            for (self.entry_order.items) |entry| {
                if (entry.status != .running) {
                    if (entry.thread) |th| {
                        batch[count] = th;
                        count += 1;
                        entry.thread = null;
                        if (count == batch.len) break;
                    }
                }
            }
            if (count > 0) {
                _ = self.pending_reap.fetchSub(count, .acq_rel);
            } else {
                self.evictCompletedLocked();
            }
            self.mu.unlock(self.io);

            for (batch[0..count]) |th| th.join();
            total_reaped += count;
            if (count == 0) break;
        }
        return total_reaped;
    }

    /// Spawns a background ephemeral exploration for `session_id` with `goal`.
    /// Defaults to `reasoning_effort = "high"` (kept constant across the whole branch).
    pub fn spawn(
        self: *TaskManager,
        engine: *core.Engine,
        session_id: []const u8,
        goal: []const u8,
        tools_scope: ?[]const []const u8,
        reasoning_effort: ?[]const u8,
        max_steps: u32,
        client: llm.Client,
    ) SpawnError![]u8 {
        return self.spawnConfigured(engine, session_id, goal, tools_scope, reasoning_effort, max_steps, client, .{});
    }

    /// Spawns a background sub-agent with explicit multi-agent governance and neutrino options (`#23`).
    pub fn spawnConfigured(
        self: *TaskManager,
        engine: *core.Engine,
        session_id: []const u8,
        goal: []const u8,
        tools_scope: ?[]const []const u8,
        reasoning_effort: ?[]const u8,
        max_steps: u32,
        client: llm.Client,
        cfg: AgentSpawnConfig,
    ) SpawnError![]u8 {
        _ = self.reapFinished();
        if (cfg.depth > max_agent_depth) return error.DepthExceeded;

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));

        self.mu.lockUncancelable(self.io);
        var active: u32 = 0;
        for (self.entry_order.items) |e| {
            if (e.status == .running) active += 1;
        }
        if (cfg.parent_id != null and active >= max_active_agents) {
            self.mu.unlock(self.io);
            return error.ActiveLimitExceeded;
        }
        self.next_id += 1;
        const seq = self.next_id;
        self.mu.unlock(self.io);

        const entry = TaskEntry.create(
            self.gpa,
            seq,
            session_id,
            goal,
            reasoning_effort orelse "high",
            tools_scope,
            max_steps,
            now_s,
        ) catch return error.OutOfMemory;
        var owned_by_manager = false;
        errdefer if (!owned_by_manager) entry.deinit(self.gpa);

        entry.applyAgentConfig(self.gpa, session_id, seq, cfg) catch return error.OutOfMemory;

        const out_id = self.gpa.dupe(u8, entry.id) catch return error.OutOfMemory;
        errdefer self.gpa.free(out_id);

        self.mu.lockUncancelable(self.io);
        self.entries_by_id.put(self.gpa, seq, entry) catch {
            self.mu.unlock(self.io);
            return error.OutOfMemory;
        };
        self.entry_order.append(self.gpa, entry) catch {
            _ = self.entries_by_id.remove(seq);
            self.mu.unlock(self.io);
            return error.OutOfMemory;
        };
        const th = std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
            .manager = self,
            .engine = engine,
            .entry = entry,
            .client = client,
            .max_steps = max_steps,
        }}) catch {
            _ = self.entry_order.pop();
            _ = self.entries_by_id.remove(seq);
            self.mu.unlock(self.io);
            return error.SpawnFailed;
        };
        entry.thread = th;
        owned_by_manager = true;
        self.mu.unlock(self.io);

        self.emitTaskHook("task_started", session_id, out_id, goal, "running");
        return out_id;
    }

    /// Requests cancellation of `task_id`. Returns `true` if the task exists.
    pub fn cancel(self: *TaskManager, task_id: []const u8) bool {
        return self.cancelCascade(task_id, null) > 0;
    }

    /// Cancels `task_id` and all descendant agents whose `parent_id` chains back to it,
    /// sending targeted `POST /v1/cancel {"request_id":"..."}` when `client_opt` is given (`#23`).
    pub fn cancelCascade(self: *TaskManager, task_id: []const u8, client_opt: ?llm.Client) u32 {
        const num_id = parseTaskId(task_id) orelse return 0;
        var req_ids: [16][]u8 = undefined;
        var req_count: usize = 0;
        defer for (req_ids[0..req_count]) |r| self.gpa.free(r);

        var cancelled: u32 = 0;
        self.mu.lockUncancelable(self.io);
        if (self.entries_by_id.get(num_id)) |root| {
            for (self.entry_order.items) |e| {
                if (e != root and !e.isDescendantOf(root.id, &self.entries_by_id)) continue;
                e.cancel_flag.store(true, .release);
                cancelled += 1;
                if (e.request_id) |rid| {
                    if (req_count < req_ids.len) {
                        if (self.gpa.dupe(u8, rid)) |dup| {
                            req_ids[req_count] = dup;
                            req_count += 1;
                        } else |err| log.debug("cancel req_id dupe failed: {t}", .{err});
                    }
                }
            }
        }
        self.mu.unlock(self.io);

        if (client_opt) |cl| {
            for (req_ids[0..req_count]) |rid| {
                _ = cl.cancelRequest(rid);
            }
        }
        return cancelled;
    }

    /// Returns extra telemetry metadata (`depth`, entropy, token usage) for `task_id`.
    pub fn getMeta(self: *TaskManager, task_id: []const u8) ?AgentMeta {
        const num_id = parseTaskId(task_id) orelse return null;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const entry = self.entries_by_id.get(num_id) orelse return null;
        return .{
            .depth = entry.depth,
            .first_step_entropy = entry.first_step_entropy,
            .mean_entropy = entry.mean_entropy,
            .prompt_tokens = entry.prompt_tokens,
            .completion_tokens = entry.completion_tokens,
            .cached_tokens = entry.cached_tokens,
        };
    }

    /// Preemptible wait over one or more `task_ids` using `std.Io.Condition`.
    /// When `wait_all` is true waits until every listed task is terminal; otherwise
    /// returns as soon as any listed task finishes. Stops promptly if `cancel_flag` trips.
    pub fn waitMany(
        self: *TaskManager,
        task_ids: []const []const u8,
        wait_all: bool,
        timeout_ms: u64,
        cancel_flag: *const std.atomic.Value(bool),
    ) bool {
        if (task_ids.len == 0) return true;
        const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const timeout_ns: i96 = @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms;

        self.mu.lockUncancelable(self.io);
        var satisfied = false;
        while (!cancel_flag.load(.acquire)) {
            var done_count: usize = 0;
            for (task_ids) |tid| {
                const n = parseTaskId(tid) orelse {
                    done_count += 1;
                    continue;
                };
                const e = self.entries_by_id.get(n) orelse {
                    done_count += 1;
                    continue;
                };
                if (e.status != .running) done_count += 1;
            }
            if ((wait_all and done_count == task_ids.len) or (!wait_all and done_count > 0)) {
                satisfied = true;
                break;
            }
            const elapsed_ns = std.Io.Clock.awake.now(self.io).nanoseconds - start_ns;
            if (elapsed_ns >= timeout_ns) break;
            const rem_ns = timeout_ns - elapsed_ns;
            const slice_ms: i64 = @intCast(@min(@as(i96, 50), @max(@as(i96, 1), @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms))));
            self.cond.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => break,
            };
        }
        self.mu.unlock(self.io);
        if (satisfied) _ = self.reapFinished();
        return satisfied;
    }

    /// Delivers a live question or steering message from the parent agent into a running task's inbox.
    pub fn sendMessage(self: *TaskManager, task_id: []const u8, message: []const u8) Allocator.Error!SendMessageOutcome {
        const num_id = parseTaskId(task_id) orelse return .not_found;
        const copy = try self.gpa.dupe(u8, message);
        errdefer self.gpa.free(copy);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const entry = self.entries_by_id.get(num_id) orelse {
            self.gpa.free(copy);
            return .not_found;
        };
        if (entry.status != .running) {
            self.gpa.free(copy);
            return .not_running;
        }
        if (entry.inbox.items.len >= max_inbox_messages) {
            self.gpa.free(entry.inbox.orderedRemove(0));
        }
        try entry.inbox.append(self.gpa, copy);
        return .delivered;
    }

    /// Records step/tool activity on an active task entry (used by background workers and inline `fork_distill`).
    pub fn recordActivityEntry(self: *TaskManager, entry: *TaskEntry, step: u32, tool_calls: u32, activity: []const u8, push_recent: bool) void {
        const act_copy = self.gpa.dupe(u8, activity) catch return;
        const rec_copy = if (push_recent) self.gpa.dupe(u8, activity) catch null else null;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        entry.steps = @max(entry.steps, step);
        entry.tool_calls_executed = @max(entry.tool_calls_executed, tool_calls);
        if (entry.current_activity) |old| self.gpa.free(old);
        entry.current_activity = act_copy;
        if (rec_copy) |rc| {
            const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
            const dur_ms: u64 = if (entry.last_action_ts_ms > 0 and now_ms > entry.last_action_ts_ms)
                @intCast(now_ms - entry.last_action_ts_ms)
            else
                0;
            entry.last_action_ts_ms = now_ms;
            if (entry.recent_actions.items.len >= max_recent_actions) {
                self.gpa.free(entry.recent_actions.orderedRemove(0));
            }
            entry.recent_actions.append(self.gpa, rc) catch self.gpa.free(rc);

            if (self.gpa.dupe(u8, activity)) |lbl| {
                const tool_tok = if (std.mem.findScalar(u8, activity, '(')) |p| activity[0..p] else activity;
                const kind = core.step_kind.classifyTool(std.mem.trim(u8, tool_tok, " \t"), activity, null);
                if (entry.timed_actions.items.len >= max_recent_actions) {
                    const old_ta = entry.timed_actions.orderedRemove(0);
                    self.gpa.free(old_ta.label);
                }
                entry.timed_actions.append(self.gpa, .{
                    .ts_ms = now_ms,
                    .kind = kind,
                    .label = lbl,
                    .duration_ms = dur_ms,
                }) catch self.gpa.free(lbl);
            } else |err| log.debug("timed action label alloc skipped: {t}", .{err});
        }
    }

    /// Restarts a finished/exhausted task with `extra_steps` more steps, resuming from
    /// its previous summary inside existing concurrency limits (`POST /tasks/:id/extend`, `#50`).
    pub fn extend(
        self: *TaskManager,
        engine: *core.Engine,
        task_id: []const u8,
        extra_steps: u32,
        client: llm.Client,
    ) Allocator.Error!ExtendOutcome {
        _ = self.reapFinished();
        const num_id = parseTaskId(task_id) orelse return .not_found;
        const clamped = std.math.clamp(if (extra_steps == 0) @as(u32, 4) else extra_steps, 1, 32);

        self.mu.lockUncancelable(self.io);
        const entry = self.entries_by_id.get(num_id) orelse {
            self.mu.unlock(self.io);
            return .not_found;
        };
        if (entry.status == .running) {
            self.mu.unlock(self.io);
            return .already_running;
        }
        if (entry.status == .cancelled) {
            self.mu.unlock(self.io);
            return .cannot_extend;
        }
        var active: u32 = 0;
        for (self.entry_order.items) |e| {
            if (e.status == .running) active += 1;
        }
        if (active >= max_active_agents) {
            self.mu.unlock(self.io);
            return .too_many_active;
        }

        const old_thread = entry.thread;
        entry.thread = null;
        if (entry.summary) |prev_sum| {
            // Only inject summary fallback when no saved history exists (`#64`).
            if (entry.history_jsonl == null) {
                const note = try self.gpa.print("Continue from your previous findings (extended +{d} steps): {s}", .{ clamped, prev_sum });
                entry.inbox.append(self.gpa, note) catch self.gpa.free(note);
            }
            self.gpa.free(prev_sum);
            entry.summary = null;
        }
        if (entry.err_msg) |em| {
            self.gpa.free(em);
            entry.err_msg = null;
        }
        entry.status = .running;
        entry.phase = .thinking;
        entry.finished_ts = null;
        entry.max_steps += clamped;
        entry.cancel_flag.store(false, .release);
        if (self.completed_count > 0) self.completed_count -= 1;

        const args: WorkerArgs = .{
            .manager = self,
            .engine = engine,
            .entry = entry,
            .client = client,
            .max_steps = clamped,
        };
        const sid_dup = self.gpa.dupe(u8, entry.session_id) catch null;
        defer if (sid_dup) |s| self.gpa.free(s);
        const tid_dup = self.gpa.dupe(u8, entry.id) catch null;
        defer if (tid_dup) |t| self.gpa.free(t);
        const goal_dup = self.gpa.dupe(u8, entry.goal) catch null;
        defer if (goal_dup) |g| self.gpa.free(g);
        const th = std.Thread.spawn(.{}, workerMain, .{args}) catch {
            entry.status = .failed;
            self.completed_count += 1;
            self.mu.unlock(self.io);
            if (old_thread) |ot| ot.join();
            return .cannot_extend;
        };
        entry.thread = th;
        self.mu.unlock(self.io);
        if (old_thread) |ot| ot.join();
        if (sid_dup != null and tid_dup != null) {
            self.emitTaskHook("task_started", sid_dup.?, tid_dup.?, goal_dup, "running");
        }
        return .extended;
    }

    /// Appends a bounded live phase + token/tool trace chunk onto an active task entry.
    pub fn recordTraceEntry(self: *TaskManager, entry: *TaskEntry, phase: protocol.TaskPhase, chunk: []const u8, reset: bool) void {
        const cap: usize = 4096;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (reset or (entry.phase != phase and chunk.len > 0)) entry.live_trace.clearRetainingCapacity();
        entry.phase = phase;
        if (chunk.len == 0) return;
        const keep = if (chunk.len > cap) chunk[chunk.len - cap ..] else chunk;
        const overflow = (entry.live_trace.items.len + keep.len) -| cap;
        if (overflow >= entry.live_trace.items.len) {
            entry.live_trace.clearRetainingCapacity();
        } else if (overflow > 0) {
            const rem = entry.live_trace.items.len - overflow;
            std.mem.copyForwards(u8, entry.live_trace.items[0..rem], entry.live_trace.items[overflow..]);
            entry.live_trace.items.len = rem;
        }
        entry.live_trace.appendSlice(self.gpa, keep) catch |err| log.debug("task trace skip: {t}", .{err});
    }

    /// Records a preliminary mid-flight progress report from a task entry.
    pub fn recordProgressEntry(self: *TaskManager, entry: *TaskEntry, message: []const u8, notify_parent: bool) void {
        const rep_copy = self.gpa.dupe(u8, message) catch return;
        const ev_copy = self.gpa.dupe(u8, message) catch {
            self.gpa.free(rep_copy);
            return;
        };

        self.mu.lockUncancelable(self.io);
        if (entry.reports.items.len >= max_preliminary_reports) {
            self.gpa.free(entry.reports.orderedRemove(0));
        }
        entry.reports.append(self.gpa, rep_copy) catch self.gpa.free(rep_copy);

        const seq = self.next_event_seq;
        self.next_event_seq += 1;
        entry.ref_count += 1;
        self.events.push(self.gpa, .{
            .seq = seq,
            .kind = .task_progress,
            .notify_parent = notify_parent,
            .progress_text = ev_copy,
            .entry = entry,
        }) catch |err| {
            log.warn("task progress event ring OOM for {s}: {t}", .{ entry.id, err });
            self.gpa.free(ev_copy);
            entry.ref_count -= 1;
        };
        const hook = self.event_hook;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        if (hook) |h| h.onEventFn(h.ctx, "task_progress", entry.session_id, entry.id, message, "running");
    }

    /// Drains any pending steering messages queued for `entry`.
    pub fn drainInboxEntry(self: *TaskManager, entry: *TaskEntry, gpa: Allocator) Allocator.Error![][]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (entry.inbox.items.len == 0) return &.{};
        const out = try gpa.alloc([]u8, entry.inbox.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |s| gpa.free(s);
            gpa.free(out);
        }
        for (entry.inbox.items, 0..) |m, i| {
            out[i] = try gpa.dupe(u8, m);
            built = i + 1;
        }
        for (entry.inbox.items) |m| self.gpa.free(m);
        entry.inbox.clearRetainingCapacity();
        return out;
    }

    /// Returns a cloned snapshot of one task by `task_id`, or `null` if not found.
    pub fn get(self: *TaskManager, task_id: []const u8) Allocator.Error!?OwnedTaskInfo {
        _ = self.reapFinished();
        const num_id = parseTaskId(task_id) orelse return null;
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const entry = self.entries_by_id.get(num_id) orelse return null;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const info = try cloneEntryInfo(arena.allocator(), entry, now_s);
        return .{ .arena = arena, .info = info };
    }

    /// Lists cloned snapshots of all retained tasks (optionally filtered to `session_id_opt`).
    pub fn list(self: *TaskManager, session_id_opt: ?[]const u8) Allocator.Error!OwnedTaskList {
        _ = self.reapFinished();
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var out: std.ArrayList(protocol.TaskInfo) = .empty;
        errdefer out.deinit(a);
        for (self.entry_order.items) |entry| {
            if (session_id_opt) |sid| {
                if (!std.mem.eql(u8, entry.session_id, sid)) continue;
            }
            try out.append(a, try cloneEntryInfo(a, entry, now_s));
        }
        return .{ .arena = arena, .items = try out.toOwnedSlice(a) };
    }

    /// Collects all `task_progress` and `task_done` events for `session_id` with sequence `> after_seq`.
    pub fn collectEvents(self: *TaskManager, session_id: []const u8, after_seq: u64) Allocator.Error!OwnedTaskEvents {
        _ = self.reapFinished();

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var out: std.ArrayList(protocol.TurnEvent) = .empty;
        errdefer out.deinit(a);
        var max_seq = after_seq;
        for (0..self.events.len) |i| {
            const ev = self.events.at(i);
            if (ev.seq <= after_seq) continue;
            const entry = ev.entry;
            if (!std.mem.eql(u8, entry.session_id, session_id)) continue;
            if (ev.seq > max_seq) max_seq = ev.seq;
            if (ev.kind == .task_progress) {
                try out.append(a, .{
                    .type = .task_progress,
                    .task_id = try a.dupe(u8, entry.id),
                    .status = "running",
                    .notify_parent = ev.notify_parent,
                    .text = if (ev.progress_text) |t| try a.dupe(u8, t) else null,
                    .steps = entry.steps,
                });
            } else {
                try out.append(a, .{
                    .type = .task_done,
                    .task_id = try a.dupe(u8, entry.id),
                    .status = @tagName(entry.status),
                    .text = if (entry.summary) |s| try a.dupe(u8, s) else null,
                    .message = if (entry.err_msg) |m| try a.dupe(u8, m) else null,
                    .steps = entry.steps,
                });
            }
        }
        return .{ .arena = arena, .events = try out.toOwnedSlice(a), .last_seq = max_seq };
    }

    /// Waits up to `timeout_ms` for `task_id` to reach a terminal state using
    /// `std.Io.Condition` (zero busy-sleep polling). Returns `true` when finished.
    pub fn waitUntilDone(self: *TaskManager, task_id: []const u8, timeout_ms: u64) bool {
        if (parseTaskId(task_id) == null) return false;
        const never = std.atomic.Value(bool).init(false);
        return self.waitMany(&.{task_id}, true, timeout_ms, &never);
    }

    /// Lock-only lookup of a finished top-level task's summary/error text for voice
    /// announcements (`#90`). Safe to call from `event_hook` (never calls `reapFinished`).
    pub fn getSummaryForAnnounceAlloc(self: *TaskManager, gpa: Allocator, task_id: []const u8) Allocator.Error!?[]u8 {
        const num_id = parseTaskId(task_id) orelse return null;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const entry = self.entries_by_id.get(num_id) orelse return null;
        if (entry.parent_id != null or entry.status == .cancelled) return null;
        const text = entry.summary orelse entry.err_msg orelse entry.goal;
        return try gpa.dupe(u8, text);
    }

    /// Returns the number of currently active (`.running`) background sub-agent tasks.
    pub fn runningCount(self: *TaskManager) u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var count: u32 = 0;
        for (self.entry_order.items) |entry| {
            if (entry.status == .running) count += 1;
        }
        return count;
    }

    /// Returns the number of currently unjoined worker thread handles (diagnostic/test helper).
    pub fn unjoinedThreadCount(self: *TaskManager) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var count: usize = 0;
        for (self.entry_order.items) |entry| {
            if (entry.thread != null) count += 1;
        }
        return count;
    }

    /// Returns the number of currently retained task entries (diagnostic/test helper).
    pub fn entryCount(self: *TaskManager) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.entry_order.items.len;
    }

    /// Returns the number of currently retained `task_done` events (diagnostic/test helper).
    pub fn eventCount(self: *TaskManager) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.events.len;
    }

    /// Evicts oldest completed entries above `max_completed` while `self.mu` is held.
    pub fn evictCompletedLocked(self: *TaskManager) void {
        while (self.completed_count > self.max_completed) {
            var oldest_idx: ?usize = null;
            var oldest_seq: u64 = std.math.maxInt(u64);
            for (self.entry_order.items, 0..) |entry, i| {
                if (entry.status != .running and entry.thread == null) {
                    if (entry.finish_seq < oldest_seq) {
                        oldest_seq = entry.finish_seq;
                        oldest_idx = i;
                    }
                }
            }
            const idx = oldest_idx orelse break;
            const entry = self.entry_order.orderedRemove(idx);
            _ = self.entries_by_id.remove(entry.num_id);
            self.completed_count -= 1;
            entry.release(self.gpa);
        }
    }

    fn workerMain(args: WorkerArgs) void {
        const self = args.manager;
        const entry = args.entry;

        var owned_refs = args.engine.store.loadRefs(entry.session_id) catch |err| {
            self.finishEntry(entry, .failed, 0, 0, null, @errorName(err));
            return;
        };
        defer owned_refs.deinit();

        var scope_view_buf: [32][]const u8 = undefined;
        var scope_opt: ?[]const []const u8 = null;
        if (entry.tools_scope) |sc| {
            const n = @min(sc.len, scope_view_buf.len);
            for (sc[0..n], 0..) |s, i| scope_view_buf[i] = s;
            scope_opt = scope_view_buf[0..n];
        }

        const HookCtx = struct {
            manager: *TaskManager,
            entry: *TaskEntry,

            fn onActivity(raw: *anyopaque, step: u32, tool_calls: u32, activity: []const u8, push_recent: bool) void {
                const c: *@This() = @ptrCast(@alignCast(raw));
                c.manager.recordActivityEntry(c.entry, step, tool_calls, activity, push_recent);
            }

            fn onReport(raw: *anyopaque, message: []const u8, notify_parent: bool) void {
                const c: *@This() = @ptrCast(@alignCast(raw));
                c.manager.recordProgressEntry(c.entry, message, notify_parent);
            }

            fn drainInbox(raw: *anyopaque, gpa: Allocator) Allocator.Error![][]u8 {
                const c: *@This() = @ptrCast(@alignCast(raw));
                return c.manager.drainInboxEntry(c.entry, gpa);
            }

            fn onTrace(raw: *anyopaque, phase: protocol.TaskPhase, text: []const u8, reset: bool) void {
                const c: *@This() = @ptrCast(@alignCast(raw));
                c.manager.recordTraceEntry(c.entry, phase, text, reset);
            }

            fn onLiveProgress(raw: *anyopaque, p: protocol.LiveProgress) void {
                const c: *@This() = @ptrCast(@alignCast(raw));
                c.manager.recordLiveProgressEntry(c.entry, p);
            }
        };
        var hook_ctx: HookCtx = .{ .manager = self, .entry = entry };
        const hooks: core.explore.ProgressHooks = .{
            .ctx = &hook_ctx,
            .onActivityFn = HookCtx.onActivity,
            .onReportFn = HookCtx.onReport,
            .drainInboxFn = HookCtx.drainInbox,
            .onTraceFn = HookCtx.onTrace,
            .onLiveProgressFn = HookCtx.onLiveProgress,
        };

        self.mu.lockUncancelable(self.io);
        const resume_hist = if (entry.history_jsonl) |h| self.gpa.dupe(u8, h) catch null else null;
        self.mu.unlock(self.io);
        defer if (resume_hist) |h| self.gpa.free(h);

        const sub = args.engine.runBackgroundExplorationOpts(
            self.gpa,
            entry.session_id,
            owned_refs.refs,
            entry.goal,
            scope_opt,
            entry.reasoning_effort,
            args.max_steps,
            args.client,
            &entry.cancel_flag,
            hooks,
            .{
                .inherit_history = entry.inherit_history,
                .cache_namespace = entry.cache_namespace,
                .request_id = entry.request_id,
                .thinking_budget_tokens = entry.thinking_budget_tokens,
                .latent_steps = entry.latent_steps,
                .include_entropy = entry.include_entropy,
                .response_format_json = entry.response_format_json,
                .tool_mode = entry.tool_mode,
                .capture_history = true,
                .resume_history_jsonl = resume_hist,
            },
        ) catch |err| {
            if (err == error.Cancelled or entry.cancel_flag.load(.acquire)) {
                self.finishEntry(entry, .cancelled, 0, 0, null, "cancelled");
            } else {
                self.finishEntry(entry, .failed, 0, 0, null, @errorName(err));
            }
            return;
        };
        self.mu.lockUncancelable(self.io);
        entry.first_step_entropy = sub.first_step_entropy;
        entry.mean_entropy = sub.mean_entropy;
        entry.prompt_tokens = sub.prompt_tokens;
        entry.completion_tokens = sub.completion_tokens;
        entry.cached_tokens = sub.cached_tokens;
        if (sub.history_jsonl) |hist| {
            if (entry.history_jsonl) |old_h| self.gpa.free(old_h);
            entry.history_jsonl = hist;
        }
        self.mu.unlock(self.io);
        if (std.mem.trim(u8, sub.summary, " \t\r\n").len == 0) {
            self.gpa.free(sub.summary);
            self.finishEntry(entry, .failed, sub.steps, sub.tool_calls_executed, null, "sub-agent completed without producing a summary");
            return;
        }
        if (sub.tool_calls_executed == 0) {
            log.info("task {s} completed in {d} step(s) with 0 tool calls", .{ entry.id, sub.steps });
        }
        self.finishEntry(entry, .done, sub.steps, sub.tool_calls_executed, sub.summary, null);
    }

    fn finishEntry(
        self: *TaskManager,
        entry: *TaskEntry,
        status: protocol.TaskStatus,
        steps: u32,
        tool_calls_executed: u32,
        summary_owned: ?[]u8,
        err_msg_opt: ?[]const u8,
    ) void {
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const err_copy = if (err_msg_opt) |m| self.gpa.dupe(u8, m) catch null else null;

        self.mu.lockUncancelable(self.io);

        entry.status = status;
        entry.phase = .idle;
        if (entry.current_progress_json) |cp| {
            self.gpa.free(cp);
            entry.current_progress_json = null;
        }
        entry.steps = steps;
        entry.tool_calls_executed = tool_calls_executed;
        entry.summary = summary_owned;
        entry.err_msg = err_copy;
        entry.finished_ts = now_s;
        self.completed_count += 1;
        if (entry.thread != null) {
            _ = self.pending_reap.fetchAdd(1, .release);
        }

        const seq = self.next_event_seq;
        self.next_event_seq += 1;
        entry.finish_seq = seq;

        // Share `entry` directly with the bounded event ring (zero string copies).
        entry.ref_count += 1;
        self.events.push(self.gpa, .{
            .seq = seq,
            .entry = entry,
        }) catch |err| {
            log.warn("task event ring OOM for {s}: {t}", .{ entry.id, err });
            entry.ref_count -= 1;
        };

        const hook = self.event_hook;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        if (hook) |h| h.onEventFn(h.ctx, "task_done", entry.session_id, entry.id, entry.goal, @tagName(status));
    }

    /// Executes the `delegate_async` tool call on behalf of `Engine.runTurn`.
    pub fn execDelegateAsync(
        self: *TaskManager,
        engine: *core.Engine,
        gpa: Allocator,
        session_id: []const u8,
        args_json: []const u8,
        client: llm.Client,
    ) Allocator.Error!tools.ToolResult {
        return task_tools.execDelegateAsync(self, engine, gpa, session_id, args_json, client);
    }

    /// Executes the `task_status` tool call returning live progress and reports.
    pub fn execTaskStatus(
        self: *TaskManager,
        gpa: Allocator,
        session_id: []const u8,
        args_json: []const u8,
    ) Allocator.Error!tools.ToolResult {
        return task_tools.execTaskStatus(self, gpa, session_id, args_json);
    }

    /// Executes the `message_task` tool call delivering a live question/instruction to a running task.
    pub fn execMessageTask(self: *TaskManager, gpa: Allocator, args_json: []const u8) Allocator.Error!tools.ToolResult {
        return task_tools.execMessageTask(self, gpa, args_json);
    }

    /// Executes the `cancel_task` tool call on behalf of `Engine.runTurn`.
    pub fn execCancelTask(self: *TaskManager, gpa: Allocator, args_json: []const u8) Allocator.Error!tools.ToolResult {
        return task_tools.execCancelTask(self, gpa, args_json);
    }
};

test {
    _ = @import("tasks_extend_test.zig");
}
