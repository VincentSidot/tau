//! Data structures, bounded event ring, and arena-owned snapshot helpers
//! backing `TaskManager` in `src/core/tasks.zig`.

const std = @import("std");
const protocol = @import("protocol");
const step_kind = @import("step_kind.zig");

const Allocator = std.mem.Allocator;

/// Owned timed action recorded on a `TaskEntry` (`#50`).
pub const OwnedTaskAction = struct {
    ts_ms: i64,
    kind: protocol.StepKind,
    label: []u8,
    duration_ms: u64 = 0,
};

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

/// Arena-owned batch of `task_done` / `task_progress` events drained for a session.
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
    DepthExceeded,
    ActiveLimitExceeded,
};

/// Optional multi-agent governance and neutrino execution config (`#23`).
pub const AgentSpawnConfig = struct {
    parent_id: ?[]const u8 = null,
    group_id: ?[]const u8 = null,
    depth: u8 = 1,
    inherit_history: bool = true,
    cache_namespace: ?[]const u8 = null,
    thinking_budget_tokens: ?u32 = null,
    latent_steps: ?u32 = null,
    include_entropy: bool = false,
    response_format_json: ?[]const u8 = null,
    tool_mode: ?[]const u8 = null,
};

/// Extra per-agent metrics snapshot (entropy, group, depth, request id).
pub const AgentMeta = struct {
    depth: u8 = 1,
    first_step_entropy: ?f32 = null,
    mean_entropy: ?f32 = null,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    cached_tokens: u32 = 0,
};

/// Callback invoked by `TaskManager` on lifecycle transitions (`task_started`,
/// `task_progress`, `task_done`) so the daemon can publish `/events` (`#64`).
pub const TaskEventHook = struct {
    ctx: *anyopaque,
    onEventFn: *const fn (
        ctx: *anyopaque,
        ev_type: []const u8,
        session_id: []const u8,
        task_id: []const u8,
        goal_opt: ?[]const u8,
        status_opt: ?[]const u8,
    ) void,
};

/// Callback invoked by `TaskManager` on live sub-agent progress updates (`#100`).
pub const TaskProgressHook = struct {
    ctx: *anyopaque,
    onProgressFn: *const fn (ctx: *anyopaque, session_id: []const u8, ev: protocol.TurnEvent) void,
};

/// Delivery outcome for `TaskManager.sendMessage`.
pub const SendMessageOutcome = enum {
    delivered,
    not_found,
    not_running,
};

/// Mutable state for one background sub-agent task managed by `TaskManager`.
pub const TaskEntry = struct {
    num_id: u64,
    id: []u8,
    session_id: []u8,
    goal: []u8,
    reasoning_effort: []u8,
    tools_scope: ?[][]u8 = null,
    status: protocol.TaskStatus = .running,
    phase: protocol.TaskPhase = .thinking,
    steps: u32 = 0,
    max_steps: u32 = 8,
    tool_calls_executed: u32 = 0,
    current_activity: ?[]u8 = null,
    live_trace: std.ArrayList(u8) = .empty,
    recent_actions: std.ArrayList([]u8) = .empty,
    timed_actions: std.ArrayList(OwnedTaskAction) = .empty,
    last_action_ts_ms: i64 = 0,
    name: ?[]u8 = null,
    reports: std.ArrayList([]u8) = .empty,
    inbox: std.ArrayList([]u8) = .empty,
    summary: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    /// Serialized JSONL history of the sub-agent's turns for `POST /tasks/:id/extend` (`#64`).
    history_jsonl: ?[]u8 = null,
    created_ts: i64 = 0,
    finished_ts: ?i64 = null,
    /// Monotonic completion order set in `finishEntry` so eviction always drops
    /// the oldest completed task rather than a newly finished earlier-spawned task.
    finish_seq: u64 = 0,
    /// Multi-agent parent identifier (e.g. `"main"` or `"t-1"`), if spawned via `agent/*`.
    parent_id: ?[]u8 = null,
    /// Optional group workspace identifier (`/void/groups/<gid>/`).
    group_id: ?[]u8 = null,
    /// Nesting depth (`1` for direct child of `main`, capped at `max_agent_depth = 2`).
    depth: u8 = 1,
    /// Targeted `X-Request-Id` sent to `neutrino-serve` for per-agent cancellation (`#141`).
    request_id: ?[]u8 = null,
    /// Optional explicit `cache_namespace` (e.g. `"grp:<gid>"`).
    cache_namespace: ?[]u8 = null,
    /// Whether to inherit parent conversation prefix (`agent/fork` vs `agent/spawn`).
    inherit_history: bool = true,
    thinking_budget_tokens: ?u32 = null,
    latent_steps: ?u32 = null,
    include_entropy: bool = false,
    response_format_json: ?[]u8 = null,
    tool_mode: ?[]u8 = null,
    first_step_entropy: ?f32 = null,
    mean_entropy: ?f32 = null,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    /// Latest serialized `.progress` JSON for this running sub-agent (`#100`, cleared on finish).
    current_progress_json: ?[]u8 = null,
    progress_gen: u64 = 0,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Shared ownership count between `entry_order` (+1) and `events` ring (+1).
    /// Protected by `TaskManager.mu`; freed when it reaches 0.
    ref_count: u8 = 1,

    /// Allocates and initializes a new running `TaskEntry`.
    pub fn create(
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
        const name_copy = try step_kind.deriveShortTaskName(gpa, goal);
        errdefer gpa.free(name_copy);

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
            .name = name_copy,
            .tools_scope = scope_copy,
            .status = .running,
            .max_steps = max_steps,
            .created_ts = created_ts,
            .ref_count = 1,
        };
        return entry;
    }

    /// Applies multi-agent `AgentSpawnConfig` fields and assigns a targeted `X-Request-Id`.
    pub fn applyAgentConfig(
        self: *TaskEntry,
        gpa: Allocator,
        session_id: []const u8,
        seq: u64,
        cfg: AgentSpawnConfig,
    ) Allocator.Error!void {
        self.depth = cfg.depth;
        self.inherit_history = cfg.inherit_history;
        self.thinking_budget_tokens = cfg.thinking_budget_tokens;
        self.latent_steps = cfg.latent_steps;
        self.include_entropy = cfg.include_entropy;
        self.request_id = try gpa.print("req-{s}-{d}", .{ session_id, seq });
        if (cfg.parent_id) |p| self.parent_id = try gpa.dupe(u8, p);
        if (cfg.group_id) |g| self.group_id = try gpa.dupe(u8, g);
        if (cfg.cache_namespace) |n| self.cache_namespace = try gpa.dupe(u8, n);
        if (cfg.response_format_json) |rf| self.response_format_json = try gpa.dupe(u8, rf);
        if (cfg.tool_mode) |tm| self.tool_mode = try gpa.dupe(u8, tm);
    }

    /// Returns true if `self` is a direct or depth-2 descendant of `root_id`.
    pub fn isDescendantOf(
        self: *const TaskEntry,
        root_id: []const u8,
        by_id: *const std.AutoHashMapUnmanaged(u64, *TaskEntry),
    ) bool {
        const pid = self.parent_id orelse return false;
        if (std.mem.eql(u8, pid, root_id)) return true;
        if (parseTaskId(pid)) |pnum| {
            if (by_id.get(pnum)) |pe| {
                if (pe.parent_id) |gpid| return std.mem.eql(u8, gpid, root_id);
            }
        }
        return false;
    }

    /// Decrements the shared reference count, freeing `self` when it reaches zero.
    pub fn release(self: *TaskEntry, gpa: Allocator) void {
        std.debug.assert(self.ref_count > 0);
        self.ref_count -= 1;
        if (self.ref_count == 0) {
            self.deinit(gpa);
        }
    }

    /// Frees all owned buffers and destroys `self`.
    pub fn deinit(self: *TaskEntry, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.session_id);
        gpa.free(self.goal);
        gpa.free(self.reasoning_effort);
        if (self.tools_scope) |scope| {
            for (scope) |s| gpa.free(s);
            gpa.free(scope);
        }
        if (self.current_activity) |a| gpa.free(a);
        self.live_trace.deinit(gpa);
        for (self.recent_actions.items) |a| gpa.free(a);
        self.recent_actions.deinit(gpa);
        for (self.timed_actions.items) |a| gpa.free(a.label);
        self.timed_actions.deinit(gpa);
        if (self.name) |n| gpa.free(n);
        for (self.reports.items) |r| gpa.free(r);
        self.reports.deinit(gpa);
        for (self.inbox.items) |m| gpa.free(m);
        self.inbox.deinit(gpa);
        if (self.summary) |s| gpa.free(s);
        if (self.err_msg) |e| gpa.free(e);
        if (self.history_jsonl) |h| gpa.free(h);
        if (self.parent_id) |p| gpa.free(p);
        if (self.group_id) |g| gpa.free(g);
        if (self.request_id) |r| gpa.free(r);
        if (self.cache_namespace) |n| gpa.free(n);
        if (self.response_format_json) |rf| gpa.free(rf);
        if (self.tool_mode) |tm| gpa.free(tm);
        if (self.current_progress_json) |cp| gpa.free(cp);
        gpa.destroy(self);
    }
};

/// Lightweight event ring slot referencing a `TaskEntry` (`task_done` or `task_progress`).
pub const TaskDoneEvent = struct {
    seq: u64,
    kind: protocol.EventKind = .task_done,
    notify_parent: bool = false,
    progress_text: ?[]u8 = null,
    entry: *TaskEntry,

    /// Releases any owned progress text and decrements `entry.ref_count`.
    pub fn release(self: TaskDoneEvent, gpa: Allocator) void {
        if (self.progress_text) |t| gpa.free(t);
        self.entry.release(gpa);
    }
};

/// Bounded circular buffer of `TaskDoneEvent`s with ref-counted `TaskEntry` handles.
pub const EventRing = struct {
    buf: []TaskDoneEvent = &.{},
    head: usize = 0,
    len: usize = 0,
    cap: usize,

    /// Releases all retained events and frees the ring buffer.
    pub fn deinit(self: *EventRing, gpa: Allocator) void {
        for (0..self.len) |i| {
            const idx = (self.head + i) % self.buf.len;
            self.buf[idx].release(gpa);
        }
        if (self.buf.len > 0) gpa.free(self.buf);
        self.buf = &.{};
        self.head = 0;
        self.len = 0;
    }

    /// Pushes `ev` into the ring, evicting and releasing the oldest slot if full.
    pub fn push(self: *EventRing, gpa: Allocator, ev: TaskDoneEvent) Allocator.Error!void {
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

    /// Returns the `idx`-th oldest event in the ring.
    pub fn at(self: *const EventRing, idx: usize) TaskDoneEvent {
        return self.buf[(self.head + idx) % self.buf.len];
    }
};

/// Parses a `"t-<num>"` task identifier into its numeric key.
pub fn parseTaskId(task_id: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, task_id, "t-")) return null;
    const digits = task_id[2..];
    if (digits.len == 0) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// Clones `entry` into an arena-allocated `protocol.TaskInfo` snapshot.
pub fn cloneEntryInfo(a: Allocator, entry: *const TaskEntry, now_s: i64) Allocator.Error!protocol.TaskInfo {
    const end_ts = entry.finished_ts orelse now_s;
    const recent = try a.alloc([]const u8, entry.recent_actions.items.len);
    for (entry.recent_actions.items, 0..) |act, i| recent[i] = try a.dupe(u8, act);
    const timed = try a.alloc(protocol.timeline.TaskAction, entry.timed_actions.items.len);
    for (entry.timed_actions.items, 0..) |ta, i| {
        timed[i] = .{
            .ts_ms = ta.ts_ms,
            .kind = ta.kind,
            .label = try a.dupe(u8, ta.label),
            .duration_ms = ta.duration_ms,
        };
    }
    const reps = try a.alloc([]const u8, entry.reports.items.len);
    for (entry.reports.items, 0..) |r, i| reps[i] = try a.dupe(u8, r);
    return .{
        .id = try a.dupe(u8, entry.id),
        .session_id = try a.dupe(u8, entry.session_id),
        .goal = try a.dupe(u8, entry.goal),
        .status = entry.status,
        .phase = entry.phase,
        .reasoning_effort = try a.dupe(u8, entry.reasoning_effort),
        .steps = entry.steps,
        .max_steps = entry.max_steps,
        .tool_calls_executed = entry.tool_calls_executed,
        .elapsed_s = @max(@as(i64, 0), end_ts - entry.created_ts),
        .current_activity = if (entry.current_activity) |act| try a.dupe(u8, act) else null,
        .live_trace = if (entry.live_trace.items.len > 0) try a.dupe(u8, entry.live_trace.items) else null,
        .recent_actions = recent,
        .reports = reps,
        .pending_messages = @intCast(entry.inbox.items.len),
        .summary = if (entry.summary) |s| try a.dupe(u8, s) else null,
        .@"error" = if (entry.err_msg) |e| try a.dupe(u8, e) else null,
        .created_ts = entry.created_ts,
        .finished_ts = entry.finished_ts,
        .parent_id = if (entry.parent_id) |p| try a.dupe(u8, p) else null,
        .group_id = if (entry.group_id) |g| try a.dupe(u8, g) else null,
        .depth = entry.depth,
        .name = if (entry.name) |n| try a.dupe(u8, n) else null,
        .actions = timed,
    };
}

/// Clones the latest serialized `.progress` JSON of all running tasks belonging to `session_id` (`#100`).
pub fn snapshotSessionProgressAlloc(
    gpa: Allocator,
    entries: []const *TaskEntry,
    session_id: []const u8,
) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    for (entries) |entry| {
        if (entry.status != .running) continue;
        if (!std.mem.eql(u8, entry.session_id, session_id)) continue;
        if (entry.current_progress_json) |pj| {
            try out.append(gpa, try gpa.dupe(u8, pj));
        }
    }
    return out.toOwnedSlice(gpa);
}
