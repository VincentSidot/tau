//! Built-in orchestration tool handlers (`delegate_async`, `task_status`,
//! `message_task`, `cancel_task`) delegating into `TaskManager`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");
const tasks = @import("tasks.zig");
const te = @import("task_entry.zig");

const Allocator = std.mem.Allocator;

/// Live `TaskManager` registration for a synchronous inline sub-agent (`fork_distill`)
/// so the Agents Inspector panel (`GET /tasks`) streams its real-time phase, steps,
/// tool calls, and token trace without triggering a spurious background wakeup event.
pub const InlineTaskHandle = struct {
    tm: *tasks.TaskManager,
    entry: *te.TaskEntry,

    /// Registers a new running inline sub-agent entry in `tm`.
    pub fn begin(
        tm: *tasks.TaskManager,
        session_id: []const u8,
        goal: []const u8,
        reasoning_effort: ?[]const u8,
        tools_scope: ?[]const []const u8,
        max_steps: u32,
    ) Allocator.Error!InlineTaskHandle {
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(tm.io, .real).toNanoseconds(), std.time.ns_per_s));
        tm.mu.lockUncancelable(tm.io);
        const num_id = tm.next_id;
        tm.next_id += 1;
        tm.mu.unlock(tm.io);

        const entry = try te.TaskEntry.create(
            tm.gpa,
            num_id,
            session_id,
            goal,
            reasoning_effort orelse "default",
            tools_scope,
            max_steps,
            now_s,
        );
        errdefer entry.release(tm.gpa);

        tm.mu.lockUncancelable(tm.io);
        defer tm.mu.unlock(tm.io);
        try tm.entry_order.append(tm.gpa, entry);
        errdefer _ = tm.entry_order.pop();
        try tm.entries_by_id.put(tm.gpa, num_id, entry);
        return .{ .tm = tm, .entry = entry };
    }

    /// Returns live `ProgressHooks` streaming step, tool, and token trace into `TaskManager`.
    pub fn progressHooks(self: *InlineTaskHandle) core.explore.ProgressHooks {
        return .{
            .ctx = self,
            .onActivityFn = onActivity,
            .onReportFn = onReport,
            .drainInboxFn = drainInbox,
            .onTraceFn = onTrace,
            .enable_report_progress = false,
        };
    }

    /// Marks the inline task complete without pushing a background wakeup event.
    pub fn finish(
        self: *InlineTaskHandle,
        status: protocol.TaskStatus,
        steps: u32,
        tool_calls_executed: u32,
        summary_opt: ?[]const u8,
        err_msg_opt: ?[]const u8,
    ) void {
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.tm.io, .real).toNanoseconds(), std.time.ns_per_s));
        const sum_copy = if (summary_opt) |s| self.tm.gpa.dupe(u8, s) catch null else null;
        const err_copy = if (err_msg_opt) |m| self.tm.gpa.dupe(u8, m) catch null else null;

        self.tm.mu.lockUncancelable(self.tm.io);
        defer self.tm.mu.unlock(self.tm.io);
        self.entry.status = status;
        self.entry.phase = .idle;
        self.entry.steps = steps;
        self.entry.tool_calls_executed = tool_calls_executed;
        self.entry.summary = sum_copy;
        self.entry.err_msg = err_copy;
        self.entry.finished_ts = now_s;
        self.entry.finish_seq = self.tm.next_event_seq;
        self.tm.next_event_seq += 1;
        self.tm.completed_count += 1;
        self.tm.evictCompletedLocked();
        self.tm.cond.broadcast(self.tm.io);
    }

    fn onActivity(raw: *anyopaque, step: u32, tool_calls: u32, activity: []const u8, push_recent: bool) void {
        const self: *InlineTaskHandle = @ptrCast(@alignCast(raw));
        self.tm.recordActivityEntry(self.entry, step, tool_calls, activity, push_recent);
    }

    fn onReport(raw: *anyopaque, message: []const u8, notify_parent: bool) void {
        const self: *InlineTaskHandle = @ptrCast(@alignCast(raw));
        self.tm.recordProgressEntry(self.entry, message, notify_parent);
    }

    fn drainInbox(raw: *anyopaque, gpa: Allocator) Allocator.Error![][]u8 {
        const self: *InlineTaskHandle = @ptrCast(@alignCast(raw));
        return self.tm.drainInboxEntry(self.entry, gpa);
    }

    fn onTrace(raw: *anyopaque, phase: protocol.TaskPhase, text: []const u8, reset: bool) void {
        const self: *InlineTaskHandle = @ptrCast(@alignCast(raw));
        self.tm.recordTraceEntry(self.entry, phase, text, reset);
    }
};

/// Executes the `delegate_async` tool call on behalf of `Engine.runTurn`.
pub fn execDelegateAsync(
    tm: *tasks.TaskManager,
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
    const task_id = tm.spawn(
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
        error.DepthExceeded => return .{ .output = try gpa.dupe(u8, "error: maximum sub-agent depth exceeded"), .exit_code = 1 },
        error.ActiveLimitExceeded => return .{ .output = try gpa.dupe(u8, "error: maximum concurrent sub-agents reached"), .exit_code = 1 },
    };
    defer gpa.free(task_id);

    const payload = try std.json.Stringify.valueAlloc(gpa, .{
        .task_id = task_id,
        .status = "running",
        .reasoning_effort = parsed.value.reasoning_effort orelse "high",
    }, .{});
    return .{ .output = payload, .exit_code = 0 };
}

/// Executes the `task_status` tool call returning live progress and reports.
pub fn execTaskStatus(
    tm: *tasks.TaskManager,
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
        var info_opt = try tm.get(tid);
        if (info_opt) |*owned| {
            defer owned.deinit();
            const body = try std.json.Stringify.valueAlloc(gpa, owned.info, .{ .emit_null_optional_fields = false });
            return .{ .output = body, .exit_code = 0 };
        }
        return .{ .output = try gpa.print("error: task '{s}' not found", .{tid}), .exit_code = 1 };
    }

    var listed = try tm.list(session_id);
    defer listed.deinit();
    const body = try std.json.Stringify.valueAlloc(gpa, protocol.TasksListResponse{
        .tasks = listed.items,
    }, .{ .emit_null_optional_fields = false });
    return .{ .output = body, .exit_code = 0 };
}

/// Executes the `message_task` tool call delivering a live question/instruction to a running task.
pub fn execMessageTask(tm: *tasks.TaskManager, gpa: Allocator, args_json: []const u8) Allocator.Error!tools.ToolResult {
    const Args = struct { task_id: []const u8, message: []const u8 };
    const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for message_task (expected {\"task_id\":\"...\",\"message\":\"...\"})"), .exit_code = 2 };
    defer parsed.deinit();
    return switch (try tm.sendMessage(parsed.value.task_id, parsed.value.message)) {
        .delivered => .{ .output = try gpa.print("{{\"task_id\":\"{s}\",\"delivered\":true}}", .{parsed.value.task_id}), .exit_code = 0 },
        .not_found => .{ .output = try gpa.print("error: task '{s}' not found", .{parsed.value.task_id}), .exit_code = 1 },
        .not_running => .{ .output = try gpa.print("error: task '{s}' is no longer running", .{parsed.value.task_id}), .exit_code = 1 },
    };
}

/// Executes the `cancel_task` tool call on behalf of `Engine.runTurn`.
pub fn execCancelTask(tm: *tasks.TaskManager, gpa: Allocator, args_json: []const u8) Allocator.Error!tools.ToolResult {
    const Args = struct { task_id: []const u8 };
    const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for cancel_task (expected {\"task_id\": \"...\"})"), .exit_code = 2 };
    defer parsed.deinit();
    if (!tm.cancel(parsed.value.task_id)) {
        return .{ .output = try gpa.print("error: task '{s}' not found", .{parsed.value.task_id}), .exit_code = 1 };
    }
    return .{ .output = try gpa.print("{{\"task_id\":\"{s}\",\"cancelled\":true}}", .{parsed.value.task_id}), .exit_code = 0 };
}
