//! Read-Distill-Drop (`runDistill`, inline `fork_distill`) and surgical session
//! compaction (`runCompact`) workflows for `core.Engine`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");
const explore = @import("explore.zig");
const task_tools = @import("task_tools.zig");
const McpBridge = core.mcp_bridge_mod.McpBridge;

const Allocator = std.mem.Allocator;

/// **Read-Distill-Drop (`tau distill`)**: explores `req.task` on a disposable
/// in-memory branch (marked `cache_policy = "ephemeral"` so noisy logs never
/// pollute parent KV/L3 cache), then commits ONLY the concise distilled summary
/// onto the parent session branch.
pub fn runDistill(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    req: protocol.DistillRequest,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
) core.Error!core.DistillOutcome {
    var owned_refs = try engine.store.loadRefs(session_id);
    defer owned_refs.deinit();

    const sub = try explore.runEphemeralExploration(
        engine,
        gpa,
        session_id,
        owned_refs.refs,
        req.task,
        req.images,
        req.allowed_tools,
        req.reasoning_effort,
        req.max_steps orelse 8,
        client,
        cancel_flag,
        null,
        null,
    );
    errdefer gpa.free(sub.summary);

    const note = try gpa.print("[distill] {s}\n\n{s}", .{ req.task, sub.summary });
    defer gpa.free(note);

    const new_head = try engine.store.appendNode(session_id, .{
        .id = "",
        .kind = .user,
        .content = note,
    });
    return .{
        .head = new_head,
        .steps = sub.steps,
        .summary = sub.summary,
    };
}

/// **Surgical Compaction (`tau compact`)**: asks the model for a concise state
/// summary (`tool_mode: "none"`), purges the old `neutrino` cache namespace
/// (`DELETE /v1/cache/namespace/:ns`), rewinds `head` directly onto `refs.pinned`
/// (`n1`), and appends a `.compact` node with the summary.
pub fn runCompact(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    req: protocol.CompactRequest,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
) core.Error!core.CompactOutcome {
    var owned_refs = try engine.store.loadRefs(session_id);
    defer owned_refs.deinit();

    var branch = try engine.store.linearizeHead(session_id);
    defer branch.deinit();

    var nodes: std.ArrayList(protocol.SessionNode) = .empty;
    defer nodes.deinit(gpa);
    try nodes.appendSlice(gpa, branch.nodes);

    const prompt = req.instructions orelse
        "Summarize our session so far concisely for seamless continuation: preserve goals, key decisions, modified files, and open next steps. Do not call tools.";
    try nodes.append(gpa, .{
        .id = "compact-req",
        .kind = .user,
        .content = prompt,
    });

    var cfg = try engine.tools_reg.loadConfig(gpa, owned_refs.refs.cwd);
    defer cfg.deinit();
    var empty_mcp: McpBridge = .{};
    const schemas = try engine.buildToolSchemas(gpa, &cfg, &empty_mcp, &.{});
    defer gpa.free(schemas);

    var resolved = try engine.resolveNodesForLlm(gpa, session_id, nodes.items, client);
    defer resolved.deinit();

    var kv_id_buf: [store.vault.kv_key_id_len]u8 = undefined;
    const is_priv = protocol.isPrivateSessionId(session_id);
    const kv_key_id = if (is_priv) null else engine.store.sessionKvKeyId(session_id, &kv_id_buf);
    var completion = try client.completeStream(gpa, .{
        .model = owned_refs.refs.model,
        .nodes = resolved.nodes,
        .tools = schemas,
        .tool_mode = "none",
        .cache_namespace = owned_refs.refs.neutrino_ns,
        .cache_policy = "ephemeral",
        .no_disk_cache = is_priv,
        .kv_key_id = kv_key_id,
    }, null, cancel_flag);
    defer completion.deinit(gpa);

    const summary = try gpa.dupe(u8, completion.content);
    errdefer gpa.free(summary);

    const cmp = try engine.store.commitCompact(session_id, summary);
    errdefer {
        gpa.free(cmp.node_id);
        gpa.free(cmp.old_ns);
        gpa.free(cmp.new_ns);
    }

    const evicted = client.evictNamespace(gpa, cmp.old_ns);
    if (cfg.on_compact_hooks.len > 0) {
        const hook_body = try std.json.Stringify.valueAlloc(gpa, .{
            .hook = "on_compact",
            .session_id = session_id,
            .old_namespace = cmp.old_ns,
            .new_namespace = cmp.new_ns,
            .evicted_cache = evicted,
        }, .{});
        defer gpa.free(hook_body);
        try engine.tools_reg.runNotifyHooks(gpa, cfg.on_compact_hooks, owned_refs.refs.cwd, hook_body);
    }
    return .{
        .head = cmp.node_id,
        .old_namespace = cmp.old_ns,
        .new_namespace = cmp.new_ns,
        .evicted_cache = evicted,
        .summary = summary,
    };
}

/// Executes an inline `fork_distill` tool call inside `Engine.runTurnWithClientBridge`.
pub fn execInlineForkDistill(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    refs: protocol.SessionRefs,
    args_json: []const u8,
    parent_reasoning_effort: ?[]const u8,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
    progress_sink: ?llm.DeltaSink,
) core.Error!tools.ToolResult {
    const Args = struct {
        task: []const u8,
        allowed_tools: ?[]const []const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try gpa.dupe(u8, "error: invalid arguments for fork_distill (expected {\"task\": \"...\"})"), .exit_code = 2 };
    };
    defer parsed.deinit();

    var inline_task = try task_tools.InlineTaskHandle.begin(
        &engine.tasks,
        session_id,
        parsed.value.task,
        parent_reasoning_effort,
        parsed.value.allowed_tools,
        6,
    );
    var finished = false;
    defer if (!finished) inline_task.finish(.cancelled, 0, 0, null, "cancelled");

    const sub = explore.runEphemeralExploration(
        engine,
        gpa,
        session_id,
        refs,
        parsed.value.task,
        &.{},
        parsed.value.allowed_tools,
        parent_reasoning_effort,
        6,
        client,
        cancel_flag,
        inline_task.progressHooks(),
        progress_sink,
    ) catch |err| {
        const st: protocol.TaskStatus = if (err == error.Cancelled or cancel_flag.load(.acquire)) .cancelled else .failed;
        inline_task.finish(st, 0, 0, null, @errorName(err));
        finished = true;
        return err;
    };
    inline_task.finish(.done, sub.steps, sub.tool_calls_executed, sub.summary, null);
    finished = true;
    return .{ .output = sub.summary, .exit_code = 0 };
}
