//! Pure agent loop (`Store` + `Llm` + `Tools` -> `TurnEvent`s).
//! Knows neither HTTP/sockets nor terminal I/O so every agent behavior (multi-step
//! tools, `fork_distill`, surgical `compact`, rollback) is deterministically
//! unit-testable in milliseconds using `llm.MockClient`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const tools = @import("tools");
/// MCP stdio bridge for `core.Engine`.
pub const mcp_bridge_mod = @import("mcp_bridge.zig");
const McpBridge = mcp_bridge_mod.McpBridge;
/// Background `thinking=high` sub-agent task manager (`delegate_async`).
pub const tasks_mod = @import("tasks.zig");
const TaskManager = tasks_mod.TaskManager;

const log = std.log.scoped(.core);
const Allocator = std.mem.Allocator;

/// Callback receiving structured `TurnEvent`s emitted during an agent turn.
pub const EventSink = struct {
    ctx: *anyopaque,
    emitFn: *const fn (ctx: *anyopaque, event: protocol.TurnEvent) void,

    /// Delivers one `TurnEvent` to the caller (e.g. daemon SSE writer or test collector).
    pub fn emit(self: EventSink, event: protocol.TurnEvent) void {
        self.emitFn(self.ctx, event);
    }
};

/// Result returned by a frontend `client_tool` execution (supports optional multimodal images).
pub const ClientToolOutput = struct {
    output: []u8,
    images: [][]u8 = &.{},
    exit_code: i32 = 0,

    /// Releases owned `output` and any `images` slices.
    pub fn deinit(self: *ClientToolOutput, gpa: Allocator) void {
        gpa.free(self.output);
        for (self.images) |img| gpa.free(img);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// Transport-agnostic bridge allowing `Engine.runTurn` to dispatch frontend-owned
/// `client_tools` without coupling `core/` to HTTP or SSE.
pub const ClientToolBridge = struct {
    ctx: *anyopaque,
    /// Pre-registers a pending `call_id` before `tool_call_request` is emitted so fast
    /// callbacks on `POST /sessions/:id/tool_result` never race with registration.
    registerFn: *const fn (ctx: *anyopaque, call_id: []const u8, timeout_ms: u32) Allocator.Error!void,
    /// Blocks until `call_id` resolves, times out, or `cancel_flag` trips.
    awaitFn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        call_id: []const u8,
        timeout_ms: u32,
        cancel_flag: *const std.atomic.Value(bool),
    ) Allocator.Error!ClientToolOutput,
};

/// Errors returned while executing an agent turn, distill, or compact.
pub const Error = error{
    OutOfMemory,
    Cancelled,
} || store.Error || llm.Error;

/// Summary returned after `Engine.runTurn` completes.
pub const TurnOutcome = struct {
    head: []u8,
    steps: u32,
    prompt_tokens: u32,
    completion_tokens: u32,
    cached_tokens: u32,

    /// Releases the owned `head` node ID string.
    pub fn deinit(self: *TurnOutcome, gpa: Allocator) void {
        gpa.free(self.head);
    }
};

/// Result returned by an ephemeral exploration (`fork_distill` or `delegate_async`).
pub const ExplorationResult = struct {
    summary: []u8,
    steps: u32,
    tool_calls_executed: u32 = 0,
};

/// Result returned by `Engine.runDistill` (Read-Distill-Drop).
pub const DistillOutcome = struct {
    head: []u8,
    steps: u32,
    summary: []u8,

    /// Releases owned strings.
    pub fn deinit(self: *DistillOutcome, gpa: Allocator) void {
        gpa.free(self.head);
        gpa.free(self.summary);
    }
};

/// Result returned by `Engine.runCompact` (surgical compaction).
pub const CompactOutcome = struct {
    head: []u8,
    old_namespace: []u8,
    new_namespace: []u8,
    evicted_cache: bool,
    summary: []u8,

    /// Releases owned strings.
    pub fn deinit(self: *CompactOutcome, gpa: Allocator) void {
        gpa.free(self.head);
        gpa.free(self.old_namespace);
        gpa.free(self.new_namespace);
        gpa.free(self.summary);
    }
};

/// Stateful core engine orchestrating `store.Store`, `tools.Registry`, `TaskManager`, and an `llm.Client`.
pub const Engine = struct {
    store: store.Store,
    tools_reg: tools.Registry,
    tasks: TaskManager,

    /// Initializes the engine over a session store directory and optional global config dir.
    pub fn init(gpa: Allocator, io: std.Io, sessions_dir: []const u8, global_config_dir: ?[]const u8) store.Error!Engine {
        return .{
            .store = try store.Store.init(gpa, io, sessions_dir),
            .tools_reg = tools.Registry.init(io, global_config_dir),
            .tasks = TaskManager.init(gpa, io),
        };
    }

    /// Cancels/joins background tasks and releases store resources.
    pub fn deinit(self: *Engine) void {
        self.tasks.deinit();
        self.store.deinit();
    }

    /// Returns active stored session count.
    pub fn sessionCount(self: *const Engine) u32 {
        return self.store.count();
    }

    /// Returns total registered core tool count.
    pub fn toolCount(_: *const Engine) u32 {
        return @intCast(tools.core_tools.len);
    }

    /// Returns merged core + custom `.zon` tool summaries for `cwd` (caller owns arena).
    pub fn listToolsForCwd(
        self: *const Engine,
        gpa: Allocator,
        cwd: []const u8,
    ) Allocator.Error!struct { arena: std.heap.ArenaAllocator, items: []protocol.ToolSummary } {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var cfg = try self.tools_reg.loadConfig(gpa, cwd);
        defer cfg.deinit();

        var list: std.ArrayList(protocol.ToolSummary) = .empty;
        for (tools.core_tools) |ct| {
            if (cfg.findTool(ct.name) != null) continue;
            try list.append(a, ct);
        }
        for (cfg.tools) |custom| {
            try list.append(a, .{
                .name = try a.dupe(u8, custom.name),
                .description = try a.dupe(u8, custom.description),
                .source = "custom.zon",
                .gpu_vram_mib = custom.gpu_vram_mib,
            });
        }
        return .{ .arena = arena, .items = try list.toOwnedSlice(a) };
    }

    /// Validates frontend `client_tools` definitions against reserved orchestration
    /// builtins, built-in host tools, custom `.zon` tools, and duplicates.
    /// Returns `null` when valid, or an allocated human-readable error message (caller frees).
    pub fn validateClientTools(
        self: *const Engine,
        gpa: Allocator,
        cwd: []const u8,
        client_tools: []const protocol.ClientToolDef,
    ) Allocator.Error!?[]u8 {
        if (client_tools.len == 0) return null;
        var cfg = self.tools_reg.loadConfig(gpa, cwd) catch return null;
        defer cfg.deinit();
        const host_defs = self.tools_reg.definitions();

        for (client_tools, 0..) |ct, i| {
            if (ct.name.len == 0 or ct.name.len > 64) {
                return try gpa.dupe(u8, "client_tool name must be 1..64 characters");
            }
            for (ct.name) |c| {
                const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                    (c >= '0' and c <= '9') or c == '_' or c == '-';
                if (!ok) {
                    return try gpa.print("client_tool '{s}' contains invalid characters", .{ct.name});
                }
            }
            if (protocol.isReservedOrchestrationTool(ct.name)) {
                return try gpa.print("client_tool '{s}' cannot shadow reserved orchestration builtin", .{ct.name});
            }
            for (host_defs) |hd| {
                if (std.mem.eql(u8, hd.name, ct.name)) {
                    return try gpa.print("client_tool '{s}' collides with host tool", .{ct.name});
                }
            }
            if (cfg.findTool(ct.name) != null) {
                return try gpa.print("client_tool '{s}' collides with configured custom tool", .{ct.name});
            }
            for (client_tools[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, ct.name)) {
                    return try gpa.print("duplicate client_tool name '{s}'", .{ct.name});
                }
            }
        }
        return null;
    }

    /// Runs one full user turn on `session_id`: appends the `user` node, loops
    /// LLM calls + tool executions up to `max_steps` (default 16), persists every
    /// `assistant` and `tool` node to JSONL, and emits `TurnEvent`s to `sink`.
    pub fn runTurn(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        req: protocol.TurnRequest,
        client: llm.Client,
        sink: ?EventSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!TurnOutcome {
        return self.runTurnWithClientBridge(gpa, session_id, req, client, sink, cancel_flag, null);
    }

    /// Runs one full user turn with an optional frontend `ClientToolBridge`.
    pub fn runTurnWithClientBridge(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        req: protocol.TurnRequest,
        client: llm.Client,
        sink: ?EventSink,
        cancel_flag: *const std.atomic.Value(bool),
        client_bridge: ?ClientToolBridge,
    ) Error!TurnOutcome {
        var owned_refs = try self.store.loadRefs(session_id);
        defer owned_refs.deinit();

        const target_branch = req.branch orelse owned_refs.refs.active_branch;

        var cfg = try self.tools_reg.loadConfig(gpa, owned_refs.refs.cwd);
        defer cfg.deinit();

        var mcp_bridge = try McpBridge.init(gpa, self.tools_reg.io, cfg.mcp_servers, owned_refs.refs.cwd);
        defer mcp_bridge.deinit(gpa);

        // Append-only MCP essential instructions injection on the first user turn
        // of a fresh session (keeps position-0 system prompt `n1` immutable for 100% KV hit).
        if (mcp_bridge.instructions.items.len > 0 and owned_refs.refs.next_seq == 2) {
            const inst_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                .id = "",
                .kind = .user,
                .content = mcp_bridge.instructions.items,
            });
            gpa.free(inst_id);
        }

        const is_task_wakeup = if (req.source) |src| std.mem.eql(u8, src, "task") else false;
        var owned_wakeup_content: ?[]u8 = null;
        defer if (owned_wakeup_content) |wc| gpa.free(wc);
        const turn_content: []const u8 = if (is_task_wakeup and !std.mem.startsWith(u8, req.content, "[async task ")) blk: {
            const tid = req.task_id orelse "task";
            const formatted = try gpa.print(
                "[async task {s} completed — terminal result; respond directly to the user in your own voice without re-delegating this task]\n{s}",
                .{ tid, req.content },
            );
            owned_wakeup_content = formatted;
            break :blk formatted;
        } else req.content;

        var last_head = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
            .id = "",
            .kind = .user,
            .content = turn_content,
            .images = req.images,
        });
        errdefer gpa.free(last_head);

        const schemas = try self.buildToolSchemas(gpa, &cfg, &mcp_bridge, owned_refs.refs.client_tools);
        defer gpa.free(schemas);

        const max_steps: u32 = @min(req.max_steps orelse 16, 64);
        var steps: u32 = 0;
        var last_prompt_toks: u32 = 0;
        var total_completion_toks: u32 = 0;
        var last_cached_toks: u32 = 0;

        var bridge: SinkBridge = .{ .sink = sink };
        const delta_sink: ?llm.DeltaSink = if (sink != null) .{
            .ctx = &bridge,
            .onReasoningFn = SinkBridge.onReasoning,
            .onContentFn = SinkBridge.onContent,
        } else null;

        while (steps < max_steps) : (steps += 1) {
            if (cancel_flag.load(.acquire)) return error.Cancelled;

            var branch = try self.store.linearizeBranch(session_id, target_branch);
            defer branch.deinit();

            var completion = try client.completeStream(gpa, .{
                .model = owned_refs.refs.model,
                .nodes = branch.nodes,
                .tools = schemas,
                .tool_mode = req.tool_mode,
                .allowed_tools = req.allowed_tools,
                .reasoning_effort = req.reasoning_effort,
                .temperature = req.temperature orelse defaultTemperatureForEffort(req.reasoning_effort),
                .max_context_images = req.max_context_images,
                .cache_namespace = owned_refs.refs.neutrino_ns,
            }, delta_sink, cancel_flag);
            defer completion.deinit(gpa);

            last_prompt_toks = completion.prompt_tokens;
            total_completion_toks += completion.completion_tokens;
            last_cached_toks = completion.cached_tokens;

            if (sink) |s| {
                s.emit(.{
                    .type = .usage,
                    .steps = steps + 1,
                    .prompt_tokens = completion.prompt_tokens,
                    .completion_tokens = completion.completion_tokens,
                    .cached_tokens = completion.cached_tokens,
                });
            }

            const proto_calls = try llm.sse.asProtocolCalls(gpa, completion.tool_calls);
            defer gpa.free(proto_calls);

            const asst_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                .id = "",
                .kind = .assistant,
                .content = if (completion.content.len > 0) completion.content else null,
                .reasoning = if (completion.reasoning.len > 0) completion.reasoning else null,
                .tool_calls = proto_calls,
            });
            gpa.free(last_head);
            last_head = asst_id;

            if (completion.tool_calls.len == 0) {
                steps += 1;
                break;
            }

            // Pre-register and dispatch every client tool call in this batch up front
            // so frontends can execute parallel client tool calls concurrently without
            // racing `POST /sessions/:id/tool_result` against registration.
            for (completion.tool_calls) |tc| {
                if (findClientTool(owned_refs.refs.client_tools, tc.name)) |ct_def| {
                    if (client_bridge) |cb| {
                        try cb.registerFn(cb.ctx, tc.id, ct_def.timeout_ms);
                    }
                    if (sink) |s| {
                        s.emit(.{
                            .type = .tool_call_request,
                            .call_id = tc.id,
                            .name = tc.name,
                            .arguments = tc.arguments,
                            .timeout_ms = ct_def.timeout_ms,
                        });
                    }
                }
            }

            var cancelled_mid_batch = false;
            for (completion.tool_calls) |tc| {
                if (findClientTool(owned_refs.refs.client_tools, tc.name)) |ct_def| {
                    var ctr = if (client_bridge) |cb|
                        try cb.awaitFn(cb.ctx, gpa, tc.id, ct_def.timeout_ms, cancel_flag)
                    else
                        ClientToolOutput{
                            .output = try gpa.dupe(u8, "error: client tool unavailable (no frontend bridge attached)"),
                            .exit_code = 1,
                        };
                    defer ctr.deinit(gpa);

                    const imgs_const: []const []const u8 = @ptrCast(ctr.images);
                    const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                        .id = "",
                        .kind = .tool,
                        .call_id = tc.id,
                        .tool_name = tc.name,
                        .content = ctr.output,
                        .images = imgs_const,
                        .exit_code = ctr.exit_code,
                    });
                    gpa.free(last_head);
                    last_head = tool_node_id;

                    if (sink) |s| {
                        s.emit(.{
                            .type = .tool_end,
                            .call_id = tc.id,
                            .name = tc.name,
                            .output = ctr.output,
                            .exit_code = ctr.exit_code,
                        });
                    }
                    if (cancel_flag.load(.acquire)) cancelled_mid_batch = true;
                    continue;
                }

                if (cancel_flag.load(.acquire)) {
                    const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                        .id = "",
                        .kind = .tool,
                        .call_id = tc.id,
                        .tool_name = tc.name,
                        .content = "error: tool call cancelled",
                        .exit_code = 130,
                    });
                    gpa.free(last_head);
                    last_head = tool_node_id;
                    cancelled_mid_batch = true;
                    continue;
                }
                if (sink) |s| {
                    s.emit(.{
                        .type = .tool_start,
                        .call_id = tc.id,
                        .name = tc.name,
                        .arguments = tc.arguments,
                    });
                }

                var tr = if (std.mem.eql(u8, tc.name, "fork_distill"))
                    try self.execInlineForkDistill(gpa, session_id, owned_refs.refs, tc.arguments, client, cancel_flag)
                else if (std.mem.eql(u8, tc.name, "delegate_async"))
                    if (is_task_wakeup)
                        tools.ToolResult{
                            .output = try gpa.dupe(u8, "delegate_async is disabled during an async task completion wakeup to prevent re-delegation loops; answer the user directly with the completed task result."),
                            .exit_code = 1,
                        }
                    else
                        try self.execDelegateAsync(gpa, session_id, tc.arguments, client)
                else if (std.mem.eql(u8, tc.name, "task_status"))
                    try self.execTaskStatus(gpa, session_id, tc.arguments)
                else if (std.mem.eql(u8, tc.name, "cancel_task"))
                    try self.execCancelTask(gpa, tc.arguments)
                else if (mcp_bridge.hasTool(tc.name))
                    try mcp_bridge.call(gpa, tc.name, tc.arguments)
                else
                    try self.executeToolGuarded(gpa, &cfg, session_id, owned_refs.refs.cwd, tc.name, tc.arguments, client);
                defer tr.deinit(gpa);

                const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                    .id = "",
                    .kind = .tool,
                    .call_id = tc.id,
                    .tool_name = tc.name,
                    .content = tr.output,
                    .exit_code = tr.exit_code,
                });
                gpa.free(last_head);
                last_head = tool_node_id;

                if (sink) |s| {
                    s.emit(.{
                        .type = .tool_end,
                        .call_id = tc.id,
                        .name = tc.name,
                        .output = tr.output,
                        .exit_code = tr.exit_code,
                    });
                }
            }
            if (cancelled_mid_batch) return error.Cancelled;
        }

        if (sink) |s| {
            s.emit(.{
                .type = .turn_done,
                .head = last_head,
                .steps = steps,
                .prompt_tokens = last_prompt_toks,
                .completion_tokens = total_completion_toks,
                .cached_tokens = last_cached_toks,
            });
        }

        return .{
            .head = last_head,
            .steps = steps,
            .prompt_tokens = last_prompt_toks,
            .completion_tokens = total_completion_toks,
            .cached_tokens = last_cached_toks,
        };
    }

    /// **Read-Distill-Drop (`tau distill`)**: explores `req.task` on a disposable
    /// in-memory branch (marked `cache_policy = "ephemeral"` so noisy logs never
    /// pollute parent KV/L3 cache), then commits ONLY the concise distilled summary
    /// onto the parent session branch.
    pub fn runDistill(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        req: protocol.DistillRequest,
        client: llm.Client,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!DistillOutcome {
        var owned_refs = try self.store.loadRefs(session_id);
        defer owned_refs.deinit();

        const sub = try self.runEphemeralExploration(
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
        );
        errdefer gpa.free(sub.summary);

        const note = try gpa.print("[distill] {s}\n\n{s}", .{ req.task, sub.summary });
        defer gpa.free(note);

        const new_head = try self.store.appendNode(session_id, .{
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
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        req: protocol.CompactRequest,
        client: llm.Client,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompactOutcome {
        var owned_refs = try self.store.loadRefs(session_id);
        defer owned_refs.deinit();

        var branch = try self.store.linearizeHead(session_id);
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

        var cfg = try self.tools_reg.loadConfig(gpa, owned_refs.refs.cwd);
        defer cfg.deinit();
        var empty_mcp: McpBridge = .{};
        const schemas = try self.buildToolSchemas(gpa, &cfg, &empty_mcp, &.{});
        defer gpa.free(schemas);

        var completion = try client.completeStream(gpa, .{
            .model = owned_refs.refs.model,
            .nodes = nodes.items,
            .tools = schemas,
            .tool_mode = "none",
            .cache_namespace = owned_refs.refs.neutrino_ns,
            .cache_policy = "ephemeral",
        }, null, cancel_flag);
        defer completion.deinit(gpa);

        const summary = try gpa.dupe(u8, completion.content);
        errdefer gpa.free(summary);

        const cmp = try self.store.commitCompact(session_id, summary);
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
            try self.tools_reg.runNotifyHooks(gpa, cfg.on_compact_hooks, owned_refs.refs.cwd, hook_body);
        }
        return .{
            .head = cmp.node_id,
            .old_namespace = cmp.old_ns,
            .new_namespace = cmp.new_ns,
            .evicted_cache = evicted,
            .summary = summary,
        };
    }

    fn executeToolGuarded(
        self: *Engine,
        gpa: Allocator,
        cfg: *const tools.config.LoadedConfig,
        session_id: []const u8,
        session_cwd: []const u8,
        name: []const u8,
        arguments_json: []const u8,
        client: llm.Client,
    ) Allocator.Error!tools.ToolResult {
        if (try self.tools_reg.checkPreToolHooks(gpa, cfg, session_id, session_cwd, name, arguments_json)) |reason| {
            return .{ .output = reason, .exit_code = 2 };
        }

        const need_vram: u64 = if (cfg.findTool(name)) |spec| spec.gpu_vram_mib else 0;
        var vram_handed_off = false;
        if (need_vram > 0) {
            vram_handed_off = client.setVramFreeMib(gpa, need_vram, false);
        }
        defer if (vram_handed_off) {
            _ = client.setVramFreeMib(gpa, null, true);
        };

        const tr = try self.tools_reg.executeWithConfig(gpa, cfg, session_cwd, name, arguments_json);

        if (cfg.post_tool_hooks.len > 0) {
            const post_body = try std.json.Stringify.valueAlloc(gpa, .{
                .hook = "post_tool",
                .session_id = session_id,
                .cwd = session_cwd,
                .tool = name,
                .exit_code = tr.exit_code,
            }, .{});
            defer gpa.free(post_body);
            try self.tools_reg.runNotifyHooks(gpa, cfg.post_tool_hooks, session_cwd, post_body);
        }
        return tr;
    }

    fn execInlineForkDistill(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        refs: protocol.SessionRefs,
        args_json: []const u8,
        client: llm.Client,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!tools.ToolResult {
        const Args = struct {
            task: []const u8,
            allowed_tools: ?[]const []const u8 = null,
        };
        const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for fork_distill (expected {\"task\": \"...\"})"), .exit_code = 2 };
        };
        defer parsed.deinit();

        const sub = try self.runEphemeralExploration(
            gpa,
            session_id,
            refs,
            parsed.value.task,
            &.{},
            parsed.value.allowed_tools,
            null,
            6,
            client,
            cancel_flag,
        );
        return .{ .output = sub.summary, .exit_code = 0 };
    }

    fn execDelegateAsync(
        self: *Engine,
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
        const task_id = self.tasks.spawn(
            self,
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
            .reasoning_effort = parsed.value.reasoning_effort orelse "high",
        }, .{});
        return .{ .output = payload, .exit_code = 0 };
    }

    fn execTaskStatus(
        self: *Engine,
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
            var info_opt = try self.tasks.get(tid);
            if (info_opt) |*owned| {
                defer owned.deinit();
                const body = try std.json.Stringify.valueAlloc(gpa, owned.info, .{ .emit_null_optional_fields = false });
                return .{ .output = body, .exit_code = 0 };
            }
            return .{ .output = try gpa.print("error: task '{s}' not found", .{tid}), .exit_code = 1 };
        }

        var listed = try self.tasks.list(session_id);
        defer listed.deinit();
        const body = try std.json.Stringify.valueAlloc(gpa, protocol.TasksListResponse{
            .tasks = listed.items,
        }, .{ .emit_null_optional_fields = false });
        return .{ .output = body, .exit_code = 0 };
    }

    fn execCancelTask(
        self: *Engine,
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

        if (!self.tasks.cancel(parsed.value.task_id)) {
            return .{ .output = try gpa.print("error: task '{s}' not found", .{parsed.value.task_id}), .exit_code = 1 };
        }
        return .{
            .output = try gpa.print("{{\"task_id\":\"{s}\",\"cancelled\":true}}", .{parsed.value.task_id}),
            .exit_code = 0,
        };
    }

    /// Runs an isolated `cache_policy = "ephemeral"` exploration for `TaskManager`.
    pub fn runBackgroundExploration(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        refs: protocol.SessionRefs,
        goal: []const u8,
        allowed_tools: ?[]const []const u8,
        reasoning_effort: ?[]const u8,
        max_steps: u32,
        client: llm.Client,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!ExplorationResult {
        return self.runEphemeralExploration(
            gpa,
            session_id,
            refs,
            goal,
            &.{},
            allowed_tools,
            reasoning_effort,
            max_steps,
            client,
            cancel_flag,
        );
    }

    fn runEphemeralExploration(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        refs: protocol.SessionRefs,
        task: []const u8,
        images: []const []const u8,
        allowed_tools: ?[]const []const u8,
        reasoning_effort: ?[]const u8,
        max_steps: u32,
        client: llm.Client,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!ExplorationResult {
        var base = try self.store.linearizeHead(session_id);
        defer base.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var scratch_nodes: std.ArrayList(protocol.SessionNode) = .empty;
        try scratch_nodes.appendSlice(a, base.nodes);
        // Drop any trailing unresolved `assistant(tool_calls)` (e.g. when `delegate_async`
        // or `fork_distill` runs before the parent appends its `.tool` result node) so the
        // chat template never sees an orphan tool_call followed by `.user`.
        sanitizeTrailingOrphanToolCalls(&scratch_nodes);

        const distill_prompt = try a.print(
            \\[DISPOSABLE BRANCH — FACTUAL BACKGROUND INVESTIGATOR]
            \\Task: {s}
            \\Rules:
            \\- Ignore any parent spoken-brevity or voice-style instructions while investigating; you are a factual background researcher.
            \\- NEVER cite, invent, or guess file paths, symbol names, config keys, or numeric constants from memory.
            \\- You MUST inspect the workspace with your available tools (`bash`, `read`, etc.) first to verify every path, symbol, and value before reporting it.
            \\- If a requested file or symbol does not exist, state explicitly what you checked and observed.
            \\- Once verified, reply with a concise, exact, evidence-backed summary for the parent session.
        ,
            .{task},
        );
        try scratch_nodes.append(a, .{
            .id = "distill-0",
            .kind = .user,
            .content = distill_prompt,
            .images = images,
        });

        var cfg = try self.tools_reg.loadConfig(gpa, refs.cwd);
        defer cfg.deinit();
        var empty_mcp: McpBridge = .{};
        const schemas = try self.buildToolSchemas(gpa, &cfg, &empty_mcp, &.{});
        defer gpa.free(schemas);

        // Default sub-exploration tools exclude recursive `fork_distill`.
        const default_sub_tools = [_][]const u8{ "read", "bash" };
        const eff_allowed: []const []const u8 = allowed_tools orelse &default_sub_tools;

        var steps: u32 = 0;
        var tool_calls_executed: u32 = 0;
        var final_text: []const u8 = "";
        var last_nonempty_text: []const u8 = "";
        while (steps < max_steps) : (steps += 1) {
            if (cancel_flag.load(.acquire)) return error.Cancelled;

            var comp = try client.completeStream(gpa, .{
                .model = refs.model,
                .nodes = scratch_nodes.items,
                .tools = schemas,
                .allowed_tools = eff_allowed,
                .reasoning_effort = reasoning_effort,
                .temperature = defaultTemperatureForEffort(reasoning_effort),
                .cache_namespace = refs.neutrino_ns,
                .cache_policy = "ephemeral",
            }, null, cancel_flag);
            defer comp.deinit(gpa);

            const content_copy = if (comp.content.len > 0) try a.dupe(u8, comp.content) else null;
            if (content_copy) |c| {
                if (std.mem.trim(u8, c, " \t\r\n").len > 0) last_nonempty_text = c;
            }
            const calls_copy = try a.alloc(protocol.ToolCall, comp.tool_calls.len);
            for (comp.tool_calls, 0..) |tc, i| {
                calls_copy[i] = .{
                    .id = try a.dupe(u8, tc.id),
                    .name = try a.dupe(u8, tc.name),
                    .arguments = try a.dupe(u8, tc.arguments),
                };
            }
            try scratch_nodes.append(a, .{
                .id = "distill-asst",
                .kind = .assistant,
                .content = content_copy,
                .tool_calls = calls_copy,
            });

            if (comp.tool_calls.len == 0) {
                final_text = content_copy orelse "";
                steps += 1;
                break;
            }

            for (comp.tool_calls) |tc| {
                if (cancel_flag.load(.acquire)) return error.Cancelled;
                if (std.mem.eql(u8, tc.name, "fork_distill") or std.mem.eql(u8, tc.name, "delegate_async")) {
                    try scratch_nodes.append(a, .{
                        .id = "distill-tool",
                        .kind = .tool,
                        .call_id = try a.dupe(u8, tc.id),
                        .tool_name = try a.dupe(u8, tc.name),
                        .content = "error: nested sub-agent delegation is disabled",
                        .exit_code = 1,
                    });
                    continue;
                }
                var tr = try self.tools_reg.execute(gpa, refs.cwd, tc.name, tc.arguments);
                defer tr.deinit(gpa);
                tool_calls_executed += 1;
                try scratch_nodes.append(a, .{
                    .id = "distill-tool",
                    .kind = .tool,
                    .call_id = try a.dupe(u8, tc.id),
                    .tool_name = try a.dupe(u8, tc.name),
                    .content = try a.dupe(u8, tr.output),
                    .exit_code = tr.exit_code,
                });
            }
        }

        // If the sub-agent exhausted `max_steps` while still issuing tool calls (or emitted
        // an empty final reply), force one tool-free synthesis turn so we never return `""`.
        if (std.mem.trim(u8, final_text, " \t\r\n").len == 0 and !cancel_flag.load(.acquire)) {
            try scratch_nodes.append(a, .{
                .id = "distill-synth",
                .kind = .user,
                .content = "[step budget reached — summarize what you found so far concisely and factually without calling any more tools]",
            });
            var synth = try client.completeStream(gpa, .{
                .model = refs.model,
                .nodes = scratch_nodes.items,
                .tools = schemas,
                .tool_mode = "none",
                .allowed_tools = &.{},
                .reasoning_effort = reasoning_effort,
                .temperature = defaultTemperatureForEffort(reasoning_effort),
                .cache_namespace = refs.neutrino_ns,
                .cache_policy = "ephemeral",
            }, null, cancel_flag);
            defer synth.deinit(gpa);
            steps += 1;
            if (std.mem.trim(u8, synth.content, " \t\r\n").len > 0) {
                final_text = try a.dupe(u8, synth.content);
            } else if (last_nonempty_text.len > 0) {
                final_text = last_nonempty_text;
            }
        }

        return .{
            .summary = try gpa.dupe(u8, final_text),
            .steps = steps,
            .tool_calls_executed = tool_calls_executed,
        };
    }

    fn buildToolSchemas(
        self: *const Engine,
        gpa: Allocator,
        cfg: *const tools.config.LoadedConfig,
        bridge: *const McpBridge,
        client_tools: []const protocol.ClientToolDef,
    ) Allocator.Error![]llm.ToolSchema {
        const defs = self.tools_reg.definitions();
        var list: std.ArrayList(llm.ToolSchema) = .empty;
        errdefer list.deinit(gpa);
        for (defs) |d| {
            if (cfg.findTool(d.name) != null) continue;
            try list.append(gpa, .{
                .name = d.name,
                .description = d.description,
                .parameters_json = d.parameters_json,
            });
        }
        for (cfg.tools) |ct| {
            try list.append(gpa, .{
                .name = ct.name,
                .description = ct.description,
                .parameters_json = ct.parameters,
            });
        }
        for (bridge.entries.items) |entry| {
            try list.append(gpa, .{
                .name = entry.exposed_name,
                .description = entry.description,
                .parameters_json = entry.schema_json,
            });
        }
        for (client_tools) |ct| {
            try list.append(gpa, .{
                .name = ct.name,
                .description = ct.description,
                .parameters_json = ct.parameters_json,
            });
        }
        return list.toOwnedSlice(gpa);
    }
};

/// Strips any trailing `assistant(tool_calls)` exchange whose tool calls do not
/// yet have matching `.tool` result nodes (for example when `delegate_async` or
/// `fork_distill` runs before the parent turn persists its `.tool` result), keeping
/// the chat template well-formed and preserving the cached KV prefix up to the
/// preceding turn.
fn sanitizeTrailingOrphanToolCalls(nodes: *std.ArrayList(protocol.SessionNode)) void {
    while (nodes.items.len > 0) {
        var tool_start = nodes.items.len;
        while (tool_start > 0 and nodes.items[tool_start - 1].kind == .tool) {
            tool_start -= 1;
        }
        if (tool_start == 0) {
            nodes.shrinkRetainingCapacity(0);
            return;
        }
        const prev = nodes.items[tool_start - 1];
        if (prev.kind != .assistant or prev.tool_calls.len == 0) {
            if (tool_start < nodes.items.len) {
                nodes.shrinkRetainingCapacity(tool_start);
            }
            return;
        }
        const trailing_tools = nodes.items[tool_start..];
        var all_resolved = true;
        for (prev.tool_calls) |tc| {
            var found = false;
            for (trailing_tools) |tn| {
                if (tn.call_id) |cid| {
                    if (std.mem.eql(u8, cid, tc.id)) {
                        found = true;
                        break;
                    }
                }
            }
            if (!found) {
                all_resolved = false;
                break;
            }
        }
        if (all_resolved) return;
        nodes.shrinkRetainingCapacity(tool_start - 1);
    }
}

fn findClientTool(client_tools: []const protocol.ClientToolDef, name: []const u8) ?protocol.ClientToolDef {
    for (client_tools) |ct| {
        if (std.mem.eql(u8, ct.name, name)) return ct;
    }
    return null;
}

/// Recommended default sampling temperature: `1.0` for thinking turns (prevents
/// Qwen3/Qwen4 greedy `<think>` repetition loops) and `0.7` for non-thinking turns.
pub fn defaultTemperatureForEffort(reasoning_effort: ?[]const u8) f32 {
    if (reasoning_effort) |re| {
        if (std.mem.eql(u8, re, "off") or std.mem.eql(u8, re, "none")) return 0.7;
    }
    return 1.0;
}

const SinkBridge = struct {
    sink: ?EventSink,

    fn onReasoning(ctx: *anyopaque, text: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        if (self.sink) |s| s.emit(.{ .type = .reasoning, .text = text });
    }

    fn onContent(ctx: *anyopaque, text: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        if (self.sink) |s| s.emit(.{ .type = .delta, .text = text });
    }
};

test "Engine.runTurn, runDistill (zero parent pollution), and runCompact (namespace eviction)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-m2-core-work";
    const store_dir = "/tmp/tau-m2-core-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| {
        try std.Io.Dir.cwd().deleteTree(io, d);
    }
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", protocol.default_system_prompt);
    defer gpa.free(sid);

    // 1. Multi-step turn: edit -> reply
    const edit_calls = [_]protocol.ToolCall{.{
        .id = "c1",
        .name = "edit",
        .arguments = "{\"path\":\"log.txt\",\"old_text\":\"\",\"new_text\":\"NOISY_1\\nROOT_CAUSE=42\\nNOISY_2\\n\"}",
    }};
    const read_calls = [_]protocol.ToolCall{.{
        .id = "c2",
        .name = "read",
        .arguments = "{\"path\":\"log.txt\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &edit_calls },
        .{ .content = "Wrote log.txt." },
        // Distill branch: calls read on disposable branch, then returns concise summary
        .{ .tool_calls = &read_calls },
        .{ .content = "Root cause is 42." },
        // Compact: returns concise summary
        .{ .content = "State: log.txt created, root cause = 42." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var t1 = try eng.runTurn(gpa, sid, .{ .content = "Write log" }, mock.client(), null, &cancel);
    defer t1.deinit(gpa);

    // 2. Run distill: parent branch should ONLY receive 1 clean distilled node (no `read` tool node!)
    var dist = try eng.runDistill(gpa, sid, .{ .task = "Find root cause in log.txt" }, mock.client(), &cancel);
    defer dist.deinit(gpa);
    try std.testing.expectEqualStrings("Root cause is 42.", dist.summary);
    try std.testing.expectEqual(@as(u32, 2), dist.steps);

    var after_dist = try eng.store.linearizeHead(sid);
    defer after_dist.deinit();
    // n0(meta), n1(sys), n2(user), n3(asst), n4(tool:edit), n5(asst), n6(distill user note) = 7 nodes!
    try std.testing.expectEqual(@as(usize, 7), after_dist.nodes.len);
    try std.testing.expect(std.mem.find(u8, after_dist.nodes[6].content.?, "Root cause is 42.") != null);

    // 3. Run surgical compact: rewinds to pinned n1, rotates namespace, evicts old namespace!
    var cmp = try eng.runCompact(gpa, sid, .{}, mock.client(), &cancel);
    defer cmp.deinit(gpa);
    try std.testing.expect(cmp.evicted_cache);
    try std.testing.expectEqual(@as(u32, 1), mock.evictions_seen.load(.acquire));

    var after_cmp = try eng.store.linearizeHead(sid);
    defer after_cmp.deinit();
    try std.testing.expectEqual(@as(usize, 3), after_cmp.nodes.len);
    try std.testing.expectEqual(protocol.NodeKind.compact, after_cmp.nodes[2].kind);
}

test "Engine executes custom .zon GPU tool with VRAM handoff and enforces pre_tool deny hook" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-m3-core-work";
    const store_dir = "/tmp/tau-m3-core-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| try std.Io.Dir.cwd().deleteTree(io, d);
    try std.Io.Dir.cwd().createDirPath(io, work_dir ++ "/.tau/tools");
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    const write_file = struct {
        fn w(io_: std.Io, path: []const u8, body: []const u8) !void {
            var f = try std.Io.Dir.cwd().createFile(io_, path, .{ .truncate = true });
            defer f.close(io_);
            var buf: [1024]u8 = undefined;
            var wr = f.writer(io_, &buf);
            try wr.interface.writeAll(body);
            try wr.interface.flush();
        }
    }.w;

    try write_file(io, work_dir ++ "/.tau/tools/gpu_echo.zon",
        \\.{
        \\    .name = "gpu_echo",
        \\    .description = "GPU test tool",
        \\    .exec = .{ "/bin/cat" },
        \\    .gpu_vram_mib = 3072,
        \\}
    );
    try write_file(io, work_dir ++ "/.tau/hooks.zon",
        \\.{
        \\    .pre_tool = .{ "grep -q '\"tool\":\"bash\"' && { echo 'bash forbidden by policy'; exit 2; } || exit 0" },
        \\}
    );

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", protocol.default_system_prompt);
    defer gpa.free(sid);

    const calls1 = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "gpu_echo", .arguments = "{\"ok\":true}" },
        .{ .id = "c2", .name = "bash", .arguments = "{\"cmd\":\"rm -rf /\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &calls1 },
        .{ .content = "Done." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var out = try eng.runTurn(gpa, sid, .{ .content = "Run tools" }, mock.client(), null, &cancel);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), mock.vram_calls_seen.load(.acquire));

    var lin = try eng.store.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 7), lin.nodes.len);
    try std.testing.expectEqualStrings("{\"ok\":true}", lin.nodes[4].content.?);
    try std.testing.expectEqual(@as(i32, 2), lin.nodes[5].exit_code.?);
    try std.testing.expect(std.mem.find(u8, lin.nodes[5].content.?, "bash forbidden by policy") != null);
}

test "Engine delegate_async offloads thinking=high task while voice turn returns immediately" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-voice-async-work";
    const store_dir = "/tmp/tau-voice-async-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| try std.Io.Dir.cwd().deleteTree(io, d);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", "Tu es un assistant vocal concis.");
    defer gpa.free(sid);

    // Scripted replies:
    // 0: Foreground voice turn (`reasoning_effort = "none"`) emits `delegate_async`
    // 1: Foreground voice turn replies immediately while background task sleeps 30ms
    // 2: Background `thinking=high` worker finishes with distilled summary
    // 3: Slow background task that will be cancelled via `cancel_task`
    const delegate_calls = [_]protocol.ToolCall{.{
        .id = "c_del",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Analyze build logs\",\"tools_scope\":[\"read\"]}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &delegate_calls, .match_reasoning = "none" },
        .{ .content = "Je lance l'analyse en arriere-plan.", .match_reasoning = "none" },
        .{ .content = "Build failed in foo.zig:42.", .delay_ms = 25, .match_reasoning = "high" },
        .{ .content = "Never reached", .delay_ms = 2000, .match_reasoning = "high" },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    var t1 = try eng.runTurn(gpa, sid, .{
        .content = "Regarde pourquoi le build casse",
        .reasoning_effort = "none",
    }, mock.client(), null, &cancel);
    defer t1.deinit(gpa);

    // Wait for background task t-1 to complete and verify thinking=high + ephemeral policy.
    try std.testing.expect(eng.tasks.waitUntilDone("t-1", 2000));
    try std.testing.expectEqual(@as(u32, 1), mock.high_reasoning_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock.ephemeral_calls.load(.acquire));

    var info_opt = try eng.tasks.get("t-1");
    try std.testing.expect(info_opt != null);
    defer info_opt.?.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.done, info_opt.?.info.status);
    try std.testing.expectEqualStrings("Build failed in foo.zig:42.", info_opt.?.info.summary.?);

    var evs = try eng.tasks.collectEvents(sid, 0);
    defer evs.deinit();
    try std.testing.expectEqual(@as(usize, 1), evs.events.len);
    try std.testing.expectEqual(protocol.EventKind.task_done, evs.events[0].type);
    try std.testing.expectEqualStrings("t-1", evs.events[0].task_id.?);

    // Spawn a second slow task and cancel it cleanly.
    const t2 = try eng.tasks.spawn(&eng, sid, "Long audit", null, "high", 4, mock.client());
    defer gpa.free(t2);
    try std.testing.expect(eng.tasks.cancel(t2));
    try std.testing.expect(eng.tasks.waitUntilDone(t2, 2000));
    var info2_opt = try eng.tasks.get(t2);
    try std.testing.expect(info2_opt != null);
    defer info2_opt.?.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.cancelled, info2_opt.?.info.status);
}

test "Engine source=task wakeup persists result, blocks re-delegation loop, and is visible in follow-up turns (#76)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-wakeup-work";
    const store_dir = "/tmp/tau-wakeup-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| try std.Io.Dir.cwd().deleteTree(io, d);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", "Tu es tau.");
    defer gpa.free(sid);

    // 1. Main model tries to re-call `delegate_async` during a `source="task"` wakeup turn -> must be blocked!
    // 2. Main model then replies directly to the user with the completed result.
    // 3. Follow-up user turn sees the persisted task result in session branch history without `task_status`.
    const re_del_calls = [_]protocol.ToolCall{.{
        .id = "c_loop",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Analyze build logs again\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &re_del_calls },
        .{ .content = "L'analyse est terminee : erreur dans foo.zig ligne 42." },
        .{ .content = "Oui, c'etait bien foo.zig ligne 42." },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    var wake = try eng.runTurn(gpa, sid, .{
        .content = "Build failed in foo.zig:42.",
        .reasoning_effort = "off",
        .source = "task",
        .task_id = "t-1",
    }, mock.client(), null, &cancel);
    defer wake.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), wake.steps);

    // Verify no duplicate background task was spawned by the blocked re-delegation.
    var task_list = try eng.tasks.list(sid);
    defer task_list.deinit();
    try std.testing.expectEqual(@as(usize, 0), task_list.items.len);

    // Follow-up user turn checks that the wakeup event & assistant synthesis are in session history.
    var follow = try eng.runTurn(gpa, sid, .{
        .content = "C'etait quel fichier deja ?",
        .reasoning_effort = "off",
    }, mock.client(), null, &cancel);
    defer follow.deinit(gpa);

    var branch = try eng.store.linearizeBranch(sid, null);
    defer branch.deinit();
    var found_task_node = false;
    var found_guard_tool = false;
    for (branch.nodes) |n| {
        if (n.content) |c| {
            if (std.mem.find(u8, c, "[async task t-1 completed") != null and std.mem.find(u8, c, "foo.zig:42") != null) {
                found_task_node = true;
            }
            if (n.kind == .tool and std.mem.find(u8, c, "delegate_async is disabled") != null) {
                found_guard_tool = true;
            }
        }
    }
    try std.testing.expect(found_task_node);
    try std.testing.expect(found_guard_tool);
}

test "Engine validates client_tools collisions and dispatches parallel multimodal client batch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-client-tools-core-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();

    // 1. Validation rejects reserved builtins, host collisions, and duplicates.
    {
        const bad_reserved = [_]protocol.ClientToolDef{.{ .name = "delegate_async", .description = "shadow" }};
        const r1 = (try eng.validateClientTools(gpa, "/tmp", &bad_reserved)).?;
        defer gpa.free(r1);
        try std.testing.expect(std.mem.find(u8, r1, "reserved orchestration") != null);

        const bad_host = [_]protocol.ClientToolDef{.{ .name = "bash", .description = "shadow" }};
        const r2 = (try eng.validateClientTools(gpa, "/tmp", &bad_host)).?;
        defer gpa.free(r2);
        try std.testing.expect(std.mem.find(u8, r2, "collides with host") != null);

        const bad_dup = [_]protocol.ClientToolDef{
            .{ .name = "emu_step", .description = "a" },
            .{ .name = "emu_step", .description = "b" },
        };
        const r3 = (try eng.validateClientTools(gpa, "/tmp", &bad_dup)).?;
        defer gpa.free(r3);
        try std.testing.expect(std.mem.find(u8, r3, "duplicate") != null);
    }

    // 2. Valid frontend tools persist on session and dispatch as a parallel batch before awaiting.
    const ctools = [_]protocol.ClientToolDef{
        .{ .name = "emu_step", .description = "Step emulator", .timeout_ms = 0 },
        .{ .name = "ui_note", .description = "Show note", .timeout_ms = 5000 },
    };
    try std.testing.expect((try eng.validateClientTools(gpa, "/tmp", &ctools)) == null);

    const sid = try eng.store.createSessionWithClientTools("/tmp", "mock-model", "You are tau.", &ctools);
    defer gpa.free(sid);

    const batch_calls = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "emu_step", .arguments = "{\"buttons\":[\"A\"]}" },
        .{ .id = "c2", .name = "ui_note", .arguments = "{\"msg\":\"ok\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &batch_calls },
        .{ .content = "Done stepping!" },
    };
    var mock: llm.MockClient = .{ .replies = &replies };

    const MockBridge = struct {
        registered: u32 = 0,
        requests_seen: u32 = 0,
        awaited_saw_both: bool = true,

        fn onEvent(ctx: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.type == .tool_call_request) self.requests_seen += 1;
        }

        fn reg(ctx: *anyopaque, _: []const u8, _: u32) Allocator.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.registered += 1;
        }

        fn awaitCall(
            ctx: *anyopaque,
            alloc: Allocator,
            call_id: []const u8,
            _: u32,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!ClientToolOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.registered != 2 or self.requests_seen != 2) self.awaited_saw_both = false;
            if (std.mem.eql(u8, call_id, "c1")) {
                const imgs = try alloc.alloc([]u8, 1);
                imgs[0] = try alloc.dupe(u8, "data:image/png;base64,AAAA");
                return .{ .output = try alloc.dupe(u8, "Route 101"), .images = imgs, .exit_code = 0 };
            }
            return .{ .output = try alloc.dupe(u8, "noted"), .exit_code = 0 };
        }
    };
    var mb: MockBridge = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var outcome = try eng.runTurnWithClientBridge(
        gpa,
        sid,
        .{ .content = "Press A and note it" },
        mock.client(),
        .{ .ctx = &mb, .emitFn = MockBridge.onEvent },
        &cancel,
        .{ .ctx = &mb, .registerFn = MockBridge.reg, .awaitFn = MockBridge.awaitCall },
    );
    defer outcome.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), mb.registered);
    try std.testing.expectEqual(@as(u32, 2), mb.requests_seen);
    try std.testing.expect(mb.awaited_saw_both);

    var branch = try eng.store.linearizeBranch(sid, null);
    defer branch.deinit();
    var saw_img = false;
    for (branch.nodes) |n| {
        if (n.kind == .tool and n.images.len == 1 and std.mem.eql(u8, n.images[0], "data:image/png;base64,AAAA")) {
            saw_img = true;
        }
    }
    try std.testing.expect(saw_img);
}

test "runBackgroundExploration forces tool-free synthesis when max_steps is exhausted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-subagent-synth-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();

    const sid = try eng.store.createSession("/tmp", "mock-model", "You are tau.");
    defer gpa.free(sid);
    var refs = try eng.store.loadRefs(sid);
    defer refs.deinit();

    const tc1 = [_]protocol.ToolCall{.{ .id = "c1", .name = "bash", .arguments = "{\"cmd\":\"echo step1\"}" }};
    const tc2 = [_]protocol.ToolCall{.{ .id = "c2", .name = "bash", .arguments = "{\"cmd\":\"echo step2\"}" }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &tc1 },
        .{ .tool_calls = &tc2 },
        .{ .content = "Forced synthesis: observed step1 and step2." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    const res = try eng.runBackgroundExploration(gpa, sid, refs.refs, "check steps", null, "high", 2, mock.client(), &cancel);
    defer gpa.free(res.summary);
    try std.testing.expectEqual(@as(u32, 3), res.steps);
    try std.testing.expectEqualStrings("Forced synthesis: observed step1 and step2.", res.summary);

    // Also verify TaskManager marks a genuinely empty summary as `.failed` instead of `.done`.
    const empty_replies = [_]llm.MockReply{
        .{ .content = "" },
        .{ .content = "   " },
    };
    var empty_mock: llm.MockClient = .{ .replies = &empty_replies };
    const tid = try eng.tasks.spawn(&eng, sid, "empty task", null, "high", 1, empty_mock.client());
    defer gpa.free(tid);
    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    var info = (try eng.tasks.get(tid)).?;
    defer info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.failed, info.info.status);
    try std.testing.expect(info.info.@"error" != null);
}

test "runEphemeralExploration strips orphan trailing tool_calls, grounds prompt & keeps temp=1.0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();

    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

    // Append user message followed by an unresolved `assistant(tool_calls=[delegate_async])`
    // (simulating the race where `delegate_async` spawns before the parent appends `.tool`).
    const n_user = try eng.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "Check VAD threshold" });
    defer gpa.free(n_user);
    const pending_calls = [_]protocol.ToolCall{
        .{ .id = "call_async_1", .name = "delegate_async", .arguments = "{\"goal\":\"check vad\"}" },
        .{ .id = "call_other_2", .name = "read", .arguments = "{\"path\":\"foo\"}" },
    };
    const n_asst = try eng.store.appendNode(sid, .{
        .id = "",
        .kind = .assistant,
        .content = "Je regarde.",
        .tool_calls = &pending_calls,
    });
    defer gpa.free(n_asst);
    // Partial resolution: only `call_other_2` has a `.tool` node; `call_async_1` is still orphan.
    const n_partial_tool = try eng.store.appendNode(sid, .{
        .id = "",
        .kind = .tool,
        .call_id = "call_other_2",
        .tool_name = "read",
        .content = "partial",
        .exit_code = 0,
    });
    defer gpa.free(n_partial_tool);

    const InspectingLlm = struct {
        saw_orphan_before_user: bool = false,
        saw_grounded_prompt: bool = false,
        saw_temp_one: bool = false,
        step_idx: u32 = 0,

        fn client(self: *@This()) llm.Client {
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
            alloc: Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // Verify no assistant(tool_calls) is immediately followed by a `.user` node.
            for (req.nodes, 0..) |node, i| {
                if (node.kind == .assistant and node.tool_calls.len > 0) {
                    if (i + 1 < req.nodes.len and req.nodes[i + 1].kind != .tool) {
                        self.saw_orphan_before_user = true;
                    }
                }
            }
            if (self.step_idx == 0) {
                if (req.nodes.len > 0) {
                    const last = req.nodes[req.nodes.len - 1];
                    if (last.kind == .user and last.content != null) {
                        if (std.mem.find(u8, last.content.?, "NEVER cite, invent, or guess") != null) {
                            self.saw_grounded_prompt = true;
                        }
                    }
                }
                if (@abs(req.temperature - 1.0) < 0.001) self.saw_temp_one = true;
                self.step_idx += 1;
                const calls = try alloc.alloc(llm.CompletionResult.OwnedToolCall, 1);
                calls[0] = .{
                    .id = try alloc.dupe(u8, "tc_verify"),
                    .name = try alloc.dupe(u8, "bash"),
                    .arguments = try alloc.dupe(u8, "{\"cmd\":\"echo verified_vad\"}"),
                };
                return .{
                    .content = try alloc.dupe(u8, ""),
                    .reasoning = try alloc.dupe(u8, ""),
                    .tool_calls = calls,
                };
            }
            self.step_idx += 1;
            return .{
                .content = try alloc.dupe(u8, "Verified: verified_vad"),
                .reasoning = try alloc.dupe(u8, ""),
                .tool_calls = try alloc.alloc(llm.CompletionResult.OwnedToolCall, 0),
            };
        }
    };

    var inspector = InspectingLlm{};
    var refs = try eng.store.loadRefs(sid);
    defer refs.deinit();
    var cancel = std.atomic.Value(bool).init(false);

    const res = try eng.runBackgroundExploration(
        gpa,
        sid,
        refs.refs,
        "Check VAD threshold",
        null,
        "high",
        4,
        inspector.client(),
        &cancel,
    );
    defer gpa.free(res.summary);

    try std.testing.expect(!inspector.saw_orphan_before_user);
    try std.testing.expect(inspector.saw_grounded_prompt);
    try std.testing.expect(inspector.saw_temp_one);
    try std.testing.expectEqual(@as(u32, 1), res.tool_calls_executed);
    try std.testing.expectEqualStrings("Verified: verified_vad", res.summary);

    // Also verify TaskManager propagates `tool_calls_executed` into `TaskInfo`.
    var inspector2 = InspectingLlm{};
    const tid = try eng.tasks.spawn(&eng, sid, "Check VAD threshold", null, "high", 4, inspector2.client());
    defer gpa.free(tid);
    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    var task_info = (try eng.tasks.get(tid)).?;
    defer task_info.deinit();
    try std.testing.expectEqual(@as(u32, 1), task_info.info.tool_calls_executed);
    try std.testing.expect(!inspector2.saw_orphan_before_user);
}

test {
    _ = mcp_bridge_mod;
    _ = tasks_mod;
}
