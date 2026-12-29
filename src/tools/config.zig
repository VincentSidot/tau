//! Project + global configuration loader (`.tau/` overrides `~/.config/tau/`).
//! Loads custom `.zon` tool manifests, lifecycle hooks (`hooks.zon`), and MCP
//! server entries (`mcp.zon`) with zero recompilation and live per-turn reload.

const std = @import("std");

const log = std.log.scoped(.tools);
const Allocator = std.mem.Allocator;

/// Schema for a custom tool manifest in `tools/*.zon`.
pub const CustomToolSpec = struct {
    name: []const u8,
    description: []const u8,
    exec: []const []const u8,
    timeout_ms: u64 = 30_000,
    gpu_vram_mib: u64 = 0,
    parameters: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
    /// Optional explicit timeline `StepKind` (`think|read|search|edit|run|web|image|agent|ask|answer|other`, `#50`).
    step: ?[]const u8 = null,
};

/// Schema for `hooks.zon` (`pre_tool`: exit 0 allow, exit 2 deny with stdout reason).
pub const HooksSpec = struct {
    pre_tool: []const []const u8 = &.{},
    post_tool: []const []const u8 = &.{},
    on_compact: []const []const u8 = &.{},
};

/// Exposure mode for an MCP server configured in `mcp.zon` (`#24`).
/// - `.direct`: advertised in top-level LLM tool schemas (classic mode, default).
/// - `.eval`: hidden from top-level LLM schemas (zero schema bloat); accessible via `eval` (`mcp/*`).
/// - `.both`: exposed both directly and inside `eval`.
pub const McpMode = enum {
    direct,
    eval,
    both,
};

/// Pooling scope for an MCP server configured in `mcp.zon` (`#58`).
/// - `.cwd`: one pooled child process per `(name, cwd, exec)` (default, project-scoped).
/// - `.global`: one pooled child process shared across all sessions/directories by `(name, exec)`.
pub const McpScope = enum {
    cwd,
    global,
};

/// Schema for one entry in `mcp.zon` (stdio MCP server, e.g. `kerr`).
pub const McpServerSpec = struct {
    name: []const u8,
    exec: []const []const u8,
    mode: McpMode = .direct,
    scope: McpScope = .cwd,
    /// Optional human-friendly title exposed by `GET /mcp` (`#86`).
    title: ?[]const u8 = null,
    /// Optional human-friendly description exposed by `GET /mcp` (`#86`).
    description: ?[]const u8 = null,
    /// Optional MCP `params._meta` key for session attribution (e.g. `"kerr/source"`, `#62`).
    /// Opt-in: nothing is sent when `null`, and never sent for private (`p-*`) sessions.
    source: ?[]const u8 = null,
};

/// Root schema for `mcp.zon`.
pub const McpConfigFile = struct {
    servers: []const McpServerSpec = &.{},
};

/// Arena-owned merged configuration (`global_dir` overridden/extended by `<cwd>/.tau`).
pub const LoadedConfig = struct {
    arena: std.heap.ArenaAllocator,
    tools: []CustomToolSpec = &.{},
    pre_tool_hooks: [][]const u8 = &.{},
    post_tool_hooks: [][]const u8 = &.{},
    on_compact_hooks: [][]const u8 = &.{},
    mcp_servers: []McpServerSpec = &.{},

    /// Releases all parsed config memory.
    pub fn deinit(self: *LoadedConfig) void {
        self.arena.deinit();
    }

    /// Finds a custom tool by name, or returns `null`.
    pub fn findTool(self: *const LoadedConfig, name: []const u8) ?CustomToolSpec {
        for (self.tools) |t| {
            if (std.mem.eql(u8, t.name, name)) return t;
        }
        return null;
    }
};

/// Loads and merges `~/.config/tau` (if provided) with `<session_cwd>/.tau`.
/// Project definitions override global tools with the same name; hooks append in order.
pub fn loadMerged(
    gpa: Allocator,
    io: std.Io,
    global_dir: ?[]const u8,
    session_cwd: []const u8,
) Allocator.Error!LoadedConfig {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var tool_list: std.ArrayList(CustomToolSpec) = .empty;
    errdefer tool_list.deinit(a);
    var pre_hooks: std.ArrayList([]const u8) = .empty;
    errdefer pre_hooks.deinit(a);
    var post_hooks: std.ArrayList([]const u8) = .empty;
    errdefer post_hooks.deinit(a);
    var compact_hooks: std.ArrayList([]const u8) = .empty;
    errdefer compact_hooks.deinit(a);
    var mcp_list: std.ArrayList(McpServerSpec) = .empty;
    errdefer mcp_list.deinit(a);

    const proj_dir = if (session_cwd.len > 0)
        try a.print("{s}/.tau", .{session_cwd})
    else
        null;

    const dirs = [_]?[]const u8{ global_dir, proj_dir };
    for (dirs) |maybe_dir| {
        const base = maybe_dir orelse continue;
        try loadToolsDir(gpa, a, io, base, &tool_list);
        try loadHooksFile(gpa, a, io, base, &pre_hooks, &post_hooks, &compact_hooks);
        try loadMcpFile(gpa, a, io, base, &mcp_list);
    }

    return .{
        .arena = arena,
        .tools = try tool_list.toOwnedSlice(a),
        .pre_tool_hooks = try pre_hooks.toOwnedSlice(a),
        .post_tool_hooks = try post_hooks.toOwnedSlice(a),
        .on_compact_hooks = try compact_hooks.toOwnedSlice(a),
        .mcp_servers = try mcp_list.toOwnedSlice(a),
    };
}

fn loadToolsDir(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    base_dir: []const u8,
    out: *std.ArrayList(CustomToolSpec),
) Allocator.Error!void {
    const tdir_path = try arena.print("{s}/tools", .{base_dir});
    var dir = std.Io.Dir.cwd().openDir(io, tdir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zon")) continue;
        const full = try arena.print("{s}/{s}", .{ tdir_path, entry.name });
        const raw = std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(256 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(raw);
        const src_z = try arena.dupeSentinel(u8, raw, 0);
        var diag: std.zon.parse.Diagnostics = undefined;
        const spec = std.zon.parse.fromSlice(CustomToolSpec, .{
            .gpa = gpa,
            .arena = arena,
            .source = src_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                log.warn("ignoring invalid tool manifest {s}", .{full});
                continue;
            },
        };
        if (spec.name.len == 0 or spec.exec.len == 0) continue;

        // Project tool overrides global tool with the same name.
        var replaced = false;
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.name, spec.name)) {
                existing.* = spec;
                replaced = true;
                break;
            }
        }
        if (!replaced) try out.append(arena, spec);
    }
}

fn loadHooksFile(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    base_dir: []const u8,
    pre_out: *std.ArrayList([]const u8),
    post_out: *std.ArrayList([]const u8),
    compact_out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const full = try arena.print("{s}/hooks.zon", .{base_dir});
    const raw = std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(256 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer gpa.free(raw);
    const src_z = try arena.dupeSentinel(u8, raw, 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const spec = std.zon.parse.fromSlice(HooksSpec, .{
        .gpa = gpa,
        .arena = arena,
        .source = src_z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            log.warn("ignoring invalid hooks file {s}", .{full});
            return;
        },
    };
    for (spec.pre_tool) |h| try pre_out.append(arena, h);
    for (spec.post_tool) |h| try post_out.append(arena, h);
    for (spec.on_compact) |h| try compact_out.append(arena, h);
}

fn loadMcpFile(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    base_dir: []const u8,
    out: *std.ArrayList(McpServerSpec),
) Allocator.Error!void {
    const full = try arena.print("{s}/mcp.zon", .{base_dir});
    const raw = std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(256 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer gpa.free(raw);
    const src_z = try arena.dupeSentinel(u8, raw, 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const spec = std.zon.parse.fromSlice(McpConfigFile, .{
        .gpa = gpa,
        .arena = arena,
        .source = src_z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            log.warn("ignoring invalid mcp file {s}", .{full});
            return;
        },
    };
    for (spec.servers) |srv| {
        if (srv.name.len == 0 or srv.exec.len == 0) continue;
        var replaced = false;
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.name, srv.name)) {
                existing.* = srv;
                replaced = true;
                break;
            }
        }
        if (!replaced) try out.append(arena, srv);
    }
}

/// Runs a subprocess with `stdin_payload` written to its `stdin` and returns
/// combined `stdout`/`stderr` (capped at `max_bytes`) plus exit code.
pub fn runWithStdin(
    gpa: Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    stdin_payload: []const u8,
    max_bytes: usize,
    timeout_ms: u64,
) Allocator.Error!struct { output: []u8, exit_code: i32 } {
    if (cwd.len > 0) {
        if (std.Io.Dir.cwd().openDir(io, cwd, .{})) |dir_handle| {
            dir_handle.close(io);
        } else |err| {
            return .{
                .output = try gpa.print("error: working directory does not exist: '{s}' ({t})", .{ cwd, err }),
                .exit_code = 1,
            };
        }
    }
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        return .{ .output = try gpa.print("error: failed to spawn '{s}': {t}", .{ argv[0], err }), .exit_code = 1 };
    };
    defer child.kill(io);

    if (child.stdin) |stdin_f| {
        var wbuf: [4096]u8 = undefined;
        var sw = stdin_f.writer(io, &wbuf);
        sw.interface.writeAll(stdin_payload) catch |err| {
            log.warn("hook/tool stdin write failed: {t}", .{err});
        };
        sw.interface.flush() catch |err| {
            log.warn("hook/tool stdin flush failed: {t}", .{err});
        };
        stdin_f.close(io);
        child.stdin = null;
    }

    const eff_timeout_ms: i64 = @intCast(@min(@max(timeout_ms, 100), 300_000));
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(eff_timeout_ms), .clock = .awake } };

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const stdout_r = mr.reader(0);
    const stderr_r = mr.reader(1);
    var truncated = false;

    while (mr.fill(256, timeout)) |_| {
        if (stdout_r.buffered().len > max_bytes or stderr_r.buffered().len > max_bytes) {
            truncated = true;
            break;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return .{
            .output = try gpa.print("error: tool timed out after {d} ms", .{eff_timeout_ms}),
            .exit_code = 124,
        },
        else => {},
    }

    const stdout_slice = mr.toOwnedSlice(0) catch return error.OutOfMemory;
    defer gpa.free(stdout_slice);
    const stderr_slice = mr.toOwnedSlice(1) catch return error.OutOfMemory;
    defer gpa.free(stderr_slice);

    const code: i32 = if (truncated)
        1
    else blk: {
        const term = child.wait(io) catch break :blk 1;
        break :blk switch (term) {
            .exited => |c| @intCast(c),
            .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
            .stopped => 128,
            .unknown => 1,
        };
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const s_len = @min(stdout_slice.len, max_bytes);
    if (s_len > 0) try out.appendSlice(gpa, stdout_slice[0..s_len]);
    if (stderr_slice.len > 0 and out.items.len < max_bytes) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
        const rem = max_bytes - out.items.len;
        try out.appendSlice(gpa, stderr_slice[0..@min(stderr_slice.len, rem)]);
    }
    if (truncated) try out.appendSlice(gpa, "\n... (truncated at output limit)\n");
    return .{ .output = try out.toOwnedSlice(gpa), .exit_code = code };
}

test "loadMerged merges global and project .zon tools (project overrides) and hooks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const gdir = "/tmp/tau-m3-cfg-global";
    const pdir = "/tmp/tau-m3-cfg-proj";
    for ([_][]const u8{ gdir, pdir }) |d| {
        try std.Io.Dir.cwd().deleteTree(io, d);
    }
    try std.Io.Dir.cwd().createDirPath(io, gdir ++ "/tools");
    try std.Io.Dir.cwd().createDirPath(io, pdir ++ "/.tau/tools");
    defer {
        for ([_][]const u8{ gdir, pdir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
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

    try write_file(io, gdir ++ "/tools/render.zon",
        \\.{
        \\    .name = "render",
        \\    .description = "global render",
        \\    .exec = .{ "/bin/cat" },
        \\    .gpu_vram_mib = 1024,
        \\}
    );
    try write_file(io, pdir ++ "/.tau/tools/render.zon",
        \\.{
        \\    .name = "render",
        \\    .description = "project override render",
        \\    .exec = .{ "/bin/cat" },
        \\    .gpu_vram_mib = 2048,
        \\}
    );
    try write_file(io, pdir ++ "/.tau/hooks.zon",
        \\.{
        \\    .pre_tool = .{ "/bin/true" },
        \\}
    );

    var cfg = try loadMerged(gpa, io, gdir, pdir);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 1), cfg.tools.len);
    try std.testing.expectEqualStrings("project override render", cfg.tools[0].description);
    try std.testing.expectEqual(@as(u64, 2048), cfg.tools[0].gpu_vram_mib);
    try std.testing.expectEqual(@as(usize, 1), cfg.pre_tool_hooks.len);

    // Execute custom tool with JSON on stdin via runWithStdin
    const res = try runWithStdin(gpa, io, cfg.tools[0].exec, pdir, "{\"hello\":1}", 4096, cfg.tools[0].timeout_ms);
    defer gpa.free(res.output);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("{\"hello\":1}", res.output);

    // Verify timeout enforcement kills runaway subprocess cleanly (exit 124)
    const timed = try runWithStdin(gpa, io, &.{ "/bin/sh", "-c", "sleep 5" }, pdir, "", 4096, 150);
    defer gpa.free(timed.output);
    try std.testing.expectEqual(@as(i32, 124), timed.exit_code);
}
