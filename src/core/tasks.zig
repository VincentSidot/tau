//! Thread-safe background sub-agent task manager for `delegate_async`,
//! `task_status`, `cancel_task`, and `task_done` SSE event delivery.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");

const log = std.log.scoped(.tasks);
const Allocator = std.mem.Allocator;

/// Default maximum number of completed tasks retained in memory.
/// Running tasks are never evicted.
pub const default_max_completed: usize = 256;

/// Default maximum number of `task_done` events retained in the event ring.
pub const default_max_events: usize = 256;

/// Arena-owned list of task snapshots returned by `TaskManager.list`.
pub const OwnedTaskList = struct {
    arena: std.heap.ArenaAllocator,
    items: []protocol.TaskInfo,

    /// Releases all cloned task info strings and slice memory.
    pub fn deinit(self: *OwnedTaskList) void {
        self.arena.deinit();
    }
};

/// Arena-owned single task snapshot returned by `TaskManager.get`.
pub const OwnedTaskInfo = struct {
    arena: std.heap.ArenaAllocator,
    info: protocol.TaskInfo,

    /// Releases cloned strings.
    pub fn deinit(self: *OwnedTaskInfo) void {
        self.arena.deinit();
    }
};

/// Arena-owned batch of `task_done` events drained for a session.
pub const OwnedTaskEvents = struct {
    arena: std.heap.ArenaAllocator,
    events: []protocol.TurnEvent,
    last_seq: u64,

    /// Releases cloned event strings and slice memory.
    pub fn deinit(self: *OwnedTaskEvents) void {
        self.arena.deinit();
    }
};

/// Errors returned while spawning a delegated background task.
pub const SpawnError = error{
    OutOfMemory,
    SpawnFailed,
};

const max_recent_actions: usize = 8;
const max_preliminary_reports: usize = 8;
const max_inbox_messages: usize = 8;

/// Delivery outcome for `TaskManager.sendMessage`.
pub const SendMessageOutcome = enum {
    delivered,
    not_found,
    not_running,
};

const TaskEntry = struct {
    num_id: u64,
    id: []u8,
    session_id: []u8,
    goal: []u8,
    reasoning_effort: []u8,
    tools_scope: ?[][]u8 = null,
    status: protocol.TaskStatus = .running,
    steps: u32 = 0,
    max_steps: u32 = 8,
    tool_calls_executed: u32 = 0,
    current_activity: ?[]u8 = null,
    recent_actions: std.ArrayList([]u8) = .empty,
    reports: std.ArrayList([]u8) = .empty,
    inbox: std.ArrayList([]u8) = .empty,
    summary: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    created_ts: i64 = 0,
    finished_ts: ?i64 = null,
    /// Monotonic completion order set in `finishEntry` so eviction always drops
    /// the oldest completed task rather than a newly finished earlier-spawned task.
    finish_seq: u64 = 0,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Shared ownership count between `entry_order` (+1) and `events` ring (+1).
    /// Protected by `TaskManager.mu`; freed when it reaches 0.
    ref_count: u8 = 1,

    fn create(
        gpa: Allocator,
        num_id: u64,
        session_id: []const u8,
        goal: []const u8,
        reasoning_effort: []const u8,
        tools_scope: ?[]const []const u8,
        max_steps: u32,
        created_ts: i64,
    ) Allocator.Error!*TaskEntry {
        const entry = try gpa.create(TaskEntry);
        errdefer gpa.destroy(entry);

        const id = try gpa.print("t-{d}", .{num_id});
        errdefer gpa.free(id);
        const sid_copy = try gpa.dupe(u8, session_id);
        errdefer gpa.free(sid_copy);
        const goal_copy = try gpa.dupe(u8, goal);
        errdefer gpa.free(goal_copy);
        const re_copy = try gpa.dupe(u8, reasoning_effort);
        errdefer gpa.free(re_copy);

        var scope_copy: ?[][]u8 = null;
        errdefer if (scope_copy) |sc| {
            for (sc) |s| gpa.free(s);
            gpa.free(sc);
        };
        if (tools_scope) |sc| {
            const arr = try gpa.alloc([]u8, sc.len);
            var built: usize = 0;
            errdefer {
                for (arr[0..built]) |s| gpa.free(s);
                gpa.free(arr);
            }
            for (sc, 0..) |item, i| {
                arr[i] = try gpa.dupe(u8, item);
                built = i + 1;
            }
            scope_copy = arr;
        }

        entry.* = .{
            .num_id = num_id,
            .id = id,
            .session_id = sid_copy,
            .goal = goal_copy,
            .reasoning_effort = re_copy,
            .tools_scope = scope_copy,
            .status = .running,
            .max_steps = max_steps,
            .created_ts = created_ts,
            .ref_count = 1,
        };
        return entry;
    }

    fn release(self: *TaskEntry, gpa: Allocator) void {
        std.debug.assert(self.ref_count > 0);
        self.ref_count -= 1;
        if (self.ref_count == 0) {
            self.deinit(gpa);
        }
    }

    fn deinit(self: *TaskEntry, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.session_id);
        gpa.free(self.goal);
        gpa.free(self.reasoning_effort);
        if (self.tools_scope) |scope| {
            for (scope) |s| gpa.free(s);
            gpa.free(scope);
        }
        if (self.current_activity) |a| gpa.free(a);
        for (self.recent_actions.items) |a| gpa.free(a);
        self.recent_actions.deinit(gpa);
        for (self.reports.items) |r| gpa.free(r);
        self.reports.deinit(gpa);
        for (self.inbox.items) |m| gpa.free(m);
        self.inbox.deinit(gpa);
        if (self.summary) |s| gpa.free(s);
        if (self.err_msg) |e| gpa.free(e);
        gpa.destroy(self);
    }
};

/// Lightweight event ring slot referencing a `TaskEntry` (`task_done` or `task_progress`).
const TaskDoneEvent = struct {
    seq: u64,
    kind: protocol.EventKind = .task_done,
    notify_parent: bool = false,
    progress_text: ?[]u8 = null,
    entry: *TaskEntry,

    fn release(self: TaskDoneEvent, gpa: Allocator) void {
        if (self.progress_text) |t| gpa.free(t);
        self.entry.release(gpa);
    }
};

const EventRing = struct {
    buf: []TaskDoneEvent = &.{},
    head: usize = 0,
    len: usize = 0,
    cap: usize,

    fn deinit(self: *EventRing, gpa: Allocator) void {
        for (0..self.len) |i| {
            const idx = (self.head + i) % self.buf.len;
            self.buf[idx].release(gpa);
        }
        if (self.buf.len > 0) gpa.free(self.buf);
        self.buf = &.{};
        self.head = 0;
        self.len = 0;
    }

    fn push(self: *EventRing, gpa: Allocator, ev: TaskDoneEvent) Allocator.Error!void {
        if (self.cap == 0) {
            ev.release(gpa);
            return;
        }
        if (self.buf.len == 0) {
            self.buf = try gpa.alloc(TaskDoneEvent, self.cap);
        }
        if (self.len < self.buf.len) {
            const tail = (self.head + self.len) % self.buf.len;
            self.buf[tail] = ev;
            self.len += 1;
        } else {
            // Ring is full: release the oldest event's entry ref and overwrite.
            self.buf[self.head].release(gpa);
            self.buf[self.head] = ev;
            self.head = (self.head + 1) % self.buf.len;
        }
    }

    fn at(self: *const EventRing, idx: usize) TaskDoneEvent {
        return self.buf[(self.head + idx) % self.buf.len];
    }
};

const WorkerArgs = struct {
    manager: *TaskManager,
    engine: *core.Engine,
    entry: *TaskEntry,
    client: llm.Client,
    max_steps: u32,
};

/// Parses a `"t-<num>"` task identifier into its numeric key.
fn parseTaskId(task_id: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, task_id, "t-")) return null;
    const digits = task_id[2..];
    if (digits.len == 0) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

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
        // Cancel every task and join all unjoined worker threads in stack batches
        // without holding `self.mu` during `join()`.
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
    /// Defaults to `reasoning_effort = "low"` (with per-step adaptive escalation
    /// inside `explore.zig`) so fast explorations avoid heavy `<think>` overhead.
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
        _ = self.reapFinished();

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));

        self.mu.lockUncancelable(self.io);
        self.next_id += 1;
        const seq = self.next_id;
        self.mu.unlock(self.io);

        const entry = TaskEntry.create(
            self.gpa,
            seq,
            session_id,
            goal,
            reasoning_effort orelse "low",
            tools_scope,
            max_steps,
            now_s,
        ) catch return error.OutOfMemory;
        var owned_by_manager = false;
        errdefer if (!owned_by_manager) entry.deinit(self.gpa);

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

        return out_id;
    }

    /// Requests cancellation of `task_id`. Returns `true` if the task exists.
    pub fn cancel(self: *TaskManager, task_id: []const u8) bool {
        const num_id = parseTaskId(task_id) orelse return false;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const entry = self.entries_by_id.get(num_id) orelse return false;
        entry.cancel_flag.store(true, .release);
        return true;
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

    /// Updates live step/activity telemetry for a running `entry`.
    fn recordActivityEntry(self: *TaskManager, entry: *TaskEntry, step: u32, tool_calls: u32, activity: []const u8, push_recent: bool) void {
        const act_copy = self.gpa.dupe(u8, activity) catch return;
        const rec_copy = if (push_recent) self.gpa.dupe(u8, activity) catch null else null;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        entry.steps = @max(entry.steps, step);
        entry.tool_calls_executed = @max(entry.tool_calls_executed, tool_calls);
        if (entry.current_activity) |old| self.gpa.free(old);
        entry.current_activity = act_copy;
        if (rec_copy) |rc| {
            if (entry.recent_actions.items.len >= max_recent_actions) {
                self.gpa.free(entry.recent_actions.orderedRemove(0));
            }
            entry.recent_actions.append(self.gpa, rc) catch self.gpa.free(rc);
        }
    }

    /// Stores a preliminary report from a running sub-agent and emits a `task_progress` SSE event.
    fn recordProgressEntry(self: *TaskManager, entry: *TaskEntry, message: []const u8, notify_parent: bool) void {
        const rep_copy = self.gpa.dupe(u8, message) catch return;
        const ev_copy = self.gpa.dupe(u8, message) catch {
            self.gpa.free(rep_copy);
            return;
        };

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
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
        self.cond.broadcast(self.io);
    }

    /// Atomically drains queued parent messages for `entry` into caller-owned slices.
    fn drainInboxEntry(self: *TaskManager, entry: *TaskEntry, gpa: Allocator) Allocator.Error![][]u8 {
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
        const num_id = parseTaskId(task_id) orelse return false;
        const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const timeout_ns: i96 = @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms;

        self.mu.lockUncancelable(self.io);
        var finished = false;
        while (true) {
            const entry = self.entries_by_id.get(num_id) orelse break;
            if (entry.status != .running) {
                finished = true;
                break;
            }
            const elapsed_ns = std.Io.Clock.awake.now(self.io).nanoseconds - start_ns;
            if (elapsed_ns >= timeout_ns) break;
            const rem_ns = timeout_ns - elapsed_ns;
            const rem_ms: i64 = @intCast(@max(
                @as(i96, 1),
                @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms),
            ));
            self.cond.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(rem_ms), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {
                    // Re-check once in case completion raced right at deadline.
                    if (self.entries_by_id.get(num_id)) |e| {
                        finished = e.status != .running;
                    }
                    break;
                },
                error.Canceled => break,
            };
        }
        self.mu.unlock(self.io);

        if (finished) _ = self.reapFinished();
        return finished;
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

    fn evictCompletedLocked(self: *TaskManager) void {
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

        // Build a read-only slice view of tools_scope if provided.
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
        };
        var hook_ctx: HookCtx = .{ .manager = self, .entry = entry };
        const hooks: core.explore.ProgressHooks = .{
            .ctx = &hook_ctx,
            .onActivityFn = HookCtx.onActivity,
            .onReportFn = HookCtx.onReport,
            .drainInboxFn = HookCtx.drainInbox,
        };

        const sub = args.engine.runBackgroundExploration(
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
        ) catch |err| {
            if (err == error.Cancelled or entry.cancel_flag.load(.acquire)) {
                self.finishEntry(entry, .cancelled, 0, 0, null, "cancelled");
            } else {
                self.finishEntry(entry, .failed, 0, 0, null, @errorName(err));
            }
            return;
        };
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
        defer self.mu.unlock(self.io);

        entry.status = status;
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

        self.cond.broadcast(self.io);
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
        const Args = struct {
            goal: []const u8,
            tools_scope: ?[]const []const u8 = null,
            reasoning_effort: ?[]const u8 = null,
            max_steps: ?u32 = null,
        };
        const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for delegate_async (expected {\"goal\": \"...\"})"), .exit_code = 2 };
        };
        defer parsed.deinit();

        const max_steps: u32 = @min(parsed.value.max_steps orelse 8, 32);
        const task_id = self.spawn(
            engine,
            session_id,
            parsed.value.goal,
            parsed.value.tools_scope,
            parsed.value.reasoning_effort,
            max_steps,
            client,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SpawnFailed => return .{ .output = try gpa.dupe(u8, "error: failed to spawn background worker thread"), .exit_code = 1 },
        };
        defer gpa.free(task_id);

        const payload = try std.json.Stringify.valueAlloc(gpa, .{
            .task_id = task_id,
            .status = "running",
            .reasoning_effort = parsed.value.reasoning_effort orelse "low",
        }, .{});
        return .{ .output = payload, .exit_code = 0 };
    }

    /// Executes the `task_status` tool call returning live progress and reports.
    pub fn execTaskStatus(
        self: *TaskManager,
        gpa: Allocator,
        session_id: []const u8,
        args_json: []const u8,
    ) Allocator.Error!tools.ToolResult {
        const Args = struct {
            task_id: ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for task_status"), .exit_code = 2 };
        };
        defer parsed.deinit();

        if (parsed.value.task_id) |tid| {
            var info_opt = try self.get(tid);
            if (info_opt) |*owned| {
                defer owned.deinit();
                const body = try std.json.Stringify.valueAlloc(gpa, owned.info, .{ .emit_null_optional_fields = false });
                return .{ .output = body, .exit_code = 0 };
            }
            return .{ .output = try gpa.print("error: task '{s}' not found", .{tid}), .exit_code = 1 };
        }

        var listed = try self.list(session_id);
        defer listed.deinit();
        const body = try std.json.Stringify.valueAlloc(gpa, protocol.TasksListResponse{
            .tasks = listed.items,
        }, .{ .emit_null_optional_fields = false });
        return .{ .output = body, .exit_code = 0 };
    }

    /// Executes the `message_task` tool call delivering a live question/instruction to a running task.
    pub fn execMessageTask(self: *TaskManager, gpa: Allocator, args_json: []const u8) Allocator.Error!tools.ToolResult {
        const Args = struct { task_id: []const u8, message: []const u8 };
        const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for message_task (expected {\"task_id\":\"...\",\"message\":\"...\"})"), .exit_code = 2 };
        defer parsed.deinit();
        return switch (try self.sendMessage(parsed.value.task_id, parsed.value.message)) {
            .delivered => .{ .output = try gpa.print("{{\"task_id\":\"{s}\",\"delivered\":true}}", .{parsed.value.task_id}), .exit_code = 0 },
            .not_found => .{ .output = try gpa.print("error: task '{s}' not found", .{parsed.value.task_id}), .exit_code = 1 },
            .not_running => .{ .output = try gpa.print("error: task '{s}' is no longer running", .{parsed.value.task_id}), .exit_code = 1 },
        };
    }

    /// Executes the `cancel_task` tool call on behalf of `Engine.runTurn`.
    pub fn execCancelTask(
        self: *TaskManager,
        gpa: Allocator,
        args_json: []const u8,
    ) Allocator.Error!tools.ToolResult {
        const Args = struct {
            task_id: []const u8,
        };
        const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for cancel_task (expected {\"task_id\": \"...\"})"), .exit_code = 2 };
        };
        defer parsed.deinit();

        if (!self.cancel(parsed.value.task_id)) {
            return .{ .output = try gpa.print("error: task '{s}' not found", .{parsed.value.task_id}), .exit_code = 1 };
        }
        return .{
            .output = try gpa.print("{{\"task_id\":\"{s}\",\"cancelled\":true}}", .{parsed.value.task_id}),
            .exit_code = 0,
        };
    }
};

fn cloneEntryInfo(a: Allocator, entry: *const TaskEntry, now_s: i64) Allocator.Error!protocol.TaskInfo {
    const end_ts = entry.finished_ts orelse now_s;
    const recent = try a.alloc([]const u8, entry.recent_actions.items.len);
    for (entry.recent_actions.items, 0..) |act, i| recent[i] = try a.dupe(u8, act);
    const reps = try a.alloc([]const u8, entry.reports.items.len);
    for (entry.reports.items, 0..) |r, i| reps[i] = try a.dupe(u8, r);
    return .{
        .id = try a.dupe(u8, entry.id),
        .session_id = try a.dupe(u8, entry.session_id),
        .goal = try a.dupe(u8, entry.goal),
        .status = entry.status,
        .reasoning_effort = try a.dupe(u8, entry.reasoning_effort),
        .steps = entry.steps,
        .max_steps = entry.max_steps,
        .tool_calls_executed = entry.tool_calls_executed,
        .elapsed_s = @max(@as(i64, 0), end_ts - entry.created_ts),
        .current_activity = if (entry.current_activity) |act| try a.dupe(u8, act) else null,
        .recent_actions = recent,
        .reports = reps,
        .pending_messages = @intCast(entry.inbox.items.len),
        .summary = if (entry.summary) |s| try a.dupe(u8, s) else null,
        .@"error" = if (entry.err_msg) |e| try a.dupe(u8, e) else null,
        .created_ts = entry.created_ts,
        .finished_ts = entry.finished_ts,
    };
}
