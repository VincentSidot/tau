//! HTTP endpoints and allowlist validation for MCP servers (`#86`):
//! - `GET /mcp?cwd=&start=1&timeout_ms=` — lists configured global + project
//!   MCP servers, their live state (`ready|asleep|failed`), and discovered tools,
//!   without leaking secrets (`env`, `exec`, arguments, or binary paths).
//! - `POST /mcp/:name/reload` — marks a pooled server for reload and notifies `/events`.
//! - `validateAllowedMcp` — rejects unknown `"mcp:<name>"` server wildcards with 400.

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const grants = @import("grants.zig");

const Allocator = std.mem.Allocator;

/// Handles `GET /mcp?cwd=...&start=1&timeout_ms=...` (`#86`).
/// Refused on share-link grants; never exposes `exec`, `env`, or command arguments.
pub fn handleListMcp(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (grants.isShareGrantRequest(req, query)) {
        try routes.respondError(d.gpa, req, .forbidden, "share grant not permitted on /mcp");
        return;
    }

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const raw_cwd = routes.queryParam(query, "cwd") orelse "";
    const cwd = try protocol.urlDecode(a, raw_cwd);
    const start_missing = if (routes.queryParam(query, "start")) |sv|
        std.mem.eql(u8, sv, "1") or std.mem.eql(u8, sv, "true")
    else
        false;
    const timeout_ms: u64 = if (routes.queryParam(query, "timeout_ms")) |tv|
        std.math.clamp(std.fmt.parseInt(u64, tv, 10) catch 5000, 50, 60_000)
    else
        5000;

    var cfg = try d.engine.tools_reg.loadConfig(d.gpa, cwd);
    defer cfg.deinit();

    // Detect `mcp.zon` edits since last inspection for this `cwd` and emit `/events` (`#86`).
    const cfg_hash = computeMcpConfigHash(cfg.mcp_servers);
    if (recordConfigHashChanged(d, cwd, cfg_hash)) {
        d.warmer.invalidateAll(d);
        d.notify.emitMcpChanged("config_changed", null);
    }

    var inspected = try d.engine.mcp_pool.inspectServers(d.gpa, cfg.mcp_servers, cwd, .{
        .start_missing = start_missing,
        .timeout_ms = timeout_ms,
    });
    defer inspected.deinit();

    const Resp = struct {
        servers: []const core.mcp_pool_mod.PublicServerInfo,
    };
    try routes.respondJson(a, req, .ok, Resp{ .servers = inspected.servers });
}

/// Handles `POST /mcp/:name/reload`: marks the server for reload and notifies `/events`.
pub fn handleReloadMcp(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    name: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const marked = d.engine.mcp_pool.markReload(name);
    d.warmer.invalidateAll(d);
    if (marked == 0) {
        // Still announce reload intent if not yet started in pool.
        d.notify.emitMcpChanged("reload", name);
    }
    const ReloadResp = struct { ok: bool = true, marked: usize };
    try routes.respondJson(d.gpa, req, .ok, ReloadResp{ .marked = marked });
}

/// Validates any `"mcp:<name>"` server wildcards in `allowed_opt` against the merged
/// `mcp.zon` servers for `cwd`. Returns an owned error string on failure, or `null` if valid.
pub fn validateAllowedMcpForCwd(
    d: *daemon_mod.Daemon,
    gpa: Allocator,
    cwd: []const u8,
    allowed_opt: ?[]const []const u8,
) Allocator.Error!?[]u8 {
    const list = allowed_opt orelse return null;
    var has_mcp_ref = false;
    for (list) |entry| {
        if (std.mem.startsWith(u8, entry, "mcp:")) {
            has_mcp_ref = true;
            break;
        }
    }
    if (!has_mcp_ref) return null;

    var cfg = try d.engine.tools_reg.loadConfig(gpa, cwd);
    defer cfg.deinit();
    if (core.tool_dispatch.findUnknownAllowedMcpServer(allowed_opt, cfg.mcp_servers)) |bad_srv| {
        if (bad_srv.len == 0) {
            return try gpa.dupe(u8, "invalid empty MCP server name 'mcp:' in allowed_tools");
        }
        return try gpa.print("unknown MCP server '{s}' in allowed_tools", .{bad_srv});
    }
    return null;
}

/// Session-scoped wrapper around `validateAllowedMcpForCwd`.
pub fn validateAllowedMcpForSession(
    d: *daemon_mod.Daemon,
    gpa: Allocator,
    sid: []const u8,
    allowed_opt: ?[]const []const u8,
) Allocator.Error!?[]u8 {
    var refs = d.engine.store.loadRefs(sid) catch return null;
    defer refs.deinit();
    return validateAllowedMcpForCwd(d, gpa, refs.refs.cwd, allowed_opt);
}

fn computeMcpConfigHash(servers: []const @import("tools").config.McpServerSpec) u64 {
    var h = std.hash.Fnv1a_64.init();
    for (servers) |s| {
        h.update(s.name);
        h.update("|");
        h.update(@tagName(s.mode));
        h.update("|");
        h.update(@tagName(s.scope));
        h.update("|");
        if (s.title) |t| h.update(t);
        h.update("|");
        if (s.description) |desc| h.update(desc);
        h.update("\n");
    }
    return h.final();
}

fn recordConfigHashChanged(d: *daemon_mod.Daemon, cwd: []const u8, hash: u64) bool {
    d.mu.lockUncancelable(d.io);
    defer d.mu.unlock(d.io);
    if (d.mcp_cfg_hashes.getEntry(cwd)) |entry| {
        if (entry.value_ptr.* == hash) return false;
        entry.value_ptr.* = hash;
        return true;
    }
    // Bound map size to prevent unbounded growth in long-lived daemons.
    if (d.mcp_cfg_hashes.count() >= 64) {
        var it = d.mcp_cfg_hashes.keyIterator();
        while (it.next()) |k| d.gpa.free(k.*);
        d.mcp_cfg_hashes.clearRetainingCapacity();
    }
    const key_dup = d.gpa.dupe(u8, cwd) catch return false;
    d.mcp_cfg_hashes.put(d.gpa, key_dup, hash) catch {
        d.gpa.free(key_dup);
        return false;
    };
    return false;
}
