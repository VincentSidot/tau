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
const eval_ctx = @import("eval_ctx.zig");
const McpBridge = core.mcp_bridge_mod.McpBridge;

const Allocator = std.mem.Allocator;

const max_compact_tool_bytes: usize = 2048;
const compact_tool_edge_bytes: usize = 512;
const compact_summary_max_tokens: u32 = 2048;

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

/// **Surgical Compaction (`tau compact` & 92% auto-fallback, `#36`)**: asks the model for a concise state
/// summary (`tool_mode: "none"`, `reasoning_effort: "off"`, oversized historical tool outputs replaced
/// with compact placeholders, with single `cut_off_retry` on `max_tokens`), purges the old `neutrino`
/// cache namespace (`DELETE /v1/cache/namespace/:ns`), rewinds `head` directly onto `refs.pinned`
/// (`n1`), updates `/void/self/compaction`, and appends a `.compact` node with the summary.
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

    var placeholders: std.ArrayList([]u8) = .empty;
    defer {
        for (placeholders.items) |p| gpa.free(p);
        placeholders.deinit(gpa);
    }

    var nodes: std.ArrayList(protocol.SessionNode) = .empty;
    defer nodes.deinit(gpa);
    for (branch.nodes) |orig| {
        var n = orig;
        // Strip historical images on the summarization call so it never blows max_ctx.
        n.images = &.{};
        if (n.kind == .tool) {
            if (n.content) |c| {
                if (c.len > max_compact_tool_bytes) {
                    const ph = try makeToolPlaceholderAlloc(gpa, c);
                    try placeholders.append(gpa, ph);
                    n.content = ph;
                }
            }
        }
        try nodes.append(gpa, n);
    }

    const prompt = req.instructions orelse
        "Summarize our session so far concisely for seamless continuation: preserve goals, key decisions, modified files, and open next steps. Any [NOTE FOR MODEL (not written by the user)] blocks are app/system context: you may use their facts, but never quote or attribute them as the user's words. Do not call tools.";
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

    var kv_id_buf: [store.vault.kv_key_id_len]u8 = undefined;
    const is_priv = protocol.isPrivateSessionId(session_id);
    const kv_key_id = if (is_priv) null else engine.store.sessionKvKeyId(session_id, &kv_id_buf);
    var completion = try client.completeStream(gpa, .{
        .model = owned_refs.refs.model,
        .nodes = nodes.items,
        .tools = schemas,
        .tool_mode = "none",
        .reasoning_effort = "off",
        .max_tokens = compact_summary_max_tokens,
        .cache_namespace = owned_refs.refs.neutrino_ns,
        .cache_policy = "ephemeral",
        .no_disk_cache = is_priv,
        .kv_key_id = kv_key_id,
    }, null, cancel_flag);
    defer completion.deinit(gpa);

    var final_summary: ?[]u8 = null;
    errdefer if (final_summary) |s| gpa.free(s);

    const trimmed_first = std.mem.trim(u8, completion.content, " \t\r\n");
    if (completion.stop_reason == .max_tokens or trimmed_first.len == 0) {
        // Hardened `cut_off_retry`: retry once with strict concise bullet instructions.
        nodes.items[nodes.items.len - 1].content =
            "Previous summary was cut off. Output a concise bullet-point summary under 500 words preserving only active goals, key decisions, modified files, and open next steps. Do not call tools.";
        var retry = try client.completeStream(gpa, .{
            .model = owned_refs.refs.model,
            .nodes = nodes.items,
            .tools = schemas,
            .tool_mode = "none",
            .reasoning_effort = "off",
            .max_tokens = compact_summary_max_tokens,
            .cache_namespace = owned_refs.refs.neutrino_ns,
            .cache_policy = "ephemeral",
            .no_disk_cache = is_priv,
            .kv_key_id = kv_key_id,
        }, null, cancel_flag);
        defer retry.deinit(gpa);
        const trimmed_retry = std.mem.trim(u8, retry.content, " \t\r\n");
        final_summary = try gpa.dupe(u8, if (trimmed_retry.len > 0) trimmed_retry else trimmed_first);
    } else {
        final_summary = try gpa.dupe(u8, completion.content);
    }

    const summary = final_summary.?;
    final_summary = null;
    errdefer gpa.free(summary);

    const cmp = try engine.store.commitCompact(session_id, summary);
    var head_id = cmp.node_id;
    errdefer {
        gpa.free(head_id);
        gpa.free(cmp.old_ns);
        gpa.free(cmp.new_ns);
    }

    try reinjectMcpInstructions(engine, gpa, session_id, &cfg, owned_refs.refs.cwd, &head_id);

    const evicted = client.evictNamespace(gpa, cmp.old_ns);
    const comp_num = engine.ctx_tracker.recordCompaction(session_id);
    syncVoidCompactionView(engine, gpa, session_id, comp_num, head_id, cmp.old_ns, cmp.new_ns, 0, 0);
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
        .head = head_id,
        .old_namespace = cmp.old_ns,
        .new_namespace = cmp.new_ns,
        .evicted_cache = evicted,
        .summary = summary,
    };
}

/// Commits a model-driven `(ctx/compact {...})` request with ZERO extra LLM call (`#36`):
/// resolves preserved images (`:none` | `:last-1` | `:all` | explicit refs), preserves up to
/// `:keep-last` recent complete user/assistant turns, evicts the old KV namespace, updates
/// `/void/self/compaction`, and runs any configured `on_compact` hooks.
pub fn commitModelCompact(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    pending: *const eval_ctx.PendingCompact,
    client: llm.Client,
) core.Error!core.CompactOutcome {
    var owned_refs = try engine.store.loadRefs(session_id);
    defer owned_refs.deinit();

    var branch = try engine.store.linearizeHead(session_id);
    defer branch.deinit();

    // 1. Resolve preserved images according to `:keep-images`.
    var kept_imgs: std.ArrayList([]u8) = .empty;
    defer {
        for (kept_imgs.items) |im| gpa.free(im);
        kept_imgs.deinit(gpa);
    }
    try collectKeptImages(engine, gpa, session_id, branch.nodes, pending.keep_images, &kept_imgs);

    // 2. Collect up to `:keep-last` complete user/assistant turns (never splitting tool call batches).
    const KeptMsg = struct {
        kind: protocol.NodeKind,
        content: []u8,
        note: ?[]u8 = null,
        dictated: ?[]protocol.DictatedSpan = null,
    };
    var kept_turns: std.ArrayList(KeptMsg) = .empty;
    defer {
        for (kept_turns.items) |km| {
            gpa.free(km.content);
            if (km.note) |n| gpa.free(n);
            if (km.dictated) |d| gpa.free(d);
        }
        kept_turns.deinit(gpa);
    }
    if (pending.keep_last > 0) {
        var collected_user: u32 = 0;
        var idx: usize = branch.nodes.len;
        while (idx > 0 and collected_user < pending.keep_last) {
            idx -= 1;
            const n = branch.nodes[idx];
            if (n.kind == .assistant and n.tool_calls.len == 0) {
                if (n.content) |c| {
                    if (std.mem.trim(u8, c, " \t\r\n").len > 0) {
                        try kept_turns.append(gpa, .{ .kind = .assistant, .content = try gpa.dupe(u8, c) });
                    }
                }
            } else if (n.kind == .user) {
                if (n.content) |c| {
                    const note_dup: ?[]u8 = if (n.note) |nt| try gpa.dupe(u8, nt) else null;
                    errdefer if (note_dup) |nd| gpa.free(nd);
                    const dict_dup: ?[]protocol.DictatedSpan = if (n.dictated) |ds|
                        (if (ds.len > 0) try gpa.dupe(protocol.DictatedSpan, ds) else null)
                    else
                        null;
                    errdefer if (dict_dup) |dd| gpa.free(dd);
                    try kept_turns.append(gpa, .{
                        .kind = .user,
                        .content = try gpa.dupe(u8, c),
                        .note = note_dup,
                        .dictated = dict_dup,
                    });
                    collected_user += 1;
                }
            }
        }
        std.mem.reverse(KeptMsg, kept_turns.items);
    }

    // 3. Build summary payload with optional pinned-vars footer and history reminder.
    var sum_buf: std.ArrayList(u8) = .empty;
    errdefer sum_buf.deinit(gpa);
    try sum_buf.appendSlice(gpa, "[model compaction summary]\n");
    try sum_buf.appendSlice(gpa, pending.summary);
    if (pending.pin_vars.len > 0) {
        try sum_buf.appendSlice(gpa, "\n\n[pinned eval vars: ");
        for (pending.pin_vars, 0..) |pv, i| {
            if (i > 0) try sum_buf.appendSlice(gpa, ", ");
            try sum_buf.appendSlice(gpa, pv);
        }
        try sum_buf.append(gpa, ']');
    }
    try sum_buf.appendSlice(gpa, "\n[pre-compaction turns remain searchable via (history/search \"...\") or /void/self/history/]");
    const full_summary = try sum_buf.toOwnedSlice(gpa);
    errdefer gpa.free(full_summary);

    const img_slices: []const []const u8 = @ptrCast(kept_imgs.items);
    const cmp = try engine.store.commitCompactWithImages(session_id, full_summary, img_slices);
    var head_id = cmp.node_id;
    errdefer {
        gpa.free(head_id);
        gpa.free(cmp.old_ns);
        gpa.free(cmp.new_ns);
    }

    var cfg = try engine.tools_reg.loadConfig(gpa, owned_refs.refs.cwd);
    defer cfg.deinit();

    // 4. Re-inject MCP server instructions immediately after the `.compact` summary
    // on the fresh KV namespace, before any preserved `:keep-last` turns (`#58`).
    try reinjectMcpInstructions(engine, gpa, session_id, &cfg, owned_refs.refs.cwd, &head_id);

    // 5. Re-append `:keep-last` clean turns under the new head (preserving `content` and `note` apart, `#70`).
    for (kept_turns.items) |km| {
        const next_id = try engine.store.appendNode(session_id, .{
            .id = "",
            .kind = km.kind,
            .content = km.content,
            .note = km.note,
            .dictated = km.dictated,
        });
        gpa.free(head_id);
        head_id = next_id;
    }

    const evicted = client.evictNamespace(gpa, cmp.old_ns);
    const comp_num = engine.ctx_tracker.recordCompaction(session_id);
    syncVoidCompactionView(engine, gpa, session_id, comp_num, head_id, cmp.old_ns, cmp.new_ns, kept_imgs.items.len, kept_turns.items.len);

    if (cfg.on_compact_hooks.len > 0) {
        const hook_body = try std.json.Stringify.valueAlloc(gpa, .{
            .hook = "on_compact",
            .session_id = session_id,
            .old_namespace = cmp.old_ns,
            .new_namespace = cmp.new_ns,
            .evicted_cache = evicted,
            .model_driven = true,
        }, .{});
        defer gpa.free(hook_body);
        try engine.tools_reg.runNotifyHooks(gpa, cfg.on_compact_hooks, owned_refs.refs.cwd, hook_body);
    }

    return .{
        .head = head_id,
        .old_namespace = cmp.old_ns,
        .new_namespace = cmp.new_ns,
        .evicted_cache = evicted,
        .summary = full_summary,
    };
}

fn reinjectMcpInstructions(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    cfg: *const tools.config.LoadedConfig,
    cwd: []const u8,
    head_id: *[]u8,
) core.Error!void {
    if (cfg.mcp_servers.len == 0) return;
    var mcp_bridge = try McpBridge.fromPoolWithContext(gpa, &engine.mcp_pool, cfg.mcp_servers, cwd, .{
        .session_id = session_id,
        .allow_reload = true,
    });
    defer mcp_bridge.deinit(gpa);
    if (mcp_bridge.instructions.items.len == 0) return;

    const inst_id = try engine.store.appendNode(session_id, .{
        .id = "",
        .kind = .system,
        .content = mcp_bridge.instructions.items,
        .mcp_resources = if (mcp_bridge.initial_resources.len > 0) mcp_bridge.initial_resources else null,
    });
    gpa.free(head_id.*);
    head_id.* = inst_id;
}

fn collectKeptImages(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    nodes: []const protocol.SessionNode,
    mode: eval_ctx.KeepImagesMode,
    out: *std.ArrayList([]u8),
) Allocator.Error!void {
    switch (mode) {
        .none => return,
        .last_1 => {
            var i: usize = nodes.len;
            while (i > 0) {
                i -= 1;
                const imgs = nodes[i].images;
                if (imgs.len > 0) {
                    try out.append(gpa, try gpa.dupe(u8, imgs[imgs.len - 1]));
                    return;
                }
            }
        },
        .all => {
            var rev: std.ArrayList([]u8) = .empty;
            defer {
                for (rev.items) |s| gpa.free(s);
                rev.deinit(gpa);
            }
            var i: usize = nodes.len;
            while (i > 0 and rev.items.len < 4) {
                i -= 1;
                var j: usize = nodes[i].images.len;
                while (j > 0 and rev.items.len < 4) {
                    j -= 1;
                    try rev.append(gpa, try gpa.dupe(u8, nodes[i].images[j]));
                }
            }
            std.mem.reverse([]u8, rev.items);
            for (rev.items) |s| {
                try out.append(gpa, s);
            }
            rev.clearRetainingCapacity();
        },
        .explicit => |refs| {
            const vfs_opt = engine.workspaces.getExisting(session_id);
            for (refs) |r| {
                if (out.items.len >= 4) break;
                if (std.mem.startsWith(u8, r, "media:") or std.mem.startsWith(u8, r, "data:")) {
                    try out.append(gpa, try gpa.dupe(u8, r));
                } else if (vfs_opt) |vfs| {
                    if (vfs.copyMediaBytes(gpa, r) catch null) |payload| {
                        defer {
                            gpa.free(payload.mime);
                            gpa.free(payload.data);
                        }
                        const enc_len = std.base64.standard.Encoder.calcSize(payload.data.len);
                        const b64 = try gpa.alloc(u8, enc_len);
                        defer gpa.free(b64);
                        _ = std.base64.standard.Encoder.encode(b64, payload.data);
                        try out.append(gpa, try gpa.print("data:{s};base64,{s}", .{ payload.mime, b64 }));
                    }
                }
            }
        },
    }
}

fn makeToolPlaceholderAlloc(gpa: Allocator, content: []const u8) Allocator.Error![]u8 {
    const head_end = protocol.clampUtf8Boundary(content, @min(compact_tool_edge_bytes, content.len));
    var tail_start = if (content.len > compact_tool_edge_bytes) content.len - compact_tool_edge_bytes else 0;
    while (tail_start < content.len and (content[tail_start] & 0xC0) == 0x80) : (tail_start += 1) {}
    if (tail_start <= head_end) return gpa.dupe(u8, content);
    const omitted = tail_start - head_end;
    return gpa.print(
        "{s}\n... [omitted {d} bytes of historical tool output during compaction] ...\n{s}",
        .{ content[0..head_end], omitted, content[tail_start..] },
    );
}

fn syncVoidCompactionView(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    compactions: u32,
    head_id: []const u8,
    old_ns: []const u8,
    new_ns: []const u8,
    kept_images: usize,
    kept_messages: usize,
) void {
    const vfs = engine.workspaces.getExisting(session_id) orelse return;
    const txt = gpa.print(
        "compactions: {d}\nlast_head: {s}\nold_namespace: {s}\nnew_namespace: {s}\nkept_images: {d}\nkept_messages: {d}\n",
        .{ compactions, head_id, old_ns, new_ns, kept_images, kept_messages },
    ) catch return;
    defer gpa.free(txt);
    vfs.setAgentCompactionView("main", txt) catch |err| {
        std.log.scoped(.core).debug("void compaction view sync skipped: {t}", .{err});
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
