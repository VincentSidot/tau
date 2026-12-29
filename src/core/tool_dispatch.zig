//! Tool schema assembly, `client_tools` validation, allow-list enforcement,
//! and hook/VRAM-guarded host tool execution for `core.Engine`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const tools = @import("tools");
const voidfs = @import("voidfs");
const core = @import("root.zig");
const McpBridge = core.mcp_bridge_mod.McpBridge;

const Allocator = std.mem.Allocator;

/// Arena-owned list of merged core + custom `.zon` tool summaries.
pub const OwnedToolSummaries = struct {
    arena: std.heap.ArenaAllocator,
    items: []protocol.ToolSummary,
};

/// Returns merged core + custom `.zon` tool summaries for `cwd` (caller owns arena).
pub fn listToolsForCwd(
    engine: *const core.Engine,
    gpa: Allocator,
    cwd: []const u8,
) Allocator.Error!OwnedToolSummaries {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var cfg = try engine.tools_reg.loadConfig(gpa, cwd);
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
    engine: *const core.Engine,
    gpa: Allocator,
    cwd: []const u8,
    client_tools: []const protocol.ClientToolDef,
) Allocator.Error!?[]u8 {
    if (client_tools.len == 0) return null;
    var cfg = engine.tools_reg.loadConfig(gpa, cwd) catch return null;
    defer cfg.deinit();
    const host_defs = engine.tools_reg.definitions();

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

/// Executes a host or custom `.zon` tool guarded by `pre_tool` deny hooks,
/// automatic GPU VRAM handoff, and `post_tool` notify hooks.
pub fn executeToolGuarded(
    engine: *core.Engine,
    gpa: Allocator,
    cfg: *const tools.config.LoadedConfig,
    session_id: []const u8,
    session_cwd: []const u8,
    name: []const u8,
    arguments_json: []const u8,
    client: llm.Client,
) Allocator.Error!tools.ToolResult {
    if (try engine.tools_reg.checkPreToolHooks(gpa, cfg, session_id, session_cwd, name, arguments_json)) |reason| {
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

    const tr = if (try tryExecVoidTool(engine, gpa, session_id, name, arguments_json)) |vtr|
        vtr
    else blk: {
        const host_tr = try engine.tools_reg.executeWithConfig(gpa, cfg, session_cwd, name, arguments_json);
        if (host_tr.exit_code == 0) notifyStalenessAfterHostTool(engine, gpa, session_id, name, arguments_json);
        break :blk host_tr;
    };

    if (cfg.post_tool_hooks.len > 0) {
        const post_body = try std.json.Stringify.valueAlloc(gpa, .{
            .hook = "post_tool",
            .session_id = session_id,
            .cwd = session_cwd,
            .tool = name,
            .exit_code = tr.exit_code,
        }, .{});
        defer gpa.free(post_body);
        try engine.tools_reg.runNotifyHooks(gpa, cfg.post_tool_hooks, session_cwd, post_body);
    }
    return tr;
}

/// Assembles combined OpenAI tool schemas (builtins, `.zon` custom tools, MCP, and `client_tools`).
/// Builds the `[AVAILABLE_TOOLS]` JSON schema list for a turn (`read`, `edit`, `bash`, `eval`
/// plus custom `.zon`, direct MCP, and `client_tools`). Legacy top-level orchestration tools
/// (`fork_distill`, `delegate_async`, `task_status`, `message_task`, `cancel_task`) are omitted
/// by default so multi-agent orchestration stays unified inside `eval` (`agent/*`), and are
/// re-exposed only when explicitly named in `allowed_tools` (e.g. voice mode).
pub fn buildToolSchemas(
    engine: *const core.Engine,
    gpa: Allocator,
    cfg: *const tools.config.LoadedConfig,
    bridge: *const McpBridge,
    client_tools: []const protocol.ClientToolDef,
) Allocator.Error![]llm.ToolSchema {
    return buildToolSchemasForTurn(engine, gpa, cfg, bridge, client_tools, null);
}

/// Turn-scoped variant of `buildToolSchemas` that re-exposes legacy top-level orchestration
/// tools whenever explicitly listed in `allowed_tools`.
pub fn buildToolSchemasForTurn(
    engine: *const core.Engine,
    gpa: Allocator,
    cfg: *const tools.config.LoadedConfig,
    bridge: *const McpBridge,
    client_tools: []const protocol.ClientToolDef,
    allowed_tools: ?[]const []const u8,
) Allocator.Error![]llm.ToolSchema {
    const defs = engine.tools_reg.definitions();
    var list: std.ArrayList(llm.ToolSchema) = .empty;
    errdefer list.deinit(gpa);
    for (defs) |d| {
        if (cfg.findTool(d.name) != null) continue;
        if (protocol.isReservedOrchestrationTool(d.name)) {
            if (!explicitlyNamed(allowed_tools, d.name)) continue;
        }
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
        if (entry.mode == .eval) continue;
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

fn explicitlyNamed(allowed_tools: ?[]const []const u8, name: []const u8) bool {
    const list = allowed_tools orelse return false;
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// Looks up a frontend-registered `client_tool` by name.
pub fn findClientTool(client_tools: []const protocol.ClientToolDef, name: []const u8) ?protocol.ClientToolDef {
    for (client_tools) |ct| {
        if (std.mem.eql(u8, ct.name, name)) return ct;
    }
    return null;
}

/// Returns true iff one `allowed_tools` entry (`"read"`, `"mcp_kerr_knowledge"`,
/// or server wildcard `"mcp:kerr"`) permits `name` (`#86`).
pub fn matchesAllowedEntry(allowed: []const u8, name: []const u8) bool {
    if (std.mem.startsWith(u8, allowed, "mcp:")) {
        const srv = allowed["mcp:".len..];
        if (srv.len == 0) return false;
        if (!std.mem.startsWith(u8, name, "mcp_")) return false;
        const rest = name["mcp_".len..];
        return std.mem.startsWith(u8, rest, srv) and rest.len > srv.len and rest[srv.len] == '_';
    }
    return std.mem.eql(u8, allowed, name);
}

/// Validates any `"mcp:<server>"` wildcard entries in `allowed_opt` against configured `mcp_servers`.
/// Returns the first unknown (or empty) server name, or `null` when all entries are valid (`#86`).
pub fn findUnknownAllowedMcpServer(
    allowed_opt: ?[]const []const u8,
    mcp_servers: []const tools.config.McpServerSpec,
) ?[]const u8 {
    const list = allowed_opt orelse return null;
    for (list) |entry| {
        if (!std.mem.startsWith(u8, entry, "mcp:")) continue;
        const srv = entry["mcp:".len..];
        if (srv.len == 0) return "";
        var found = false;
        for (mcp_servers) |ms| {
            if (std.mem.eql(u8, ms.name, srv)) {
                found = true;
                break;
            }
        }
        if (!found) return srv;
    }
    return null;
}

/// Expands any `"mcp:<server>"` entries in `allowed_opt` into the concrete exposed
/// MCP tool names discovered on `bridge` (for upstream Neutrino `allowed_tools` masking, `#86`).
/// Returns `null` when no expansion is needed (caller uses `allowed_opt` directly).
pub fn expandAllowedToolsForLlm(
    gpa: Allocator,
    allowed_opt: ?[]const []const u8,
    bridge: *const McpBridge,
) Allocator.Error!?[]const []const u8 {
    const list = allowed_opt orelse return null;
    var has_wildcard = false;
    for (list) |entry| {
        if (std.mem.startsWith(u8, entry, "mcp:")) {
            has_wildcard = true;
            break;
        }
    }
    if (!has_wildcard) return null;

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (list) |entry| {
        if (std.mem.startsWith(u8, entry, "mcp:")) {
            for (bridge.entries.items) |be| {
                if (be.mode == .eval) continue;
                if (matchesAllowedEntry(entry, be.exposed_name)) {
                    var dup = false;
                    for (out.items) |prev| {
                        if (std.mem.eql(u8, prev, be.exposed_name)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try out.append(gpa, be.exposed_name);
                }
            }
        } else {
            try out.append(gpa, entry);
        }
    }
    return try out.toOwnedSlice(gpa);
}

/// Returns `true` for knowledge-base write/feedback tools that are never granted
/// to private (`p-*`) threads so private sessions stay strictly read-only (`#109`).
pub fn isPrivateBlockedTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "mcp_kerr_propose") or
        std.mem.eql(u8, name, "mcp_kerr_signal");
}

/// Resolved per-turn tool schemas, `tool_mode`, and allow-lists (`#109`).
pub const ResolvedTurnTools = struct {
    schemas: []llm.ToolSchema,
    tool_mode: ?[]const u8 = null,
    /// Policy allow-list enforced by `isToolAllowed` and `eval` (may retain `"mcp:<srv>"`).
    allowed_tools: ?[]const []const u8 = null,
    /// Concrete tool names forwarded to Neutrino `allowed_tools` masking.
    llm_allowed_tools: ?[]const []const u8 = null,
    owned_allowed: ?[]const []const u8 = null,
    owned_llm_allowed: ?[]const []const u8 = null,

    /// Releases owned schema and allow-list slices.
    pub fn deinit(self: *ResolvedTurnTools, gpa: Allocator) void {
        gpa.free(self.schemas);
        if (self.owned_allowed) |oa| gpa.free(oa);
        if (self.owned_llm_allowed) |ol| gpa.free(ol);
    }
};

/// Resolves effective tool schemas, `tool_mode`, and `allowed_tools` for one turn (`#109`):
/// - Keeps legacy pre-`#109` open `chat`/`writer` threads in `tool_mode = "none"` unless overridden.
/// - Strips `mcp_kerr_propose` and `mcp_kerr_signal` on private (`p-*`) threads.
/// - Degrades cleanly to `tool_mode = "none"` with zero schemas when an allow-list
///   matches none of the turn's available direct tools (e.g. `chat`/`writer` without `kerr`).
pub fn resolveTurnTools(
    engine: *const core.Engine,
    gpa: Allocator,
    cfg: *const tools.config.LoadedConfig,
    mcp_bridge: *const McpBridge,
    refs: protocol.SessionRefs,
    req: protocol.TurnRequest,
    eff: core.modes_mod.EffectiveTurnParams,
    is_private: bool,
) Allocator.Error!ResolvedTurnTools {
    const legacy_no_tools = req.tool_mode == null and
        req.allowed_tools == null and
        refs.next_seq > 2 and
        !(refs.first_turn_tools orelse false) and
        core.modes_mod.isLegacyNoToolsMode(refs.mode);
    const is_none = legacy_no_tools or (if (eff.tool_mode) |tm| std.ascii.eqlIgnoreCase(tm, "none") else false);
    if (is_none) {
        return .{
            .schemas = try gpa.alloc(llm.ToolSchema, 0),
            .tool_mode = "none",
            .allowed_tools = null,
            .llm_allowed_tools = null,
        };
    }

    var owned_allowed: ?[]const []const u8 = null;
    errdefer if (owned_allowed) |oa| gpa.free(oa);
    var eff_allowed: ?[]const []const u8 = eff.allowed_tools;
    if (is_private) {
        if (eff.allowed_tools) |list| {
            var filtered: std.ArrayList([]const u8) = .empty;
            errdefer filtered.deinit(gpa);
            for (list) |item| {
                if (isPrivateBlockedTool(item)) continue;
                try filtered.append(gpa, item);
            }
            owned_allowed = try filtered.toOwnedSlice(gpa);
            eff_allowed = owned_allowed;
        }
    }

    const schemas = try buildToolSchemasForTurn(engine, gpa, cfg, mcp_bridge, refs.client_tools, eff_allowed);
    errdefer gpa.free(schemas);

    var owned_llm_allowed: ?[]const []const u8 = null;
    errdefer if (owned_llm_allowed) |ol| gpa.free(ol);
    var llm_allowed: ?[]const []const u8 = null;

    if (eff_allowed) |list| {
        const expanded = try expandAllowedToolsForLlm(gpa, list, mcp_bridge);
        defer if (expanded) |ea| gpa.free(ea);
        const candidates = expanded orelse list;

        var matched: std.ArrayList([]const u8) = .empty;
        errdefer matched.deinit(gpa);
        for (candidates) |name| {
            if (is_private and isPrivateBlockedTool(name)) continue;
            if (!schemaListContains(schemas, name)) continue;
            if (!sliceContainsStr(matched.items, name)) {
                try matched.append(gpa, name);
            }
        }
        if (matched.items.len == 0) {
            matched.deinit(gpa);
            gpa.free(schemas);
            if (owned_allowed) |oa| gpa.free(oa);
            return .{
                .schemas = try gpa.alloc(llm.ToolSchema, 0),
                .tool_mode = "none",
                .allowed_tools = null,
                .llm_allowed_tools = null,
            };
        }
        owned_llm_allowed = try matched.toOwnedSlice(gpa);
        llm_allowed = owned_llm_allowed;
    } else if (is_private) {
        var has_blocked = false;
        for (schemas) |s| {
            if (isPrivateBlockedTool(s.name)) {
                has_blocked = true;
                break;
            }
        }
        if (has_blocked) {
            var filtered: std.ArrayList([]const u8) = .empty;
            errdefer filtered.deinit(gpa);
            for (schemas) |s| {
                if (isPrivateBlockedTool(s.name)) continue;
                try filtered.append(gpa, s.name);
            }
            owned_llm_allowed = try filtered.toOwnedSlice(gpa);
            llm_allowed = owned_llm_allowed;
        }
    }

    return .{
        .schemas = schemas,
        .tool_mode = eff.tool_mode,
        .allowed_tools = eff_allowed,
        .llm_allowed_tools = llm_allowed,
        .owned_allowed = owned_allowed,
        .owned_llm_allowed = owned_llm_allowed,
    };
}

/// Input specification for `resolveFirstTurnPrefix`, shared by real first turns and
/// ahead-of-time mode warming (`#125`).
pub const FirstTurnPrefixInput = struct {
    cwd: []const u8,
    model: []const u8,
    mode_id: ?[]const u8 = null,
    explicit_system: ?[]const u8 = null,
    explicit_skills: []const []const u8 = &.{},
    client_tools: []const protocol.ClientToolDef = &.{},
    explicit_profile: ?[]const u8 = null,
    profile_specified: bool = false,
    explicit_reasoning_effort: ?[]const u8 = null,
    is_private: bool = false,
};

/// Arena-owned exact first-turn system messages, tool schemas, `tool_mode`,
/// `llm_allowed_tools`, and `reasoning_effort` (`#125`).
pub const FirstTurnPrefix = struct {
    arena: std.heap.ArenaAllocator,
    system_nodes: []const protocol.SessionNode,
    schemas: []const llm.ToolSchema,
    tool_mode: ?[]const u8 = null,
    llm_allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,

    /// Releases all owned arena allocations.
    pub fn deinit(self: *FirstTurnPrefix) void {
        self.arena.deinit();
    }
};

/// Single source of truth assembling the exact system messages and tools sent on a
/// real first turn (position-0 system prompt + skills, optional MCP `instructions` node,
/// full unfiltered tool schemas from `resolveTurnTools`, `tool_mode`, `llm_allowed_tools`,
/// and resolved `reasoning_effort`, `#125`). Used directly by `daemon.mode_warm` so
/// reading ahead can NEVER diverge from a real first turn.
pub fn resolveFirstTurnPrefix(
    engine: *core.Engine,
    gpa: Allocator,
    input: FirstTurnPrefixInput,
) (Allocator.Error || error{ModeNotFound})!FirstTurnPrefix {
    var owned_mode: ?core.modes_mod.OwnedMode = null;
    defer if (owned_mode) |*om| om.deinit();
    var mode_spec: ?protocol.modes.ModeSpec = null;
    if (input.explicit_system == null) {
        if (input.mode_id) |mid| {
            owned_mode = core.modes_mod.getMode(gpa, engine.tools_reg.io, engine.tools_reg.global_config_dir, mid) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.ModeNotFound,
            };
            mode_spec = owned_mode.?.mode;
        }
    }

    const mode_sys: ?[]const u8 = if (mode_spec) |ms|
        (if (ms.system_prompt.len > 0) ms.system_prompt else null)
    else
        null;
    const base_sys: []const u8 = input.explicit_system orelse mode_sys orelse protocol.default_system_prompt;
    const eff_skills: []const []const u8 = if (input.explicit_skills.len > 0)
        input.explicit_skills
    else if (mode_spec) |ms|
        ms.skills
    else
        &.{};
    const composed_sys = try tools.skills.composeSystemWithSkills(
        gpa,
        engine.tools_reg.io,
        engine.tools_reg.global_config_dir,
        input.cwd,
        base_sys,
        eff_skills,
    );
    defer if (composed_sys) |cs| gpa.free(cs);

    // Resolve profile identically to `session_routes.zig` + `core/root.zig`.
    var def_prof_owned: ?[]u8 = null;
    defer if (def_prof_owned) |dp| gpa.free(dp);
    const prof_id: ?[]const u8 = if (input.profile_specified)
        input.explicit_profile
    else if (mode_spec != null and mode_spec.?.profile != null)
        mode_spec.?.profile
    else blk: {
        def_prof_owned = try core.modes_mod.getDefaultProfile(gpa, engine.tools_reg.io, engine.tools_reg.global_config_dir, input.model);
        break :blk def_prof_owned;
    };
    var owned_profile: ?core.modes_mod.OwnedProfile = if (prof_id) |pid|
        core.modes_mod.getProfile(gpa, engine.tools_reg.io, engine.tools_reg.global_config_dir, input.model, pid) catch null
    else
        null;
    defer if (owned_profile) |*op| op.deinit();

    const turn_req: protocol.TurnRequest = .{
        .content = "",
        .reasoning_effort = input.explicit_reasoning_effort,
    };
    const eff = core.modes_mod.resolveTurnParams(
        turn_req,
        if (owned_profile) |op| op.profile else null,
        mode_spec,
    );

    // Load tools & MCP pool identically to `core/root.zig` (runs for ALL modes, Imagine, and private threads!).
    var cfg = try engine.tools_reg.loadConfig(gpa, input.cwd);
    defer cfg.deinit();
    var mcp_bridge = try McpBridge.fromPoolWithContext(gpa, &engine.mcp_pool, cfg.mcp_servers, input.cwd, .{
        .model = input.model,
        .allow_reload = true,
    });
    defer mcp_bridge.deinit(gpa);

    const synth_refs: protocol.SessionRefs = .{
        .head = "n1",
        .pinned = "n1",
        .active_branch = "main",
        .next_seq = 2,
        .cwd = input.cwd,
        .model = input.model,
        .neutrino_ns = "",
        .created_ts = 0,
        .mode = if (input.explicit_system == null) input.mode_id else null,
        .client_tools = input.client_tools,
    };
    var resolved = try resolveTurnTools(engine, gpa, &cfg, &mcp_bridge, synth_refs, turn_req, eff, input.is_private);
    defer resolved.deinit(gpa);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    // System nodes: n1 (composed system prompt) + optional n2 (MCP instructions), matching `core/root.zig`.
    var nodes_list: std.ArrayList(protocol.SessionNode) = .empty;
    errdefer nodes_list.deinit(a);
    try nodes_list.append(a, .{
        .id = "n1",
        .kind = .system,
        .content = try a.dupe(u8, composed_sys orelse base_sys),
    });
    if (mcp_bridge.instructions.items.len > 0) {
        try nodes_list.append(a, .{
            .id = "n2",
            .kind = .system,
            .content = try a.dupe(u8, mcp_bridge.instructions.items),
        });
    }

    var schemas_dup = try a.alloc(llm.ToolSchema, resolved.schemas.len);
    for (resolved.schemas, 0..) |sc, i| {
        schemas_dup[i] = .{
            .name = try a.dupe(u8, sc.name),
            .description = try a.dupe(u8, sc.description),
            .parameters_json = try a.dupe(u8, sc.parameters_json),
        };
    }

    var allowed_dup: ?[]const []const u8 = null;
    if (resolved.llm_allowed_tools) |al| {
        const list = try a.alloc([]const u8, al.len);
        for (al, 0..) |name, i| list[i] = try a.dupe(u8, name);
        allowed_dup = list;
    }

    const eff_reasoning: ?[]const u8 = if (eff.reasoning_effort) |re| blk: {
        if (re.len == 0) break :blk null;
        const resolved_re: []const u8 = if (std.mem.eql(u8, re, "auto")) "low" else re;
        break :blk try a.dupe(u8, resolved_re);
    } else null;

    const sys_nodes_owned = try nodes_list.toOwnedSlice(a);
    const tool_mode_dup = if (resolved.tool_mode) |tm| try a.dupe(u8, tm) else null;
    return .{
        .arena = arena,
        .system_nodes = sys_nodes_owned,
        .schemas = schemas_dup,
        .tool_mode = tool_mode_dup,
        .llm_allowed_tools = allowed_dup,
        .reasoning_effort = eff_reasoning,
    };
}

fn schemaListContains(schemas: []const llm.ToolSchema, name: []const u8) bool {
    for (schemas) |s| {
        if (std.mem.eql(u8, s.name, name)) return true;
    }
    return false;
}

fn sliceContainsStr(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// Returns true iff `name` is permitted to execute under the turn's `tool_mode`
/// and `allowed_tools` policy (defense-in-depth independent of server-side logit masking).
pub fn isToolAllowed(tool_mode: ?[]const u8, allowed_tools: ?[]const []const u8, name: []const u8) bool {
    if (tool_mode) |tm| {
        if (std.mem.eql(u8, tm, "none")) return false;
    }
    if (allowed_tools) |list| {
        for (list) |allowed| {
            if (matchesAllowedEntry(allowed, name)) return true;
        }
        return false;
    }
    return true;
}

fn tryExecVoidTool(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!?tools.ToolResult {
    if (std.mem.eql(u8, name, "read")) {
        const ReadArgs = struct { path: []const u8, offset: ?usize = null, limit: ?usize = null };
        const parsed = std.json.parseFromSlice(ReadArgs, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        if (!voidfs.isVoidPath(parsed.value.path)) return null;
        const vfs = try engine.workspaces.getOrCreate(session_id);
        const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(engine.tools_reg.io, .real).toNanoseconds(), std.time.ns_per_ms));
        const end_line: ?usize = if (parsed.value.offset != null or parsed.value.limit != null)
            @max(@as(usize, 1), parsed.value.offset orelse 1) + @max(@as(usize, 1), parsed.value.limit orelse 200) - 1
        else
            null;
        const txt = vfs.readAlloc("main", parsed.value.path, parsed.value.offset, end_line, now_ms) catch |err| {
            return .{ .output = try gpa.print("error: cannot read '{s}': {t} (hint: read \"/void\" or \"/void/manual/void\")", .{ parsed.value.path, err }), .exit_code = 1 };
        };
        return .{ .output = txt, .exit_code = 0 };
    }
    if (std.mem.eql(u8, name, "edit")) {
        const EditArgs = struct { path: []const u8, old_text: []const u8, new_text: []const u8 };
        const parsed = std.json.parseFromSlice(EditArgs, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        if (!voidfs.isVoidPath(parsed.value.path)) return null;
        const vfs = try engine.workspaces.getOrCreate(session_id);
        var w = vfs.editAlloc("main", parsed.value.path, parsed.value.old_text, parsed.value.new_text) catch |err| {
            return .{ .output = try gpa.print("error: cannot edit '{s}': {t} (writable: /void/self/scratch/*, /void/agents/<id>/inbox, /void/groups/<gid>/board|shared/*)", .{ parsed.value.path, err }), .exit_code = 1 };
        };
        defer w.deinit(gpa);
        return .{
            .output = try gpa.print("wrote {d} bytes to {s} (rev={d})", .{ w.bytes, w.normalized_path, w.rev }),
            .exit_code = 0,
        };
    }
    return null;
}

fn notifyStalenessAfterHostTool(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
) void {
    const vfs = engine.workspaces.getOrCreate(session_id) catch return;
    if (std.mem.eql(u8, name, "edit")) {
        const PathOnly = struct { path: []const u8 };
        const parsed = std.json.parseFromSlice(PathOnly, gpa, arguments_json, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        vfs.notifyFileModified(parsed.value.path);
    } else if (std.mem.eql(u8, name, "bash")) {
        vfs.notifyPostBash();
    }
}

/// Resolved per-turn model-only metadata (`note` + `dictated` spans, `#70`, `#85`).
pub const ResolvedTurnMeta = struct {
    note: ?[]const u8 = null,
    dictated: ?[]const protocol.DictatedSpan = null,
    owned_note: ?[]u8 = null,
    owned_dictated: ?[]protocol.DictatedSpan = null,

    /// Releases any inherited owned copies.
    pub fn deinit(self: *ResolvedTurnMeta, gpa: Allocator) void {
        if (self.owned_note) |n| gpa.free(n);
        if (self.owned_dictated) |d| gpa.free(d);
    }
};

/// Resolves per-turn `note` (`#70`) and `dictated` spans (`#85`):
/// - Explicit `req.note` / `req.dictated` always win.
/// - On retry/edit via `from_node_id`: `note` inherits from the source node when omitted;
///   `dictated` inherits when `content` is unchanged (retry) and resets on edited content unless supplied.
pub fn resolveTurnMeta(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    req: protocol.TurnRequest,
) Allocator.Error!ResolvedTurnMeta {
    var out: ResolvedTurnMeta = .{};
    errdefer out.deinit(gpa);

    if (req.note) |raw_note| {
        const tr = std.mem.trim(u8, raw_note, " \t\r\n");
        if (tr.len > 0) out.note = tr;
    }
    if (req.dictated) |ds| {
        if (ds.len > 0) out.dictated = ds;
    }

    const need_note = req.note == null;
    const need_dictated = req.dictated == null;
    if (req.from_node_id) |src_nid| {
        if (need_note or need_dictated) {
            if (engine.store.loadAllNodes(session_id)) |all_val| {
                var all_nodes = all_val;
                defer all_nodes.deinit();
                for (all_nodes.nodes) |n| {
                    if (!std.mem.eql(u8, n.id, src_nid)) continue;
                    if (need_note) {
                        if (n.note) |old_note| {
                            const tr = std.mem.trim(u8, old_note, " \t\r\n");
                            if (tr.len > 0) {
                                out.owned_note = try gpa.dupe(u8, tr);
                                out.note = out.owned_note;
                            }
                        }
                    }
                    if (need_dictated) {
                        // Retry (identical content) keeps prior dictated spans; an edit with new content uses only its own.
                        if (n.dictated) |old_ds| {
                            if (old_ds.len > 0 and std.mem.eql(u8, n.content orelse "", req.content)) {
                                out.owned_dictated = try gpa.dupe(protocol.DictatedSpan, old_ds);
                                out.dictated = out.owned_dictated;
                            }
                        }
                    }
                    break;
                }
            } else |err| {
                std.log.scoped(.core).debug("failed loading nodes for from_node_id inheritance: {t}", .{err});
            }
        }
    }

    // Consume one-shot `cwd` change notice into the model-only `note` field (never into user `content`, `#87`).
    if (engine.store.loadRefs(session_id)) |refs_val| {
        var refs = refs_val;
        defer refs.deinit();
        if (refs.refs.cwd_notice_pending orelse false) {
            const cwd_msg = try gpa.print("The working folder is now {s}.", .{refs.refs.cwd});
            errdefer gpa.free(cwd_msg);
            if (out.note) |prev| {
                const merged = try gpa.print("{s}\n{s}", .{ prev, cwd_msg });
                gpa.free(cwd_msg);
                if (out.owned_note) |old| gpa.free(old);
                out.owned_note = merged;
                out.note = merged;
            } else {
                out.owned_note = cwd_msg;
                out.note = cwd_msg;
            }
            engine.store.patchMetadata(session_id, .{ .cwd_notice_pending = .clear }) catch |err| {
                std.log.scoped(.core).debug("clearing cwd_notice_pending skipped: {t}", .{err});
            };
        }
    } else |err| {
        std.log.scoped(.core).debug("checking cwd_notice_pending skipped: {t}", .{err});
    }

    return out;
}

/// Resolves the model-only `note` for a user turn: uses explicit `req.note` when provided,
/// otherwise inherits the prior node's `note` when retrying/editing via `req.from_node_id` (`#70`).
pub fn resolveTurnNote(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    req: protocol.TurnRequest,
    owned_out: *?[]u8,
) Allocator.Error!?[]const u8 {
    if (req.note) |raw_note| {
        const tr = std.mem.trim(u8, raw_note, " \t\r\n");
        return if (tr.len > 0) tr else null;
    }
    const src_nid = req.from_node_id orelse return null;
    var all_nodes = engine.store.loadAllNodes(session_id) catch |err| {
        std.log.scoped(.core).debug("failed loading nodes for from_node_id note inheritance: {t}", .{err});
        return null;
    };
    defer all_nodes.deinit();
    for (all_nodes.nodes) |n| {
        if (std.mem.eql(u8, n.id, src_nid)) {
            if (n.note) |old_note| {
                const tr = std.mem.trim(u8, old_note, " \t\r\n");
                if (tr.len > 0) {
                    owned_out.* = try gpa.dupe(u8, tr);
                    return owned_out.*;
                }
            }
            return null;
        }
    }
    return null;
}

/// Resolves `media:<file>` sidecar references on `nodes` into lightweight
/// `neutrino://media/<sha256>` handles (when Neutrino `#159` advertises `vision.media_refs`),
/// `file://` URIs, or inline `data:` URIs.
/// Zero allocation and zero capability RPC when no node carries a `media:` ref.
pub fn resolveNodesForLlm(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    nodes: []const protocol.SessionNode,
    client: llm.Client,
) store.Error!store.media.ResolvedNodes {
    var has_ref = false;
    outer: for (nodes) |n| {
        for (n.images) |u| {
            if (store.media.isMediaRef(u)) {
                has_ref = true;
                break :outer;
            }
        }
    }
    if (!has_ref) return .{ .nodes = nodes };

    const caps: llm.Capabilities = if (client.fetchCapabilities(gpa)) |raw| blk: {
        defer gpa.free(raw);
        break :blk llm.parseCapabilities(gpa, raw);
    } else .{};

    var client_copy = client;
    const uploader_bridge = struct {
        fn ensure(ctx: *anyopaque, alloc: Allocator, sha256_hex: []const u8, raw_bytes: []const u8) bool {
            const c: *const llm.Client = @ptrCast(@alignCast(ctx));
            return c.ensureMedia(alloc, sha256_hex, raw_bytes);
        }
    };
    const uploader: ?store.media.MediaUploader = if (caps.vision_media_refs and client.ensureMediaFn != null)
        .{ .ctx = @ptrCast(&client_copy), .ensureFn = uploader_bridge.ensure }
    else
        null;

    return engine.store.resolveNodesForLlm(gpa, session_id, nodes, .{
        .prefer_file_url = caps.vision_file_urls,
        .media_uploader = uploader,
    });
}
