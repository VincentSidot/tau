//! Core tool-call validation, strict schema-aware repair accounting, helpful refusal
//! diagnostics, and consecutive-unreadable retry/stop control (`#129`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const core = @import("root.zig");

const log = std.log.scoped(.core);
const Allocator = std.mem.Allocator;

/// Consecutive all-unreadable answers before retrying once from the last good state (`#129`).
pub const max_consecutive_unreadable: u32 = 3;

/// Maximum number of distinct model keys retained in daemon-lifetime `ToolCallStats`.
const max_tracked_models: usize = 64;

/// Maximum byte prefix of the raw malformed input echoed back to the model (`#129`).
pub const received_preview_bytes: usize = 80;

/// Clear explanation stored and emitted when the retry from the last good state also fails.
pub const unreadable_stop_message: []const u8 =
    "Stopped: the model emitted unreadable tool calls 3 times in a row and failed again after retrying from the last good state.";

/// Per-model counts of repaired and refused malformed tool calls (`#129`).
pub const ModelToolStats = struct {
    repaired: u64 = 0,
    refused: u64 = 0,
};

/// Outcome kind recorded into `ToolCallStats`.
pub const CounterKind = enum {
    repaired,
    refused,
};

/// Thread-safe, bounded per-model counter table owned by `core.Engine` (`#129`).
pub const ToolCallStats = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    by_model: std.StringHashMapUnmanaged(ModelToolStats) = .{},

    /// Initializes an empty per-model counter table.
    pub fn init(gpa: Allocator, io: std.Io) ToolCallStats {
        return .{ .gpa = gpa, .io = io };
    }

    /// Releases all owned model-name keys and map backing storage.
    pub fn deinit(self: *ToolCallStats) void {
        var it = self.by_model.iterator();
        while (it.next()) |kv| self.gpa.free(kv.key_ptr.*);
        self.by_model.deinit(self.gpa);
    }

    /// Increments `kind` for `model` and returns the updated per-model totals.
    pub fn record(self: *ToolCallStats, model: []const u8, kind: CounterKind) ModelToolStats {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.by_model.getPtr(model)) |entry| {
            switch (kind) {
                .repaired => entry.repaired += 1,
                .refused => entry.refused += 1,
            }
            return entry.*;
        }
        if (self.by_model.count() >= max_tracked_models) {
            return switch (kind) {
                .repaired => .{ .repaired = 1, .refused = 0 },
                .refused => .{ .repaired = 0, .refused = 1 },
            };
        }
        const key = self.gpa.dupe(u8, model) catch return .{};
        const initial: ModelToolStats = switch (kind) {
            .repaired => .{ .repaired = 1, .refused = 0 },
            .refused => .{ .repaired = 0, .refused = 1 },
        };
        self.by_model.put(self.gpa, key, initial) catch {
            self.gpa.free(key);
            return initial;
        };
        return initial;
    }

    /// Returns a snapshot of `(repaired, refused)` for `model` (zeroes if unseen).
    pub fn snapshot(self: *ToolCallStats, model: []const u8) ModelToolStats {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.by_model.get(model) orelse .{};
    }
};

/// Result of running `processToolCalls` on one LLM completion's `tool_calls`.
pub const ProcessedBatch = struct {
    /// Per-call refusal error string (`null` when valid, repaired, or handled by allow-list).
    refused_errors: []?[]u8 = &.{},
    refused_count: usize = 0,
    repaired_count: usize = 0,

    /// Releases all owned refusal error strings and the outer slice.
    pub fn deinit(self: *ProcessedBatch, gpa: Allocator) void {
        for (self.refused_errors) |err_opt| {
            if (err_opt) |msg| gpa.free(msg);
        }
        if (self.refused_errors.len > 0) gpa.free(self.refused_errors);
    }

    /// Returns `true` when every call in the non-empty batch was refused as unreadable.
    pub fn allUnreadable(self: *const ProcessedBatch, total_calls: usize) bool {
        return total_calls > 0 and self.refused_count == total_calls;
    }
};

/// Next action decided by `UnreadableTurnTracker` after a step completes.
pub const StepDecision = enum {
    continue_normal,
    retry_from_good,
    stop_unreadable,
};

/// Tracks consecutive all-unreadable answers within one turn (`#129`):
/// after `3` in a row, strips those bad answers from the next request to retry ONCE
/// from the last good node; if the retry is also all-unreadable, stops the turn cleanly.
pub const UnreadableTurnTracker = struct {
    consecutive_unreadable: u32 = 0,
    retried_from_good: bool = false,
    retry_from_good_next: bool = false,
    good_prefix_node_id: []u8,

    /// Initializes the tracker anchored at `initial_good_node_id` (typically the user turn node).
    pub fn init(gpa: Allocator, initial_good_node_id: []const u8) Allocator.Error!UnreadableTurnTracker {
        return .{ .good_prefix_node_id = try gpa.dupe(u8, initial_good_node_id) };
    }

    /// Releases the owned `good_prefix_node_id`.
    pub fn deinit(self: *UnreadableTurnTracker, gpa: Allocator) void {
        gpa.free(self.good_prefix_node_id);
    }

    /// Updates `good_prefix_node_id` when a healthy step or steer advances the conversation.
    pub fn markGood(self: *UnreadableTurnTracker, gpa: Allocator, node_id: []const u8) Allocator.Error!void {
        const dup = try gpa.dupe(u8, node_id);
        gpa.free(self.good_prefix_node_id);
        self.good_prefix_node_id = dup;
        self.consecutive_unreadable = 0;
        self.retried_from_good = false;
        self.retry_from_good_next = false;
    }

    /// Consumes the one-shot retry flag at the start of an LLM step.
    pub fn takeRetryFlag(self: *UnreadableTurnTracker) bool {
        const v = self.retry_from_good_next;
        self.retry_from_good_next = false;
        return v;
    }

    /// When `is_retry` is `true`, returns the prefix of `nodes` ending at `good_prefix_node_id`
    /// so the 3 prior unreadable answers are excluded from the retry request.
    pub fn sliceNodesForRequest(self: *const UnreadableTurnTracker, nodes: []const protocol.SessionNode, is_retry: bool) []const protocol.SessionNode {
        if (!is_retry) return nodes;
        for (nodes, 0..) |n, idx| {
            if (std.mem.eql(u8, n.id, self.good_prefix_node_id)) {
                return nodes[0 .. idx + 1];
            }
        }
        return nodes;
    }

    /// Records the outcome of a tool-call step and returns whether to continue, retry once, or stop.
    pub fn recordStepOutcome(
        self: *UnreadableTurnTracker,
        gpa: Allocator,
        all_unreadable: bool,
        was_retry_step: bool,
        new_head: []const u8,
    ) Allocator.Error!StepDecision {
        if (!all_unreadable) {
            try self.markGood(gpa, new_head);
            return .continue_normal;
        }
        if (was_retry_step) {
            return .stop_unreadable;
        }
        self.consecutive_unreadable += 1;
        if (self.consecutive_unreadable >= max_consecutive_unreadable and !self.retried_from_good) {
            self.retried_from_good = true;
            self.retry_from_good_next = true;
            return .retry_from_good;
        }
        return .continue_normal;
    }
};

/// Validates and (when strictly unambiguous against `schemas`) repairs every tool call in
/// `calls`. Repaired calls are updated in-place; refused calls retain their raw `(name, arguments)`
/// so the stored thread preserves the exact model output while outbound requests sanitize them.
pub fn processToolCalls(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    model: []const u8,
    schemas: []const llm.ToolSchema,
    eff_tool_mode: ?[]const u8,
    eff_allowed_tools: ?[]const []const u8,
    is_priv: bool,
    calls: []llm.CompletionResult.OwnedToolCall,
) Allocator.Error!ProcessedBatch {
    if (calls.len == 0) return .{};
    const errors = try gpa.alloc(?[]u8, calls.len);
    @memset(errors, null);
    var batch: ProcessedBatch = .{ .refused_errors = errors };
    errdefer batch.deinit(gpa);

    for (calls, 0..) |*tc, i| {
        const name_trim = std.mem.trim(u8, tc.name, " \t\r\n");

        // Let the explicit allow-list / private-session guard handle known-but-disallowed tools
        // so `tool_mode="none"` or restricted `allowed_tools` keep their exact `exit_code=126` diagnostics.
        if (isKnownToolName(engine, schemas, name_trim) and
            ((is_priv and core.tool_dispatch.isPrivateBlockedTool(name_trim)) or !core.isToolAllowed(eff_tool_mode, eff_allowed_tools, name_trim)))
        {
            continue;
        }

        // First validate against turn `schemas`; fall back to built-in orchestration schema
        // when tests/callers invoke reserved orchestration tools directly (`fork_distill`, etc.).
        var res = try llm.tool_repair.repairAndValidate(gpa, tc.name, tc.arguments, schemas);
        if (res == .refused and res.refused == .unknown_tool and protocol.isReservedOrchestrationTool(name_trim)) {
            if (findBuiltinSchema(engine, name_trim)) |builtin_sc| {
                const one = [_]llm.ToolSchema{builtin_sc};
                res = try llm.tool_repair.repairAndValidate(gpa, tc.name, tc.arguments, &one);
            }
        }

        switch (res) {
            .ok => {},
            .repaired => |rep| {
                const orig_args_preview = protocol.truncateUtf8(tc.arguments, received_preview_bytes);
                const totals = engine.tool_call_stats.record(model, .repaired);
                log.info(
                    "repaired malformed tool call (model={s}, session={s}, tool={s}, repaired={d}, refused={d}, raw_prefix={s})",
                    .{ model, session_id, rep.name, totals.repaired, totals.refused, orig_args_preview },
                );
                gpa.free(tc.name);
                gpa.free(tc.arguments);
                tc.name = rep.name;
                tc.arguments = rep.arguments;
                batch.repaired_count += 1;
            },
            .refused => |kind| {
                const raw_preview = if (kind == .unknown_tool)
                    protocol.truncateUtf8(tc.name, received_preview_bytes)
                else
                    protocol.truncateUtf8(tc.arguments, received_preview_bytes);
                const totals = engine.tool_call_stats.record(model, .refused);
                log.warn(
                    "refused unreadable tool call (model={s}, session={s}, kind={t}, tool={s}, repaired={d}, refused={d}, raw_prefix={s})",
                    .{ model, session_id, kind, protocol.truncateUtf8(tc.name, 48), totals.repaired, totals.refused, raw_preview },
                );
                batch.refused_errors[i] = try formatRefusalMessageAlloc(gpa, kind, tc.name, tc.arguments, schemas);
                batch.refused_count += 1;
            },
        }
    }
    return batch;
}

/// Pre-registers and dispatches every allowed, non-refused `client_tool` call in a batch up front
/// so frontends can execute parallel client tool calls without racing `POST /sessions/:id/tool_result`.
pub fn preRegisterClientTools(
    calls: []const llm.CompletionResult.OwnedToolCall,
    guard_batch: *const ProcessedBatch,
    client_tools: []const protocol.ClientToolDef,
    eff_tool_mode: ?[]const u8,
    eff_allowed_tools: ?[]const []const u8,
    is_priv: bool,
    client_bridge: ?core.ClientToolBridge,
    sink: ?core.EventSink,
) Allocator.Error!void {
    for (calls, 0..) |tc, tc_i| {
        if (guard_batch.refused_errors[tc_i] != null) continue;
        if ((is_priv and core.tool_dispatch.isPrivateBlockedTool(tc.name)) or !core.isToolAllowed(eff_tool_mode, eff_allowed_tools, tc.name)) continue;
        if (core.tool_dispatch.findClientTool(client_tools, tc.name)) |ct_def| {
            if (client_bridge) |cb| {
                try cb.registerFn(cb.ctx, tc.id, ct_def.timeout_ms);
            }
            if (sink) |s| {
                const ct_step = core.step_kind.classifyTool(tc.name, tc.arguments, ct_def.step);
                s.emit(.{
                    .type = .tool_call_request,
                    .call_id = tc.id,
                    .name = tc.name,
                    .arguments = tc.arguments,
                    .timeout_ms = ct_def.timeout_ms,
                    .step = .{ .kind = ct_step },
                });
            }
        }
    }
}

/// Appends a failed `.tool` node to `target_branch` and optionally emits `.tool_end` on `sink`.
pub fn appendToolErrorNode(
    st: *store.Store,
    session_id: []const u8,
    target_branch: []const u8,
    call_id: []const u8,
    tool_name: []const u8,
    message: []const u8,
    exit_code: i32,
    sink: ?core.EventSink,
) store.Error![]u8 {
    const node_id = try st.appendNodeOnBranch(session_id, target_branch, null, .{
        .id = "",
        .kind = .tool,
        .call_id = call_id,
        .tool_name = tool_name,
        .content = message,
        .exit_code = exit_code,
    });
    if (sink) |s| {
        s.emit(.{
            .type = .tool_end,
            .call_id = call_id,
            .name = tool_name,
            .output = message,
            .exit_code = exit_code,
        });
    }
    return node_id;
}

/// Appends a final `.assistant` stop node explaining why the turn halted on repeated
/// unreadable tool calls, emits `.delta` on `sink`, and returns the new head node id.
pub fn appendUnreadableStopNode(
    st: *store.Store,
    session_id: []const u8,
    target_branch: []const u8,
    sink: ?core.EventSink,
) store.Error![]u8 {
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(st.io).nanoseconds, std.time.ns_per_ms));
    const stop_id = try st.appendNodeOnBranch(session_id, target_branch, null, .{
        .id = "",
        .kind = .assistant,
        .content = unreadable_stop_message,
        .stop_reason = .unreadable_tool_calls,
        .started_ms = now_ms,
        .duration_ms = 0,
        .step = .answer,
    });
    if (sink) |s| {
        s.emit(.{ .type = .delta, .text = unreadable_stop_message });
    }
    return stop_id;
}

/// Formats a helpful error result for an unreadable tool call: shows the first 80 UTF-8 bytes
/// received plus one concrete valid JSON example for that tool (or available tool names).
pub fn formatRefusalMessageAlloc(
    gpa: Allocator,
    kind: llm.tool_repair.RefusalKind,
    raw_name: []const u8,
    raw_args: []const u8,
    schemas: []const llm.ToolSchema,
) Allocator.Error![]u8 {
    switch (kind) {
        .unknown_tool => {
            const name_preview = protocol.truncateUtf8(raw_name, received_preview_bytes);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.print(gpa, "error: unknown or unreadable tool name (received: ", .{});
            try protocol.appendJsonString(gpa, &out, name_preview);
            if (schemas.len == 0) {
                try out.appendSlice(gpa, "). No tools are available in this turn.");
                return out.toOwnedSlice(gpa);
            }
            try out.appendSlice(gpa, "). Available tools: ");
            const cap = @min(schemas.len, 12);
            for (schemas[0..cap], 0..) |sc, i| {
                if (i > 0) try out.appendSlice(gpa, ", ");
                try out.appendSlice(gpa, sc.name);
            }
            if (schemas.len > cap) {
                try out.print(gpa, " (+{d} more)", .{schemas.len - cap});
            }
            const first_ex = try exampleForToolAlloc(gpa, schemas[0].name, schemas);
            defer gpa.free(first_ex);
            try out.print(gpa, ". Example for {s}: {s}", .{ schemas[0].name, first_ex });
            return out.toOwnedSlice(gpa);
        },
        .invalid_arguments => {
            const args_preview = protocol.truncateUtf8(raw_args, received_preview_bytes);
            const example = try exampleForToolAlloc(gpa, raw_name, schemas);
            defer gpa.free(example);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.print(gpa, "error: unreadable arguments for '{s}' — expected a valid JSON object (received: ", .{raw_name});
            try protocol.appendJsonString(gpa, &out, args_preview);
            try out.print(gpa, "). Valid example: {s}", .{example});
            return out.toOwnedSlice(gpa);
        },
    }
}

/// Returns one concise, schema-valid JSON object example for `tool_name` (`#129`).
pub fn exampleForToolAlloc(gpa: Allocator, tool_name: []const u8, schemas: []const llm.ToolSchema) Allocator.Error![]u8 {
    if (std.mem.eql(u8, tool_name, "bash")) return gpa.dupe(u8, "{\"cmd\": \"git status\"}");
    if (std.mem.eql(u8, tool_name, "read")) return gpa.dupe(u8, "{\"path\": \"README.md\"}");
    if (std.mem.eql(u8, tool_name, "edit")) return gpa.dupe(u8, "{\"path\": \"file.txt\", \"old_text\": \"before\", \"new_text\": \"after\"}");
    if (std.mem.eql(u8, tool_name, "eval")) return gpa.dupe(u8, "{\"code\": \"(ls \\\"/void\\\")\"}");
    if (std.mem.eql(u8, tool_name, "fork_distill")) return gpa.dupe(u8, "{\"task\": \"Find where routes are defined\"}");
    if (std.mem.eql(u8, tool_name, "delegate_async")) return gpa.dupe(u8, "{\"goal\": \"Run tests and report failures\"}");
    if (std.mem.eql(u8, tool_name, "task_status")) return gpa.dupe(u8, "{\"task_id\": \"task-1\"}");
    if (std.mem.eql(u8, tool_name, "message_task")) return gpa.dupe(u8, "{\"task_id\": \"task-1\", \"message\": \"focus on src/\"}");
    if (std.mem.eql(u8, tool_name, "cancel_task")) return gpa.dupe(u8, "{\"task_id\": \"task-1\"}");

    if (llm.tool_repair.findSchema(schemas, tool_name)) |sc| {
        if (try exampleFromSchemaAlloc(gpa, sc.parameters_json)) |ex| return ex;
    }
    return gpa.dupe(u8, "{}");
}

fn exampleFromSchemaAlloc(gpa: Allocator, parameters_json: []const u8) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, parameters_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    const props = if (root.get("properties")) |pv| (if (pv == .object) pv.object else return null) else return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '{');
    var emitted: usize = 0;

    if (root.get("required")) |rv| {
        if (rv == .array) {
            for (rv.array.items) |req_item| {
                if (req_item != .string) continue;
                const key = req_item.string;
                if (emitted > 0) try out.appendSlice(gpa, ", ");
                try appendSampleProperty(gpa, &out, key, props.get(key));
                emitted += 1;
                if (emitted >= 3) break;
            }
        }
    }
    if (emitted == 0) {
        var it = props.iterator();
        if (it.next()) |kv| {
            try appendSampleProperty(gpa, &out, kv.key_ptr.*, kv.value_ptr.*);
            emitted += 1;
        }
    }
    try out.append(gpa, '}');
    return try out.toOwnedSlice(gpa);
}

fn appendSampleProperty(gpa: Allocator, out: *std.ArrayList(u8), key: []const u8, prop_opt: ?std.json.Value) Allocator.Error!void {
    try protocol.appendJsonString(gpa, out, key);
    try out.appendSlice(gpa, ": ");
    const prop_type: []const u8 = if (prop_opt) |pv| blk: {
        if (pv == .object) {
            if (pv.object.get("type")) |tv| {
                if (tv == .string) break :blk tv.string;
            }
        }
        break :blk "string";
    } else "string";

    if (std.mem.eql(u8, prop_type, "integer") or std.mem.eql(u8, prop_type, "number")) {
        try out.appendSlice(gpa, "1");
    } else if (std.mem.eql(u8, prop_type, "boolean")) {
        try out.appendSlice(gpa, "true");
    } else if (std.mem.eql(u8, prop_type, "array")) {
        try out.appendSlice(gpa, "[]");
    } else if (std.mem.eql(u8, prop_type, "object")) {
        try out.appendSlice(gpa, "{}");
    } else {
        try out.appendSlice(gpa, "\"...\"");
    }
}

fn isKnownToolName(engine: *const core.Engine, schemas: []const llm.ToolSchema, name: []const u8) bool {
    if (llm.tool_repair.findSchema(schemas, name) != null) return true;
    return findBuiltinSchema(engine, name) != null;
}

fn findBuiltinSchema(engine: *const core.Engine, name: []const u8) ?llm.ToolSchema {
    for (engine.tools_reg.definitions()) |d| {
        if (std.mem.eql(u8, d.name, name)) {
            return .{
                .name = d.name,
                .description = d.description,
                .parameters_json = d.parameters_json,
            };
        }
    }
    return null;
}

test "#129: formatRefusalMessageAlloc includes 80-byte received prefix and schema-derived example" {
    const gpa = std.testing.allocator;
    const schemas = [_]llm.ToolSchema{
        .{
            .name = "bash",
            .description = "shell",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"}},\"required\":[\"cmd\"]}",
        },
        .{
            .name = "custom_search",
            .description = "search",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"query\",\"limit\"]}",
        },
    };

    const long_junk: [120]u8 = @splat('x');
    const msg_bash = try formatRefusalMessageAlloc(gpa, .invalid_arguments, "bash", &long_junk, &schemas);
    defer gpa.free(msg_bash);
    try std.testing.expect(std.mem.find(u8, msg_bash, long_junk[0..80]) != null);
    try std.testing.expect(std.mem.find(u8, msg_bash, long_junk[0..81]) == null);
    try std.testing.expect(std.mem.find(u8, msg_bash, "{\"cmd\": \"git status\"}") != null);

    const msg_custom = try formatRefusalMessageAlloc(gpa, .invalid_arguments, "custom_search", "true\"}", &schemas);
    defer gpa.free(msg_custom);
    try std.testing.expect(std.mem.find(u8, msg_custom, "true\\\"}") != null);
    try std.testing.expect(std.mem.find(u8, msg_custom, "{\"query\": \"...\", \"limit\": 1}") != null);

    const msg_unknown = try formatRefusalMessageAlloc(gpa, .unknown_tool, "oD2wK9wQpP:bogus", "{}", &schemas);
    defer gpa.free(msg_unknown);
    try std.testing.expect(std.mem.find(u8, msg_unknown, "oD2wK9wQpP:bogus") != null);
    try std.testing.expect(std.mem.find(u8, msg_unknown, "bash, custom_search") != null);
}

test "#129: UnreadableTurnTracker triggers single retry after 3 bad steps then stops" {
    const gpa = std.testing.allocator;
    var tracker = try UnreadableTurnTracker.init(gpa, "n2");
    defer tracker.deinit(gpa);

    try std.testing.expectEqual(StepDecision.continue_normal, try tracker.recordStepOutcome(gpa, true, false, "n4"));
    try std.testing.expectEqual(StepDecision.continue_normal, try tracker.recordStepOutcome(gpa, true, false, "n6"));
    try std.testing.expectEqual(StepDecision.retry_from_good, try tracker.recordStepOutcome(gpa, true, false, "n8"));
    try std.testing.expect(tracker.takeRetryFlag());
    try std.testing.expect(!tracker.takeRetryFlag());

    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "sys" },
        .{ .id = "n2", .kind = .user, .content = "hi" },
        .{ .id = "n3", .kind = .assistant },
        .{ .id = "n4", .kind = .tool },
    };
    const sliced = tracker.sliceNodesForRequest(&nodes, true);
    try std.testing.expectEqual(@as(usize, 2), sliced.len);
    try std.testing.expectEqualStrings("n2", sliced[1].id);

    // Retry fails -> stop immediately.
    try std.testing.expectEqual(StepDecision.stop_unreadable, try tracker.recordStepOutcome(gpa, true, true, "n10"));
}
