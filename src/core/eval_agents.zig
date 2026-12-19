//! Multi-agent orchestration & system introspection host functions for `eval` (`#23`):
//! `agent/group`, `agent/group-close`, `agent/fork`, `agent/spawn`, `agent/pmap`,
//! `agent/list`, `agent/status`, `agent/send`, `agent/post`, `agent/read-board`,
//! `agent/await`, `agent/cancel`, `agent/kv-fork`, `agent/kv-merge`, and `sys/status`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const lisp = @import("lisp");
const eval_bridge = @import("eval_bridge.zig");
const tool_dispatch = @import("tool_dispatch.zig");

const log = std.log.scoped(.core);
const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;
const EvalContext = eval_bridge.EvalContext;

/// Dispatches `agent/*` host functions from `eval_bridge.zig`.
pub fn handleAgent(
    ctx: EvalContext,
    aa: Allocator,
    name: []const u8,
    args: []const Value,
    remaining_ms: u64,
    now_ms: i64,
) EvalError!Value {
    if (std.mem.eql(u8, name, "agent/group")) return try handleGroup(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/group-close")) return try handleGroupClose(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/fork")) return try handleSpawnOrFork(ctx, aa, args, true);
    if (std.mem.eql(u8, name, "agent/spawn")) return try handleSpawnOrFork(ctx, aa, args, false);
    if (std.mem.eql(u8, name, "agent/pmap")) return try handlePmap(ctx, aa, args, remaining_ms);
    if (std.mem.eql(u8, name, "agent/list")) return try handleList(ctx, aa);
    if (std.mem.eql(u8, name, "agent/status")) return try handleStatus(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/send")) return try handleSend(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/post")) return try handlePost(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/read-board")) return try handleReadBoard(ctx, aa, args, now_ms);
    if (std.mem.eql(u8, name, "agent/await")) return try handleAwait(ctx, aa, args, remaining_ms);
    if (std.mem.eql(u8, name, "agent/cancel")) return try handleCancel(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/kv-fork")) return try handleKvFork(ctx, aa, args);
    if (std.mem.eql(u8, name, "agent/kv-merge")) return try handleKvMerge(ctx, aa, args);
    return makeErr(aa, "unknown agent/* function; see (help :agents)");
}

/// Dispatches `sys/*` host functions (`sys/status`).
pub fn handleSys(ctx: EvalContext, aa: Allocator, name: []const u8, _: []const Value) EvalError!Value {
    if (!std.mem.eql(u8, name, "sys/status")) {
        return makeErr(aa, "unknown sys/* function; expected (sys/status)");
    }
    const caps = fetchCapabilities(ctx);
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "session_id", .{ .string = try aa.dupe(u8, ctx.session_id) });
    m = try lisp.value.mapAssoc(aa, m, "cwd", .{ .string = try aa.dupe(u8, ctx.session_cwd) });
    m = try lisp.value.mapAssoc(aa, m, "private", .{ .bool = protocol.isPrivateSessionId(ctx.session_id) });
    if (ctx.engine.store.loadRefs(ctx.session_id)) |*refs_const| {
        var owned_refs = refs_const.*;
        defer owned_refs.deinit();
        m = try lisp.value.mapAssoc(aa, m, "model", .{ .string = try aa.dupe(u8, owned_refs.refs.model) });
        m = try lisp.value.mapAssoc(aa, m, "branch", .{ .string = try aa.dupe(u8, owned_refs.refs.active_branch) });
    } else |err| log.debug("sys/status refs lookup skipped: {t}", .{err});
    if (ctx.engine.perms.statusFlags(ctx.session_id, ctx.session_cwd)) |pf| {
        m = try lisp.value.mapAssoc(aa, m, "guard", .{ .keyword = pf.guard.label() });
        m = try lisp.value.mapAssoc(aa, m, "profile", .{ .keyword = pf.profile.name() });
        m = try lisp.value.mapAssoc(aa, m, "afk", .{ .bool = pf.afk });
    } else |err| log.debug("sys/status perms lookup skipped: {t}", .{err});
    m = try lisp.value.mapAssoc(aa, m, "neutrino_native", .{ .bool = caps.neutrino_native });
    m = try lisp.value.mapAssoc(aa, m, "max_slots", .{ .int = @intCast(caps.max_slots) });
    m = try lisp.value.mapAssoc(aa, m, "max_ctx", .{ .int = @intCast(caps.max_ctx) });
    m = try lisp.value.mapAssoc(aa, m, "vram_ceiling_mib", .{ .int = @intCast(caps.vram_ceiling_mib) });
    m = try lisp.value.mapAssoc(aa, m, "vision", .{ .bool = caps.vision });
    m = try lisp.value.mapAssoc(aa, m, "vqa_score", .{ .bool = caps.vqa_score });
    m = try lisp.value.mapAssoc(aa, m, "vqa_score_batch", .{ .bool = caps.vqa_score_batch });
    m = try lisp.value.mapAssoc(aa, m, "cancel_by_request_id", .{ .bool = caps.cancel_by_request_id });
    m = try lisp.value.mapAssoc(aa, m, "judge", .{ .bool = caps.judge });
    m = try lisp.value.mapAssoc(aa, m, "latent_steps", .{ .bool = caps.latent_steps });
    m = try lisp.value.mapAssoc(aa, m, "json_schema", .{ .bool = caps.json_schema });
    m = try lisp.value.mapAssoc(aa, m, "image_enabled", .{ .bool = caps.image_enabled });
    m = try lisp.value.mapAssoc(aa, m, "active_agents", .{ .int = @intCast(ctx.engine.tasks.runningCount()) });
    m = try lisp.value.mapAssoc(aa, m, "max_active_agents", .{ .int = @intCast(@import("tasks.zig").max_active_agents) });
    return .{ .map = m };
}

fn fetchCapabilities(ctx: EvalContext) llm.Capabilities {
    if (ctx.client.fetchCapabilities(ctx.gpa)) |raw| {
        defer ctx.gpa.free(raw);
        return llm.parseCapabilities(ctx.gpa, raw);
    }
    return .{};
}

fn handleGroup(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len < 1 or args[0] != .string) {
        return makeErr(aa, "agent/group expects (agent/group \"name\" [opts])");
    }
    const gid = args[0].string;
    ctx.vfs.createGroup(gid, ctx.agent_id) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("agent/group failed: {t}", .{err}));
    };
    const path = try aa.print("/void/groups/{s}/", .{gid});
    const ns = try aa.print("grp:{s}", .{gid});
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = try aa.dupe(u8, gid) });
    m = try lisp.value.mapAssoc(aa, m, "path", .{ .string = path });
    m = try lisp.value.mapAssoc(aa, m, "namespace", .{ .string = ns });
    return .{ .map = m };
}

fn handleGroupClose(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) {
        return makeErr(aa, "agent/group-close expects (agent/group-close \"gid\")");
    }
    const ns = try aa.print("grp:{s}", .{args[0].string});
    const evicted = ctx.client.evictNamespace(ctx.gpa, ns);
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "namespace", .{ .string = ns });
    m = try lisp.value.mapAssoc(aa, m, "evicted_cache", .{ .bool = evicted });
    return .{ .map = m };
}

const ParsedAgentSpec = struct {
    task: []const u8,
    group_id: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    thinking_budget_tokens: ?u32 = null,
    latent_steps: ?u32 = null,
    include_entropy: bool = false,
    max_steps: u32 = 8,
    tools_scope: ?[]const []const u8 = null,
    response_format_json: ?[]const u8 = null,
    schema_val: ?Value = null,
    tool_mode: ?[]const u8 = null,
};

fn parseAgentSpec(
    ctx: EvalContext,
    aa: Allocator,
    spec: Value,
    caps: llm.Capabilities,
) EvalError!?ParsedAgentSpec {
    if (spec != .map) return null;
    const ms = spec.map;
    const task_v = lisp.value.mapGet(ms, "task") orelse return null;
    if (task_v != .string or task_v.string.len == 0) return null;

    var out: ParsedAgentSpec = .{ .task = task_v.string };
    if (lisp.value.mapGet(ms, "group")) |gv| {
        if (gv == .string and gv.string.len > 0) out.group_id = gv.string;
    }
    if (lisp.value.mapGet(ms, "thinking")) |tv| {
        out.reasoning_effort = tv.asKey();
    } else if (lisp.value.mapGet(ms, "reasoning")) |rv| {
        out.reasoning_effort = rv.asKey();
    }
    if (lisp.value.mapGet(ms, "thinking-budget")) |tb| {
        if (tb == .int and tb.int > 0) out.thinking_budget_tokens = @intCast(tb.int);
    }
    if (lisp.value.mapGet(ms, "latent-steps")) |ls| {
        if (ls == .int and ls.int > 0 and caps.latent_steps) out.latent_steps = @intCast(ls.int);
    }
    if (lisp.value.mapGet(ms, "include-entropy")) |ie| {
        if (ie == .bool) out.include_entropy = ie.bool;
    }
    if (lisp.value.mapGet(ms, "max-steps")) |msv| {
        if (msv == .int and msv.int > 0) out.max_steps = @intCast(@min(msv.int, 32));
    }
    if (lisp.value.mapGet(ms, "tools")) |tlv| {
        if (tlv == .vec) {
            var list: std.ArrayList([]const u8) = .empty;
            errdefer list.deinit(aa);
            for (tlv.vec) |item| {
                const tname = item.asKey() orelse continue;
                // Enforce monotonic tool restriction: child.allowed <= parent.allowed.
                if (!tool_dispatch.isToolAllowed(ctx.tool_mode, ctx.allowed_tools, tname)) continue;
                try list.append(aa, tname);
            }
            out.tools_scope = try list.toOwnedSlice(aa);
            if (out.tools_scope.?.len == 0) out.tool_mode = "none";
        }
    } else if (ctx.allowed_tools) |parent_allowed| {
        out.tools_scope = parent_allowed;
    }
    if (lisp.value.mapGet(ms, "schema")) |sv| {
        out.schema_val = sv;
        if (caps.json_schema or sv == .map) {
            out.response_format_json = try buildResponseFormatJson(aa, sv);
        }
    }
    return out;
}

/// Converts a Lisp `:schema` map (`{:field :string :score :int ...}` or JSON Schema map)
/// into an OpenAI `response_format` JSON object (`neutrino#143`).
pub fn buildResponseFormatJson(aa: Allocator, schema_val: Value) Allocator.Error![]const u8 {
    if (schema_val != .map) return "{\"type\":\"json_object\"}";
    const ms = schema_val.map;
    // If caller already supplied full JSON Schema (`{:type "object" :properties {...}}`), wrap directly.
    if (lisp.value.mapGet(ms, "properties") != null) {
        var raw_schema: std.ArrayList(u8) = .empty;
        errdefer raw_schema.deinit(aa);
        try lisp.value.toJson(aa, schema_val, &raw_schema);
        return try aa.print(
            "{{\"type\":\"json_schema\",\"json_schema\":{{\"name\":\"agent_output\",\"schema\":{s}}}}}",
            .{raw_schema.items},
        );
    }
    // Otherwise interpret concise EDN shape `{:field :string :ok :bool :n :int :items :vec}`.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(aa);
    try out.appendSlice(aa, "{\"type\":\"json_schema\",\"json_schema\":{\"name\":\"agent_output\",\"schema\":{\"type\":\"object\",\"properties\":{");
    for (ms, 0..) |e, i| {
        if (i > 0) try out.append(aa, ',');
        try protocol.appendJsonString(aa, &out, e.key);
        const jtype = ednTypeToJsonType(e.value.asKey() orelse "string");
        try out.print(aa, ":{{\"type\":\"{s}\"}}", .{jtype});
    }
    try out.appendSlice(aa, "},\"required\":[");
    for (ms, 0..) |e, i| {
        if (i > 0) try out.append(aa, ',');
        try protocol.appendJsonString(aa, &out, e.key);
    }
    try out.appendSlice(aa, "],\"additionalProperties\":false}}}");
    return out.toOwnedSlice(aa);
}

fn ednTypeToJsonType(t: []const u8) []const u8 {
    if (std.mem.eql(u8, t, "int") or std.mem.eql(u8, t, "integer")) return "integer";
    if (std.mem.eql(u8, t, "float") or std.mem.eql(u8, t, "number")) return "number";
    if (std.mem.eql(u8, t, "bool") or std.mem.eql(u8, t, "boolean")) return "boolean";
    if (std.mem.eql(u8, t, "vec") or std.mem.eql(u8, t, "array")) return "array";
    if (std.mem.eql(u8, t, "map") or std.mem.eql(u8, t, "object")) return "object";
    return "string";
}

fn handleSpawnOrFork(ctx: EvalContext, aa: Allocator, args: []const Value, inherit_history: bool) EvalError!Value {
    if (args.len != 1 or args[0] != .map) {
        return makeErr(aa, if (inherit_history) "agent/fork expects {:task \"...\" ...}" else "agent/spawn expects {:task \"...\" ...}");
    }
    const caps = fetchCapabilities(ctx);
    const spec = (try parseAgentSpec(ctx, aa, args[0], caps)) orelse {
        return makeErr(aa, "agent spec requires non-empty :task string");
    };
    const ns: ?[]const u8 = if (spec.group_id) |gid| try aa.print("grp:{s}", .{gid}) else null;
    const child_depth: u8 = if (std.mem.eql(u8, ctx.agent_id, "main")) 1 else 2;

    const tid = ctx.engine.tasks.spawnConfigured(
        ctx.engine,
        ctx.session_id,
        spec.task,
        spec.tools_scope,
        spec.reasoning_effort,
        spec.max_steps,
        ctx.client,
        .{
            .parent_id = ctx.agent_id,
            .group_id = spec.group_id,
            .depth = child_depth,
            .inherit_history = inherit_history,
            .cache_namespace = ns,
            .thinking_budget_tokens = spec.thinking_budget_tokens,
            .latent_steps = spec.latent_steps,
            .include_entropy = spec.include_entropy,
            .response_format_json = spec.response_format_json,
            .tool_mode = spec.tool_mode,
        },
    ) catch |err| return mapSpawnErr(aa, err);
    defer ctx.gpa.free(tid);

    // CoW-clone parent VoidFS ValueStore & MediaStore for fork, or create fresh space for spawn.
    if (inherit_history) {
        ctx.vfs.forkAgentCow(ctx.agent_id, tid) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    } else {
        ctx.vfs.ensureAgent(tid) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
        };
    }
    if (spec.group_id) |gid| {
        ctx.vfs.addGroupMember(gid, tid) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    }

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = try aa.dupe(u8, tid) });
    m = try lisp.value.mapAssoc(aa, m, "mode", .{ .keyword = if (inherit_history) "fork" else "spawn" });
    if (spec.group_id) |gid| {
        m = try lisp.value.mapAssoc(aa, m, "group", .{ .string = try aa.dupe(u8, gid) });
    }
    return .{ .map = m };
}

fn handlePmap(ctx: EvalContext, aa: Allocator, args: []const Value, remaining_ms: u64) EvalError!Value {
    if (args.len < 1 or args[0] != .vec) {
        return makeErr(aa, "agent/pmap expects (agent/pmap specs [opts]) or (agent/pmap items (fn [x] {...}) [opts])");
    }
    const specs = args[0].vec;
    if (specs.len == 0) return .{ .vec = &.{} };

    const caps = fetchCapabilities(ctx);
    const hard_cap: usize = @intCast(@min(caps.max_slots, @import("tasks.zig").max_active_agents));
    var concurrency: usize = @max(@as(usize, 1), hard_cap);
    var timeout_ms: u64 = @min(remaining_ms, 60_000);
    var inherit_history = false;
    var default_group: ?[]const u8 = null;

    if (args.len >= 2 and args[1] == .map) {
        const opts = args[1].map;
        if (lisp.value.mapGet(opts, "concurrency")) |cv| {
            if (cv == .int and cv.int > 0) {
                concurrency = @min(@as(usize, @intCast(cv.int)), @max(@as(usize, 1), hard_cap));
            }
        }
        if (lisp.value.mapGet(opts, "timeout-ms")) |tv| {
            if (tv == .int and tv.int > 0) timeout_ms = @min(@as(u64, @intCast(tv.int)), remaining_ms);
        }
        if (lisp.value.mapGet(opts, "inherit-history")) |iv| {
            if (iv == .bool) inherit_history = iv.bool;
        }
        if (lisp.value.mapGet(opts, "group")) |gv| {
            if (gv == .string and gv.string.len > 0) default_group = gv.string;
        }
    }

    const results = try aa.alloc(Value, specs.len);
    var cursor: usize = 0;
    while (cursor < specs.len) {
        if (ctx.cancel_flag.load(.acquire)) return error.Cancelled;
        const batch_end = @min(specs.len, cursor + concurrency);
        const batch_len = batch_end - cursor;

        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |id| ctx.gpa.free(id);
            ids.deinit(ctx.gpa);
        }
        var id_views = try aa.alloc([]const u8, batch_len);
        var active_views: usize = 0;
        var slot_indices = try aa.alloc(usize, batch_len);
        var slot_schemas = try aa.alloc(?Value, batch_len);

        for (cursor..batch_end) |idx| {
            const parsed_opt = try parseAgentSpec(ctx, aa, specs[idx], caps);
            if (parsed_opt == null) {
                results[idx] = try makeErr(aa, "invalid pmap item spec (missing :task)");
                continue;
            }
            const sp = parsed_opt.?;
            const gid = sp.group_id orelse default_group;
            const ns: ?[]const u8 = if (gid) |g| try aa.print("grp:{s}", .{g}) else null;
            const tid = ctx.engine.tasks.spawnConfigured(
                ctx.engine,
                ctx.session_id,
                sp.task,
                sp.tools_scope,
                sp.reasoning_effort orelse "low",
                sp.max_steps,
                ctx.client,
                .{
                    .parent_id = ctx.agent_id,
                    .group_id = gid,
                    .depth = if (std.mem.eql(u8, ctx.agent_id, "main")) 1 else 2,
                    .inherit_history = inherit_history,
                    .cache_namespace = ns,
                    .thinking_budget_tokens = sp.thinking_budget_tokens,
                    .latent_steps = sp.latent_steps,
                    .include_entropy = sp.include_entropy,
                    .response_format_json = sp.response_format_json,
                    .tool_mode = sp.tool_mode orelse (if (sp.tools_scope == null) "none" else null),
                },
            ) catch |err| {
                results[idx] = try mapSpawnErr(aa, err);
                continue;
            };
            try ids.append(ctx.gpa, tid);
            id_views[active_views] = tid;
            slot_indices[active_views] = idx;
            slot_schemas[active_views] = sp.schema_val;
            active_views += 1;
        }

        if (active_views > 0) {
            _ = ctx.engine.tasks.waitMany(id_views[0..active_views], true, timeout_ms, ctx.cancel_flag);
            for (0..active_views) |bi| {
                const idx = slot_indices[bi];
                const tid = id_views[bi];
                if (ctx.cancel_flag.load(.acquire)) {
                    _ = ctx.engine.tasks.cancelCascade(tid, ctx.client);
                }
                results[idx] = try collectAgentResult(ctx, aa, tid, slot_schemas[bi]);
            }
        }
        cursor = batch_end;
    }
    return .{ .vec = results };
}

fn collectAgentResult(ctx: EvalContext, aa: Allocator, tid: []const u8, schema_opt: ?Value) EvalError!Value {
    var owned = try ctx.engine.tasks.get(tid) orelse return makeErr(aa, "agent not found");
    defer owned.deinit();
    const info = owned.info;
    const meta = ctx.engine.tasks.getMeta(tid);

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = try aa.dupe(u8, info.id) });
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = info.status == .done });
    m = try lisp.value.mapAssoc(aa, m, "status", .{ .keyword = @tagName(info.status) });
    m = try lisp.value.mapAssoc(aa, m, "steps", .{ .int = @intCast(info.steps) });
    if (info.summary) |s| {
        m = try lisp.value.mapAssoc(aa, m, "result", .{ .string = try aa.dupe(u8, s) });
        if (schema_opt) |sv| {
            // Local structured JSON parse + shape validation fallback when `:schema` was requested.
            if (lisp.value.fromJson(aa, s)) |parsed_data| {
                m = try lisp.value.mapAssoc(aa, m, "data", parsed_data);
                if (!matchesSimpleSchema(parsed_data, sv)) {
                    m = try lisp.value.mapAssoc(aa, m, "schema_valid", .{ .bool = false });
                } else {
                    m = try lisp.value.mapAssoc(aa, m, "schema_valid", .{ .bool = true });
                }
            } else |_| {
                m = try lisp.value.mapAssoc(aa, m, "schema_valid", .{ .bool = false });
            }
        }
    }
    if (info.@"error") |e| {
        m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = try aa.dupe(u8, e) });
    }
    if (meta) |mt| {
        if (mt.first_step_entropy) |e0| m = try lisp.value.mapAssoc(aa, m, "entropy", .{ .float = @floatCast(e0) });
        if (mt.mean_entropy) |em| m = try lisp.value.mapAssoc(aa, m, "mean_entropy", .{ .float = @floatCast(em) });
        m = try lisp.value.mapAssoc(aa, m, "depth", .{ .int = @intCast(mt.depth) });
    }
    return .{ .map = m };
}

fn matchesSimpleSchema(data: Value, schema: Value) bool {
    if (data != .map or schema != .map) return true;
    if (lisp.value.mapGet(schema.map, "properties") != null) return true;
    for (schema.map) |e| {
        const fv = lisp.value.mapGet(data.map, e.key) orelse return false;
        const want = e.value.asKey() orelse continue;
        if (std.mem.eql(u8, want, "string") and fv != .string) return false;
        if (std.mem.eql(u8, want, "int") and fv != .int) return false;
        if (std.mem.eql(u8, want, "bool") and fv != .bool) return false;
        if (std.mem.eql(u8, want, "vec") and fv != .vec) return false;
        if (std.mem.eql(u8, want, "map") and fv != .map) return false;
    }
    return true;
}

fn handleList(ctx: EvalContext, aa: Allocator) EvalError!Value {
    var owned = try ctx.engine.tasks.list(ctx.session_id);
    defer owned.deinit();
    const out = try aa.alloc(Value, owned.items.len);
    for (owned.items, 0..) |info, i| {
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = try aa.dupe(u8, info.id) });
        m = try lisp.value.mapAssoc(aa, m, "status", .{ .keyword = @tagName(info.status) });
        m = try lisp.value.mapAssoc(aa, m, "phase", .{ .keyword = @tagName(info.phase) });
        m = try lisp.value.mapAssoc(aa, m, "steps", .{ .int = @intCast(info.steps) });
        m = try lisp.value.mapAssoc(aa, m, "goal", .{ .string = try aa.dupe(u8, info.goal) });
        out[i] = .{ .map = m };
    }
    return .{ .vec = out };
}

fn handleStatus(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "agent/status expects (agent/status \"t-1\")");
    return try collectAgentResult(ctx, aa, args[0].string, null);
}

fn handleSend(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) {
        return makeErr(aa, "agent/send expects (agent/send \"t-1\" \"message\")");
    }
    const tid = args[0].string;
    const msg = args[1].string;
    const outcome = try ctx.engine.tasks.sendMessage(tid, msg);
    // Also mirror signed message into /void/agents/<id>/inbox if agent space exists.
    const inbox_path = try aa.print("/void/agents/{s}/inbox", .{tid});
    if (ctx.vfs.editAlloc(ctx.agent_id, inbox_path, "", msg)) |w| {
        var w_mut = w;
        w_mut.deinit(ctx.gpa);
    } else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = outcome == .delivered });
    m = try lisp.value.mapAssoc(aa, m, "outcome", .{ .keyword = @tagName(outcome) });
    return .{ .map = m };
}

fn handlePost(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 2 or args[0] != .string) {
        return makeErr(aa, "agent/post expects (agent/post \"gid\" msg)");
    }
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(aa);
    if (args[1] == .string) {
        try buf.appendSlice(aa, args[1].string);
    } else {
        try lisp.value.formatEdn(aa, args[1], &buf, 64 * 1024);
    }
    const path = try aa.print("/void/groups/{s}/board", .{args[0].string});
    var w = ctx.vfs.editAlloc(ctx.agent_id, path, "", buf.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("agent/post failed: {t}", .{err}));
    };
    defer w.deinit(ctx.gpa);
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "seq", .{ .int = @intCast(w.rev) });
    return .{ .map = m };
}

fn handleReadBoard(ctx: EvalContext, aa: Allocator, args: []const Value, now_ms: i64) EvalError!Value {
    if (args.len < 1 or args[0] != .string) {
        return makeErr(aa, "agent/read-board expects (agent/read-board \"gid\" [opts])");
    }
    const path = try aa.print("/void/groups/{s}/board", .{args[0].string});
    const raw = ctx.vfs.readAlloc(ctx.agent_id, path, null, null, now_ms) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("agent/read-board failed: {t}", .{err}));
    };
    defer ctx.gpa.free(raw);
    return .{ .string = try aa.dupe(u8, raw) };
}

fn handleAwait(ctx: EvalContext, aa: Allocator, args: []const Value, remaining_ms: u64) EvalError!Value {
    if (args.len < 1) return makeErr(aa, "agent/await expects (agent/await id|[ids] [opts])");
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(aa);
    const single = args[0] == .string;
    if (single) {
        try ids.append(aa, args[0].string);
    } else if (args[0] == .vec) {
        for (args[0].vec) |v| {
            if (v == .string) try ids.append(aa, v.string);
        }
    } else {
        return makeErr(aa, "agent/await expects string id or vector of ids");
    }
    var wait_all = true;
    var timeout_ms: u64 = @min(remaining_ms, 60_000);
    if (args.len >= 2 and args[1] == .map) {
        if (lisp.value.mapGet(args[1].map, "mode")) |mv| {
            if (mv.asKey()) |k| {
                if (std.mem.eql(u8, k, "any")) wait_all = false;
            }
        }
        if (lisp.value.mapGet(args[1].map, "timeout-ms")) |tv| {
            if (tv == .int and tv.int > 0) timeout_ms = @min(@as(u64, @intCast(tv.int)), remaining_ms);
        }
    }
    _ = ctx.engine.tasks.waitMany(ids.items, wait_all, timeout_ms, ctx.cancel_flag);
    if (ctx.cancel_flag.load(.acquire)) return error.Cancelled;
    if (single) return try collectAgentResult(ctx, aa, ids.items[0], null);
    const out = try aa.alloc(Value, ids.items.len);
    for (ids.items, 0..) |id, i| out[i] = try collectAgentResult(ctx, aa, id, null);
    return .{ .vec = out };
}

fn handleCancel(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .string) return makeErr(aa, "agent/cancel expects (agent/cancel \"t-1\")");
    const count = ctx.engine.tasks.cancelCascade(args[0].string, ctx.client);
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = count > 0 });
    m = try lisp.value.mapAssoc(aa, m, "cancelled", .{ .int = @intCast(count) });
    return .{ .map = m };
}

fn handleKvFork(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1 or args[0] != .int or args[0].int < 0) {
        return makeErr(aa, "agent/kv-fork expects (agent/kv-fork session_id_int)");
    }
    const new_id = ctx.client.forkSession(ctx.gpa, @intCast(args[0].int)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("agent/kv-fork failed: {t}", .{err}));
    };
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "session_id", .{ .int = @intCast(new_id) });
    return .{ .map = m };
}

fn handleKvMerge(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len < 1 or args[0] != .vec) {
        return makeErr(aa, "agent/kv-merge expects (agent/kv-merge [sid1 sid2] [separator])");
    }
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(aa);
    for (args[0].vec) |v| {
        if (v == .int and v.int >= 0) try ids.append(aa, @intCast(v.int));
    }
    if (ids.items.len == 0) return makeErr(aa, "agent/kv-merge requires non-empty session id vector");
    const sep: ?[]const u8 = if (args.len >= 2 and args[1] == .string) args[1].string else null;
    const merged_id = ctx.client.mergeSessions(ctx.gpa, ids.items, sep) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return makeErr(aa, try aa.print("agent/kv-merge failed: {t}", .{err}));
    };
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "session_id", .{ .int = @intCast(merged_id) });
    return .{ .map = m };
}

fn mapSpawnErr(aa: Allocator, err: anyerror) EvalError!Value {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return makeErr(aa, try aa.print("agent spawn failed: {t}", .{err}));
}

fn makeErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}
