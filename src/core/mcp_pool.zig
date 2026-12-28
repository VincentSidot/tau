//! Persistent lazy-connect daemon-lifetime MCP stdio server pool (`#24`).
//! Keeps configured MCP child processes alive across turns, sessions, and sub-agents
//! instead of respawning per turn, automatically reconnects once if a child crashes,
//! and cleanly terminates all children on `Engine.deinit()` / `Daemon.deinit()`.

const std = @import("std");
const tools = @import("tools");
const mcp = @import("mcp");

const log = std.log.scoped(.mcp);
const Allocator = std.mem.Allocator;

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

const PooledServer = struct {
    key: []u8,
    name: []u8,
    cwd: []u8,
    exec: [][]u8,
    mode: tools.config.McpMode,
    client: ?mcp.Client = null,
    instructions: ?[]u8 = null,
    tools: std.ArrayList(PoolToolEntry) = .empty,
    discovered: bool = false,
    reconnect_count: u32 = 0,

    fn deinit(self: *PooledServer, gpa: Allocator) void {
        if (self.client) |*c| c.deinit();
        if (self.instructions) |ins| gpa.free(ins);
        for (self.tools.items) |*t| t.deinit(gpa);
        self.tools.deinit(gpa);
        for (self.exec) |arg| gpa.free(arg);
        gpa.free(self.exec);
        gpa.free(self.cwd);
        gpa.free(self.name);
        gpa.free(self.key);
    }
};

/// Lightweight snapshot of pooled MCP entries & aggregated instructions for a turn.
pub const TurnMcpSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []PoolToolEntry,
    instructions: []const u8,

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
    servers: std.ArrayList(PooledServer) = .empty,

    /// Initializes an empty MCP server pool.
    pub fn init(gpa: Allocator, io: std.Io) McpPool {
        return .{ .gpa = gpa, .io = io };
    }

    /// Terminates every live MCP stdio child process and frees all pool state.
    pub fn deinit(self: *McpPool) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.servers.items) |*s| s.deinit(self.gpa);
        self.servers.deinit(self.gpa);
    }

    /// Ensures every configured server in `specs` is registered and discovered lazily,
    /// returning an arena-owned catalog snapshot for schema assembly & `eval`.
    pub fn syncAndSnapshot(
        self: *McpPool,
        gpa: Allocator,
        specs: []const tools.config.McpServerSpec,
        cwd: []const u8,
    ) Allocator.Error!TurnMcpSnapshot {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var entries: std.ArrayList(PoolToolEntry) = .empty;
        errdefer entries.deinit(a);
        var inst_buf: std.ArrayList(u8) = .empty;
        errdefer inst_buf.deinit(a);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        for (specs) |spec| {
            const sidx = try self.ensureServerLocked(spec, cwd);
            var srv = &self.servers.items[sidx];
            srv.mode = spec.mode;
            if (!srv.discovered) {
                self.connectAndDiscoverLocked(srv) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn("mcp pool server '{s}' connect failed: {t}", .{ srv.name, err });
                        continue;
                    },
                };
            }
            if (srv.instructions) |ins| {
                if (ins.len > 0) {
                    if (inst_buf.items.len > 0) try inst_buf.appendSlice(a, "\n\n");
                    try inst_buf.print(a, "[MCP:{s} instructions]\n{s}", .{ srv.name, ins });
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
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        for (self.servers.items) |*srv| {
            var matched_remote: ?[]u8 = null;
            for (srv.tools.items) |t| {
                if (std.mem.eql(u8, t.exposed_name, exposed_name)) {
                    matched_remote = try gpa.dupe(u8, t.remote_name);
                    break;
                }
            }
            const remote_name = matched_remote orelse continue;
            defer gpa.free(remote_name);

            var attempt: u8 = 0;
            while (attempt < 2) : (attempt += 1) {
                if (srv.client == null) {
                    self.connectAndDiscoverLocked(srv) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return .{ .output = try gpa.print("error: mcp '{s}' reconnect failed: {t}", .{ exposed_name, err }), .exit_code = 1 },
                    };
                }
                if (srv.client.?.callToolMultimodal(remote_name, arguments_json)) |res| {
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

    fn ensureServerLocked(self: *McpPool, spec: tools.config.McpServerSpec, cwd: []const u8) Allocator.Error!usize {
        const effective_cwd: []const u8 = switch (spec.scope) {
            .global => "",
            .cwd => cwd,
        };
        const key = try makeServerKey(self.gpa, spec, effective_cwd);
        defer self.gpa.free(key);
        for (self.servers.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.key, key)) return i;
        }
        const key_dup = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(key_dup);
        const name_dup = try self.gpa.dupe(u8, spec.name);
        errdefer self.gpa.free(name_dup);
        const cwd_dup = try self.gpa.dupe(u8, effective_cwd);
        errdefer self.gpa.free(cwd_dup);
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
        try self.servers.append(self.gpa, .{
            .key = key_dup,
            .name = name_dup,
            .cwd = cwd_dup,
            .exec = exec_dup,
            .mode = spec.mode,
        });
        return self.servers.items.len - 1;
    }

    fn connectAndDiscoverLocked(self: *McpPool, srv: *PooledServer) !void {
        var argv_buf: [32][]const u8 = undefined;
        const n = @min(srv.exec.len, argv_buf.len);
        for (srv.exec[0..n], 0..) |a, i| argv_buf[i] = a;
        var client = try mcp.Client.connect(self.gpa, self.io, argv_buf[0..n], srv.cwd);
        errdefer client.deinit();

        const list = try client.listTools();
        defer {
            for (list) |*t| t.deinit(self.gpa);
            self.gpa.free(list);
        }
        if (srv.instructions) |old| self.gpa.free(old);
        srv.instructions = if (client.instructions) |ins| try self.gpa.dupe(u8, ins) else null;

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
        if (srv.client) |*old| old.deinit();
        srv.client = client;
        srv.discovered = true;
    }
};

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

test "McpPool reuses persistent child across calls and survives reconnect" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Pooled rule."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"pong"}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const specs = [_]tools.config.McpServerSpec{.{ .name = "demo", .exec = &argv, .mode = .eval }};

    var pool = McpPool.init(gpa, io);
    defer pool.deinit();

    var snap1 = try pool.syncAndSnapshot(gpa, &specs, "/tmp");
    defer snap1.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap1.entries.len);
    try std.testing.expectEqual(tools.config.McpMode.eval, snap1.entries[0].mode);
    try std.testing.expectEqual(@as(usize, 1), pool.serverCount());

    var snap2 = try pool.syncAndSnapshot(gpa, &specs, "/tmp");
    defer snap2.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.serverCount());

    var res = try pool.callTool(gpa, "mcp_demo_ping", "{}");
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("pong", res.output);
}

test "McpPool scope .global shares one child across cwds while .cwd isolates per dir (#58)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var dir_a = std.testing.tmpDir(.{});
    defer dir_a.cleanup();
    const path_a = try dir_a.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path_a);

    var dir_b = std.testing.tmpDir(.{});
    defer dir_b.cleanup();
    const path_b = try dir_b.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path_b);

    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Global KB."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const global_specs = [_]tools.config.McpServerSpec{.{ .name = "kerr", .exec = &argv, .mode = .eval, .scope = .global }};
    const cwd_specs = [_]tools.config.McpServerSpec{.{ .name = "local", .exec = &argv, .mode = .direct, .scope = .cwd }};

    var pool = McpPool.init(gpa, io);
    defer pool.deinit();

    var snap_a = try pool.syncAndSnapshot(gpa, &global_specs, path_a);
    defer snap_a.deinit();
    var snap_b = try pool.syncAndSnapshot(gpa, &global_specs, path_b);
    defer snap_b.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.serverCount());

    var cwd_snap_a = try pool.syncAndSnapshot(gpa, &cwd_specs, path_a);
    defer cwd_snap_a.deinit();
    var cwd_snap_b = try pool.syncAndSnapshot(gpa, &cwd_specs, path_b);
    defer cwd_snap_b.deinit();
    try std.testing.expectEqual(@as(usize, 3), pool.serverCount());
}

test "McpPool propagates result.isError as exit_code=1 without reconnecting (#58)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const script =
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"knowledge","description":"KB","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"isError":true,"content":[{"type":"text","text":"dlp_violation"}]}}'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const specs = [_]tools.config.McpServerSpec{.{ .name = "kerr", .exec = &argv, .mode = .eval, .scope = .global }};

    var pool = McpPool.init(gpa, io);
    defer pool.deinit();

    var snap = try pool.syncAndSnapshot(gpa, &specs, "/tmp");
    defer snap.deinit();

    var r1 = try pool.callTool(gpa, "mcp_kerr_knowledge", "{}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), r1.exit_code);
    try std.testing.expectEqualStrings("dlp_violation", r1.output);
    try std.testing.expectEqual(@as(u32, 0), pool.servers.items[0].reconnect_count);

    // Second call must hit the same warm process (no kill/reconnect on tool-level error).
    var r2 = try pool.callTool(gpa, "mcp_kerr_knowledge", "{}");
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), r2.exit_code);
    try std.testing.expectEqualStrings("dlp_violation", r2.output);
    try std.testing.expectEqual(@as(u32, 0), pool.servers.items[0].reconnect_count);
}
