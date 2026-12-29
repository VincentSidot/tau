//! Persistent lazy-connect daemon-lifetime MCP stdio server pool (`#24`).
//! Keeps configured MCP child processes alive across turns, sessions, and sub-agents
//! instead of respawning per turn, automatically reconnects once if a child crashes,
//! and cleanly terminates all children on `Engine.deinit()` / `Daemon.deinit()`.

const std = @import("std");
const protocol = @import("protocol");
const tools = @import("tools");
const mcp = @import("mcp");
const mcp_coerce = @import("mcp_coerce.zig");

const log = std.log.scoped(.mcp);
const Allocator = std.mem.Allocator;

/// Session attribution passed to `tools/call` when an MCP server opts in via `.source` (`#62`).
/// Private sessions (`p-*`) never emit `_meta`, and session titles are never included.
pub const CallContext = struct {
    session_id: []const u8 = "",
    model: []const u8 = "",
};

/// Optional callback fired right before `McpPool` starts/reloads an MCP server (`#100`).
pub const StartProgressHook = struct {
    ctx: *anyopaque,
    onStartingFn: *const fn (ctx: *anyopaque, server_name: []const u8) void,
};

/// Options controlling `McpPool.syncAndSnapshotOpts` (`#62`, `#100`).
pub const SnapshotOptions = struct {
    /// When `true` (e.g. a new session or post-compaction), stale servers are
    /// re-initialized before snapshotting. Running sessions pass `false` so
    /// their instructions and prompt KV cache stay unchanged.
    allow_reload: bool = true,
    /// Optional hook notified before starting/reloading an MCP server (`stage = "tools"`, `#100`).
    on_server_start: ?StartProgressHook = null,
};

/// Formats `params._meta` JSON for a session-attributed MCP `tools/call` (`#62`).
/// Returns `null` when `source_key` is empty, `ctx.session_id` is empty, or the
/// session is private (`p-*`).
pub fn buildSourceMetaJson(gpa: Allocator, source_key: ?[]const u8, ctx: CallContext) Allocator.Error!?[]u8 {
    const sk = source_key orelse return null;
    if (sk.len == 0 or ctx.session_id.len == 0) return null;
    if (protocol.isPrivateSessionId(ctx.session_id)) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '{');
    try protocol.appendJsonString(gpa, &out, sk);
    try out.appendSlice(gpa, ":{\"kind\":\"tau-session\",\"id\":");
    try protocol.appendJsonString(gpa, &out, ctx.session_id);
    try out.appendSlice(gpa, ",\"model\":");
    try protocol.appendJsonString(gpa, &out, ctx.model);
    try out.appendSlice(gpa, "}}");
    return try out.toOwnedSlice(gpa);
}

/// Cached tool catalog entry discovered from a pooled MCP server.
pub const PoolToolEntry = struct {
    exposed_name: []u8,
    server_name: []u8,
    remote_name: []u8,
    description: []u8,
    schema_json: []u8,
    mode: tools.config.McpMode,

    fn deinit(self: *PoolToolEntry, gpa: Allocator) void {
        gpa.free(self.exposed_name);
        gpa.free(self.server_name);
        gpa.free(self.remote_name);
        gpa.free(self.description);
        gpa.free(self.schema_json);
    }
};

/// Live status of one configured MCP server reported by `GET /mcp` (`#86`).
pub const ServerState = enum {
    ready,
    asleep,
    failed,

    /// Wire string representation.
    pub fn asStr(self: ServerState) []const u8 {
        return switch (self) {
            .ready => "ready",
            .asleep => "asleep",
            .failed => "failed",
        };
    }
};

/// One sanitized MCP tool entry returned by `GET /mcp` (`#86`).
pub const PublicToolSummary = struct {
    name: []const u8,
    description: []const u8,
};

/// One sanitized MCP server entry returned by `GET /mcp` (zero secrets/exec/env/paths, `#86`).
pub const PublicServerInfo = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mode: []const u8,
    state: []const u8,
    @"error": ?[]const u8 = null,
    tools: []const PublicToolSummary = &.{},
};

/// Arena-owned list of sanitized MCP server summaries for `GET /mcp` (`#86`).
pub const OwnedMcpInspection = struct {
    arena: std.heap.ArenaAllocator,
    servers: []PublicServerInfo,
    changed: bool = false,

    /// Releases all arena memory.
    pub fn deinit(self: *OwnedMcpInspection) void {
        self.arena.deinit();
    }
};

/// Options for `McpPool.inspectServers` (`#86`).
pub const InspectOptions = struct {
    /// When `true`, starts asleep/stale servers with per-server `timeout_ms`.
    start_missing: bool = false,
    /// Per-server startup & discovery timeout in milliseconds.
    timeout_ms: u64 = 5000,
};

/// Optional daemon hook notified whenever MCP server state or catalog changes (`#86`).
pub const EventHook = struct {
    ctx: *anyopaque,
    onChangedFn: *const fn (ctx: *anyopaque, reason: []const u8, server_name: ?[]const u8) void,
};

const PooledServer = struct {
    key: []u8,
    name: []u8,
    cwd: []u8,
    exec: [][]u8,
    mode: tools.config.McpMode,
    source_meta_key: ?[]u8 = null,
    /// Per-server mutex serializing RPCs & re-initialization without blocking
    /// other servers or `markReload()` (`#62`).
    call_mu: std.Io.Mutex = .init,
    client: ?mcp.Client = null,
    title: ?[]u8 = null,
    description: ?[]u8 = null,
    last_error: ?[]u8 = null,
    instructions: ?[]u8 = null,
    instructions_rev: ?[]u8 = null,
    tools: std.ArrayList(PoolToolEntry) = .empty,
    resources_subscribe: bool = false,
    resources: std.ArrayList(mcp.ResourceInfo) = .empty,
    resources_dirty: bool = false,
    resources_list_dirty: bool = false,
    discovered: bool = false,
    needs_reload: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reconnect_count: u32 = 0,
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    fn retain(self: *PooledServer) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    fn release(self: *PooledServer, gpa: Allocator) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.deinit(gpa);
            gpa.destroy(self);
        }
    }

    fn deinit(self: *PooledServer, gpa: Allocator) void {
        if (self.client) |*c| c.deinit();
        if (self.title) |t| gpa.free(t);
        if (self.description) |d| gpa.free(d);
        if (self.last_error) |e| gpa.free(e);
        if (self.instructions) |ins| gpa.free(ins);
        if (self.instructions_rev) |rev| gpa.free(rev);
        if (self.source_meta_key) |sk| gpa.free(sk);
        for (self.tools.items) |*t| t.deinit(gpa);
        self.tools.deinit(gpa);
        for (self.resources.items) |*r| r.deinit(gpa);
        self.resources.deinit(gpa);
        for (self.exec) |arg| gpa.free(arg);
        gpa.free(self.exec);
        gpa.free(self.cwd);
        gpa.free(self.name);
        gpa.free(self.key);
    }
};

/// Lightweight snapshot of pooled MCP entries, instructions, and subscribed resource lists for a turn.
pub const TurnMcpSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []PoolToolEntry,
    instructions: []const u8,
    /// Current resources for every server advertising `capabilities.resources.subscribe` (`#110`).
    server_resources: []protocol.mcp_notice.ServerResourcesSnapshot = &.{},
    /// Subset of `server_resources` for servers that contributed non-empty `instructions` (`#110`).
    initial_resources: []protocol.mcp_notice.ServerResourcesSnapshot = &.{},

    /// Releases arena memory (underlying live MCP connections remain in `McpPool`).
    pub fn deinit(self: *TurnMcpSnapshot) void {
        self.arena.deinit();
    }
};

/// Thread-safe persistent pool of MCP stdio servers owned by `core.Engine`.
pub const McpPool = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    servers: std.ArrayList(*PooledServer) = .empty,
    event_hook: ?EventHook = null,

    /// Initializes an empty MCP server pool.
    pub fn init(gpa: Allocator, io: std.Io) McpPool {
        return .{ .gpa = gpa, .io = io };
    }

    /// Installs an optional lifecycle change callback for `/events` (`#86`).
    pub fn setEventHook(self: *McpPool, hook: ?EventHook) void {
        self.mu.lockUncancelable(self.io);
        self.event_hook = hook;
        self.mu.unlock(self.io);
    }

    fn emitChanged(self: *McpPool, reason: []const u8, server_name: ?[]const u8) void {
        self.mu.lockUncancelable(self.io);
        const hook = self.event_hook;
        self.mu.unlock(self.io);
        if (hook) |h| h.onChangedFn(h.ctx, reason, server_name);
    }

    /// Terminates every live MCP stdio child process and frees all pool state.
    pub fn deinit(self: *McpPool) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.servers.items) |s| s.release(self.gpa);
        self.servers.deinit(self.gpa);
    }

    /// Stops and removes any pooled server that belongs to the global scope or `cwd`
    /// and is no longer present in `specs` (`#99`). In-flight calls finish cleanly
    /// before the child process is terminated and the struct is freed.
    pub fn pruneRemovedServers(
        self: *McpPool,
        specs: []const tools.config.McpServerSpec,
        cwd: []const u8,
    ) Allocator.Error!usize {
        var active_keys: std.ArrayList([]u8) = .empty;
        defer {
            for (active_keys.items) |k| self.gpa.free(k);
            active_keys.deinit(self.gpa);
        }
        try active_keys.ensureTotalCapacity(self.gpa, specs.len);
        for (specs) |spec| {
            const eff_cwd: []const u8 = switch (spec.scope) {
                .global => "",
                .cwd => cwd,
            };
            try active_keys.append(self.gpa, try makeServerKey(self.gpa, spec, eff_cwd));
        }

        var removed: std.ArrayList(*PooledServer) = .empty;
        defer removed.deinit(self.gpa);

        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            var i: usize = 0;
            while (i < self.servers.items.len) {
                const srv = self.servers.items[i];
                const in_scope = (srv.cwd.len == 0) or std.mem.eql(u8, srv.cwd, cwd);
                if (!in_scope) {
                    i += 1;
                    continue;
                }
                var still_configured = false;
                for (active_keys.items) |ak| {
                    if (std.mem.eql(u8, srv.key, ak)) {
                        still_configured = true;
                        break;
                    }
                }
                if (still_configured) {
                    i += 1;
                    continue;
                }
                _ = self.servers.orderedRemove(i);
                removed.append(self.gpa, srv) catch {
                    self.servers.append(self.gpa, srv) catch srv.release(self.gpa);
                    return error.OutOfMemory;
                };
            }
        }

        for (removed.items) |srv| {
            srv.call_mu.lockUncancelable(self.io);
            if (srv.client) |*c| {
                c.deinit();
                srv.client = null;
            }
            srv.call_mu.unlock(self.io);
            self.emitChanged("removed", srv.name);
            srv.release(self.gpa);
        }
        return removed.items.len;
    }

    /// Marks every pooled instance named `server_name` to re-initialize before the next
    /// new session without interrupting any calls currently in progress (`#62`).
    /// Returns the number of matching pooled server instances marked.
    pub fn markReload(self: *McpPool, server_name: []const u8) usize {
        var marked: usize = 0;
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (self.servers.items) |srv| {
                if (std.mem.eql(u8, srv.name, server_name)) {
                    srv.needs_reload.store(true, .release);
                    marked += 1;
                }
            }
        }
        if (marked > 0) self.emitChanged("reload", server_name);
        return marked;
    }

    /// Inspects configured MCP servers for `cwd` without starting asleep servers unless
    /// `opts.start_missing` is `true` (in which case missing servers start concurrently
    /// with per-server `opts.timeout_ms`, `#86`). Never exposes `exec`, `env`, or paths.
    pub fn inspectServers(
        self: *McpPool,
        gpa: Allocator,
        specs: []const tools.config.McpServerSpec,
        cwd: []const u8,
        opts: InspectOptions,
    ) Allocator.Error!OwnedMcpInspection {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const pruned = try self.pruneRemovedServers(specs, cwd);
        var changed = pruned > 0;
        if (opts.start_missing and specs.len > 0) {
            const StartJob = struct {
                pool: *McpPool,
                srv: *PooledServer,
                timeout_ms: u64,
                did_change: std.atomic.Value(bool) = .init(false),

                fn run(job: *@This()) void {
                    job.srv.call_mu.lockUncancelable(job.pool.io);
                    defer job.srv.call_mu.unlock(job.pool.io);
                    if (job.srv.client != null and job.srv.discovered and !job.srv.needs_reload.load(.acquire)) return;
                    job.pool.connectAndDiscoverWithTimeoutLocked(job.srv, job.timeout_ms) catch |err| {
                        log.warn("mcp start '{s}' failed: {t}", .{ job.srv.name, err });
                    };
                    job.did_change.store(true, .release);
                }
            };

            const jobs = try a.alloc(StartJob, specs.len);
            const threads = try a.alloc(?std.Thread, specs.len);
            var spawned: usize = 0;
            errdefer {
                for (threads[0..spawned]) |th_opt| if (th_opt) |th| th.join();
                for (jobs[0..spawned]) |j| j.srv.release(self.gpa);
            }
            for (specs, 0..) |spec, i| {
                const srv = try self.ensureServer(spec, cwd);
                srv.call_mu.lockUncancelable(self.io);
                srv.mode = spec.mode;
                srv.call_mu.unlock(self.io);
                jobs[i] = .{ .pool = self, .srv = srv, .timeout_ms = opts.timeout_ms };
                threads[i] = std.Thread.spawn(.{}, StartJob.run, .{&jobs[i]}) catch blk: {
                    StartJob.run(&jobs[i]);
                    break :blk null;
                };
                spawned = i + 1;
            }
            for (threads) |th_opt| {
                if (th_opt) |th| th.join();
            }
            for (jobs) |*j| {
                if (j.did_change.load(.acquire)) changed = true;
                j.srv.release(self.gpa);
            }
        }

        const out = try a.alloc(PublicServerInfo, specs.len);
        for (specs, 0..) |spec, i| {
            const effective_cwd: []const u8 = switch (spec.scope) {
                .global => "",
                .cwd => cwd,
            };
            const srv_opt = try self.findExistingServer(spec, effective_cwd);
            defer if (srv_opt) |srv| srv.release(self.gpa);
            var state: ServerState = .asleep;
            var title_opt: ?[]const u8 = spec.title;
            var desc_opt: ?[]const u8 = spec.description;
            var err_opt: ?[]const u8 = null;
            var pub_tools: []PublicToolSummary = &.{};

            if (srv_opt) |srv| {
                srv.call_mu.lockUncancelable(self.io);
                defer srv.call_mu.unlock(self.io);
                if (srv.client != null and srv.discovered) {
                    state = .ready;
                } else if (srv.last_error != null) {
                    state = .failed;
                    err_opt = try a.dupe(u8, srv.last_error.?);
                }
                if (title_opt == null and srv.title != null) title_opt = try a.dupe(u8, srv.title.?);
                if (desc_opt == null and srv.description != null) desc_opt = try a.dupe(u8, srv.description.?);
                if (srv.tools.items.len > 0) {
                    const list = try a.alloc(PublicToolSummary, srv.tools.items.len);
                    for (srv.tools.items, 0..) |t, ti| {
                        list[ti] = .{
                            .name = try a.dupe(u8, t.exposed_name),
                            .description = try a.dupe(u8, t.description),
                        };
                    }
                    pub_tools = list;
                }
            }

            out[i] = .{
                .name = try a.dupe(u8, spec.name),
                .title = if (title_opt) |t| try a.dupe(u8, t) else null,
                .description = if (desc_opt) |d| try a.dupe(u8, d) else null,
                .mode = @tagName(spec.mode),
                .state = state.asStr(),
                .@"error" = err_opt,
                .tools = pub_tools,
            };
        }

        return .{ .arena = arena, .servers = out, .changed = changed };
    }

    /// Ensures every configured server in `specs` is registered and discovered lazily,
    /// returning an arena-owned catalog snapshot for schema assembly & `eval`.
    pub fn syncAndSnapshot(
        self: *McpPool,
        gpa: Allocator,
        specs: []const tools.config.McpServerSpec,
        cwd: []const u8,
    ) Allocator.Error!TurnMcpSnapshot {
        return self.syncAndSnapshotOpts(gpa, specs, cwd, .{ .allow_reload = true });
    }

    /// Ensures configured servers are discovered and optionally reloads stale ones (`#62`).
    pub fn syncAndSnapshotOpts(
        self: *McpPool,
        gpa: Allocator,
        specs: []const tools.config.McpServerSpec,
        cwd: []const u8,
        opts: SnapshotOptions,
    ) Allocator.Error!TurnMcpSnapshot {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var entries: std.ArrayList(PoolToolEntry) = .empty;
        errdefer entries.deinit(a);
        var inst_buf: std.ArrayList(u8) = .empty;
        errdefer inst_buf.deinit(a);
        var srv_res_list: std.ArrayList(protocol.mcp_notice.ServerResourcesSnapshot) = .empty;
        errdefer srv_res_list.deinit(a);
        var init_res_list: std.ArrayList(protocol.mcp_notice.ServerResourcesSnapshot) = .empty;
        errdefer init_res_list.deinit(a);

        _ = try self.pruneRemovedServers(specs, cwd);

        for (specs) |spec| {
            const srv = try self.ensureServer(spec, cwd);
            defer srv.release(self.gpa);
            srv.call_mu.lockUncancelable(self.io);
            defer srv.call_mu.unlock(self.io);

            srv.mode = spec.mode;
            try self.syncSourceMetaKeyLocked(srv, spec.source);
            if (srv.client) |*c| {
                c.pollNotifications();
                if (c.takeToolsListChanged()) srv.needs_reload.store(true, .release);
                const r_upd = c.takeResourcesUpdated();
                const r_lst = c.takeResourcesListChanged();
                if (r_upd or r_lst) {
                    srv.needs_reload.store(true, .release);
                    srv.resources_dirty = true;
                    if (r_lst) srv.resources_list_dirty = true;
                }
            }

            if (!srv.discovered or (opts.allow_reload and srv.needs_reload.load(.acquire))) {
                if (opts.on_server_start) |hook| hook.onStartingFn(hook.ctx, srv.name);
                self.connectAndDiscoverLocked(srv) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn("mcp pool server '{s}' connect failed: {t}", .{ srv.name, err });
                        if (!srv.discovered) continue;
                    },
                };
            } else if (srv.resources_dirty and srv.resources_subscribe and srv.client != null) {
                try self.refreshServerResourcesLocked(srv);
            }
            if (srv.instructions) |ins| {
                if (ins.len > 0) {
                    if (inst_buf.items.len > 0) try inst_buf.appendSlice(a, "\n\n");
                    try inst_buf.print(a, "[MCP:{s} instructions]\n{s}", .{ srv.name, ins });
                }
            }
            if (srv.resources_subscribe) {
                const res_snap = try a.alloc(protocol.mcp_notice.ResourceSnapshot, srv.resources.items.len);
                for (srv.resources.items, 0..) |r, ri| {
                    res_snap[ri] = .{
                        .uri = try a.dupe(u8, r.uri),
                        .name = try a.dupe(u8, r.name),
                        .title = if (r.displayTitle()) |t| try a.dupe(u8, t) else null,
                        .last_modified = if (r.last_modified) |lm| try a.dupe(u8, lm) else null,
                    };
                }
                const entry_snap: protocol.mcp_notice.ServerResourcesSnapshot = .{
                    .server = try a.dupe(u8, srv.name),
                    .resources = res_snap,
                };
                try srv_res_list.append(a, entry_snap);
                if (srv.instructions) |ins| {
                    if (ins.len > 0) try init_res_list.append(a, entry_snap);
                }
            }
            for (srv.tools.items) |t| {
                try entries.append(a, .{
                    .exposed_name = try a.dupe(u8, t.exposed_name),
                    .server_name = try a.dupe(u8, t.server_name),
                    .remote_name = try a.dupe(u8, t.remote_name),
                    .description = try a.dupe(u8, t.description),
                    .schema_json = try a.dupe(u8, t.schema_json),
                    .mode = srv.mode,
                });
            }
        }
        return .{
            .arena = arena,
            .entries = try entries.toOwnedSlice(a),
            .instructions = try inst_buf.toOwnedSlice(a),
            .server_resources = try srv_res_list.toOwnedSlice(a),
            .initial_resources = try init_res_list.toOwnedSlice(a),
        };
    }

    /// Calls `exposed_name` (`mcp_<srv>_<tool>`) via the pooled connection, retrying
    /// once with an automatic reconnect if the stdio child crashed.
    pub fn callTool(
        self: *McpPool,
        gpa: Allocator,
        exposed_name: []const u8,
        arguments_json: []const u8,
    ) Allocator.Error!tools.ToolResult {
        return self.callToolWithContext(gpa, exposed_name, arguments_json, .{});
    }

    /// Calls `exposed_name` with optional session attribution `_meta` and tracks
    /// `result._meta["<server>/instructions_rev"]` & `notifications/tools/list_changed` (`#62`).
    pub fn callToolWithContext(
        self: *McpPool,
        gpa: Allocator,
        exposed_name: []const u8,
        arguments_json: []const u8,
        call_ctx: CallContext,
    ) Allocator.Error!tools.ToolResult {
        var cands: [32]*PooledServer = undefined;
        var cand_len: usize = 0;
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (self.servers.items) |srv| {
                if (cand_len >= cands.len) break;
                if (matchesExposedPrefix(exposed_name, srv.name)) {
                    srv.retain();
                    cands[cand_len] = srv;
                    cand_len += 1;
                }
            }
        }
        defer {
            for (cands[0..cand_len]) |srv| srv.release(self.gpa);
        }

        for (cands[0..cand_len]) |srv| {
            srv.call_mu.lockUncancelable(self.io);
            defer srv.call_mu.unlock(self.io);

            var matched_remote: ?[]u8 = null;
            var matched_schema: ?[]u8 = null;
            for (srv.tools.items) |t| {
                if (std.mem.eql(u8, t.exposed_name, exposed_name)) {
                    matched_remote = try gpa.dupe(u8, t.remote_name);
                    errdefer gpa.free(matched_remote.?);
                    matched_schema = try gpa.dupe(u8, t.schema_json);
                    break;
                }
            }
            const remote_name = matched_remote orelse continue;
            defer gpa.free(remote_name);
            defer if (matched_schema) |ms| gpa.free(ms);

            const coerced_args = if (matched_schema) |ms|
                try mcp_coerce.coerceArgumentsAlloc(gpa, arguments_json, ms)
            else
                null;
            defer if (coerced_args) |ca| gpa.free(ca);
            const eff_args = coerced_args orelse arguments_json;

            const meta_json = try buildSourceMetaJson(gpa, srv.source_meta_key, call_ctx);
            defer if (meta_json) |mj| gpa.free(mj);

            var rev_key_buf: [160]u8 = undefined;
            const rev_key: ?[]const u8 = std.mem.print(&rev_key_buf, "{s}/instructions_rev", .{srv.name}) catch null;

            var attempt: u8 = 0;
            while (attempt < 2) : (attempt += 1) {
                if (srv.client == null) {
                    self.connectAndDiscoverLocked(srv) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return .{ .output = try gpa.print("error: mcp '{s}' reconnect failed: {t}", .{ exposed_name, err }), .exit_code = 1 },
                    };
                }
                if (srv.client.?.callToolWithOptions(remote_name, eff_args, .{
                    .meta_json = meta_json,
                    .instructions_rev_key = rev_key,
                })) |res| {
                    if (srv.client.?.takeToolsListChanged()) {
                        srv.needs_reload.store(true, .release);
                    }
                    const r_upd = srv.client.?.takeResourcesUpdated();
                    const r_lst = srv.client.?.takeResourcesListChanged();
                    if (r_upd or r_lst) {
                        srv.needs_reload.store(true, .release);
                        srv.resources_dirty = true;
                        if (r_lst) srv.resources_list_dirty = true;
                    }
                    if (res.instructions_rev) |rev| {
                        const changed = if (srv.instructions_rev) |known| !std.mem.eql(u8, known, rev) else true;
                        if (changed) {
                            if (srv.instructions_rev) |old| self.gpa.free(old);
                            srv.instructions_rev = rev;
                            srv.needs_reload.store(true, .release);
                        } else {
                            self.gpa.free(rev);
                        }
                    }
                    return .{
                        .output = res.output,
                        .images = res.images,
                        .exit_code = if (res.is_error) 1 else 0,
                    };
                } else |err| {
                    log.warn("mcp pool call '{s}' failed (attempt {d}): {t}", .{ exposed_name, attempt + 1, err });
                    if (srv.client) |*c| c.deinit();
                    srv.client = null;
                    srv.reconnect_count += 1;
                }
            }
            return .{ .output = try gpa.print("error: mcp tool '{s}' failed after reconnect", .{exposed_name}), .exit_code = 1 };
        }
        return .{ .output = try gpa.print("error: unknown pooled mcp tool '{s}'", .{exposed_name}), .exit_code = 1 };
    }

    /// Returns number of active pooled servers (diagnostic/test helper).
    pub fn serverCount(self: *McpPool) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.servers.items.len;
    }

    fn syncSourceMetaKeyLocked(self: *McpPool, srv: *PooledServer, desired: ?[]const u8) Allocator.Error!void {
        if (desired) |d| {
            if (srv.source_meta_key) |cur| {
                if (std.mem.eql(u8, cur, d)) return;
                const dup = try self.gpa.dupe(u8, d);
                self.gpa.free(cur);
                srv.source_meta_key = dup;
            } else {
                srv.source_meta_key = try self.gpa.dupe(u8, d);
            }
        } else if (srv.source_meta_key) |cur| {
            self.gpa.free(cur);
            srv.source_meta_key = null;
        }
    }

    fn ensureServer(self: *McpPool, spec: tools.config.McpServerSpec, cwd: []const u8) Allocator.Error!*PooledServer {
        const effective_cwd: []const u8 = switch (spec.scope) {
            .global => "",
            .cwd => cwd,
        };
        const key = try makeServerKey(self.gpa, spec, effective_cwd);
        defer self.gpa.free(key);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.servers.items) |s| {
            if (std.mem.eql(u8, s.key, key)) {
                s.retain();
                return s;
            }
        }
        const key_dup = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(key_dup);
        const name_dup = try self.gpa.dupe(u8, spec.name);
        errdefer self.gpa.free(name_dup);
        const cwd_dup = try self.gpa.dupe(u8, effective_cwd);
        errdefer self.gpa.free(cwd_dup);
        const src_dup: ?[]u8 = if (spec.source) |sk| try self.gpa.dupe(u8, sk) else null;
        errdefer if (src_dup) |sk| self.gpa.free(sk);
        const exec_dup = try self.gpa.alloc([]u8, spec.exec.len);
        var built: usize = 0;
        errdefer {
            for (exec_dup[0..built]) |a| self.gpa.free(a);
            self.gpa.free(exec_dup);
        }
        for (spec.exec, 0..) |arg, i| {
            exec_dup[i] = try self.gpa.dupe(u8, arg);
            built = i + 1;
        }
        const srv = try self.gpa.create(PooledServer);
        errdefer self.gpa.destroy(srv);
        srv.* = .{
            .key = key_dup,
            .name = name_dup,
            .cwd = cwd_dup,
            .exec = exec_dup,
            .mode = spec.mode,
            .source_meta_key = src_dup,
        };
        try self.servers.append(self.gpa, srv);
        srv.retain();
        return srv;
    }

    fn findExistingServer(self: *McpPool, spec: tools.config.McpServerSpec, effective_cwd: []const u8) Allocator.Error!?*PooledServer {
        const key = try makeServerKey(self.gpa, spec, effective_cwd);
        defer self.gpa.free(key);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.servers.items) |s| {
            if (std.mem.eql(u8, s.key, key)) {
                s.retain();
                return s;
            }
        }
        return null;
    }

    /// Default bounded startup timeout (ms) for lazy MCP connects during turns so a hung server never wedges a turn.
    pub const default_connect_timeout_ms: u64 = 10_000;

    fn connectAndDiscoverLocked(self: *McpPool, srv: *PooledServer) !void {
        return self.connectAndDiscoverWithTimeoutLocked(srv, default_connect_timeout_ms);
    }

    fn connectAndDiscoverWithTimeoutLocked(self: *McpPool, srv: *PooledServer, timeout_ms: ?u64) !void {
        var argv_buf: [32][]const u8 = undefined;
        const n = @min(srv.exec.len, argv_buf.len);
        for (srv.exec[0..n], 0..) |a, i| argv_buf[i] = a;
        var client = mcp.Client.connectWithTimeout(self.gpa, self.io, argv_buf[0..n], srv.cwd, timeout_ms) catch |err| {
            self.recordFailureLocked(srv, err);
            return err;
        };
        errdefer client.deinit();

        const list = client.listTools() catch |err| {
            self.recordFailureLocked(srv, err);
            return err;
        };
        defer {
            for (list) |*t| t.deinit(self.gpa);
            self.gpa.free(list);
        }

        var fresh_resources: ?[]mcp.ResourceInfo = null;
        errdefer if (fresh_resources) |fr| {
            for (fr) |*r| r.deinit(self.gpa);
            self.gpa.free(fr);
        };
        if (client.resources_subscribe) {
            if (client.listResources()) |rlist| {
                fresh_resources = rlist;
                for (rlist) |r| {
                    client.subscribeResource(r.uri) catch |err| {
                        log.debug("mcp pool '{s}' subscribe '{s}' failed: {t}", .{ srv.name, r.uri, err });
                    };
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => log.debug("mcp pool '{s}' initial resources/list failed: {t}", .{ srv.name, err }),
            }
        }
        // Clear startup deadline now that handshake + discovery succeeded.
        client.read_deadline_ns = null;

        if (srv.instructions) |old| self.gpa.free(old);
        srv.instructions = if (client.instructions) |ins| try self.gpa.dupe(u8, ins) else null;
        if (srv.title) |old| self.gpa.free(old);
        srv.title = if (client.server_title) |t| try self.gpa.dupe(u8, t) else null;
        if (srv.description) |old| self.gpa.free(old);
        srv.description = if (client.server_description) |d| try self.gpa.dupe(u8, d) else null;
        if (srv.last_error) |old| {
            self.gpa.free(old);
            srv.last_error = null;
        }
        if (client.instructions_rev) |rev| {
            const rev_dup = try self.gpa.dupe(u8, rev);
            if (srv.instructions_rev) |old| self.gpa.free(old);
            srv.instructions_rev = rev_dup;
        }

        for (srv.tools.items) |*old| old.deinit(self.gpa);
        srv.tools.clearRetainingCapacity();
        for (list) |t| {
            const exp = try self.gpa.print("mcp_{s}_{s}", .{ srv.name, t.name });
            errdefer self.gpa.free(exp);
            const sname = try self.gpa.dupe(u8, srv.name);
            errdefer self.gpa.free(sname);
            const rname = try self.gpa.dupe(u8, t.name);
            errdefer self.gpa.free(rname);
            const desc = try self.gpa.dupe(u8, t.description);
            errdefer self.gpa.free(desc);
            const schema = try self.gpa.dupe(u8, t.input_schema_json);
            errdefer self.gpa.free(schema);
            try srv.tools.append(self.gpa, .{
                .exposed_name = exp,
                .server_name = sname,
                .remote_name = rname,
                .description = desc,
                .schema_json = schema,
                .mode = srv.mode,
            });
        }
        for (srv.resources.items) |*old| old.deinit(self.gpa);
        srv.resources.clearRetainingCapacity();
        srv.resources_subscribe = client.resources_subscribe;
        srv.resources_dirty = client.takeResourcesUpdated();
        srv.resources_list_dirty = client.takeResourcesListChanged();
        if (srv.resources_list_dirty) srv.resources_dirty = true;
        if (fresh_resources) |fr| {
            try srv.resources.ensureTotalCapacity(self.gpa, fr.len);
            for (fr) |r| srv.resources.appendAssumeCapacity(r);
            self.gpa.free(fr);
            fresh_resources = null;
        }
        if (srv.client) |*old| old.deinit();
        srv.client = client;
        srv.discovered = true;
        srv.needs_reload.store(false, .release);
        self.emitChanged("ready", srv.name);
    }

    fn refreshServerResourcesLocked(self: *McpPool, srv: *PooledServer) Allocator.Error!void {
        const c = if (srv.client) |*cl| cl else return;
        const fresh = c.listResources() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.debug("mcp pool '{s}' resources/list refresh failed: {t}", .{ srv.name, err });
                return;
            },
        };
        if (srv.resources_list_dirty) {
            for (fresh) |r| {
                var already = false;
                for (srv.resources.items) |old| {
                    if (std.mem.eql(u8, old.uri, r.uri)) {
                        already = true;
                        break;
                    }
                }
                if (!already) {
                    c.subscribeResource(r.uri) catch |err| {
                        log.debug("mcp pool '{s}' subscribe '{s}' failed: {t}", .{ srv.name, r.uri, err });
                    };
                }
            }
        }
        for (srv.resources.items) |*old| old.deinit(self.gpa);
        srv.resources.clearRetainingCapacity();
        srv.resources.ensureTotalCapacity(self.gpa, fresh.len) catch |err| {
            for (fresh) |*r| r.deinit(self.gpa);
            self.gpa.free(fresh);
            return err;
        };
        for (fresh) |r| srv.resources.appendAssumeCapacity(r);
        self.gpa.free(fresh);
        srv.resources_dirty = false;
        srv.resources_list_dirty = false;
    }

    fn recordFailureLocked(self: *McpPool, srv: *PooledServer, err: anyerror) void {
        const msg: []const u8 = switch (err) {
            error.Timeout => "startup timed out",
            error.SpawnFailed => "failed to start server process",
            error.ProtocolError => "invalid MCP protocol response",
            error.ServerError => "server returned error",
            error.IoFailed => "server closed connection",
            else => "connection failed",
        };
        if (self.gpa.dupe(u8, msg)) |dup| {
            if (srv.last_error) |old| self.gpa.free(old);
            srv.last_error = dup;
        } else |alloc_err| {
            log.debug("mcp error message dupe failed: {t}", .{alloc_err});
        }
        self.emitChanged("failed", srv.name);
    }
};

fn matchesExposedPrefix(exposed_name: []const u8, server_name: []const u8) bool {
    if (!std.mem.startsWith(u8, exposed_name, "mcp_")) return false;
    const rest = exposed_name["mcp_".len..];
    if (!std.mem.startsWith(u8, rest, server_name)) return false;
    return rest.len > server_name.len and rest[server_name.len] == '_';
}

fn makeServerKey(gpa: Allocator, spec: tools.config.McpServerSpec, effective_cwd: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    switch (spec.scope) {
        .global => try out.print(gpa, "{s}|global", .{spec.name}),
        .cwd => try out.print(gpa, "{s}|cwd:{s}", .{ spec.name, effective_cwd }),
    }
    for (spec.exec) |arg| try out.print(gpa, "|{s}", .{arg});
    return out.toOwnedSlice(gpa);
}
