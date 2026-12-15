//! Thread-safe background sub-agent task manager for `delegate_async`,
//! `task_status`, `cancel_task`, and `task_done` SSE event delivery.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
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

const TaskEntry = struct {
    num_id: u64,
    id: []u8,
    session_id: []u8,
    goal: []u8,
    reasoning_effort: []u8,
    tools_scope: ?[][]u8 = null,
    status: protocol.TaskStatus = .running,
    steps: u32 = 0,
    tool_calls_executed: u32 = 0,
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
        if (self.summary) |s| gpa.free(s);
        if (self.err_msg) |e| gpa.free(e);
        gpa.destroy(self);
    }
};

/// Lightweight event ring slot referencing a completed `TaskEntry` without
/// duplicating its `session_id`, `summary`, or `err_msg` strings.
const TaskDoneEvent = struct {
    seq: u64,
    entry: *TaskEntry,
};

const EventRing = struct {
    buf: []TaskDoneEvent = &.{},
    head: usize = 0,
    len: usize = 0,
    cap: usize,

    fn deinit(self: *EventRing, gpa: Allocator) void {
        for (0..self.len) |i| {
            const idx = (self.head + i) % self.buf.len;
            self.buf[idx].entry.release(gpa);
        }
        if (self.buf.len > 0) gpa.free(self.buf);
        self.buf = &.{};
        self.head = 0;
        self.len = 0;
    }

    fn push(self: *EventRing, gpa: Allocator, ev: TaskDoneEvent) Allocator.Error!void {
        if (self.cap == 0) {
            ev.entry.release(gpa);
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
            self.buf[self.head].entry.release(gpa);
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
    /// Defaults to `reasoning_effort = "high"` so fast `thinking=off` turns can
    /// offload deep reasoning/tool work without blocking. Returns allocated `task_id`.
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
            reasoning_effort orelse "high",
            tools_scope,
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

    /// Returns a cloned snapshot of one task by `task_id`, or `null` if not found.
    pub fn get(self: *TaskManager, task_id: []const u8) Allocator.Error!?OwnedTaskInfo {
        _ = self.reapFinished();
        const num_id = parseTaskId(task_id) orelse return null;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const entry = self.entries_by_id.get(num_id) orelse return null;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const info = try cloneEntryInfo(arena.allocator(), entry);
        return .{ .arena = arena, .info = info };
    }

    /// Lists cloned snapshots of all retained tasks (optionally filtered to `session_id_opt`).
    pub fn list(self: *TaskManager, session_id_opt: ?[]const u8) Allocator.Error!OwnedTaskList {
        _ = self.reapFinished();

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
            try out.append(a, try cloneEntryInfo(a, entry));
        }
        return .{ .arena = arena, .items = try out.toOwnedSlice(a) };
    }

    /// Collects all `task_done` events for `session_id` with sequence `> after_seq`.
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
            try out.append(a, .{
                .type = .task_done,
                .task_id = try a.dupe(u8, entry.id),
                .status = @tagName(entry.status),
                .text = if (entry.summary) |s| try a.dupe(u8, s) else null,
                .message = if (entry.err_msg) |m| try a.dupe(u8, m) else null,
                .steps = entry.steps,
            });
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
};

fn cloneEntryInfo(a: Allocator, entry: *const TaskEntry) Allocator.Error!protocol.TaskInfo {
    return .{
        .id = try a.dupe(u8, entry.id),
        .session_id = try a.dupe(u8, entry.session_id),
        .goal = try a.dupe(u8, entry.goal),
        .status = entry.status,
        .reasoning_effort = try a.dupe(u8, entry.reasoning_effort),
        .steps = entry.steps,
        .tool_calls_executed = entry.tool_calls_executed,
        .summary = if (entry.summary) |s| try a.dupe(u8, s) else null,
        .@"error" = if (entry.err_msg) |e| try a.dupe(u8, e) else null,
        .created_ts = entry.created_ts,
        .finished_ts = entry.finished_ts,
    };
}

// ---- Unit tests ------------------------------------------------------------

const StatelessTestLlm = struct {
    mode: enum { ok, fail, block_until_release } = .ok,
    io: std.Io,
    release_flag: std.atomic.Value(bool) = .init(false),
    started_count: std.atomic.Value(u32) = .init(0),

    fn client(self: *StatelessTestLlm) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeErased,
            .evictNamespaceFn = noopEvict,
            .setVramFreeMibFn = noopVram,
        };
    }

    fn noopEvict(_: *anyopaque, _: Allocator, _: []const u8) bool {
        return true;
    }

    fn noopVram(_: *anyopaque, _: Allocator, _: ?u64, _: bool) bool {
        return true;
    }

    fn completeErased(
        ctx: *anyopaque,
        gpa: Allocator,
        _: llm.ChatRequest,
        _: ?llm.DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *StatelessTestLlm = @ptrCast(@alignCast(ctx));
        _ = self.started_count.fetchAdd(1, .acq_rel);
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        switch (self.mode) {
            .ok => {
                return .{
                    .content = try gpa.dupe(u8, "distilled ok"),
                    .reasoning = try gpa.dupe(u8, ""),
                    .tool_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0),
                };
            },
            .fail => return error.HttpError,
            .block_until_release => {
                while (!self.release_flag.load(.acquire)) {
                    if (cancel_flag.load(.acquire)) return error.Cancelled;
                    self.io.sleep(.fromMilliseconds(2), .awake) catch |err| {
                        log.warn("test llm sleep error: {t}", .{err});
                        break;
                    };
                }
                if (cancel_flag.load(.acquire)) return error.Cancelled;
                return .{
                    .content = try gpa.dupe(u8, "unblocked ok"),
                    .reasoning = try gpa.dupe(u8, ""),
                    .tool_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0),
                };
            },
        }
    }
};

test "TaskManager reaps threads and bounds entries/events across >500 tasks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try core.Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();

    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

    var fast_llm = StatelessTestLlm{ .mode = .ok, .io = io };

    const total_tasks: usize = 520;
    for (0..total_tasks) |i| {
        const goal = try gpa.print("task #{d}", .{i + 1});
        defer gpa.free(goal);
        const tid = try eng.tasks.spawn(&eng, sid, goal, null, "high", 1, fast_llm.client());
        defer gpa.free(tid);
        try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    }

    _ = eng.tasks.reapFinished();
    try std.testing.expectEqual(@as(usize, 0), eng.tasks.unjoinedThreadCount());
    try std.testing.expectEqual(default_max_completed, eng.tasks.entryCount());
    try std.testing.expectEqual(default_max_events, eng.tasks.eventCount());

    // Oldest task should have been evicted; newest task must remain accessible.
    try std.testing.expect((try eng.tasks.get("t-1")) == null);
    var latest = (try eng.tasks.get("t-520")).?;
    defer latest.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.done, latest.info.status);
    try std.testing.expectEqualStrings("distilled ok", latest.info.summary.?);

    var evs = try eng.tasks.collectEvents(sid, 0);
    defer evs.deinit();
    try std.testing.expectEqual(default_max_events, evs.events.len);
    try std.testing.expectEqual(@as(u64, total_tasks), evs.last_seq);
}

test "TaskManager never evicts running tasks, supports cancel/error paths & Condition wait" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try core.Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();
    // Use tight limits to verify eviction skips `.running` tasks.
    eng.tasks.deinit();
    eng.tasks = TaskManager.initWithLimits(gpa, io, 3, 3);

    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

    // 1. Spawn a long-running task that stays `.running` while completed tasks churn.
    var slow_llm = StatelessTestLlm{ .mode = .block_until_release, .io = io };
    const slow_id = try eng.tasks.spawn(&eng, sid, "slow task", null, "high", 1, slow_llm.client());
    defer gpa.free(slow_id);

    // Confirm waitUntilDone returns false quickly on timeout while still running.
    try std.testing.expect(!eng.tasks.waitUntilDone(slow_id, 10));
    try std.testing.expect(!eng.tasks.waitUntilDone("invalid-id", 10));

    // 2. Spawn 4 fast `.done` tasks + 1 `.failed` task to exceed max_completed=3.
    var ok_llm = StatelessTestLlm{ .mode = .ok, .io = io };
    for (0..4) |_| {
        const tid = try eng.tasks.spawn(&eng, sid, "fast", null, "high", 1, ok_llm.client());
        defer gpa.free(tid);
        try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    }

    var fail_llm = StatelessTestLlm{ .mode = .fail, .io = io };
    const fail_id = try eng.tasks.spawn(&eng, sid, "failing", null, "high", 1, fail_llm.client());
    defer gpa.free(fail_id);
    try std.testing.expect(eng.tasks.waitUntilDone(fail_id, 5000));

    var fail_info = (try eng.tasks.get(fail_id)).?;
    defer fail_info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.failed, fail_info.info.status);
    try std.testing.expect(fail_info.info.@"error" != null);

    // Slow task must STILL be retained alongside the 3 retained completed tasks (total 4).
    try std.testing.expectEqual(@as(usize, 4), eng.tasks.entryCount());
    try std.testing.expectEqual(@as(usize, 3), eng.tasks.eventCount());
    var slow_info = (try eng.tasks.get(slow_id)).?;
    defer slow_info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.running, slow_info.info.status);

    // 3. Cancel the slow task and verify Condition wakes promptly & reaps its thread.
    try std.testing.expect(eng.tasks.cancel(slow_id));
    try std.testing.expect(!eng.tasks.cancel("t-99999"));
    try std.testing.expect(eng.tasks.waitUntilDone(slow_id, 5000));

    var slow_done = (try eng.tasks.get(slow_id)).?;
    defer slow_done.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.cancelled, slow_done.info.status);
    try std.testing.expectEqual(@as(usize, 0), eng.tasks.unjoinedThreadCount());
    try std.testing.expectEqual(@as(usize, 3), eng.tasks.entryCount());
}
