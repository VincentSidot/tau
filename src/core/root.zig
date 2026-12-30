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
/// Zero-cost FR+EN `thinking=auto` router paired with `neutrino#110` soft budget & entropy (`tau#11`).
pub const thinking_mod = @import("thinking.zig");
/// Tool schema assembly, `client_tools` validation, allow-list enforcement, and host tool dispatch.
pub const tool_dispatch = @import("tool_dispatch.zig");
/// Malformed tool-call repair accounting, helpful refusal messages, and retry/stop guard (`#129`).
pub const tool_guard_mod = @import("tool_guard.zig");
const compact_mod = @import("compact.zig");
/// Bounded per-session `/void/` workspace pool (`#20` / `#22`).
pub const workspace_pool_mod = @import("workspace_pool.zig");
/// Persistent daemon-lifetime lazy-connect MCP stdio pool (`#24`).
pub const mcp_pool_mod = @import("mcp_pool.zig");
/// Open-thread MCP resource change detection and one-line notice formatting (`#110`).
pub const mcp_notice_mod = @import("mcp_notice.zig");
/// Core `eval` Clojure-EDN host bridge (`#22`).
pub const eval_bridge_mod = @import("eval_bridge.zig");
/// 3-scope shell permissions pool, `POST /v1/judge` client & interactive approvals (`#26`).
pub const judge_mod = @import("judge.zig");
/// Unified `PermissionSet` confinement & elevation gate for host `read`/`edit` tools (`#26`).
pub const file_guard_mod = @import("file_guard.zig");
/// Per-turn progress throttling and `SinkBridge` (`#100`).
pub const progress_mod = @import("progress.zig");
/// Named modes and per-model execution profiles (`#52`).
pub const modes_mod = @import("modes.zig");
/// Autonomous user-triggered `/loop` runner (`#28`).
pub const loop_mod = @import("loop.zig");
/// Pure-Zig 5-field cron expression parser (`#29`).
pub const cron_expr_mod = @import("cron_expr.zig");
/// Persistent programmable `cron/*` scheduler (`#29`).
pub const scheduler_mod = @import("scheduler.zig");
/// `loop/*` and `cron/*` Lisp `eval` host bindings (`#28` / `#29`).
pub const eval_autonomy_mod = @import("eval_autonomy.zig");
/// Pure step classifier, compact session timeline builder, and task-name helper (`#50`).
pub const step_kind = @import("step_kind.zig");
/// Vault-aware cross-session search across titles & content (`#51`).
pub const search = @import("search.zig");
const eval_host_mod = @import("eval_host.zig");
const eval_ctx_mod = @import("eval_ctx.zig");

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
    VisionVramExceeded,
} || store.Error || llm.Error;

/// Summary returned after `Engine.runTurn` completes.
pub const TurnOutcome = struct {
    head: []u8,
    steps: u32,
    prompt_tokens: u32,
    completion_tokens: u32,
    cached_tokens: u32,
    stop_reason: ?protocol.StopReason = null,
    thinking_budget_hit: bool = false,
    loop_metrics: ?protocol.LoopMetrics = null,
    max_steps_reached: bool = false,

    /// Releases the owned `head` node ID string.
    pub fn deinit(self: *TurnOutcome, gpa: Allocator) void {
        gpa.free(self.head);
    }
};

/// Result returned by an ephemeral exploration (`fork_distill`, `delegate_async`, or `agent/fork`).
pub const ExplorationResult = struct {
    summary: []u8,
    steps: u32,
    tool_calls_executed: u32 = 0,
    first_step_entropy: ?f32 = null,
    mean_entropy: ?f32 = null,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    /// Optional serialized JSONL history of the sub-agent's own turns for `extend` (`#64`).
    history_jsonl: ?[]u8 = null,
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

/// Stateful core engine orchestrating `store.Store`, `tools.Registry`, `TaskManager`, `McpPool`, and an `llm.Client`.
pub const Engine = struct {
    store: store.Store,
    tools_reg: tools.Registry,
    tasks: TaskManager,
    workspaces: workspace_pool_mod.WorkspacePool,
    mcp_pool: mcp_pool_mod.McpPool,
    perms: judge_mod.SessionPermPool,
    approvals: judge_mod.PendingApprovals,
    loops: loop_mod.LoopManager,
    crons: scheduler_mod.CronScheduler,
    ctx_tracker: eval_ctx_mod.SessionCtxTracker,
    tool_call_stats: tool_guard_mod.ToolCallStats,
    bash_spill_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Initializes the engine over a session store directory and optional global config dir.
    pub fn init(gpa: Allocator, io: std.Io, sessions_dir: []const u8, global_config_dir: ?[]const u8) store.Error!Engine {
        var st = try store.Store.init(gpa, io, sessions_dir);
        errdefer st.deinit();
        var ws = try workspace_pool_mod.WorkspacePool.init(gpa, io, sessions_dir);
        errdefer ws.deinit();
        var pm = try judge_mod.SessionPermPool.init(gpa, io, global_config_dir);
        errdefer pm.deinit();
        const cr = scheduler_mod.CronScheduler.init(gpa, io, sessions_dir) catch return error.OutOfMemory;
        return .{
            .store = st,
            .tools_reg = tools.Registry.init(io, global_config_dir),
            .tasks = TaskManager.init(gpa, io),
            .workspaces = ws,
            .mcp_pool = mcp_pool_mod.McpPool.init(gpa, io),
            .perms = pm,
            .approvals = judge_mod.PendingApprovals.init(gpa, io),
            .loops = loop_mod.LoopManager.init(gpa, io),
            .crons = cr,
            .ctx_tracker = eval_ctx_mod.SessionCtxTracker.init(gpa, io),
            .tool_call_stats = tool_guard_mod.ToolCallStats.init(gpa, io),
        };
    }

    /// Cancels/joins background tasks and releases store, MCP pool, approvals, permissions, and workspace resources.
    pub fn deinit(self: *Engine) void {
        self.tool_call_stats.deinit();
        self.ctx_tracker.deinit();
        self.crons.deinit();
        self.loops.deinit();
        self.approvals.deinit();
        self.tasks.deinit();
        self.mcp_pool.deinit();
        self.perms.deinit();
        self.workspaces.deinit();
        self.store.deinit();
    }

    /// Best-effort push of the unlocked vault L3 KV key to Neutrino (`POST /v1/cache/key`, `#160`).
    pub fn syncVaultKeyToNeutrino(self: *Engine, client: llm.Client) bool {
        var key_b64: [44]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_b64);
        var key_id: [store.vault.kv_key_id_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_id);
        if (!self.store.copyNeutrinoKvKey(&key_b64, &key_id)) return false;
        return client.pushKvKey(&key_b64, &key_id);
    }

    /// Best-effort lock & zeroize of the vault L3 KV key on Neutrino (`DELETE /v1/cache/key`, `#160`).
    pub fn clearVaultKeyOnNeutrino(self: *Engine, gpa: Allocator, client: llm.Client) bool {
        _ = self;
        return client.deleteKvKey(gpa, null);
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
    pub fn listToolsForCwd(self: *const Engine, gpa: Allocator, cwd: []const u8) Allocator.Error!tool_dispatch.OwnedToolSummaries {
        return tool_dispatch.listToolsForCwd(self, gpa, cwd);
    }

    /// Validates frontend `client_tools` definitions against reserved builtins and duplicates.
    pub fn validateClientTools(self: *const Engine, gpa: Allocator, cwd: []const u8, client_tools: []const protocol.ClientToolDef) Allocator.Error!?[]u8 {
        return tool_dispatch.validateClientTools(self, gpa, cwd, client_tools);
    }

    /// Runs one full user turn on `session_id` (unlimited steps when `req.max_steps` is `null` or `0`).
    pub fn runTurn(self: *Engine, gpa: Allocator, session_id: []const u8, req: protocol.TurnRequest, client: llm.Client, sink: ?EventSink, cancel_flag: *const std.atomic.Value(bool)) Error!TurnOutcome {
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
        var active_ns = try gpa.dupe(u8, owned_refs.refs.neutrino_ns);
        defer gpa.free(active_ns);

        const target_branch = req.branch orelse owned_refs.refs.active_branch;

        var cfg = try self.tools_reg.loadConfig(gpa, owned_refs.refs.cwd);
        defer cfg.deinit();

        var bridge = progress_mod.SinkBridge.init(sink, self.store.io, null);
        var mcp_bridge = try McpBridge.fromPoolWithContext(gpa, &self.mcp_pool, cfg.mcp_servers, owned_refs.refs.cwd, .{
            .session_id = session_id,
            .model = owned_refs.refs.model,
            .allow_reload = owned_refs.refs.next_seq == 2,
            .on_server_start = if (sink != null) .{
                .ctx = &bridge,
                .onStartingFn = progress_mod.SinkBridge.onMcpServerStarting,
            } else null,
        });
        defer mcp_bridge.deinit(gpa);
        const vfs_init = try self.workspaces.getOrCreate(session_id);
        try vfs_init.setScriptDirs(owned_refs.refs.cwd, self.tools_reg.global_config_dir);

        // Resolve session's active mode & per-model profile BEFORE syncing permissions (`#52`, `#57.2`).
        // If a saved mode no longer exists (e.g. removed `sculpt`, `#99`), degrade safely to `chat`
        // (`tool_mode = "none"`, zero tools — never granting more tools than `chat`).
        var owned_mode: ?modes_mod.OwnedMode = null;
        defer if (owned_mode) |*om| om.deinit();
        var effective_mode_spec: ?protocol.modes.ModeSpec = null;
        if (owned_refs.refs.mode) |mid| {
            if (modes_mod.getMode(gpa, self.store.io, self.tools_reg.global_config_dir, mid)) |om| {
                owned_mode = om;
                effective_mode_spec = owned_mode.?.mode;
            } else |_| {
                effective_mode_spec = modes_mod.findBuiltinMode("chat");
            }
        }
        var owned_profile: ?modes_mod.OwnedProfile = if (owned_refs.refs.profile) |pid|
            modes_mod.getProfile(gpa, self.store.io, self.tools_reg.global_config_dir, owned_refs.refs.model, pid) catch null
        else
            null;
        defer if (owned_profile) |*op| op.deinit();
        const eff = modes_mod.resolveTurnParams(
            req,
            if (owned_profile) |op| op.profile else null,
            effective_mode_spec,
        );
        try self.perms.setProfileGuard(session_id, owned_refs.refs.cwd, eff.guard);
        try judge_mod.syncVoidPermissions(self, gpa, session_id, owned_refs.refs.cwd);
        try judge_mod.syncVoidStatus(self, gpa, session_id, owned_refs.refs, target_branch);
        const turn_num = self.workspaces.bumpTurn(session_id);
        const is_priv = protocol.isPrivateSessionId(session_id);
        var resolved_tools = try tool_dispatch.resolveTurnTools(self, gpa, &cfg, &mcp_bridge, owned_refs.refs, req, eff, is_priv);
        defer resolved_tools.deinit(gpa);
        const schemas = resolved_tools.schemas;
        const eff_tool_mode = resolved_tools.tool_mode;
        const eff_allowed_tools = resolved_tools.allowed_tools;
        const llm_allowed_tools = resolved_tools.llm_allowed_tools;

        // Append-only MCP essential instructions injection on the first user turn
        // of a fresh session (keeps position-0 system prompt `n1` immutable for 100% KV hit).
        if (owned_refs.refs.next_seq == 2) {
            if (owned_refs.refs.first_turn_tools == null) {
                self.store.patchMetadata(session_id, .{
                    .first_turn_tools = .{ .set = resolved_tools.schemas.len > 0 },
                }) catch |err| {
                    log.debug("recording first_turn_tools skipped: {t}", .{err});
                };
            }
            if (mcp_bridge.instructions.items.len > 0) {
                const inst_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                    .id = "",
                    .kind = .system,
                    .content = mcp_bridge.instructions.items,
                    .mcp_resources = if (mcp_bridge.initial_resources.len > 0) mcp_bridge.initial_resources else null,
                });
                gpa.free(inst_id);
            }
        } else {
            // Append one-line notice right before this user message if any subscribed
            // MCP server's essential resources changed since the thread's last snapshot (`#110`).
            try mcp_notice_mod.emitOpenThreadNotices(
                self,
                gpa,
                session_id,
                target_branch,
                &mcp_bridge,
                eff_tool_mode,
                eff_allowed_tools,
                is_priv,
                sink,
            );
        }

        // Emit any runtime permission guard toggle (`disabled` on <-> off) as a genuine
        // mid-conversation `.system` node right before this user turn (zero `n1` mutation ->
        // 100% KV prefix hit, authentic `[SYSTEM_PROMPT]` tokens on Tekken/ChatML/Llama3).
        if (try self.perms.consumeGuardTransitionNoticeAlloc(gpa, session_id, owned_refs.refs.cwd)) |notice| {
            defer gpa.free(notice);
            const sys_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                .id = "",
                .kind = .system,
                .content = notice,
            });
            gpa.free(sys_id);
        }

        const is_task_wakeup = if (req.source) |src| std.mem.eql(u8, src, "task") else false;
        const is_progress_wakeup = if (req.source) |src| std.mem.eql(u8, src, "task_progress") else false;
        const block_redelegate = is_task_wakeup or is_progress_wakeup;
        var owned_wakeup_content: ?[]u8 = null;
        defer if (owned_wakeup_content) |wc| gpa.free(wc);
        const turn_content: []const u8 = if (is_task_wakeup and !std.mem.startsWith(u8, req.content, "[async task ")) blk: {
            const formatted = try protocol.formatAsyncTaskReport(gpa, req.task_id orelse "task", null, req.content);
            owned_wakeup_content = formatted;
            break :blk formatted;
        } else req.content;

        var turn_meta = try tool_dispatch.resolveTurnMeta(self, gpa, session_id, req);
        defer turn_meta.deinit(gpa);

        var last_head = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
            .id = "",
            .kind = .user,
            .content = turn_content,
            .note = turn_meta.note,
            .dictated = turn_meta.dictated,
            .source = if (is_task_wakeup) "task" else null,
            .task_id = if (is_task_wakeup) req.task_id else null,
            .images = req.images,
        });
        errdefer gpa.free(last_head);

        if (eff.vram_mib) |vm| {
            _ = client.setVramFreeMib(gpa, vm, false);
        }

        const max_steps: ?u32 = if (req.max_steps) |m| (if (m > 0) m else null) else null;
        var steps: u32 = 0;
        var last_prompt_toks: u32 = 0;
        var total_completion_toks: u32 = 0;
        var last_cached_toks: u32 = 0;
        var stop_tracker: thinking_mod.TurnStopTracker = .{};
        var auto_compacted_this_turn = false;
        var unreadable_tracker = try tool_guard_mod.UnreadableTurnTracker.init(gpa, last_head);
        defer unreadable_tracker.deinit(gpa);

        var session_max_ctx: u64 = self.ctx_tracker.snapshot(session_id).max_ctx;
        if (session_max_ctx == 0) {
            if (client.fetchCapabilities(gpa)) |raw_caps| {
                defer gpa.free(raw_caps);
                session_max_ctx = llm.parseCapabilities(gpa, raw_caps).max_ctx;
            }
        }

        const delta_sink: ?llm.DeltaSink = .{
            .ctx = &bridge,
            .onReasoningFn = progress_mod.SinkBridge.onReasoning,
            .onContentFn = progress_mod.SinkBridge.onContent,
            .onProgressFn = progress_mod.SinkBridge.onProgress,
        };

        var auto_thinking = thinking_mod.resolveForTurn(eff.reasoning_effort, turn_content);
        const is_auto_thinking = if (eff.reasoning_effort) |re| std.mem.eql(u8, re, "auto") else false;

        // Discard any stale unconsumed steer from a prior finished turn, and guarantee cleanup on exit
        // so an unapplied steer (e.g. 1-step turn with no tool calls) can never duplicate into the next turn.
        self.clearMainSteerInbox(gpa, session_id);
        defer self.clearMainSteerInbox(gpa, session_id);

        while (if (max_steps) |limit| steps < limit else true) : (steps += 1) {
            if (cancel_flag.load(.acquire)) return error.Cancelled;

            // Drain any live user steering sent via `POST /sessions/:id/steer` between tool steps
            // in append-only order (zero KV cache invalidation).
            if (steps > 0) {
                if (self.workspaces.getExisting(session_id)) |vfs| {
                    var steered = try vfs.drainAgentInboxWithNote(gpa, "main");
                    defer steered.deinit(gpa);
                    if (steered.text.len > 0) {
                        const steer_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                            .id = "",
                            .kind = .user,
                            .content = steered.text,
                            .note = steered.note,
                            .dictated = steered.dictated,
                        });
                        gpa.free(last_head);
                        last_head = steer_node_id;
                        if (unreadable_tracker.consecutive_unreadable == 0) try unreadable_tracker.markGood(gpa, last_head);
                        if (sink) |s| {
                            s.emit(.{ .type = .steer_applied, .text = steered.text });
                        }
                    }
                }
            }

            bridge.beginStep(steps + 1);
            const ctx_t0_ns = std.Io.Clock.awake.now(self.store.io).nanoseconds;
            var branch = try self.store.linearizeBranch(session_id, target_branch);
            defer branch.deinit();

            var resolved = try self.resolveNodesForLlm(gpa, session_id, branch.nodes, client);
            defer resolved.deinit();
            const ctx_ms: i64 = @intCast(@max(@as(i96, 0), @divTrunc(std.Io.Clock.awake.now(self.store.io).nanoseconds - ctx_t0_ns, std.time.ns_per_ms)));
            if (ctx_ms > progress_mod.context_wait_threshold_ms) {
                bridge.emitStage("context", null, @intCast(ctx_ms));
            }

            const is_unreadable_retry = unreadable_tracker.takeRetryFlag();
            const req_nodes = unreadable_tracker.sliceNodesForRequest(resolved.nodes, is_unreadable_retry);
            const step_effort: ?[]const u8 = if (auto_thinking.effort.len > 0) auto_thinking.effort else null;
            var kv_id_buf: [store.vault.kv_key_id_len]u8 = undefined;
            const kv_key_id = if (is_priv) null else self.store.sessionKvKeyId(session_id, &kv_id_buf);
            const asst_started_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.store.io).nanoseconds, std.time.ns_per_ms));
            const asst_t0_ns = std.Io.Clock.awake.now(self.store.io).nanoseconds;
            var completion = client.completeStream(gpa, .{
                .model = owned_refs.refs.model,
                .nodes = req_nodes,
                .tools = schemas,
                .tool_mode = eff_tool_mode,
                .allowed_tools = llm_allowed_tools,
                .reasoning_effort = step_effort,
                .thinking_budget_tokens = auto_thinking.budget_tokens,
                .include_entropy = auto_thinking.include_entropy and steps == 0,
                .temperature = eff.temperature,
                .top_p = eff.top_p,
                .top_k = eff.top_k,
                .min_p = eff.min_p,
                .max_tokens = eff.max_tokens orelse llm.default_max_tokens,
                .max_context_images = req.max_context_images,
                .cache_namespace = active_ns,
                .no_disk_cache = is_priv,
                .kv_key_id = kv_key_id,
            }, delta_sink, cancel_flag) catch |err| return progress_mod.handleTurnLlmError(&self.store, gpa, session_id, target_branch, owned_refs.refs.model, resolved.nodes, asst_started_ms, asst_t0_ns, err);
            defer completion.deinit(gpa);
            if (completion.kv_key_missing) {
                _ = self.syncVaultKeyToNeutrino(client);
            }
            stop_tracker.record(&completion);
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
            self.ctx_tracker.recordUsage(session_id, last_prompt_toks, if (session_max_ctx > 0) session_max_ctx else null);

            if (sink) |s| {
                s.emit(.{
                    .type = .usage,
                    .steps = steps + 1,
                    .prompt_tokens = completion.prompt_tokens,
                    .completion_tokens = completion.completion_tokens,
                    .cached_tokens = completion.cached_tokens,
                    .thinking_budget_hit = if (completion.thinking_budget_hit) true else null,
                });
            }

            var guard_batch = try tool_guard_mod.processToolCalls(self, gpa, session_id, owned_refs.refs.model, schemas, eff_tool_mode, eff_allowed_tools, is_priv, completion.tool_calls);
            defer guard_batch.deinit(gpa);

            const proto_calls = try llm.sse.asProtocolCalls(gpa, completion.tool_calls);
            defer gpa.free(proto_calls);

            const asst_dur_ms: u64 = blk: {
                const elapsed_ns = std.Io.Clock.awake.now(self.store.io).nanoseconds - asst_t0_ns;
                break :blk if (elapsed_ns > 0) @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms)) else 0;
            };
            const asst_thinking_ms: ?u64 = if (completion.reasoning.len > 0) bridge.thinkingMs() else null;
            const asst_step: protocol.StepKind = if (proto_calls.len == 0)
                .answer
            else if (completion.reasoning.len > 0)
                .think
            else
                .other;
            const asst_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                .id = "",
                .kind = .assistant,
                .content = if (completion.content.len > 0) completion.content else null,
                .reasoning = if (completion.reasoning.len > 0) completion.reasoning else null,
                .tool_calls = proto_calls,
                .stop_reason = completion.stop_reason,
                .thinking_budget_hit = if (completion.thinking_budget_hit) true else null,
                .loop_metrics = completion.loop_metrics,
                .started_ms = asst_started_ms,
                .duration_ms = asst_dur_ms,
                .thinking_ms = asst_thinking_ms,
                .step = asst_step,
            });
            gpa.free(last_head);
            last_head = asst_id;

            if (completion.tool_calls.len == 0) {
                if (stop_tracker.shouldRecoverTruncatedToolCall(completion.content, steps, max_steps)) {
                    const nudge_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                        .id = "",
                        .kind = .system,
                        .content = thinking_mod.truncation_recovery_prompt,
                    });
                    gpa.free(nudge_id);
                    continue;
                }
                stop_tracker.broke_cleanly = true;
                steps += 1;
                break;
            }

            const ct_batch_started_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.store.io).nanoseconds, std.time.ns_per_ms));
            const ct_batch_t0_ns = std.Io.Clock.awake.now(self.store.io).nanoseconds;
            try tool_guard_mod.preRegisterClientTools(completion.tool_calls, &guard_batch, owned_refs.refs.client_tools, eff_tool_mode, eff_allowed_tools, is_priv, client_bridge, sink);

            const branch_imgs = eval_ctx_mod.countBranchStats(branch.nodes).images;
            var pending_compact: ?eval_ctx_mod.PendingCompact = null;
            defer if (pending_compact) |*pc| pc.deinit(gpa);
            var batch_added_imgs: usize = 0;
            var cancelled_mid_batch = false;
            var delegate_ok_count: usize = 0;
            for (completion.tool_calls, 0..) |tc, tc_idx| {
                if (guard_batch.refused_errors[tc_idx]) |refused_msg| {
                    const tool_node_id = try tool_guard_mod.appendToolErrorNode(&self.store, session_id, target_branch, tc.id, tc.name, refused_msg, 2, sink);
                    gpa.free(last_head);
                    last_head = tool_node_id;
                    continue;
                }
                if ((is_priv and tool_dispatch.isPrivateBlockedTool(tc.name)) or !isToolAllowed(eff_tool_mode, eff_allowed_tools, tc.name)) {
                    const denied_msg = try gpa.print("error: tool '{s}' is not allowed in this turn", .{tc.name});
                    defer gpa.free(denied_msg);
                    log.warn("blocked disallowed tool call '{s}' (session={s}, tool_mode={s})", .{ tc.name, session_id, eff_tool_mode orelse "auto" });
                    const tool_node_id = try tool_guard_mod.appendToolErrorNode(&self.store, session_id, target_branch, tc.id, tc.name, denied_msg, 126, sink);
                    gpa.free(last_head);
                    last_head = tool_node_id;
                    continue;
                }

                if (tool_dispatch.findClientTool(owned_refs.refs.client_tools, tc.name)) |ct_def| {
                    const ct_step = step_kind.classifyTool(tc.name, tc.arguments, ct_def.step);
                    var ctr = if (client_bridge) |cb|
                        try cb.awaitFn(cb.ctx, gpa, tc.id, ct_def.timeout_ms, cancel_flag)
                    else
                        ClientToolOutput{
                            .output = try gpa.dupe(u8, "error: client tool unavailable (no frontend bridge attached)"),
                            .exit_code = 1,
                        };
                    defer ctr.deinit(gpa);

                    const ct_elapsed_ms: u64 = @intCast(@max(@as(i96, 0), @divTrunc(std.Io.Clock.awake.now(self.store.io).nanoseconds - ct_batch_t0_ns, std.time.ns_per_ms)));
                    const imgs_const: []const []const u8 = @ptrCast(ctr.images);
                    const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                        .id = "",
                        .kind = .tool,
                        .call_id = tc.id,
                        .tool_name = tc.name,
                        .content = ctr.output,
                        .images = imgs_const,
                        .exit_code = ctr.exit_code,
                        .started_ms = ct_batch_started_ms,
                        .duration_ms = ct_elapsed_ms,
                        .step = ct_step,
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
                            .step = .{ .kind = ct_step },
                            .elapsed_ms = ct_elapsed_ms,
                        });
                    }
                    if (cancel_flag.load(.acquire)) cancelled_mid_batch = true;
                    continue;
                }

                if (cancel_flag.load(.acquire)) {
                    const tool_node_id = try tool_guard_mod.appendToolErrorNode(&self.store, session_id, target_branch, tc.id, tc.name, "error: tool call cancelled", 130, null);
                    gpa.free(last_head);
                    last_head = tool_node_id;
                    cancelled_mid_batch = true;
                    continue;
                }
                const custom_step: ?[]const u8 = if (cfg.findTool(tc.name)) |ct| ct.step else null;
                const tool_step = step_kind.classifyTool(tc.name, tc.arguments, custom_step);
                const tool_started_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.store.io).nanoseconds, std.time.ns_per_ms));
                const tool_t0_ns = std.Io.Clock.awake.now(self.store.io).nanoseconds;
                if (sink) |s| {
                    s.emit(.{
                        .type = .tool_start,
                        .call_id = tc.id,
                        .name = tc.name,
                        .arguments = tc.arguments,
                        .step = .{ .kind = tool_step },
                    });
                }

                var tr = if (std.mem.eql(u8, tc.name, "fork_distill"))
                    try compact_mod.execInlineForkDistill(self, gpa, session_id, owned_refs.refs, tc.arguments, step_effort, client, cancel_flag, delta_sink)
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
                else if (std.mem.eql(u8, tc.name, "eval")) blk: {
                    const vfs = try self.workspaces.getOrCreate(session_id);
                    break :blk try eval_bridge_mod.execEval(.{
                        .engine = self,
                        .gpa = gpa,
                        .cfg = &cfg,
                        .mcp_bridge = &mcp_bridge,
                        .vfs = vfs,
                        .session_id = session_id,
                        .session_cwd = owned_refs.refs.cwd,
                        .turn_num = turn_num,
                        .tool_mode = eff_tool_mode,
                        .allowed_tools = eff_allowed_tools,
                        .user_goal = req.content,
                        .sink = sink,
                        .client = client,
                        .cancel_flag = cancel_flag,
                        .pending_compact = &pending_compact,
                        .approval_policy = judge_mod.ApprovalPolicy.fromRequest(req.approvals, req.approval_timeout_ms),
                    }, tc.arguments);
                } else if (mcp_bridge.hasTool(tc.name))
                    try mcp_bridge.call(gpa, tc.name, tc.arguments)
                else if (std.mem.eql(u8, tc.name, "bash") and cfg.findTool("bash") == null) blk: {
                    if (try self.tools_reg.checkPreToolHooks(gpa, &cfg, session_id, owned_refs.refs.cwd, tc.name, tc.arguments)) |reason| {
                        break :blk tools.ToolResult{ .output = reason, .exit_code = 2 };
                    }
                    var btr = try judge_mod.executeSandboxedBash(self, gpa, session_id, owned_refs.refs.cwd, req.content, tc.arguments, client, sink, cancel_flag, judge_mod.ApprovalPolicy.fromRequest(req.approvals, req.approval_timeout_ms));
                    if (btr.exit_code == 0) {
                        if (self.workspaces.getExisting(session_id)) |vfs| vfs.notifyPostBash();
                    }
                    if (btr.output.len > eval_host_mod.sh_spill_threshold) {
                        const vfs = try self.workspaces.getOrCreate(session_id);
                        const seq = self.bash_spill_seq.fetchAdd(1, .monotonic) + 1;
                        if (try eval_host_mod.spillBashOutputIfNeeded(gpa, vfs, btr.output, seq)) |compact| {
                            gpa.free(btr.output);
                            btr.output = compact;
                        }
                    }
                    break :blk btr;
                } else if ((std.mem.eql(u8, tc.name, "read") or std.mem.eql(u8, tc.name, "edit")) and cfg.findTool(tc.name) == null) blk: {
                    if (try file_guard_mod.checkHostFileAccess(self, gpa, session_id, owned_refs.refs.cwd, req.content, tc.name, tc.arguments, client, sink, cancel_flag, judge_mod.ApprovalPolicy.fromRequest(req.approvals, req.approval_timeout_ms))) |denied| {
                        break :blk denied;
                    }
                    break :blk try self.executeToolGuarded(gpa, &cfg, session_id, owned_refs.refs.cwd, tc.name, tc.arguments, client);
                } else try self.executeToolGuarded(gpa, &cfg, session_id, owned_refs.refs.cwd, tc.name, tc.arguments, client);
                defer tr.deinit(gpa);
                if (std.mem.eql(u8, tc.name, "delegate_async") and tr.exit_code == 0) {
                    delegate_ok_count += 1;
                }

                const tr_imgs: []const []const u8 = @ptrCast(tr.images);
                batch_added_imgs += tr.images.len;
                // Append-only compaction threshold nudge on the last tool output of the batch (0 KV invalidation, `#36`).
                if (tc_idx + 1 == completion.tool_calls.len and pending_compact == null) {
                    if (self.ctx_tracker.checkAndAdvanceNudge(session_id, last_prompt_toks, session_max_ctx, branch_imgs + batch_added_imgs)) |tier| {
                        const footer = try eval_ctx_mod.formatNudgeFooterAlloc(gpa, tier, last_prompt_toks, session_max_ctx, branch_imgs + batch_added_imgs);
                        defer gpa.free(footer);
                        const merged = try gpa.print("{s}{s}", .{ tr.output, footer });
                        gpa.free(tr.output);
                        tr.output = merged;
                    }
                }
                const tool_dur_ms: u64 = blk: {
                    const elapsed_ns = std.Io.Clock.awake.now(self.store.io).nanoseconds - tool_t0_ns;
                    break :blk if (elapsed_ns > 0) @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms)) else 0;
                };
                const tool_node_id = try self.store.appendNodeOnBranch(session_id, target_branch, null, .{
                    .id = "",
                    .kind = .tool,
                    .call_id = tc.id,
                    .tool_name = tc.name,
                    .content = tr.output,
                    .images = tr_imgs,
                    .exit_code = tr.exit_code,
                    .started_ms = tool_started_ms,
                    .duration_ms = tool_dur_ms,
                    .step = tool_step,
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
                        .step = .{ .kind = tool_step },
                        .elapsed_ms = tool_dur_ms,
                    });
                }
            }
            if (cancelled_mid_batch) return error.Cancelled;

            // Commit model-driven `(ctx/compact {...})` or 92% safety-net fallback atomically after tool batch (`#36`).
            if (pending_compact) |*pc| {
                bridge.emitStage("compact", null, 0);
                var cmp = try compact_mod.commitModelCompact(self, gpa, session_id, pc, client);
                defer cmp.deinit(gpa);
                gpa.free(last_head);
                last_head = try gpa.dupe(u8, cmp.head);
                gpa.free(active_ns);
                active_ns = try gpa.dupe(u8, cmp.new_namespace);
                last_prompt_toks = 0;
                pc.deinit(gpa);
                pending_compact = null;
            } else if (!auto_compacted_this_turn and branch.nodes.len > 4 and session_max_ctx > 0 and (@as(u64, last_prompt_toks) * 100) / session_max_ctx >= eval_ctx_mod.auto_fallback_pct) {
                bridge.emitStage("compact", null, 0);
                if (compact_mod.runCompact(self, gpa, session_id, .{}, client, cancel_flag)) |*cmp_val| {
                    var cmp = cmp_val.*;
                    defer cmp.deinit(gpa);
                    gpa.free(last_head);
                    last_head = try gpa.dupe(u8, cmp.head);
                    gpa.free(active_ns);
                    active_ns = try gpa.dupe(u8, cmp.new_namespace);
                    last_prompt_toks = 0;
                    auto_compacted_this_turn = true;
                } else |err| {
                    log.warn("92% safety-net auto-compact skipped: {t}", .{err});
                }
            }
            switch (try unreadable_tracker.recordStepOutcome(gpa, guard_batch.allUnreadable(completion.tool_calls.len), is_unreadable_retry, last_head)) {
                .continue_normal => {},
                .retry_from_good => log.warn("3 consecutive unreadable tool-call answers (model={s}, session={s}); retrying once from {s}", .{ owned_refs.refs.model, session_id, unreadable_tracker.good_prefix_node_id }),
                .stop_unreadable => {
                    log.warn("stopping turn after retry from last good state still emitted unreadable tool calls (model={s}, session={s})", .{ owned_refs.refs.model, session_id });
                    const stop_id = try tool_guard_mod.appendUnreadableStopNode(&self.store, session_id, target_branch, sink);
                    gpa.free(last_head);
                    last_head = stop_id;
                    stop_tracker.stop_reason = .unreadable_tool_calls;
                    stop_tracker.broke_cleanly = true;
                    steps += 1;
                    break;
                },
            }
            // Avoid a redundant second acknowledgement turn ONLY when EVERY call in the
            // batch was a `delegate_async` that succeeded and the assistant already spoke (`#59`).
            const only_delegate_ok = completion.tool_calls.len > 0 and delegate_ok_count == completion.tool_calls.len;
            if (only_delegate_ok and std.mem.trim(u8, completion.content, " \t\r\n").len > 0) {
                stop_tracker.broke_cleanly = true;
                steps += 1;
                break;
            }
        }
        if (!stop_tracker.broke_cleanly) {
            if (max_steps) |limit| {
                if (steps >= limit) stop_tracker.max_steps_reached = true;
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
                .stop_reason = stop_tracker.stop_reason,
                .thinking_budget_hit = if (stop_tracker.thinking_budget_hit) true else null,
                .loop_metrics = stop_tracker.loop_metrics,
                .max_steps_reached = if (stop_tracker.max_steps_reached) true else null,
            });
        }
        self.crons.onSessionTurnCompleted(session_id);

        return .{
            .head = last_head,
            .steps = steps,
            .prompt_tokens = last_prompt_toks,
            .completion_tokens = total_completion_toks,
            .cached_tokens = last_cached_toks,
            .stop_reason = stop_tracker.stop_reason,
            .thinking_budget_hit = stop_tracker.thinking_budget_hit,
            .loop_metrics = stop_tracker.loop_metrics,
            .max_steps_reached = stop_tracker.max_steps_reached,
        };
    }

    /// Resolves any `media:<file>` sidecar refs on `nodes` for LLM transmission (`#31`).
    pub fn resolveNodesForLlm(self: *Engine, gpa: Allocator, session_id: []const u8, nodes: []const protocol.SessionNode, client: llm.Client) store.Error!store.media.ResolvedNodes {
        return tool_dispatch.resolveNodesForLlm(self, gpa, session_id, nodes, client);
    }

    fn clearMainSteerInbox(self: *Engine, gpa: Allocator, session_id: []const u8) void {
        if (self.workspaces.getExisting(session_id)) |vfs| {
            const dropped = vfs.drainAgentInbox(gpa, "main") catch return;
            gpa.free(dropped);
        }
    }

    /// **Read-Distill-Drop (`tau distill`)**: explores `req.task` on a disposable in-memory branch.
    pub fn runDistill(self: *Engine, gpa: Allocator, session_id: []const u8, req: protocol.DistillRequest, client: llm.Client, cancel_flag: *const std.atomic.Value(bool)) Error!DistillOutcome {
        return compact_mod.runDistill(self, gpa, session_id, req, client, cancel_flag);
    }

    /// **Surgical Compaction (`tau compact`)**: summarizes state, evicts old KV namespace, and appends `.compact`.
    pub fn runCompact(self: *Engine, gpa: Allocator, session_id: []const u8, req: protocol.CompactRequest, client: llm.Client, cancel_flag: *const std.atomic.Value(bool)) Error!CompactOutcome {
        return compact_mod.runCompact(self, gpa, session_id, req, client, cancel_flag);
    }

    /// Executes a host or custom `.zon` tool guarded by hooks and GPU VRAM handoff.
    pub fn executeToolGuarded(self: *Engine, gpa: Allocator, cfg: *const tools.config.LoadedConfig, session_id: []const u8, session_cwd: []const u8, name: []const u8, arguments_json: []const u8, client: llm.Client) Allocator.Error!tools.ToolResult {
        return tool_dispatch.executeToolGuarded(self, gpa, cfg, session_id, session_cwd, name, arguments_json, client);
    }

    /// Runs an isolated `cache_policy = "ephemeral"` exploration for `TaskManager` with full options.
    pub fn runBackgroundExplorationOpts(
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
        opts: explore.ExploreOptions,
    ) Error!ExplorationResult {
        return explore.runEphemeralExplorationOpts(self, gpa, session_id, refs, goal, &.{}, allowed_tools, reasoning_effort, max_steps, client, cancel_flag, hooks, null, opts);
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
        return self.runBackgroundExplorationOpts(gpa, session_id, refs, goal, allowed_tools, reasoning_effort, max_steps, client, cancel_flag, hooks, .{});
    }

    /// Assembles combined OpenAI tool schemas (builtins, `.zon` custom tools, MCP, and `client_tools`).
    pub fn buildToolSchemas(
        self: *const Engine,
        gpa: Allocator,
        cfg: *const tools.config.LoadedConfig,
        bridge: *const McpBridge,
        client_tools: []const protocol.ClientToolDef,
    ) Allocator.Error![]llm.ToolSchema {
        return tool_dispatch.buildToolSchemas(self, gpa, cfg, bridge, client_tools);
    }
};

/// Returns true iff `name` is permitted to execute under the turn's `tool_mode`
/// and `allowed_tools` policy (defense-in-depth independent of server-side logit masking).
pub const isToolAllowed = tool_dispatch.isToolAllowed;

/// Recommended default sampling temperature (`1.0` for thinking turns, `0.7` for non-thinking turns).
pub const defaultTemperatureForEffort = thinking_mod.defaultTemperatureForEffort;

test {
    _ = progress_mod;
    _ = tool_guard_mod;
    _ = mcp_bridge_mod;
    _ = mcp_pool_mod;
    _ = mcp_notice_mod;
    _ = @import("mcp_coerce.zig");
    _ = judge_mod;
    _ = tasks_mod;
    _ = explore;
    _ = thinking_mod;
    _ = cron_expr_mod;
    _ = modes_mod;
    _ = @import("eval_host.zig");
    _ = @import("eval_ctx.zig");
    _ = @import("tests_turn.zig");
    _ = @import("tests_tools.zig");
    _ = @import("tests_explore.zig");
    _ = @import("tests_eval.zig");
    _ = @import("tests_eval_agents.zig");
    _ = @import("tests_permissions.zig");
    _ = @import("tests_autonomy.zig");
    _ = @import("tests_mcp.zig");
    _ = @import("tests_modes_109.zig");
    _ = @import("tests_mcp_110.zig");
    _ = @import("tests_tool_guard_129.zig");
    _ = step_kind;
    _ = search;
}
