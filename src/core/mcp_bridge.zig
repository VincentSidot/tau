//! MCP stdio bridge connecting `core.Engine` to configured servers (e.g. `kerr`).
//! Collects advertised tools (`mcp_<server>_<tool>`) and aggregates server
//! `instructions` (e.g. `kerr` essential knowledge) for append-only injection.

const std = @import("std");
const tools = @import("tools");
const mcp = @import("mcp");
const mcp_pool_mod = @import("mcp_pool.zig");

const log = std.log.scoped(.mcp);
const Allocator = std.mem.Allocator;

/// One MCP tool mapped to its backing client connection.
pub const Entry = struct {
    exposed_name: []u8,
    remote_name: []u8,
    description: []u8,
    schema_json: []u8,
    client_idx: usize,
    mode: tools.config.McpMode = .direct,
};

/// Active set of MCP server connections for a single agent turn
/// (either standalone or backed by the daemon's persistent `McpPool`).
pub const McpBridge = struct {
    clients: std.ArrayList(mcp.Client) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// Aggregated `instructions` strings returned by MCP servers during `initialize`.
    instructions: std.ArrayList(u8) = .empty,
    /// Optional backing persistent pool (`null` in standalone `init` mode).
    pool: ?*mcp_pool_mod.McpPool = null,

    /// Populates a turn-scoped `McpBridge` view backed by the persistent `McpPool` (`#24`).
    pub fn fromPool(
        gpa: Allocator,
        pool: *mcp_pool_mod.McpPool,
        servers: []const tools.config.McpServerSpec,
        cwd: []const u8,
    ) Allocator.Error!McpBridge {
        var b: McpBridge = .{ .pool = pool };
        errdefer b.deinit(gpa);
        if (servers.len == 0) return b;

        var snap = try pool.syncAndSnapshot(gpa, servers, cwd);
        defer snap.deinit();

        if (snap.instructions.len > 0) {
            try b.instructions.appendSlice(gpa, snap.instructions);
        }
        for (snap.entries) |e| {
            const exposed = try gpa.dupe(u8, e.exposed_name);
            errdefer gpa.free(exposed);
            const remote = try gpa.dupe(u8, e.remote_name);
            errdefer gpa.free(remote);
            const desc = try gpa.dupe(u8, e.description);
            errdefer gpa.free(desc);
            const schema = try gpa.dupe(u8, e.schema_json);
            errdefer gpa.free(schema);
            try b.entries.append(gpa, .{
                .exposed_name = exposed,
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
                    .mode = srv.mode,
                });
            }
        }
        return b;
    }

    /// Terminates all child MCP servers and frees all bridge memory.
    pub fn deinit(self: *McpBridge, gpa: Allocator) void {
        self.instructions.deinit(gpa);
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

    /// True if `name` matches an exposed `mcp_<server>_<tool>` entry.
    pub fn hasTool(self: *const McpBridge, name: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.exposed_name, name)) return true;
        }
        return false;
    }

    /// Invokes the matching MCP tool and returns its multimodal output as a `tools.ToolResult`.
    pub fn call(self: *McpBridge, gpa: Allocator, name: []const u8, arguments_json: []const u8) Allocator.Error!tools.ToolResult {
        if (self.pool) |p| {
            return p.callTool(gpa, name, arguments_json);
        }
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.exposed_name, name)) {
                const res = self.clients.items[e.client_idx].callToolMultimodal(e.remote_name, arguments_json) catch |err| {
                    return .{ .output = try gpa.print("error: mcp tool '{s}' failed: {t}", .{ name, err }), .exit_code = 1 };
                };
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
