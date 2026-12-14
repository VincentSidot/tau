//! Thread-safe background sub-agent task manager for `delegate_async`,
//! `task_status`, `cancel_task`, and `task_done` SSE event delivery.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const Allocator = std.mem.Allocator;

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
    id: []u8,
    session_id: []u8,
    goal: []u8,
    reasoning_effort: []u8,
    tools_scope: ?[][]u8 = null,
    status: protocol.TaskStatus = .running,
    steps: u32 = 0,
    summary: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    created_ts: i64 = 0,
    finished_ts: ?i64 = null,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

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

const TaskDoneEvent = struct {
    seq: u64,
    session_id: []u8,
    task_id: []u8,
    status: protocol.TaskStatus,
    summary: ?[]u8,
    err_msg: ?[]u8,
    steps: u32,

    fn deinit(self: *TaskDoneEvent, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.task_id);
        if (self.summary) |s| gpa.free(s);
        if (self.err_msg) |e| gpa.free(e);
    }
};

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
    next_id: u64 = 0,
    next_event_seq: u64 = 1,
    entries: std.ArrayList(*TaskEntry) = .empty,
    events: std.ArrayList(TaskDoneEvent) = .empty,

    /// Initializes an empty `TaskManager`.
    pub fn init(gpa: Allocator, io: std.Io) TaskManager {
        return .{ .gpa = gpa, .io = io };
    }

    /// Cancels all running background workers, joins their threads, and frees all memory.
    pub fn deinit(self: *TaskManager) void {
        var threads: std.ArrayList(std.Thread) = .empty;
        defer threads.deinit(self.gpa);

        self.mu.lockUncancelable(self.io);
        for (self.entries.items) |entry| {
            entry.cancel_flag.store(true, .release);
            if (entry.thread) |th| {
                threads.append(self.gpa, th) catch {
                    // Fallback: join synchronously below if OOM while collecting.
                    self.mu.unlock(self.io);
                    th.join();
                    self.mu.lockUncancelable(self.io);
                };
                entry.thread = null;
            }
        }
        self.mu.unlock(self.io);

        for (threads.items) |th| th.join();

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |entry| entry.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        for (self.events.items) |*ev| ev.deinit(self.gpa);
        self.events.deinit(self.gpa);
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
        const entry = self.gpa.create(TaskEntry) catch return error.OutOfMemory;
        errdefer self.gpa.destroy(entry);

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));

        self.mu.lockUncancelable(self.io);
        self.next_id += 1;
        const seq = self.next_id;
        self.mu.unlock(self.io);

        const id = self.gpa.print("t-{d}", .{seq}) catch return error.OutOfMemory;
        errdefer self.gpa.free(id);
        const sid_copy = self.gpa.dupe(u8, session_id) catch return error.OutOfMemory;
        errdefer self.gpa.free(sid_copy);
        const goal_copy = self.gpa.dupe(u8, goal) catch return error.OutOfMemory;
        errdefer self.gpa.free(goal_copy);
        const re_copy = self.gpa.dupe(u8, reasoning_effort orelse "high") catch return error.OutOfMemory;
        errdefer self.gpa.free(re_copy);

        var scope_copy: ?[][]u8 = null;
        errdefer if (scope_copy) |sc| {
            for (sc) |s| self.gpa.free(s);
            self.gpa.free(sc);
        };
        if (tools_scope) |sc| {
            const arr = self.gpa.alloc([]u8, sc.len) catch return error.OutOfMemory;
            var built: usize = 0;
            errdefer {
                for (arr[0..built]) |s| self.gpa.free(s);
                self.gpa.free(arr);
            }
            for (sc, 0..) |item, i| {
                arr[i] = self.gpa.dupe(u8, item) catch return error.OutOfMemory;
                built = i + 1;
            }
            scope_copy = arr;
        }

        entry.* = .{
            .id = id,
            .session_id = sid_copy,
            .goal = goal_copy,
            .reasoning_effort = re_copy,
            .tools_scope = scope_copy,
            .status = .running,
            .created_ts = now_s,
        };

        const out_id = self.gpa.dupe(u8, id) catch return error.OutOfMemory;
        errdefer self.gpa.free(out_id);

        self.mu.lockUncancelable(self.io);
        self.entries.append(self.gpa, entry) catch {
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
            _ = self.entries.pop();
            self.mu.unlock(self.io);
            entry.deinit(self.gpa);
            return error.SpawnFailed;
        };
        entry.thread = th;
        self.mu.unlock(self.io);

        return out_id;
    }

    /// Requests cancellation of `task_id`. Returns `true` if the task exists.
    pub fn cancel(self: *TaskManager, task_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.id, task_id)) {
                entry.cancel_flag.store(true, .release);
                return true;
            }
        }
        return false;
    }

    /// Returns a cloned snapshot of one task by `task_id`, or `null` if not found.
    pub fn get(self: *TaskManager, task_id: []const u8) Allocator.Error!?OwnedTaskInfo {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.id, task_id)) {
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                errdefer arena.deinit();
                const info = try cloneEntryInfo(arena.allocator(), entry);
                return .{ .arena = arena, .info = info };
            }
        }
        return null;
    }

    /// Lists cloned snapshots of all tasks (optionally filtered to `session_id_opt`).
    pub fn list(self: *TaskManager, session_id_opt: ?[]const u8) Allocator.Error!OwnedTaskList {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var out: std.ArrayList(protocol.TaskInfo) = .empty;
        for (self.entries.items) |entry| {
            if (session_id_opt) |sid| {
                if (!std.mem.eql(u8, entry.session_id, sid)) continue;
            }
            try out.append(a, try cloneEntryInfo(a, entry));
        }
        return .{ .arena = arena, .items = try out.toOwnedSlice(a) };
    }

    /// Collects all `task_done` events for `session_id` with sequence `> after_seq`.
    pub fn collectEvents(self: *TaskManager, session_id: []const u8, after_seq: u64) Allocator.Error!OwnedTaskEvents {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var out: std.ArrayList(protocol.TurnEvent) = .empty;
        var max_seq = after_seq;
        for (self.events.items) |ev| {
            if (ev.seq <= after_seq) continue;
            if (!std.mem.eql(u8, ev.session_id, session_id)) continue;
            if (ev.seq > max_seq) max_seq = ev.seq;
            try out.append(a, .{
                .type = .task_done,
                .task_id = try a.dupe(u8, ev.task_id),
                .status = @tagName(ev.status),
                .text = if (ev.summary) |s| try a.dupe(u8, s) else null,
                .message = if (ev.err_msg) |m| try a.dupe(u8, m) else null,
                .steps = ev.steps,
            });
        }
        return .{ .arena = arena, .events = try out.toOwnedSlice(a), .last_seq = max_seq };
    }

    /// Waits up to `timeout_ms` for `task_id` to reach a terminal state (helper for tests/CLI).
    pub fn waitUntilDone(self: *TaskManager, task_id: []const u8, timeout_ms: u64) bool {
        var waited: u64 = 0;
        while (waited <= timeout_ms) : (waited += 5) {
            self.mu.lockUncancelable(self.io);
            var finished = false;
            var exists = false;
            for (self.entries.items) |entry| {
                if (std.mem.eql(u8, entry.id, task_id)) {
                    exists = true;
                    finished = entry.status != .running;
                    break;
                }
            }
            self.mu.unlock(self.io);
            if (!exists or finished) return finished;
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        return false;
    }

    fn workerMain(args: WorkerArgs) void {
        const self = args.manager;
        const entry = args.entry;

        var owned_refs = args.engine.store.loadRefs(entry.session_id) catch |err| {
            self.finishEntry(entry, .failed, 0, null, @errorName(err));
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
                self.finishEntry(entry, .cancelled, 0, null, "cancelled");
            } else {
                self.finishEntry(entry, .failed, 0, null, @errorName(err));
            }
            return;
        };
        if (std.mem.trim(u8, sub.summary, " \t\r\n").len == 0) {
            self.gpa.free(sub.summary);
            self.finishEntry(entry, .failed, sub.steps, null, "sub-agent completed without producing a summary");
            return;
        }
        self.finishEntry(entry, .done, sub.steps, sub.summary, null);
    }

    fn finishEntry(
        self: *TaskManager,
        entry: *TaskEntry,
        status: protocol.TaskStatus,
        steps: u32,
        summary_owned: ?[]u8,
        err_msg_opt: ?[]const u8,
    ) void {
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const err_copy = if (err_msg_opt) |m| self.gpa.dupe(u8, m) catch null else null;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        entry.status = status;
        entry.steps = steps;
        entry.summary = summary_owned;
        entry.err_msg = err_copy;
        entry.finished_ts = now_s;

        const seq = self.next_event_seq;
        self.next_event_seq += 1;

        const ev_sid = self.gpa.dupe(u8, entry.session_id) catch return;
        const ev_tid = self.gpa.dupe(u8, entry.id) catch {
            self.gpa.free(ev_sid);
            return;
        };
        const ev_sum = if (summary_owned) |s| self.gpa.dupe(u8, s) catch null else null;
        const ev_err = if (err_msg_opt) |m| self.gpa.dupe(u8, m) catch null else null;
        self.events.append(self.gpa, .{
            .seq = seq,
            .session_id = ev_sid,
            .task_id = ev_tid,
            .status = status,
            .summary = ev_sum,
            .err_msg = ev_err,
            .steps = steps,
        }) catch {
            self.gpa.free(ev_sid);
            self.gpa.free(ev_tid);
            if (ev_sum) |s| self.gpa.free(s);
            if (ev_err) |e| self.gpa.free(e);
        };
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
        .summary = if (entry.summary) |s| try a.dupe(u8, s) else null,
        .@"error" = if (entry.err_msg) |e| try a.dupe(u8, e) else null,
        .created_ts = entry.created_ts,
        .finished_ts = entry.finished_ts,
    };
}
