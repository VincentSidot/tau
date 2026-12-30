//! Ephemeral Read-Distill-Drop & background `delegate_async` exploration loop
//! (`cache_policy = "ephemeral"`), split from `src/core/root.zig`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");

const log = std.log.scoped(.core);
const Allocator = std.mem.Allocator;

/// Optional live progress and parent-inbox bridge attached when `runEphemeralExploration`
/// executes inside a background `TaskManager` worker.
pub const ProgressHooks = struct {
    ctx: *anyopaque,
    onActivityFn: *const fn (ctx: *anyopaque, step: u32, tool_calls: u32, activity: []const u8, push_recent: bool) void,
    onReportFn: *const fn (ctx: *anyopaque, message: []const u8, notify_parent: bool) void,
    drainInboxFn: *const fn (ctx: *anyopaque, gpa: Allocator) Allocator.Error![][]u8,
    /// Optional live phase + bounded trace callback (reasoning, generation, and tool call streams).
    onTraceFn: ?*const fn (ctx: *anyopaque, phase: protocol.TaskPhase, text: []const u8, reset: bool) void = null,
    /// Optional live inference progress callback tagged with step (`#100`).
    onLiveProgressFn: ?*const fn (ctx: *anyopaque, progress: protocol.LiveProgress) void = null,
    /// When `false` (inline `fork_distill`), streams live telemetry & steering without exposing `report_progress`.
    enable_report_progress: bool = true,
};

/// Returns the branch-constant `reasoning_effort` for every step of a multi-step
/// sub-agent exploration so models that encode `reasoning_effort` at position 0
/// (e.g. `nemochonk*` / Mistral 5) never suffer silent KV prefix invalidation
/// mid-branch.
pub fn stepReasoningEffort(
    base_effort: ?[]const u8,
    step: u32,
    last_had_error: bool,
    has_parent_msg: bool,
    is_synthesis: bool,
    escalated: bool,
) ?[]const u8 {
    _ = step;
    _ = last_had_error;
    _ = has_parent_msg;
    _ = is_synthesis;
    _ = escalated;
    return base_effort;
}

/// Optional neutrino-native execution overrides for multi-agent explorations (`#23`).
pub const ExploreOptions = struct {
    /// When `true` (`agent/fork`), inherits the linearized parent conversation prefix.
    /// When `false` (`agent/spawn`), starts cleanly with system prompt + task only.
    inherit_history: bool = true,
    /// Optional explicit `cache_namespace` override (e.g. `"grp:<gid>"`).
    cache_namespace: ?[]const u8 = null,
    /// Optional client request id forwarded as `X-Request-Id` for targeted cancel.
    request_id: ?[]const u8 = null,
    /// Optional explicit token cap inside `<think>` (`thinking_budget_tokens`).
    thinking_budget_tokens: ?u32 = null,
    /// Optional LaTER latent exploration steps (`neutrino#99`).
    latent_steps: ?u32 = null,
    /// Optional step-0 entropy telemetry request (`neutrino#110`).
    include_entropy: bool = false,
    /// Optional OpenAI `response_format` JSON schema constraint (`neutrino#143`).
    response_format_json: ?[]const u8 = null,
    /// Optional tool mode override (e.g. `"none"` for pure structured `agent/pmap` workers).
    tool_mode: ?[]const u8 = null,
    /// When `true`, returns serialized JSONL of the sub-agent's own turns in `history_jsonl` (`#64`).
    capture_history: bool = false,
    /// Optional prior JSONL history from an earlier run of this task for `POST /tasks/:id/extend` (`#64`).
    resume_history_jsonl: ?[]const u8 = null,
};

/// Runs a disposable `cache_policy = "ephemeral"` sub-exploration (used by both
/// inline `fork_distill` and background `TaskManager` workers) and returns the
/// distilled summary plus step/tool telemetry without polluting the parent branch.
pub fn runEphemeralExploration(
    engine: *core.Engine,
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
    hooks: ?ProgressHooks,
    progress_sink: ?llm.DeltaSink,
) core.Error!core.ExplorationResult {
    return runEphemeralExplorationOpts(
        engine,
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
        progress_sink,
        .{},
    );
}

/// Extended variant of `runEphemeralExploration` accepting `ExploreOptions` (`#23`).
pub fn runEphemeralExplorationOpts(
    engine: *core.Engine,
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
    hooks: ?ProgressHooks,
    progress_sink: ?llm.DeltaSink,
    opts: ExploreOptions,
) core.Error!core.ExplorationResult {
    var base = try engine.store.linearizeHead(session_id);
    defer base.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var scratch_nodes: std.ArrayList(protocol.SessionNode) = .empty;
    errdefer scratch_nodes.deinit(a);
    const want_report_progress = if (hooks) |h| h.enable_report_progress else false;
    var resumed_history = false;
    if (opts.resume_history_jsonl) |jsonl| {
        if (jsonl.len > 0) {
            try parseSavedHistoryNodes(a, jsonl, &scratch_nodes);
            if (scratch_nodes.items.len > 0) {
                resumed_history = true;
                try scratch_nodes.append(a, .{
                    .id = "distill-extend",
                    .kind = .user,
                    .content = try a.print("[extended +{d} steps — continue from your prior investigation above]", .{max_steps}),
                });
            }
        }
    }
    if (!resumed_history) {
        if (opts.inherit_history) {
            try scratch_nodes.appendSlice(a, base.nodes);
            // Drop any trailing unresolved `assistant(tool_calls)` (e.g. when `delegate_async`
            // or `fork_distill` runs before the parent appends its `.tool` result) so the
            // chat template never sees an orphan tool_call followed by `.user`.
            sanitizeTrailingOrphanToolCalls(&scratch_nodes);
        } else {
            // Clean spawn: keep position-0 system prompt (`n1`) only for KV stability.
            for (base.nodes) |node| {
                if (node.kind == .system) {
                    try scratch_nodes.append(a, node);
                    break;
                }
            }
        }

        const progress_rule: []const u8 = if (want_report_progress)
            "\n- You also have `report_progress(message, notify_parent?, escalate_thinking?)`: ONLY use it for a brief 1-sentence mid-flight status update while you still have more work to do, or to answer a `[MESSAGE FROM PARENT AGENT]` right away (`notify_parent=true`). NEVER call `report_progress` when you are already ready to give your final summary — just return your final answer directly."
        else
            "";

        const distill_prompt = try a.print(
            \\[DISPOSABLE BRANCH — FACTUAL BACKGROUND INVESTIGATOR]
            \\Task: {s}
            \\Rules:
            \\- Ignore any parent spoken-brevity or voice-style instructions while investigating; you are a factual background researcher.
            \\- NEVER cite, invent, or guess file paths, symbol names, config keys, or numeric constants from memory.
            \\- You MUST inspect the workspace with your available tools (`bash`, `read`, etc.) first to verify every path, symbol, and value before reporting it.
            \\- If a requested file or symbol does not exist, state explicitly what you checked and observed.{s}
            \\- Once verified, reply with a concise, exact, evidence-backed summary for the parent session.
        ,
            .{ task, progress_rule },
        );
        try scratch_nodes.append(a, .{
            .id = "distill-0",
            .kind = .user,
            .content = distill_prompt,
            .images = images,
        });
    }

    var cfg = try engine.tools_reg.loadConfig(gpa, refs.cwd);
    defer cfg.deinit();
    var empty_mcp: core.mcp_bridge_mod.McpBridge = .{};
    const base_schemas = try engine.buildToolSchemas(gpa, &cfg, &empty_mcp, &.{});
    defer gpa.free(base_schemas);

    var schemas_list: std.ArrayList(llm.ToolSchema) = .empty;
    errdefer schemas_list.deinit(a);
    try schemas_list.appendSlice(a, base_schemas);
    if (want_report_progress) {
        const rp = tools.sub_agent_report_progress_def;
        try schemas_list.append(a, .{
            .name = rp.name,
            .description = rp.description,
            .parameters_json = rp.parameters_json,
        });
    }

    // Default sub-exploration tools exclude recursive `fork_distill` / `delegate_async`.
    const default_sub_tools = [_][]const u8{ "read", "bash" };
    const raw_allowed: []const []const u8 = allowed_tools orelse &default_sub_tools;
    var allowed_list: std.ArrayList([]const u8) = .empty;
    errdefer allowed_list.deinit(a);
    try allowed_list.appendSlice(a, raw_allowed);
    if (want_report_progress) {
        try allowed_list.append(a, "report_progress");
    }
    const eff_allowed = allowed_list.items;

    var steps: u32 = 0;
    var tool_calls_executed: u32 = 0;
    var final_text: []const u8 = "";
    var last_nonempty_text: []const u8 = "";
    var last_had_error = false;
    var has_parent_msg = false;
    var escalated = false;
    var prev_tool_sig: []const u8 = "";
    var first_step_entropy: ?f32 = null;
    var mean_entropy: ?f32 = null;
    var total_prompt_tokens: u32 = 0;
    var total_completion_tokens: u32 = 0;
    var total_cached_tokens: u32 = 0;
    const eff_ns = opts.cache_namespace orelse refs.neutrino_ns;
    const no_disk_cache = protocol.isPrivateSessionId(session_id);
    var kv_key_id_buf: [22]u8 = undefined;
    const kv_key_id = engine.store.sessionKvKeyId(session_id, &kv_key_id_buf);

    while (steps < max_steps) : (steps += 1) {
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        if (hooks) |h| {
            if (try appendDrainedParentMessages(a, gpa, h, &scratch_nodes)) {
                has_parent_msg = true;
            }
        }

        const eff_step = stepReasoningEffort(reasoning_effort, steps, last_had_error, has_parent_msg, false, escalated);
        // Consume one-shot triggers before running this step.
        last_had_error = false;
        has_parent_msg = false;
        escalated = false;

        if (hooks) |h| {
            var abuf: [96]u8 = undefined;
            const act = std.mem.print(&abuf, "step {d}/{d} ({s})", .{ steps + 1, max_steps, eff_step orelse "default" }) catch "thinking";
            h.onActivityFn(h.ctx, steps + 1, tool_calls_executed, act, false);
        }

        const TraceBridge = struct {
            h: ?ProgressHooks = null,
            prog: ?llm.DeltaSink = null,
            step_num: u32 = 1,
            io: std.Io,
            gate: core.progress_mod.ProgressGate = .{},
            fn onReasoning(raw: *anyopaque, text: []const u8) void {
                const self_b: *@This() = @ptrCast(@alignCast(raw));
                if (self_b.h) |hh| if (hh.onTraceFn) |cb| cb(hh.ctx, .thinking, text, false);
            }
            fn onContent(raw: *anyopaque, text: []const u8) void {
                const self_b: *@This() = @ptrCast(@alignCast(raw));
                if (self_b.h) |hh| if (hh.onTraceFn) |cb| cb(hh.ctx, .generating, text, false);
            }
            fn onProgress(raw: *anyopaque, p: protocol.LiveProgress) void {
                const self_b: *@This() = @ptrCast(@alignCast(raw));
                var stamped = p.normalized();
                if (stamped.step == null) stamped.step = self_b.step_num;
                if (self_b.prog) |ps| ps.onProgress(stamped);
                if (self_b.h) |hh| {
                    if (hh.onLiveProgressFn) |cb| {
                        const now_ns = std.Io.Clock.awake.now(self_b.io).nanoseconds;
                        if (self_b.gate.shouldEmit(stamped.stage, stamped.detail, stamped.step, now_ns)) {
                            cb(hh.ctx, stamped);
                        }
                    }
                }
            }
        };
        const has_trace = if (hooks) |h| h.onTraceFn != null else false;
        const has_hook_prog = if (hooks) |h| h.onLiveProgressFn != null else false;
        const has_prog = (if (progress_sink) |ps| ps.onProgressFn != null else false) or has_hook_prog;
        var tb: TraceBridge = .{ .h = hooks, .prog = progress_sink, .step_num = steps + 1, .io = engine.store.io };
        const sink: ?llm.DeltaSink = if (has_trace or has_prog) .{
            .ctx = &tb,
            .onReasoningFn = TraceBridge.onReasoning,
            .onContentFn = TraceBridge.onContent,
            .onProgressFn = if (has_prog) TraceBridge.onProgress else null,
        } else null;
        if (hooks) |h| {
            if (h.onTraceFn) |cb| cb(h.ctx, .thinking, "", true);
        }

        var resolved = try engine.resolveNodesForLlm(gpa, session_id, scratch_nodes.items, client);
        defer resolved.deinit();

        var comp = try client.completeStream(gpa, .{
            .model = refs.model,
            .nodes = resolved.nodes,
            .tools = schemas_list.items,
            .tool_mode = opts.tool_mode,
            .allowed_tools = eff_allowed,
            .reasoning_effort = eff_step,
            .thinking_budget_tokens = opts.thinking_budget_tokens,
            .include_entropy = opts.include_entropy,
            .latent_steps = opts.latent_steps,
            .response_format_json = opts.response_format_json,
            .request_id = opts.request_id,
            .temperature = null,
            .cache_namespace = eff_ns,
            .cache_policy = "ephemeral",
            .no_disk_cache = no_disk_cache,
            .kv_key_id = kv_key_id,
        }, sink, cancel_flag);
        defer comp.deinit(gpa);
        if (comp.kv_key_missing) _ = engine.syncVaultKeyToNeutrino(client);
        total_prompt_tokens +|= comp.prompt_tokens;
        total_completion_tokens +|= comp.completion_tokens;
        total_cached_tokens +|= comp.cached_tokens;
        if (first_step_entropy == null and comp.first_step_entropy != null) {
            first_step_entropy = comp.first_step_entropy;
        }
        if (comp.mean_entropy != null) mean_entropy = comp.mean_entropy;

        var guard_batch = try core.tool_guard_mod.processToolCalls(engine, gpa, session_id, refs.model, schemas_list.items, opts.tool_mode, eff_allowed, no_disk_cache, comp.tool_calls);
        defer guard_batch.deinit(gpa);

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

        for (comp.tool_calls, 0..) |tc, tc_idx| {
            if (cancel_flag.load(.acquire)) return error.Cancelled;
            if (guard_batch.refused_errors[tc_idx]) |refused_msg| {
                try scratch_nodes.append(a, .{
                    .id = "distill-tool",
                    .kind = .tool,
                    .call_id = try a.dupe(u8, tc.id),
                    .tool_name = try a.dupe(u8, tc.name),
                    .content = try a.dupe(u8, refused_msg),
                    .exit_code = 2,
                });
                last_had_error = true;
                continue;
            }
            if (hooks) |h| {
                if (std.mem.eql(u8, tc.name, "report_progress")) {
                    const out_json = try handleReportProgress(a, gpa, h, tc.arguments, &escalated);
                    try scratch_nodes.append(a, .{
                        .id = "distill-tool",
                        .kind = .tool,
                        .call_id = try a.dupe(u8, tc.id),
                        .tool_name = try a.dupe(u8, tc.name),
                        .content = out_json,
                        .exit_code = 0,
                    });
                    continue;
                }
            }
            if (std.mem.eql(u8, tc.name, "fork_distill") or std.mem.eql(u8, tc.name, "delegate_async")) {
                try scratch_nodes.append(a, .{
                    .id = "distill-tool",
                    .kind = .tool,
                    .call_id = try a.dupe(u8, tc.id),
                    .tool_name = try a.dupe(u8, tc.name),
                    .content = "error: nested sub-agent delegation is disabled",
                    .exit_code = 1,
                });
                last_had_error = true;
                continue;
            }
            if (!core.isToolAllowed(null, eff_allowed, tc.name)) {
                const denied_msg = try a.print("error: tool '{s}' is not allowed in this sub-exploration", .{tc.name});
                log.warn("blocked disallowed sub-agent tool call '{s}' (session={s})", .{ tc.name, session_id });
                try scratch_nodes.append(a, .{
                    .id = "distill-tool",
                    .kind = .tool,
                    .call_id = try a.dupe(u8, tc.id),
                    .tool_name = try a.dupe(u8, tc.name),
                    .content = denied_msg,
                    .exit_code = 126,
                });
                last_had_error = true;
                continue;
            }
            if (hooks) |h| {
                var abuf: [160]u8 = undefined;
                const arg_clip = protocol.truncateUtf8(tc.arguments, 96);
                const act = std.mem.print(&abuf, "{s}({s})", .{ tc.name, arg_clip }) catch tc.name;
                h.onActivityFn(h.ctx, steps + 1, tool_calls_executed + 1, act, true);
                if (h.onTraceFn) |cb| cb(h.ctx, .tool_call, act, true);
            }
            const cur_sig = try a.print("{s}:{s}", .{ tc.name, tc.arguments });
            if (prev_tool_sig.len > 0 and std.mem.eql(u8, prev_tool_sig, cur_sig)) {
                last_had_error = true;
            }
            prev_tool_sig = cur_sig;

            var tr = try engine.executeToolGuarded(gpa, &cfg, session_id, refs.cwd, tc.name, tc.arguments, client);
            defer tr.deinit(gpa);
            if (hooks) |h| {
                if (h.onTraceFn) |cb| {
                    if (tr.output.len > 0) {
                        cb(h.ctx, .tool_call, "\n", false);
                        cb(h.ctx, .tool_call, protocol.truncateUtf8(tr.output, 512), false);
                    }
                }
            }
            tool_calls_executed += 1;
            if (tr.exit_code != 0) last_had_error = true;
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

    // Capture the sub-agent's own conversation history BEFORE any forced step-budget
    // synthesis prompt so `POST /tasks/:id/extend` resumes cleanly with full tool history (`#64`).
    const saved_history: ?[]u8 = if (opts.capture_history)
        try serializeHistoryNodes(gpa, scratch_nodes.items)
    else
        null;
    errdefer if (saved_history) |h| gpa.free(h);

    // If the sub-agent exhausted `max_steps` while still issuing tool calls (or emitted
    // an empty final reply), force one tool-free synthesis turn so we never return `""`.
    if (std.mem.trim(u8, final_text, " \t\r\n").len == 0 and !cancel_flag.load(.acquire)) {
        const synth_eff = stepReasoningEffort(reasoning_effort, steps, last_had_error, has_parent_msg, true, escalated);
        if (hooks) |h| {
            h.onActivityFn(h.ctx, steps + 1, tool_calls_executed, "synthesizing summary", false);
        }
        try scratch_nodes.append(a, .{
            .id = "distill-synth",
            .kind = .user,
            .content = "[step budget reached — summarize what you found so far concisely and factually without calling any more tools]",
        });
        var synth_resolved = try engine.resolveNodesForLlm(gpa, session_id, scratch_nodes.items, client);
        defer synth_resolved.deinit();

        var synth = try client.completeStream(gpa, .{
            .model = refs.model,
            .nodes = synth_resolved.nodes,
            .tools = schemas_list.items,
            .tool_mode = "none",
            .allowed_tools = &.{},
            .reasoning_effort = synth_eff,
            .thinking_budget_tokens = opts.thinking_budget_tokens,
            .response_format_json = opts.response_format_json,
            .request_id = opts.request_id,
            .temperature = null,
            .cache_namespace = eff_ns,
            .cache_policy = "ephemeral",
            .no_disk_cache = no_disk_cache,
            .kv_key_id = kv_key_id,
        }, null, cancel_flag);
        defer synth.deinit(gpa);
        if (synth.kv_key_missing) _ = engine.syncVaultKeyToNeutrino(client);
        total_prompt_tokens +|= synth.prompt_tokens;
        total_completion_tokens +|= synth.completion_tokens;
        total_cached_tokens +|= synth.cached_tokens;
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
        .first_step_entropy = first_step_entropy,
        .mean_entropy = mean_entropy,
        .prompt_tokens = total_prompt_tokens,
        .completion_tokens = total_completion_tokens,
        .cached_tokens = total_cached_tokens,
        .history_jsonl = saved_history,
    };
}

fn serializeHistoryNodes(gpa: Allocator, nodes: []const protocol.SessionNode) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (nodes) |n| {
        const line = try std.json.Stringify.valueAlloc(gpa, n, .{ .emit_null_optional_fields = false });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn parseSavedHistoryNodes(a: Allocator, jsonl: []const u8, out: *std.ArrayList(protocol.SessionNode)) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, jsonl, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const node = std.json.parseFromSliceLeaky(protocol.SessionNode, a, line, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try out.append(a, node);
    }
}

fn appendDrainedParentMessages(
    a: Allocator,
    gpa: Allocator,
    h: ProgressHooks,
    scratch_nodes: *std.ArrayList(protocol.SessionNode),
) Allocator.Error!bool {
    const msgs = try h.drainInboxFn(h.ctx, gpa);
    if (msgs.len == 0) return false;
    defer {
        for (msgs) |m| gpa.free(m);
        gpa.free(msgs);
    }
    var joined: std.ArrayList(u8) = .empty;
    errdefer joined.deinit(a);
    try joined.appendSlice(
        a,
        "[MESSAGE FROM PARENT AGENT — address this promptly; if it asks a question or status check, call report_progress with notify_parent=true right away]\n",
    );
    for (msgs, 0..) |m, i| {
        if (i > 0) try joined.append(a, '\n');
        try joined.appendSlice(a, m);
    }
    try scratch_nodes.append(a, .{
        .id = "distill-parent-msg",
        .kind = .user,
        .content = joined.items,
    });
    return true;
}

fn handleReportProgress(
    a: Allocator,
    gpa: Allocator,
    h: ProgressHooks,
    args_json: []const u8,
    escalated: *bool,
) Allocator.Error![]const u8 {
    const Args = struct {
        message: []const u8,
        notify_parent: ?bool = null,
        escalate_thinking: ?bool = null,
    };
    const parsed = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
        return "error: invalid arguments for report_progress (expected {\"message\":\"...\"})";
    };
    defer parsed.deinit();
    const notify = parsed.value.notify_parent orelse false;
    const esc = parsed.value.escalate_thinking orelse false;
    if (esc) escalated.* = true;
    h.onReportFn(h.ctx, parsed.value.message, notify);
    return a.print("{{\"ok\":true,\"notified_parent\":{},\"escalated_thinking\":{}}}", .{ notify, esc });
}

/// Strips any trailing `assistant(tool_calls)` exchange whose tool calls do not
/// yet have matching `.tool` result nodes (for example when `delegate_async` or
/// `fork_distill` runs before the parent turn persists its `.tool` result), keeping
/// the chat template well-formed and preserving the cached KV prefix up to the
/// preceding turn.
pub fn sanitizeTrailingOrphanToolCalls(nodes: *std.ArrayList(protocol.SessionNode)) void {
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

test "runBackgroundExploration forces tool-free synthesis when max_steps is exhausted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-subagent-synth-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var eng = try core.Engine.init(gpa, io, store_dir, null);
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

    const res = try eng.runBackgroundExploration(gpa, sid, refs.refs, "check steps", null, "high", 2, mock.client(), &cancel, null);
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

    var eng = try core.Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();

    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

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
        saw_temp_omitted: bool = false,
        step_idx: u32 = 0,

        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }

        fn complete(
            self: *@This(),
            alloc: Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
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
                if (req.temperature == null) self.saw_temp_omitted = true;
                self.step_idx += 1;
                return llm.mock.singleToolCallResult(alloc, "tc_verify", "bash", "{\"cmd\":\"echo verified_vad\"}");
            }
            self.step_idx += 1;
            return llm.mock.textResult(alloc, "Verified: verified_vad");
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
        null,
    );
    defer gpa.free(res.summary);

    try std.testing.expect(!inspector.saw_orphan_before_user);
    try std.testing.expect(inspector.saw_grounded_prompt);
    try std.testing.expect(inspector.saw_temp_omitted);
    try std.testing.expectEqual(@as(u32, 1), res.tool_calls_executed);
    try std.testing.expectEqualStrings("Verified: verified_vad", res.summary);

    var inspector2 = InspectingLlm{};
    const tid = try eng.tasks.spawn(&eng, sid, "Check VAD threshold", null, "high", 4, inspector2.client());
    defer gpa.free(tid);
    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    var task_info = (try eng.tasks.get(tid)).?;
    defer task_info.deinit();
    try std.testing.expectEqual(@as(u32, 1), task_info.info.tool_calls_executed);
    try std.testing.expect(!inspector2.saw_orphan_before_user);
}

test "runEphemeralExploration keeps reasoning_effort constant across tool errors and synthesis" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try core.Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();

    const sid = try eng.store.createSession(tmp_path, "nemochonk-nano-95b-a7b", "You are tau.");
    defer gpa.free(sid);
    var refs = try eng.store.loadRefs(sid);
    defer refs.deinit();

    const EffortRecorder = struct {
        expected: ?[]const u8,
        mismatch: bool = false,
        calls: u32 = 0,

        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }

        fn complete(
            self: *@This(),
            alloc: Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const matches = if (self.expected) |exp|
                if (req.reasoning_effort) |got| std.mem.eql(u8, exp, got) else false
            else
                req.reasoning_effort == null;
            if (!matches) self.mismatch = true;
            const step_n = self.calls;
            self.calls += 1;
            if (step_n < 2) {
                return llm.mock.singleToolCallResult(alloc, if (step_n == 0) "c_err_0" else "c_err_1", "bash", "{\"cmd\":\"exit 1\"}");
            }
            return llm.mock.textResult(alloc, "Constant-effort summary.");
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    const cases = [_]?[]const u8{ null, "off", "low", "high" };
    for (cases) |effort| {
        var rec = EffortRecorder{ .expected = effort };
        const res = try eng.runBackgroundExploration(gpa, sid, refs.refs, "check kv invariance", null, effort, 2, rec.client(), &cancel, null);
        defer gpa.free(res.summary);
        try std.testing.expect(!rec.mismatch);
        try std.testing.expectEqual(@as(u32, 3), rec.calls);
        try std.testing.expectEqualStrings("Constant-effort summary.", res.summary);
    }
}
