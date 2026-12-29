//! Daemon endpoint resolution for `tau` client commands (`tau`, `tau chat`, etc.),
//! `--no-daemon` embedded mode, and `tau daemon` listener startup (`#105`).

const std = @import("std");
const protocol = @import("protocol");
const daemon = @import("daemon");
const render = @import("render.zig");
const args_mod = @import("args.zig");

const Allocator = std.mem.Allocator;
const ConnOpts = args_mod.ConnOpts;

/// Resolved client endpoint plus any owned socket/directory paths or embedded daemon.
pub const ResolvedEndpoint = struct {
    endpoint: protocol.Endpoint,
    owned_sock: ?[]u8 = null,
    owned_sessions_dir: ?[]u8 = null,
    owned_cfg_dir: ?[]u8 = null,
    embedded: ?daemon.Embedded = null,

    /// Stops any embedded daemon and frees owned path allocations.
    pub fn deinit(self: *ResolvedEndpoint, gpa: Allocator) void {
        if (self.embedded) |*emb| emb.deinit();
        if (self.owned_sock) |p| gpa.free(p);
        if (self.owned_sessions_dir) |p| gpa.free(p);
        if (self.owned_cfg_dir) |p| gpa.free(p);
    }
};

/// Resolves the daemon endpoint for client commands (`tau`, `tau chat`, etc.)
/// using the shared `protocol.resolveDaemonEndpoint` rules (`#105`).
pub fn resolveClientEndpoint(
    gpa: Allocator,
    environ_map: *const std.process.Environ.Map,
    conn: ConnOpts,
) (Allocator.Error || protocol.AddressError)!protocol.OwnedEndpoint {
    return protocol.resolveDaemonEndpoint(gpa, environ_map, conn.socket, conn.host);
}

/// Resolves the listening endpoint for `tau daemon`: `--listen` / `--socket` > `TAU_SOCKET` > default (`#105`).
pub fn resolveDaemonListenEndpoint(
    gpa: Allocator,
    environ_map: *const std.process.Environ.Map,
    socket_opt: ?[]const u8,
    listen_opt: ?[]const u8,
) (Allocator.Error || protocol.AddressError)!protocol.OwnedEndpoint {
    if (listen_opt) |raw| return .{ .endpoint = .{ .tcp = try protocol.parseHostPort(raw) } };
    if (socket_opt) |s| return .{ .endpoint = .{ .unix = s } };
    if (environ_map.get("TAU_SOCKET")) |env_sock| {
        if (env_sock.len > 0) return .{ .endpoint = .{ .unix = env_sock } };
    }
    const sock = try protocol.defaultSocketPath(gpa, environ_map);
    return .{ .endpoint = .{ .unix = sock }, .owned_path = sock };
}

/// Resolves a client endpoint (or launches an embedded daemon for `--no-daemon`),
/// writing user-facing error messages to `stderr` on failure.
pub fn resolveEndpoint(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    conn: ConnOpts,
) ?ResolvedEndpoint {
    if (conn.no_daemon) {
        if (conn.host != null or conn.socket != null) {
            render.writeStderr(io, "tau: --no-daemon cannot be combined with --host or --socket\n");
            return null;
        }
        var owned_sessions: ?[]u8 = null;
        errdefer if (owned_sessions) |p| gpa.free(p);
        const sessions_dir = conn.data_dir orelse blk: {
            const p = protocol.defaultSessionsDir(gpa, environ_map) catch {
                render.writeStderr(io, "tau: out of memory\n");
                return null;
            };
            owned_sessions = p;
            break :blk p;
        };
        const cfg_dir = protocol.defaultConfigDir(gpa, environ_map) catch {
            if (owned_sessions) |p| gpa.free(p);
            render.writeStderr(io, "tau: out of memory\n");
            return null;
        };
        const neutrino_url = conn.neutrino_url orelse environ_map.get("TAU_NEUTRINO") orelse protocol.default_neutrino_url;
        const emb = daemon.Embedded.start(gpa, io, sessions_dir, cfg_dir, neutrino_url, null) catch |err| {
            gpa.free(cfg_dir);
            if (owned_sessions) |p| gpa.free(p);
            render.writeStderr(io, switch (err) {
                error.StoreInitFailed => "tau: failed to open sessions directory\n",
                error.OutOfMemory => "tau: out of memory\n",
                else => "tau: failed to start in-process standalone engine\n",
            });
            return null;
        };
        return .{
            .endpoint = .{ .unix = emb.socketPath() },
            .owned_sessions_dir = owned_sessions,
            .owned_cfg_dir = cfg_dir,
            .embedded = emb,
        };
    }
    const resolved = resolveClientEndpoint(gpa, environ_map, conn) catch |err| {
        render.writeStderr(io, if (err == error.OutOfMemory) "tau: out of memory\n" else "tau: invalid --host / TAU_HOST (expected host:port)\n");
        return null;
    };
    return .{ .endpoint = resolved.endpoint, .owned_sock = resolved.owned_path };
}
