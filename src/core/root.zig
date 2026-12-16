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
/// Ephemeral Read-Distill-Drop and background exploration helpers.
pub const explore = @import("explore.zig");
/// Native `tau imagine` image tool executor (`generate_image`, `edit_image`, `inspect_region`, `compare_images`).
pub const image_tools_mod = @import("image_tools.zig");
/// `tau imagine` Art-Director orchestration (`audit_image`, `refine_image`, `search_reference`, `finish_imagine`).
pub const imagine_mod = @import("imagine.zig");
/// `tau imagine` V2 tools (`compose_layers`, `extract_layout_json`, `merge_candidates`).
pub const imagine_v2_mod = @import("imagine_v2.zig");
/// Zero-cost FR+EN `thinking=auto` router paired with `neutrino#110` soft budget & entropy (`tau#11`).
pub const thinking_mod = @import("thinking.zig");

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
        errdefer list.deinit(a);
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
        const is_progress_wakeup = if (req.source) |src| std.mem.eql(u8, src, "task_progress") else false;
        const block_redelegate = is_task_wakeup or is_progress_wakeup;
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

        var caps: llm.image_api.CapabilitiesInfo = .{};
        defer caps.deinit(gpa);
        if (client.fetchCapabilities(gpa)) |raw_caps| {
            defer gpa.free(raw_caps);
            caps = try llm.image_api.parseCapabilities(gpa, raw_caps);
        }
        var img_ctx: image_tools_mod.ImageToolContext = .{
            .io = self.tools_reg.io,
            .store_dir = self.store.dir_path,
            .session_id = session_id,
            .caps = &caps,
        };
        defer img_ctx.deinit(gpa);

        const schemas = try self.buildToolSchemasWithOptions(gpa, &cfg, &mcp_bridge, owned_refs.refs.client_tools, caps.image_enabled);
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

        var auto_thinking = thinking_mod.resolveForTurn(req.reasoning_effort, turn_content);
        const is_auto_thinking = if (req.reasoning_effort) |re| std.mem.eql(u8, re, "auto") else false;

        while (steps < max_steps) : (steps += 1) {
            if (cancel_flag.load(.acquire)) return error.Cancelled;

            var branch = try self.store.linearizeBranch(session_id, target_branch);
            defer branch.deinit();

            const step_effort: ?[]const u8 = if (auto_thinking.effort.len > 0) auto_thinking.effort else null;
            var completion = try client.completeStream(gpa, .{
                .model = owned_refs.refs.model,
                .nodes = branch.nodes,
                .tools = schemas,
                .tool_mode = req.tool_mode,
                .allowed_tools = req.allowed_tools,
                .reasoning_effort = step_effort,
                .thinking_budget_tokens = auto_thinking.budget_tokens,
                .include_entropy = auto_thinking.include_entropy and steps == 0,
                .temperature = req.temperature orelse defaultTemperatureForEffort(step_effort),
                .max_context_images = req.max_context_images,
                .cache_namespace = owned_refs.refs.neutrino_ns,
            }, delta_sink, cancel_flag);
            defer completion.deinit(gpa);
            if (is_auto_thinking and steps == 0) {
                if (completion.first_step_entropy) |ent| {
                    if (ent >= thinking_mod.entropy_escalate_threshold) {
                        auto_thinking = .{ .effort = "high", .budget_tokens = null, .include_entropy = false };
                    }
                }
            }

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

            // Pre-register and dispatch every allowed client tool call in this batch up front
            // so frontends can execute parallel client tool calls concurrently without
            // racing `POST /sessions/:id/tool_result` against registration.
            for (completion.tool_calls) |tc| {
                if (!isToolAllowed(req.tool_mode, req.allowed_tools, tc.name)) continue;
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
            var only_delegate_ok = completion.tool_calls.len > 0;
            for (completion.tool_calls) |tc| {
                if (!isToolAllowed(req.tool_mode, req.allowed_tools, tc.name)) {
                    const denied_msg = try gpa.print("error: tool '{s}' is not allowed in this turn", .{tc.name});
                    defer gpa.free(denied_msg);
                    log.warn("blocked disallowed tool call '{s}' (session={s}, tool_mode={s})", .{
                        tc.name,
                        session_id,
                        req.tool_mode orelse "auto",
                    });
                    const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                        .id = "",
                        .kind = .tool,
                        .call_id = tc.id,
                        .tool_name = tc.name,
                        .content = denied_msg,
                        .exit_code = 126,
                    });
                    gpa.free(last_head);
                    last_head = tool_node_id;
                    if (sink) |s| {
                        s.emit(.{
                            .type = .tool_end,
                            .call_id = tc.id,
                            .name = tc.name,
                            .output = denied_msg,
                            .exit_code = 126,
                        });
                    }
                    continue;
                }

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
                    if (block_redelegate)
                        tools.ToolResult{
                            .output = try gpa.dupe(u8, "delegate_async is disabled during an async task completion wakeup to prevent re-delegation loops; answer the user directly with the completed task result."),
                            .exit_code = 1,
                        }
                    else
                        try self.tasks.execDelegateAsync(self, gpa, session_id, tc.arguments, client)
                else if (std.mem.eql(u8, tc.name, "task_status"))
                    try self.tasks.execTaskStatus(gpa, session_id, tc.arguments)
                else if (std.mem.eql(u8, tc.name, "message_task"))
                    try self.tasks.execMessageTask(gpa, tc.arguments)
                else if (std.mem.eql(u8, tc.name, "cancel_task"))
                    try self.tasks.execCancelTask(gpa, tc.arguments)
                else if (tools.image.isImageTool(tc.name) and caps.image_enabled)
                    try image_tools_mod.execute(gpa, &img_ctx, client, tc.name, tc.arguments)
                else if (imagine_mod.isDirectorTool(tc.name) and caps.image_enabled)
                    try imagine_mod.executeDirectorTool(gpa, self.tools_reg.io, self.store.dir_path, session_id, owned_refs.refs.model, &caps, client, cancel_flag, &img_ctx.tracker, tc.name, tc.arguments)
                else if (imagine_v2_mod.isV2Tool(tc.name) and caps.image_enabled)
                    try imagine_v2_mod.execute(gpa, self.tools_reg.io, self.store.dir_path, session_id, owned_refs.refs.model, client, cancel_flag, tc.name, tc.arguments)
                else if (mcp_bridge.hasTool(tc.name))
                    try mcp_bridge.call(gpa, tc.name, tc.arguments)
                else
                    try self.executeToolGuarded(gpa, &cfg, session_id, owned_refs.refs.cwd, tc.name, tc.arguments, client);
                defer tr.deinit(gpa);
                if (!std.mem.eql(u8, tc.name, "delegate_async") or tr.exit_code != 0) {
                    only_delegate_ok = false;
                }

                const tr_imgs: []const []const u8 = @ptrCast(tr.images);
                const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                    .id = "",
                    .kind = .tool,
                    .call_id = tc.id,
                    .tool_name = tc.name,
                    .content = tr.output,
                    .images = tr_imgs,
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
            // Avoid a redundant second acknowledgement turn when the assistant already spoke
            // its launch announcement alongside `delegate_async`.
            if (only_delegate_ok and std.mem.trim(u8, completion.content, " \t\r\n").len > 0) {
                steps += 1;
                break;
            }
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
            null,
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

    /// Executes a host or custom `.zon` tool guarded by `pre_tool` deny hooks,
    /// automatic GPU VRAM handoff, and `post_tool` notify hooks.
    pub fn executeToolGuarded(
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
            null,
        );
        return .{ .output = sub.summary, .exit_code = 0 };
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
        hooks: ?explore.ProgressHooks,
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
            hooks,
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
        hooks: ?explore.ProgressHooks,
    ) Error!ExplorationResult {
        return explore.runEphemeralExploration(
            self,
            gpa,
            session_id,
            refs,
            task,
            images,
            allowed_tools,
            reasoning_effort,
            max_steps,
            client,
            cancel_flag,
            hooks,
        );
    }

    /// Assembles combined OpenAI tool schemas (builtins, `.zon` custom tools, MCP, and `client_tools`).
    pub fn buildToolSchemas(
        self: *const Engine,
        gpa: Allocator,
        cfg: *const tools.config.LoadedConfig,
        bridge: *const McpBridge,
        client_tools: []const protocol.ClientToolDef,
    ) Allocator.Error![]llm.ToolSchema {
        return self.buildToolSchemasWithOptions(gpa, cfg, bridge, client_tools, false);
    }

    /// Assembles combined OpenAI tool schemas, optionally including native `tau imagine` tools (`tau#12`).
    pub fn buildToolSchemasWithOptions(
        self: *const Engine,
        gpa: Allocator,
        cfg: *const tools.config.LoadedConfig,
        bridge: *const McpBridge,
        client_tools: []const protocol.ClientToolDef,
        include_image_tools: bool,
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
        if (include_image_tools) {
            for (tools.image.image_tool_defs) |d| {
                if (cfg.findTool(d.name) != null) continue;
                try list.append(gpa, .{
                    .name = d.name,
                    .description = d.description,
                    .parameters_json = d.parameters_json,
                });
            }
            for (imagine_mod.director_tool_defs) |d| {
                if (cfg.findTool(d.name) != null) continue;
                try list.append(gpa, .{
                    .name = d.name,
                    .description = d.description,
                    .parameters_json = d.parameters_json,
                });
            }
            for (imagine_v2_mod.v2_tool_defs) |d| {
                if (cfg.findTool(d.name) != null) continue;
                try list.append(gpa, .{
                    .name = d.name,
                    .description = d.description,
                    .parameters_json = d.parameters_json,
                });
            }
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

fn findClientTool(client_tools: []const protocol.ClientToolDef, name: []const u8) ?protocol.ClientToolDef {
    for (client_tools) |ct| {
        if (std.mem.eql(u8, ct.name, name)) return ct;
    }
    return null;
}

/// Returns true iff `name` is permitted to execute under the turn's `tool_mode`
/// and `allowed_tools` policy (defense-in-depth independent of server-side logit masking).
pub fn isToolAllowed(tool_mode: ?[]const u8, allowed_tools: ?[]const []const u8, name: []const u8) bool {
    if (tool_mode) |tm| {
        if (std.mem.eql(u8, tm, "none")) return false;
    }
    if (allowed_tools) |list| {
        for (list) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }
    return true;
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

test {
    _ = mcp_bridge_mod;
    _ = tasks_mod;
    _ = explore;
    _ = image_tools_mod;
    _ = imagine_mod;
    _ = imagine_v2_mod;
    _ = thinking_mod;
    _ = @import("tests.zig");
}
