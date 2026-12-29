//! MCP stdio bridge connecting `core.Engine` to configured servers (e.g. `kerr`).
//! Collects advertised tools (`mcp_<server>_<tool>`) and aggregates server
//! `instructions` (e.g. `kerr` essential knowledge) for append-only injection.

const std = @import("std");
const protocol = @import("protocol");
const tools = @import("tools");
const mcp = @import("mcp");
const mcp_pool_mod = @import("mcp_pool.zig");
const mcp_coerce = @import("mcp_coerce.zig");

const log = std.log.scoped(.mcp);
const Allocator = std.mem.Allocator;

/// One MCP tool mapped to its backing client connection.
pub const Entry = struct {
    exposed_name: []u8,
    server_name: []u8,
    remote_name: []u8,
    description: []u8,
    schema_json: []u8,
    client_idx: usize,
    mode: tools.config.McpMode = .direct,
};

/// Options passed when constructing a turn-scoped `McpBridge` from `McpPool` (`#62`, `#100`).
pub const PoolBridgeOptions = struct {
    session_id: []const u8 = "",
    model: []const u8 = "",
    /// When `true` (new session / post-compaction), stale servers are re-initialized.
    allow_reload: bool = true,
    /// Optional hook notified when an MCP server is starting (`stage = "tools"`, `#100`).
    on_server_start: ?mcp_pool_mod.StartProgressHook = null,
};

/// Active set of MCP server connections for a single agent turn
/// (either standalone or backed by the daemon's persistent `McpPool`).
pub const McpBridge = struct {
    clients: std.ArrayList(mcp.Client) = .empty,
    client_sources: std.ArrayList(?[]u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// Aggregated `instructions` strings returned by MCP servers during `initialize`.
    instructions: std.ArrayList(u8) = .empty,
    /// Optional backing persistent pool (`null` in standalone `init` mode).
    pool: ?*mcp_pool_mod.McpPool = null,
    /// Session attribution context forwarded on `tools/call` when `.source` is configured (`#62`).
    session_id: ?[]u8 = null,
    model: ?[]u8 = null,
    /// Optional arena owning `server_resources` and `initial_resources` slices (`#110`).
    resources_arena: ?std.heap.ArenaAllocator = null,
    /// Current resource lists for all servers declaring `capabilities.resources.subscribe` (`#110`).
    server_resources: []const protocol.mcp_notice.ServerResourcesSnapshot = &.{},
    /// Subset of `server_resources` for servers that contributed non-empty `instructions` (`#110`).
    initial_resources: []const protocol.mcp_notice.ServerResourcesSnapshot = &.{},

    /// Populates a turn-scoped `McpBridge` view backed by the persistent `McpPool` (`#24`).
    pub fn fromPool(
        gpa: Allocator,
        pool: *mcp_pool_mod.McpPool,
        servers: []const tools.config.McpServerSpec,
        cwd: []const u8,
    ) Allocator.Error!McpBridge {
        return fromPoolWithContext(gpa, pool, servers, cwd, .{});
    }

    /// Populates a turn-scoped `McpBridge` view with session attribution & reload control (`#62`).
    pub fn fromPoolWithContext(
        gpa: Allocator,
        pool: *mcp_pool_mod.McpPool,
        servers: []const tools.config.McpServerSpec,
        cwd: []const u8,
        opts: PoolBridgeOptions,
    ) Allocator.Error!McpBridge {
        var b: McpBridge = .{ .pool = pool };
        errdefer b.deinit(gpa);
        if (opts.session_id.len > 0) b.session_id = try gpa.dupe(u8, opts.session_id);
        if (opts.model.len > 0) b.model = try gpa.dupe(u8, opts.model);
        if (servers.len == 0) {
            _ = try pool.pruneRemovedServers(servers, cwd);
            return b;
        }

        var snap = try pool.syncAndSnapshotOpts(gpa, servers, cwd, .{
            .allow_reload = opts.allow_reload,
            .on_server_start = opts.on_server_start,
        });
        defer snap.deinit();

        if (snap.instructions.len > 0) {
            try b.instructions.appendSlice(gpa, snap.instructions);
        }
        if (snap.server_resources.len > 0 or snap.initial_resources.len > 0) {
            var r_arena = std.heap.ArenaAllocator.init(gpa);
            errdefer r_arena.deinit();
            const ra = r_arena.allocator();
            b.server_resources = try cloneServerResourcesSlice(ra, snap.server_resources);
            b.initial_resources = try cloneServerResourcesSlice(ra, snap.initial_resources);
            b.resources_arena = r_arena;
        }
        for (snap.entries) |e| {
            const exposed = try gpa.dupe(u8, e.exposed_name);
            errdefer gpa.free(exposed);
            const srv_name = try gpa.dupe(u8, e.server_name);
            errdefer gpa.free(srv_name);
            const remote = try gpa.dupe(u8, e.remote_name);
            errdefer gpa.free(remote);
            const desc = try gpa.dupe(u8, e.description);
            errdefer gpa.free(desc);
            const schema = try gpa.dupe(u8, e.schema_json);
            errdefer gpa.free(schema);
            try b.entries.append(gpa, .{
                .exposed_name = exposed,
                .server_name = srv_name,
                .remote_name = remote,
                .description = desc,
                .schema_json = schema,
                .client_idx = 0,
                .mode = e.mode,
            });
        }
        return b;
    }

    /// Connects to every configured MCP server in `servers`, discovers its tools,
    /// and collects any `instructions` returned during `initialize`.
    pub fn init(
        gpa: Allocator,
        io: std.Io,
        servers: []const tools.config.McpServerSpec,
        cwd: []const u8,
    ) Allocator.Error!McpBridge {
        var b: McpBridge = .{};
        errdefer b.deinit(gpa);

        for (servers) |srv| {
            const effective_cwd: []const u8 = switch (srv.scope) {
                .global => "",
                .cwd => cwd,
            };
            var client = mcp.Client.connect(gpa, io, srv.exec, effective_cwd) catch |err| {
                log.warn("mcp server '{s}' connect failed: {t}", .{ srv.name, err });
                continue;
            };
            const list = client.listTools() catch |err| {
                log.warn("mcp server '{s}' tools/list failed: {t}", .{ srv.name, err });
                client.deinit();
                continue;
            };
            defer {
                for (list) |*t| t.deinit(gpa);
                gpa.free(list);
            }

            if (client.instructions) |inst| {
                if (inst.len > 0) {
                    if (b.instructions.items.len > 0) try b.instructions.appendSlice(gpa, "\n\n");
                    try b.instructions.print(gpa, "[MCP:{s} instructions]\n{s}", .{ srv.name, inst });
                }
            }

            const cidx = b.clients.items.len;
            const src_dup: ?[]u8 = if (srv.source) |sk| try gpa.dupe(u8, sk) else null;
            errdefer if (src_dup) |sk| gpa.free(sk);
            try b.client_sources.append(gpa, src_dup);
            try b.clients.append(gpa, client);
            for (list) |t| {
                const exposed = try gpa.print("mcp_{s}_{s}", .{ srv.name, t.name });
                errdefer gpa.free(exposed);
                const srv_name = try gpa.dupe(u8, srv.name);
                errdefer gpa.free(srv_name);
                const remote = try gpa.dupe(u8, t.name);
                errdefer gpa.free(remote);
                const desc = try gpa.dupe(u8, t.description);
                errdefer gpa.free(desc);
                const schema = try gpa.dupe(u8, t.input_schema_json);
                errdefer gpa.free(schema);
                try b.entries.append(gpa, .{
                    .exposed_name = exposed,
                    .server_name = srv_name,
                    .remote_name = remote,
                    .description = desc,
                    .schema_json = schema,
                    .client_idx = cidx,
                    .mode = srv.mode,
                });
            }
        }
        return b;
    }

    /// Terminates all child MCP servers and frees all bridge memory.
    pub fn deinit(self: *McpBridge, gpa: Allocator) void {
        if (self.resources_arena) |*ra| ra.deinit();
        if (self.session_id) |sid| gpa.free(sid);
        if (self.model) |m| gpa.free(m);
        self.instructions.deinit(gpa);
        for (self.entries.items) |e| {
            gpa.free(e.exposed_name);
            gpa.free(e.server_name);
            gpa.free(e.remote_name);
            gpa.free(e.description);
            gpa.free(e.schema_json);
        }
        self.entries.deinit(gpa);
        for (self.client_sources.items) |sk| {
            if (sk) |s| gpa.free(s);
        }
        self.client_sources.deinit(gpa);
        for (self.clients.items) |*c| c.deinit();
        self.clients.deinit(gpa);
    }

    /// True if `name` matches an exposed `mcp_<server>_<tool>` entry.
    pub fn hasTool(self: *const McpBridge, name: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.exposed_name, name)) return true;
        }
        return false;
    }

    /// Invokes the matching MCP tool and returns its multimodal output as a `tools.ToolResult`.
    pub fn call(self: *McpBridge, gpa: Allocator, name: []const u8, arguments_json: []const u8) Allocator.Error!tools.ToolResult {
        const call_ctx: mcp_pool_mod.CallContext = .{
            .session_id = self.session_id orelse "",
            .model = self.model orelse "",
        };
        if (self.pool) |p| {
            return p.callToolWithContext(gpa, name, arguments_json, call_ctx);
        }
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.exposed_name, name)) {
                const coerced = try mcp_coerce.coerceArgumentsAlloc(gpa, arguments_json, e.schema_json);
                defer if (coerced) |ca| gpa.free(ca);
                const eff_args = coerced orelse arguments_json;
                const src_key = if (e.client_idx < self.client_sources.items.len) self.client_sources.items[e.client_idx] else null;
                const meta_json = try mcp_pool_mod.buildSourceMetaJson(gpa, src_key, call_ctx);
                defer if (meta_json) |mj| gpa.free(mj);
                const res = self.clients.items[e.client_idx].callToolWithOptions(e.remote_name, eff_args, .{
                    .meta_json = meta_json,
                }) catch |err| {
                    return .{ .output = try gpa.print("error: mcp tool '{s}' failed: {t}", .{ name, err }), .exit_code = 1 };
                };
                if (res.instructions_rev) |rev| gpa.free(rev);
                return .{
                    .output = res.output,
                    .images = res.images,
                    .exit_code = if (res.is_error) 1 else 0,
                };
            }
        }
        return .{ .output = try gpa.print("error: unknown mcp tool '{s}'", .{name}), .exit_code = 1 };
    }
};

fn cloneServerResourcesSlice(
    a: Allocator,
    src: []const protocol.mcp_notice.ServerResourcesSnapshot,
) Allocator.Error![]const protocol.mcp_notice.ServerResourcesSnapshot {
    const out = try a.alloc(protocol.mcp_notice.ServerResourcesSnapshot, src.len);
    for (src, 0..) |srv, i| {
        const res = try a.alloc(protocol.mcp_notice.ResourceSnapshot, srv.resources.len);
        for (srv.resources, 0..) |r, j| {
            res[j] = .{
                .uri = try a.dupe(u8, r.uri),
                .name = try a.dupe(u8, r.name),
                .title = if (r.title) |t| try a.dupe(u8, t) else null,
                .last_modified = if (r.last_modified) |lm| try a.dupe(u8, lm) else null,
            };
        }
        out[i] = .{
            .server = try a.dupe(u8, srv.server),
            .resources = res,
        };
    }
    return out;
}

test "McpBridge discovers tools, aggregates instructions, and routes calls" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Rule 1: verify before claiming."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"read","description":"Read card","inputSchema":{"type":"object","properties":{"id":{"type":"string"}}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"card-content"}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", mock_script };
    const servers = [_]tools.config.McpServerSpec{.{ .name = "kerr", .exec = &argv }};

    var bridge = try McpBridge.init(gpa, io, &servers, "/tmp");
    defer bridge.deinit(gpa);

    try std.testing.expect(bridge.hasTool("mcp_kerr_read"));
    try std.testing.expect(std.mem.find(u8, bridge.instructions.items, "Rule 1: verify before claiming.") != null);

    var res = try bridge.call(gpa, "mcp_kerr_read", "{\"id\":\"kv-1\"}");
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("card-content", res.output);
}
