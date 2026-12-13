//! Pure agent loop (`Store` + `Llm` + `Tools` -> `TurnEvent`s).
//! Knows neither HTTP/sockets nor terminal I/O so every agent behavior (multi-step
//! tools, `fork_distill`, surgical `compact`, rollback) is deterministically
//! unit-testable in milliseconds using `llm.MockClient`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const tools = @import("tools");
const mcp = @import("mcp");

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

/// Stateful core engine orchestrating `store.Store`, `tools.Registry`, and an `llm.Client`.
pub const Engine = struct {
    store: store.Store,
    tools_reg: tools.Registry,

    /// Initializes the engine over a session store directory and optional global config dir.
    pub fn init(gpa: Allocator, io: std.Io, sessions_dir: []const u8, global_config_dir: ?[]const u8) store.Error!Engine {
        return .{
            .store = try store.Store.init(gpa, io, sessions_dir),
            .tools_reg = tools.Registry.init(io, global_config_dir),
        };
    }

    /// Releases store resources.
    pub fn deinit(self: *Engine) void {
        self.store.deinit();
    }

    /// Returns active stored session count.
    pub fn sessionCount(self: *const Engine) u32 {
        return self.store.count();
    }

    /// Returns total registered tool count.
    pub fn toolCount(_: *const Engine) u32 {
        return @intCast(tools.core_tools.len);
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
        var owned_refs = try self.store.loadRefs(session_id);
        defer owned_refs.deinit();

        const target_branch = req.branch orelse owned_refs.refs.active_branch;
        var last_head = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
            .id = "",
            .kind = .user,
            .content = req.content,
            .images = req.images,
        });
        errdefer gpa.free(last_head);

        var cfg = try self.tools_reg.loadConfig(gpa, owned_refs.refs.cwd);
        defer cfg.deinit();

        var mcp_bridge = try McpBridge.init(gpa, self.tools_reg.io, cfg.mcp_servers, owned_refs.refs.cwd);
        defer mcp_bridge.deinit(gpa);

        const schemas = try self.buildToolSchemas(gpa, &cfg, &mcp_bridge);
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
                .cache_namespace = owned_refs.refs.neutrino_ns,
            }, delta_sink, cancel_flag);
            defer completion.deinit(gpa);

            last_prompt_toks = completion.prompt_tokens;
            total_completion_toks += completion.completion_tokens;
            last_cached_toks = completion.cached_tokens;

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

            for (completion.tool_calls) |tc| {
                if (cancel_flag.load(.acquire)) return error.Cancelled;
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
        const schemas = try self.buildToolSchemas(gpa, &cfg, &empty_mcp);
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
    ) Error!struct { summary: []u8, steps: u32 } {
        var base = try self.store.linearizeHead(session_id);
        defer base.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var scratch_nodes: std.ArrayList(protocol.SessionNode) = .empty;
        try scratch_nodes.appendSlice(a, base.nodes);

        const distill_prompt = try a.print(
            "[DISPOSABLE BRANCH — READ-DISTILL-DROP]\nTask: {s}\nInspect what is needed, then reply with a compact, factual summary for the parent session.",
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
        const schemas = try self.buildToolSchemas(gpa, &cfg, &empty_mcp);
        defer gpa.free(schemas);

        // Default sub-exploration tools exclude recursive `fork_distill`.
        const default_sub_tools = [_][]const u8{ "read", "bash" };
        const eff_allowed: []const []const u8 = allowed_tools orelse &default_sub_tools;

        var steps: u32 = 0;
        var final_text: []const u8 = "";
        while (steps < max_steps) : (steps += 1) {
            if (cancel_flag.load(.acquire)) return error.Cancelled;

            var comp = try client.completeStream(gpa, .{
                .model = refs.model,
                .nodes = scratch_nodes.items,
                .tools = schemas,
                .allowed_tools = eff_allowed,
                .reasoning_effort = reasoning_effort,
                .cache_namespace = refs.neutrino_ns,
                .cache_policy = "ephemeral",
            }, null, cancel_flag);
            defer comp.deinit(gpa);

            const content_copy = if (comp.content.len > 0) try a.dupe(u8, comp.content) else null;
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
                if (std.mem.eql(u8, tc.name, "fork_distill")) {
                    try scratch_nodes.append(a, .{
                        .id = "distill-tool",
                        .kind = .tool,
                        .call_id = try a.dupe(u8, tc.id),
                        .tool_name = "fork_distill",
                        .content = "error: nested fork_distill is disabled",
                        .exit_code = 1,
                    });
                    continue;
                }
                var tr = try self.tools_reg.execute(gpa, refs.cwd, tc.name, tc.arguments);
                defer tr.deinit(gpa);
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
        return .{ .summary = try gpa.dupe(u8, final_text), .steps = steps };
    }

    fn buildToolSchemas(self: *const Engine, gpa: Allocator, cfg: *const tools.config.LoadedConfig, bridge: *const McpBridge) Allocator.Error![]llm.ToolSchema {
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
        return list.toOwnedSlice(gpa);
    }
};

const McpBridge = struct {
    const Entry = struct {
        exposed_name: []u8,
        remote_name: []u8,
        description: []u8,
        schema_json: []u8,
        client_idx: usize,
    };

    clients: std.ArrayList(mcp.Client) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    fn init(gpa: Allocator, io: std.Io, servers: []const tools.config.McpServerSpec, cwd: []const u8) Allocator.Error!McpBridge {
        var b: McpBridge = .{};
        errdefer b.deinit(gpa);
        for (servers) |srv| {
            var client = mcp.Client.connect(gpa, io, srv.exec, cwd) catch |err| {
                std.log.warn("mcp server '{s}' connect failed: {t}", .{ srv.name, err });
                continue;
            };
            const list = client.listTools() catch |err| {
                std.log.warn("mcp server '{s}' tools/list failed: {t}", .{ srv.name, err });
                client.deinit();
                continue;
            };
            defer {
                for (list) |*t| t.deinit(gpa);
                gpa.free(list);
            }
            const cidx = b.clients.items.len;
            try b.clients.append(gpa, client);
            for (list) |t| {
                const exposed = try gpa.print("mcp_{s}_{s}", .{ srv.name, t.name });
                errdefer gpa.free(exposed);
                const remote = try gpa.dupe(u8, t.name);
                errdefer gpa.free(remote);
                const desc = try gpa.dupe(u8, t.description);
                errdefer gpa.free(desc);
                const schema = try gpa.dupe(u8, t.input_schema_json);
                errdefer gpa.free(schema);
                try b.entries.append(gpa, .{
                    .exposed_name = exposed,
                    .remote_name = remote,
                    .description = desc,
                    .schema_json = schema,
                    .client_idx = cidx,
                });
            }
        }
        return b;
    }

    fn deinit(self: *McpBridge, gpa: Allocator) void {
        for (self.entries.items) |e| {
            gpa.free(e.exposed_name);
            gpa.free(e.remote_name);
            gpa.free(e.description);
            gpa.free(e.schema_json);
        }
        self.entries.deinit(gpa);
        for (self.clients.items) |*c| c.deinit();
        self.clients.deinit(gpa);
    }

    fn hasTool(self: *const McpBridge, name: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.exposed_name, name)) return true;
        }
        return false;
    }

    fn call(self: *McpBridge, gpa: Allocator, name: []const u8, arguments_json: []const u8) Allocator.Error!tools.ToolResult {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.exposed_name, name)) {
                const out = self.clients.items[e.client_idx].callTool(e.remote_name, arguments_json) catch |err| {
                    return .{ .output = try gpa.print("error: mcp tool '{s}' failed: {t}", .{ name, err }), .exit_code = 1 };
                };
                return .{ .output = out, .exit_code = 0 };
            }
        }
        return .{ .output = try gpa.print("error: unknown mcp tool '{s}'", .{name}), .exit_code = 1 };
    }
};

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
                std.log.warn("cleanup {s} failed: {t}", .{ d, err });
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
    try std.testing.expectEqual(@as(u32, 1), mock.evictions_seen);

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
                std.log.warn("cleanup {s} failed: {t}", .{ d, err });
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

    try std.testing.expectEqual(@as(u32, 2), mock.vram_calls_seen);

    var lin = try eng.store.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 7), lin.nodes.len);
    try std.testing.expectEqualStrings("{\"ok\":true}", lin.nodes[4].content.?);
    try std.testing.expectEqual(@as(i32, 2), lin.nodes[5].exit_code.?);
    try std.testing.expect(std.mem.find(u8, lin.nodes[5].content.?, "bash forbidden by policy") != null);
}
