//! Stateless scriptable CLI client (`tau`) and `tau daemon` command dispatcher.
//! Never auto-starts the daemon: fails fast with a clear message if unreachable.

const std = @import("std");
const protocol = @import("protocol");
const daemon = @import("daemon");
const http = @import("http");
const render = @import("render.zig");
const talk_choices = @import("talk_choices.zig");
const chat = @import("chat.zig");
const chat_models = @import("chat_models.zig");
const vault_cmd = @import("vault_cmd.zig");
const watch_tui = @import("watch_tui.zig");
/// Pure CLI argument parser and command definitions.
pub const args_mod = @import("args.zig");

const Allocator = std.mem.Allocator;
const ConnOpts = args_mod.ConnOpts;

/// Runs the CLI command and returns a POSIX exit code (`0` OK, `1` runtime error, `2` usage error).
pub fn run(
    gpa: Allocator,
    io: std.Io,
    argv: []const []const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var eff_argv = argv;
    while (eff_argv.len >= 2 and std.mem.eql(u8, eff_argv[0], "--log-level")) {
        protocol.logging.configure(eff_argv[1]);
        eff_argv = eff_argv[2..];
    }
    const cmd = args_mod.parseArgs(eff_argv) catch |err| {
        render.writeStderr(io, switch (err) {
            error.UnknownCommand => "tau: unknown command (try: tau --help)\n",
            error.UnknownFlag => "tau: unknown flag (try: tau --help)\n",
            error.MissingValue => "tau: missing value for argument\n",
            error.MissingSessionId => "tau: missing session id (-s <id>)\n",
            error.InvalidNumber => "tau: invalid numeric flag value\n",
        });
        return 2;
    };

    if (commandLogLevel(cmd)) |spec| {
        protocol.logging.configure(spec);
    }

    return switch (cmd) {
        .help => blk: {
            render.writeStdout(io, usage_text);
            break :blk 0;
        },
        .version => blk: {
            var buf: [64]u8 = undefined;
            const line = std.mem.print(&buf, "tau {s}\n", .{protocol.version}) catch "tau\n";
            render.writeStdout(io, line);
            break :blk 0;
        },
        .daemon => |cfg| runDaemon(gpa, io, environ_map, cfg.socket, cfg.listen, cfg.data_dir, cfg.neutrino_url, cfg.default_model),
        .health => |conn| runHealth(gpa, io, environ_map, conn),
        .models => |opt| runModels(gpa, io, environ_map, opt),
        .tools => |opt| runTools(gpa, io, environ_map, opt.conn, opt.cwd),
        .skills => |opt| runSkills(gpa, io, environ_map, opt.conn, opt.cwd, opt.show_name),
        .vram => |opt| runVram(gpa, io, environ_map, opt),
        .ls => |conn| runListSessions(gpa, io, environ_map, conn),
        .new_session => |opt| runNewSession(gpa, io, environ_map, opt.conn, opt.cwd, opt.system, opt.persona, opt.model, opt.quiet, opt.private, opt.plain),
        .tree => |opt| runTree(gpa, io, environ_map, opt.conn, opt.session_id),
        .show => |opt| runShow(gpa, io, environ_map, opt.conn, opt.session_id, opt.node_id),
        .fork => |opt| runFork(gpa, io, environ_map, opt.conn, opt.session_id, opt.name),
        .distill => |opt| runDistill(gpa, io, environ_map, opt),
        .compact => |opt| runCompact(gpa, io, environ_map, opt.conn, opt.session_id, opt.instructions),
        .rollback => |opt| runRollback(gpa, io, environ_map, opt.conn, opt.session_id, opt.node_id),
        .rm => |opt| runDelete(gpa, io, environ_map, opt.conn, opt.session_id),
        .cancel => |opt| runCancel(gpa, io, environ_map, opt.conn, opt.session_id),
        .heard => |opt| runHeard(gpa, io, environ_map, opt),
        .tasks => |opt| runTasks(gpa, io, environ_map, opt.conn, opt.session_id),
        .task => |opt| runTaskShow(gpa, io, environ_map, opt.conn, opt.task_id),
        .task_cancel => |opt| runTaskCancel(gpa, io, environ_map, opt.conn, opt.task_id),
        .events => |opt| runEvents(gpa, io, environ_map, opt),
        .send => |opt| runSend(gpa, io, environ_map, opt),
        .chat => |opt| runChat(gpa, io, environ_map, opt),
        .vault => |opt| runVault(gpa, io, environ_map, opt.conn, opt.opts),
        .watch => |opt| runWatch(gpa, io, environ_map, opt.conn, opt.session_id, opt.interval_ms),
        .modes => |conn| execJsonCmd(gpa, io, environ_map, conn, "GET", "/modes", null, true),
        .profiles => |opt| blk: {
            const p = gpa.print("/profiles/{s}", .{opt.model}) catch break :blk 1;
            defer gpa.free(p);
            break :blk execJsonCmd(gpa, io, environ_map, opt.conn, "GET", p, null, true);
        },
        .crons => |conn| execJsonCmd(gpa, io, environ_map, conn, "GET", "/crons", null, true),
        .search => |opt| runSearch(gpa, io, environ_map, opt),
    };
}

const ResolvedEndpoint = struct {
    endpoint: protocol.Endpoint,
    owned_sock: ?[]u8 = null,
    owned_sessions_dir: ?[]u8 = null,
    owned_cfg_dir: ?[]u8 = null,
    embedded: ?daemon.Embedded = null,

    fn deinit(self: *ResolvedEndpoint, gpa: Allocator) void {
        if (self.embedded) |*emb| emb.deinit();
        if (self.owned_sock) |p| gpa.free(p);
        if (self.owned_sessions_dir) |p| gpa.free(p);
        if (self.owned_cfg_dir) |p| gpa.free(p);
    }
};

fn resolveEndpoint(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts) ?ResolvedEndpoint {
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
    const effective_host = conn.host orelse environ_map.get("TAU_HOST");
    if (conn.socket) |s| return .{ .endpoint = .{ .unix = s } };
    if (effective_host) |raw_h| {
        const hp = protocol.parseHostPort(raw_h) catch {
            render.writeStderr(io, "tau: invalid --host / TAU_HOST (expected host:port)\n");
            return null;
        };
        return .{ .endpoint = .{ .tcp = hp } };
    }
    const sock = protocol.defaultSocketPath(gpa, environ_map) catch {
        render.writeStderr(io, "tau: out of memory\n");
        return null;
    };
    return .{ .endpoint = .{ .unix = sock }, .owned_sock = sock };
}

fn reportClientError(io: std.Io, err: http.ClientError) u8 {
    render.writeStderr(io, switch (err) {
        error.DaemonNotRunning => "tau: daemon is not running (start with: tau daemon)\n",
        error.SocketPathTooLong => "tau: Unix socket path exceeds 108 bytes\n",
        error.InvalidAddress => "tau: invalid daemon host address\n",
        error.MalformedResponse => "tau: malformed HTTP response from daemon\n",
        error.HttpError => "tau: daemon returned an HTTP error\n",
        error.IoFailed => "tau: communication error with daemon\n",
        error.OutOfMemory => "tau: out of memory\n",
    });
    return 1;
}

fn runDaemon(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    socket_opt: ?[]const u8,
    listen_opt: ?[]const u8,
    data_dir_opt: ?[]const u8,
    neutrino_url: []const u8,
    default_model: []const u8,
) u8 {
    var owned_sock: ?[]u8 = null;
    defer if (owned_sock) |p| gpa.free(p);
    var owned_data: ?[]u8 = null;
    defer if (owned_data) |p| gpa.free(p);

    const endpoint: protocol.Endpoint = if (listen_opt) |raw| blk: {
        const hp = protocol.parseHostPort(raw) catch {
            render.writeStderr(io, "tau: invalid --listen address (expected host:port)\n");
            return 2;
        };
        break :blk .{ .tcp = hp };
    } else blk: {
        const sock = socket_opt orelse (protocol.defaultSocketPath(gpa, environ_map) catch return 1);
        if (socket_opt == null) owned_sock = @constCast(sock);
        break :blk .{ .unix = sock };
    };

    const sessions_dir = data_dir_opt orelse blk: {
        const p = protocol.defaultSessionsDir(gpa, environ_map) catch return 1;
        owned_data = p;
        break :blk p;
    };
    const cfg_dir = protocol.defaultConfigDir(gpa, environ_map) catch return 1;
    defer gpa.free(cfg_dir);

    const private_ttl_s: i64 = if (environ_map.get("TAU_PRIVATE_TTL_S")) |raw_ttl|
        std.fmt.parseInt(i64, raw_ttl, 10) catch (12 * 3600)
    else
        12 * 3600;

    var d = daemon.Daemon.bind(gpa, io, .{
        .endpoint = endpoint,
        .sessions_dir = sessions_dir,
        .global_config_dir = cfg_dir,
        .home_dir = environ_map.get("HOME"),
        .neutrino_url = neutrino_url,
        .default_model = default_model,
        .private_idle_ttl_s = private_ttl_s,
    }) catch |err| {
        render.writeStderr(io, switch (err) {
            error.AlreadyRunning => "tau: daemon is already running on this socket\n",
            error.SocketPathTooLong => "tau: Unix socket path exceeds 108 bytes\n",
            error.InvalidAddress => "tau: invalid listen IP address\n",
            error.CreateDirFailed => "tau: failed to create socket parent directory\n",
            error.BindFailed => "tau: failed to bind daemon listener\n",
            error.StoreInitFailed => "tau: failed to open sessions directory\n",
            error.OutOfMemory => "tau: out of memory\n",
        });
        return 1;
    };
    defer d.deinit();

    var msg_buf: [320]u8 = undefined;
    const banner = switch (endpoint) {
        .unix => |p| std.mem.print(&msg_buf, "tau daemon {s} listening on unix://{s} (neutrino={s})\n", .{
            protocol.version, p, neutrino_url,
        }) catch "tau daemon listening\n",
        .tcp => |hp| std.mem.print(&msg_buf, "tau daemon {s} listening on http://{s}:{d} (neutrino={s})\n", .{
            protocol.version, hp.host, hp.port, neutrino_url,
        }) catch "tau daemon listening\n",
    };
    render.writeStderr(io, banner);
    d.serveForever();
    return 0;
}

fn runHealth(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", "/health", null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.HealthResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    var buf: [256]u8 = undefined;
    const line = std.mem.print(&buf, "status={s} version={s} sessions={d} tools={d} neutrino={s}\n", .{
        parsed.value.status, parsed.value.version, parsed.value.sessions, parsed.value.tools, parsed.value.neutrino_url,
    }) catch "ok\n";
    render.writeStdout(io, line);
    return 0;
}

fn runTools(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, cwd_opt: ?[]const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_cwd: ?[:0]u8 = null;
    defer if (owned_cwd) |c| gpa.free(c);
    const cwd = cwd_opt orelse blk: {
        owned_cwd = std.process.currentPathAlloc(io, gpa) catch break :blk "";
        break :blk owned_cwd.?;
    };
    const path = if (cwd.len > 0) blk: {
        const enc = protocol.urlEncode(gpa, cwd) catch return 1;
        defer gpa.free(enc);
        break :blk gpa.print("/tools?cwd={s}", .{enc}) catch return 1;
    } else gpa.dupe(u8, "/tools") catch return 1;
    defer gpa.free(path);

    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    render.printToolsTable(gpa, io, resp.body);
    return 0;
}

fn runSkills(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    conn: ConnOpts,
    cwd_opt: ?[]const u8,
    show_name: ?[]const u8,
) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_cwd: ?[:0]u8 = null;
    defer if (owned_cwd) |c| gpa.free(c);
    const cwd = cwd_opt orelse blk: {
        owned_cwd = std.process.currentPathAlloc(io, gpa) catch break :blk "";
        break :blk owned_cwd.?;
    };
    const enc = if (cwd.len > 0) (protocol.urlEncode(gpa, cwd) catch return 1) else null;
    defer if (enc) |e| gpa.free(e);

    const path = if (show_name) |sname| (if (enc) |e|
        gpa.print("/skills/{s}?cwd={s}", .{ sname, e }) catch return 1
    else
        gpa.print("/skills/{s}", .{sname}) catch return 1) else (if (enc) |e|
        gpa.print("/skills?cwd={s}", .{e}) catch return 1
    else
        gpa.dupe(u8, "/skills") catch return 1);
    defer gpa.free(path);

    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    if (show_name != null) {
        const parsed = std.json.parseFromSlice(protocol.SkillDetailResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
            render.writeStdout(io, resp.body);
            render.writeStdout(io, "\n");
            return 0;
        };
        defer parsed.deinit();
        render.writeStdout(io, parsed.value.body);
        render.writeStdout(io, "\n");
        return 0;
    }
    const parsed = std.json.parseFromSlice(protocol.SkillsListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    var buf: [384]u8 = undefined;
    for (parsed.value.skills) |s| {
        const line = std.mem.print(&buf, "{s}\t[{s}]\t{d}B\t{s}\n", .{
            s.name, s.scope, s.bytes, s.description[0..@min(s.description.len, 90)],
        }) catch continue;
        render.writeStdout(io, line);
    }
    return 0;
}

fn runVram(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);

    const is_post = opt.free_mib != null or opt.ceiling_mib != null or opt.auto_vram != null;
    var body_owned: ?[]u8 = null;
    defer if (body_owned) |b| gpa.free(b);
    if (is_post) {
        const Payload = struct {
            free_mib: ?u64 = null,
            vram_ceiling_mib: ?u64 = null,
            auto_vram: ?bool = null,
        };
        body_owned = std.json.Stringify.valueAlloc(gpa, Payload{
            .free_mib = opt.free_mib,
            .vram_ceiling_mib = opt.ceiling_mib,
            .auto_vram = opt.auto_vram,
        }, .{ .emit_null_optional_fields = false }) catch return 1;
    }

    if (!is_post) {
        var resp = http.requestJson(gpa, io, ep.endpoint, "GET", "/vram/status", null) catch |err| return reportClientError(io, err);
        defer resp.deinit(gpa);
        if (opt.conn.json or resp.status != 200) {
            render.writeStdout(io, resp.body);
            render.writeStdout(io, "\n");
            return if (resp.status == 200) 0 else 1;
        }
        const tbl = render.formatVramStatusTable(gpa, resp.body) catch {
            render.writeStdout(io, resp.body);
            render.writeStdout(io, "\n");
            return 0;
        };
        defer gpa.free(tbl);
        render.writeStdout(io, tbl);
        if (tbl.len == 0 or tbl[tbl.len - 1] != '\n') render.writeStdout(io, "\n");
        return 0;
    }

    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", "/vram", body_owned) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    render.writeStdout(io, resp.body);
    render.writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runNewSession(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, cwd_opt: ?[]const u8, system_opt: ?[]const u8, persona_opt: ?[]const u8, model_opt: ?[]const u8, quiet: bool, private: bool, plain: bool) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_cwd: ?[:0]u8 = null;
    defer if (owned_cwd) |c| gpa.free(c);
    const cwd = cwd_opt orelse blk: {
        owned_cwd = std.process.currentPathAlloc(io, gpa) catch {
            render.writeStderr(io, "tau: cannot determine current working directory\n");
            return 1;
        };
        break :blk owned_cwd.?;
    };

    const body = std.json.Stringify.valueAlloc(gpa, protocol.CreateSessionRequest{
        .cwd = cwd,
        .system = system_opt,
        .persona = persona_opt,
        .model = model_opt,
        .private = private,
        .plain = plain,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", "/sessions", body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or (resp.status != 200 and resp.status != 201)) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200 or resp.status == 201) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.SessionSummary, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    if (quiet) {
        render.writeStdout(io, parsed.value.id);
        render.writeStdout(io, "\n");
    } else {
        var buf: [256]u8 = undefined;
        const line = std.mem.print(&buf, "{s}\tbranch={s}\thead={s}\tcwd={s}\n", .{
            parsed.value.id, parsed.value.branch, parsed.value.head, parsed.value.cwd,
        }) catch "created\n";
        render.writeStdout(io, line);
    }
    return 0;
}

fn runListSessions(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", "/sessions", null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.SessionsListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    var buf: [512]u8 = undefined;
    for (parsed.value.sessions) |s| {
        const pin: []const u8 = if (s.pinned) "* " else "  ";
        const title_str: []const u8 = s.title orelse "-";
        const line = std.mem.print(&buf, "{s}{s}\t{s}\tbranch={s}\tnodes={d}\tcwd={s}\n", .{
            pin, s.id, title_str, s.branch, s.node_count, s.cwd,
        }) catch continue;
        render.writeStdout(io, line);
    }
    return 0;
}

fn runTree(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}", .{sid}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    var buf: [320]u8 = undefined;
    for (parsed.value.nodes) |n| {
        const mark: []const u8 = if (std.mem.eql(u8, n.id, parsed.value.summary.head)) "*" else " ";
        const parent = n.parent orelse "-";
        const preview_raw = n.content orelse n.tool_name orelse "";
        const line = std.mem.print(&buf, "{s} {s}\t<- {s}\t[{s}]\t{s}\n", .{
            mark, n.id, parent, @tagName(n.kind), preview_raw[0..@min(preview_raw.len, 60)],
        }) catch continue;
        render.writeStdout(io, line);
    }
    return 0;
}

fn runShow(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, node_id: []const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}", .{sid}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 1;
    }
    if (!render.printNodeDetail(gpa, io, resp.body, node_id, conn.json)) {
        render.writeStderr(io, "tau: node not found\n");
        return 1;
    }
    return 0;
}

fn execJsonCmd(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    conn: ConnOpts,
    method: []const u8,
    path: []const u8,
    body: ?[]const u8,
    always_print: bool,
) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    var resp = http.requestJson(gpa, io, ep.endpoint, method, path, body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (always_print or conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
    }
    return if (resp.status == 200) 0 else 1;
}

fn splitCsvList(gpa: Allocator, csv: []const u8, out: *std.ArrayList([]const u8)) bool {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |item| {
        const t = std.mem.trim(u8, item, " \t");
        if (t.len > 0) out.append(gpa, t) catch return false;
    }
    return true;
}

fn runFork(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, name: ?[]const u8) u8 {
    const path = gpa.print("/sessions/{s}/fork", .{sid}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.ForkRequest{ .name = name }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);
    return execJsonCmd(gpa, io, environ_map, conn, "POST", path, body, true);
}

fn runDistill(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_img: ?[]u8 = null;
    defer if (owned_img) |im| gpa.free(im);
    var imgs_slice: []const []const u8 = &.{};
    var img_arr: [1][]const u8 = undefined;
    if (opt.image_path) |p| {
        owned_img = render.encodeImageFileToDataUri(gpa, io, p) catch {
            render.writeStderr(io, "tau: failed to read image file\n");
            return 1;
        };
        img_arr[0] = owned_img.?;
        imgs_slice = &img_arr;
    }

    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(gpa);
    if (opt.allowed_tools_csv) |csv| {
        if (!splitCsvList(gpa, csv, &allowed_list)) return 1;
    }

    const body = std.json.Stringify.valueAlloc(gpa, protocol.DistillRequest{
        .task = opt.task,
        .images = imgs_slice,
        .allowed_tools = if (opt.allowed_tools_csv != null) allowed_list.items else null,
        .reasoning_effort = opt.reasoning_effort,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    const path = gpa.print("/sessions/{s}/distill", .{opt.session_id}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", path, body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (opt.conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.DistillResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    render.writeStdout(io, parsed.value.summary);
    render.writeStdout(io, "\n");
    return 0;
}

fn runCompact(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, instructions: ?[]const u8) u8 {
    const path = gpa.print("/sessions/{s}/compact", .{sid}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.CompactRequest{ .instructions = instructions }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);
    return execJsonCmd(gpa, io, environ_map, conn, "POST", path, body, true);
}

fn runRollback(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, node_id: []const u8) u8 {
    const path = gpa.print("/sessions/{s}/rollback", .{sid}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.RollbackRequest{ .node_id = node_id }, .{}) catch return 1;
    defer gpa.free(body);
    return execJsonCmd(gpa, io, environ_map, conn, "POST", path, body, true);
}

fn runDelete(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8) u8 {
    const path = gpa.print("/sessions/{s}", .{sid}) catch return 1;
    defer gpa.free(path);
    return execJsonCmd(gpa, io, environ_map, conn, "DELETE", path, null, false);
}

fn runCancel(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8) u8 {
    const path = gpa.print("/sessions/{s}/cancel", .{sid}) catch return 1;
    defer gpa.free(path);
    return execJsonCmd(gpa, io, environ_map, conn, "POST", path, "{}", false);
}

fn runHeard(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    const path = gpa.print("/sessions/{s}/heard", .{opt.session_id}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.HeardRequest{
        .heard_bytes = opt.heard_bytes,
        .node_id = opt.node_id,
        .branch = opt.branch,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);
    return execJsonCmd(gpa, io, environ_map, opt.conn, "PATCH", path, body, true);
}

fn runTasks(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid_opt: ?[]const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = if (sid_opt) |sid|
        gpa.print("/tasks?session_id={s}", .{sid}) catch return 1
    else
        gpa.dupe(u8, "/tasks") catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.TasksListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    var buf: [320]u8 = undefined;
    for (parsed.value.tasks) |t| {
        const line = std.mem.print(&buf, "{s}\t[{s}]\tsession={s}\treasoning={s}\tsteps={d}\t{s}\n", .{
            t.id, @tagName(t.status), t.session_id, t.reasoning_effort, t.steps, t.goal[0..@min(t.goal.len, 60)],
        }) catch continue;
        render.writeStdout(io, line);
    }
    return 0;
}

fn runTaskShow(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, tid: []const u8) u8 {
    const path = gpa.print("/tasks/{s}", .{tid}) catch return 1;
    defer gpa.free(path);
    return execJsonCmd(gpa, io, environ_map, conn, "GET", path, null, true);
}

fn runTaskCancel(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, tid: []const u8) u8 {
    const path = gpa.print("/tasks/{s}/cancel", .{tid}) catch return 1;
    defer gpa.free(path);
    return execJsonCmd(gpa, io, environ_map, conn, "POST", path, "{}", true);
}

fn runEvents(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}/events?after={d}&wait_ms={d}", .{ opt.session_id, opt.after, opt.wait_ms }) catch return 1;
    defer gpa.free(path);
    var renderer: render.SseRenderer = .{ .gpa = gpa, .io = io, .json = opt.conn.json };
    http.getSse(gpa, io, ep.endpoint, path, .{
        .ctx = &renderer,
        .onJsonLineFn = render.SseRenderer.onLine,
    }) catch |err| return reportClientError(io, err);
    return if (renderer.had_error) 1 else 0;
}

fn runSend(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);

    var prompt_buf: std.ArrayList(u8) = .empty;
    defer prompt_buf.deinit(gpa);

    const stdin_file = std.Io.File.stdin();
    const stdin_is_pipe = blk: {
        const st = stdin_file.stat(io) catch break :blk false;
        break :blk (st.kind == .named_pipe or st.kind == .file);
    };
    if (stdin_is_pipe) {
        var rbuf: [4096]u8 = undefined;
        var sr = stdin_file.reader(io, &rbuf);
        const piped = sr.interface.allocRemaining(gpa, .limited(4 << 20)) catch {
            render.writeStderr(io, "tau: failed reading stdin\n");
            return 1;
        };
        defer gpa.free(piped);
        if (piped.len > 0) prompt_buf.appendSlice(gpa, piped) catch return 1;
    }
    if (opt.message) |msg| {
        if (prompt_buf.items.len > 0) prompt_buf.appendSlice(gpa, "\n\n") catch return 1;
        prompt_buf.appendSlice(gpa, msg) catch return 1;
    }
    if (prompt_buf.items.len == 0 and opt.image_path == null) {
        render.writeStderr(io, "tau: send requires a message, --image, or piped stdin\n");
        return 2;
    }

    var owned_img: ?[]u8 = null;
    defer if (owned_img) |im| gpa.free(im);
    var imgs_slice: []const []const u8 = &.{};
    var img_arr: [1][]const u8 = undefined;
    if (opt.image_path) |p| {
        owned_img = render.encodeImageFileToDataUri(gpa, io, p) catch {
            render.writeStderr(io, "tau: failed to read image file\n");
            return 1;
        };
        img_arr[0] = owned_img.?;
        imgs_slice = &img_arr;
    }

    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(gpa);
    if (opt.allowed_tools_csv) |csv| {
        if (!splitCsvList(gpa, csv, &allowed_list)) return 1;
    }

    const body = std.json.Stringify.valueAlloc(gpa, protocol.TurnRequest{
        .content = prompt_buf.items,
        .images = imgs_slice,
        .branch = opt.branch,
        .tool_mode = opt.tool_mode,
        .allowed_tools = if (opt.allowed_tools_csv != null) allowed_list.items else null,
        .reasoning_effort = opt.reasoning_effort,
        .max_steps = opt.max_steps,
        .approvals = "deny",
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    const path = gpa.print("/sessions/{s}/turns", .{opt.session_id}) catch return 1;
    defer gpa.free(path);

    var renderer: render.SseRenderer = .{ .gpa = gpa, .io = io, .json = opt.conn.json };
    http.postSse(gpa, io, ep.endpoint, path, body, .{
        .ctx = &renderer,
        .onJsonLineFn = render.SseRenderer.onLine,
    }) catch |err| return reportClientError(io, err);
    return if (renderer.had_error) 1 else 0;
}

fn commandLogLevel(cmd: args_mod.Command) ?[]const u8 {
    return switch (cmd) {
        .help, .version => null,
        .daemon => |d| d.log_level,
        .health => |c| c.log_level,
        .models => |o| o.conn.log_level,
        .ls => |c| c.log_level,
        .tools => |o| o.conn.log_level,
        .skills => |o| o.conn.log_level,
        .vram => |o| o.conn.log_level,
        .new_session => |o| o.conn.log_level,
        .tree => |o| o.conn.log_level,
        .show => |o| o.conn.log_level,
        .fork => |o| o.conn.log_level,
        .distill => |o| o.conn.log_level,
        .compact => |o| o.conn.log_level,
        .rollback => |o| o.conn.log_level,
        .rm => |o| o.conn.log_level,
        .cancel => |o| o.conn.log_level,
        .heard => |o| o.conn.log_level,
        .tasks => |o| o.conn.log_level,
        .task => |o| o.conn.log_level,
        .task_cancel => |o| o.conn.log_level,
        .events => |o| o.conn.log_level,
        .send => |o| o.conn.log_level,
        .chat => |o| o.conn.log_level,
        .vault => |o| o.conn.log_level,
        .watch => |o| o.conn.log_level,
        .modes => |c| c.log_level,
        .profiles => |o| o.conn.log_level,
        .crons => |c| c.log_level,
        .search => |o| o.conn.log_level,
    };
}

fn runSearch(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);

    const enc_q = protocol.urlEncode(gpa, opt.query) catch return 1;
    defer gpa.free(enc_q);
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    path.print(gpa, "/search?q={s}", .{enc_q}) catch return 1;
    if (opt.project) |p| {
        const ep_p = protocol.urlEncode(gpa, p) catch return 1;
        defer gpa.free(ep_p);
        path.print(gpa, "&project={s}", .{ep_p}) catch return 1;
    }
    if (opt.kind) |k| path.print(gpa, "&kind={s}", .{k}) catch return 1;
    if (opt.limit) |l| path.print(gpa, "&limit={d}", .{l}) catch return 1;
    if (opt.regex) path.appendSlice(gpa, "&regex=1") catch return 1;

    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path.items, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (opt.conn.json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const fmt = render.formatSearchResults(gpa, resp.body) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer gpa.free(fmt);
    render.writeStdout(io, fmt);
    render.writeStdout(io, "\n");
    return 0;
}

fn runVault(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, opts: vault_cmd.VaultOptions) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    return vault_cmd.runVault(gpa, io, environ_map, ep.endpoint, conn.json, opts);
}

fn runModels(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);
    return chat_models.runCliModels(gpa, io, ep.endpoint, opt.action, opt.model_id, null, opt.force, opt.conn.json);
}

fn runChat(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    opt: anytype,
) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_cwd: ?[:0]u8 = null;
    defer if (owned_cwd) |c| gpa.free(c);
    // The daemon does not know from where a short path starts; one it does not have here may be there.
    owned_cwd = if (opt.cwd) |c| (if (std.mem.startsWith(u8, c, "/") or std.mem.startsWith(u8, c, "~")) null else std.Io.Dir.cwd().realPathFileAlloc(io, c, gpa) catch null) else std.process.currentPathAlloc(io, gpa) catch null;
    const cwd = owned_cwd orelse opt.cwd orelse ".";

    var owned_desktop_sock: ?[]u8 = null;
    defer if (owned_desktop_sock) |ds| gpa.free(ds);
    const desktop_socket: ?[]const u8 = if (opt.desktop_mode != null) blk: {
        if (opt.desktop_socket) |s| break :blk s;
        owned_desktop_sock = protocol.desktop.defaultSocketPathAlloc(gpa, environ_map) catch break :blk null;
        break :blk owned_desktop_sock;
    } else null;

    const choices = talk_choices.pathAlloc(gpa, environ_map) catch null;
    defer if (choices) |p| gpa.free(p);
    var room: [128]u8 = undefined;
    return chat.run(gpa, io, .{
        .talk = opt.talk,
        .choices = choices,
        .endpoint = ep.endpoint,
        .doors = .fromMap(environ_map, &room),
        .lend = .fromMap(environ_map),
        .session_id = opt.session_id,
        .cwd = cwd,
        .cwd_chosen = opt.cwd != null,
        .branch = opt.branch,
        .system = opt.system,
        .persona = opt.persona,
        .model = opt.model,
        .reasoning = opt.reasoning,
        .tool_mode = opt.tool_mode,
        .allowed_tools_csv = opt.allowed_tools_csv,
        .show_thoughts = opt.show_thoughts,
        .private = opt.private,
        .plain = opt.plain,
        .desktop_mode = opt.desktop_mode,
        .desktop_socket = desktop_socket,
        .term_env = .fromMap(environ_map),
    });
}

fn runWatch(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    conn: ConnOpts,
    session_id: ?[]const u8,
    interval_ms: u64,
) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 1;
    defer ep.deinit(gpa);
    return watch_tui.runInteractive(gpa, io, ep.endpoint, session_id, interval_ms, .fromMap(environ_map));
}

const usage_text =
    \\tau - minimal neutrino-first agent harness (single static binary)
    \\
    \\Usage:
    \\  tau daemon   [--socket <path> | --listen <host:port>] [--neutrino <url>] [--data-dir <dir>]
    \\  tau health   [--socket <path> | --host <host:port>] [--json]
    \\  tau models   [use <id> | unload] [--force] [--json]
    \\  tau modes    [--json]
    \\  tau profiles <model> [--json]
    \\  tau crons    [--json]
    \\  tau tools    [--cwd <dir>] [--json]
    \\  tau skills   [show <name>] [--cwd <dir>] [--json]
    \\  tau vram     [--free <MiB> | --ceiling <MiB> | --auto | --no-auto] [--json]
    \\  tau new      [--cwd <dir>] [--system <text>] [--persona <text>] [--model <id>] [--private|-p] [--plain] [--quiet] [--json]
    \\  tau ls | sessions [--json]
    \\  tau send     -s <id> [-b <branch>] [--image <file>] [--tool-mode <m>] [--allowed-tools <a,b>] [--reasoning <lvl>] [--json] [<msg>]
    \\  tau chat     [-s <id>] [--cwd <dir>] [-b <branch>] [--persona <name>] [--desktop[=live|pip]] [--desktop-socket <p>] [--private|-p] [--plain] [--reasoning <lvl>] [--tool-mode <m>] [--allowed-tools <a,b>] [--thoughts]
    \\               [--talk] [--voice <id>] [--lang <code>] [--speed <0.5..1.5>] [--hold] [--once]
    \\  tau watch    [-s <id>] [--interval <ms>] [--socket <path> | --host <host:port>]
    \\  tau vault    status|init|unlock|lock|migrate|add-slot|rm-slot|export-session [--json]
    \\
    \\Standalone (in-process, no external daemon):
    \\  Add --no-daemon (or --standalone) [--neutrino <url>] [--data-dir <dir>] to any client command.
    \\  Environment: TAU_HOST=<host:port>, TAU_NEUTRINO=<url>.
    \\
    \\Suite apps (separate binaries built via `zig build apps` on top of `tau daemon`):
    \\  tau-assistant  voice & hands-free assistant
    \\  tau-imagine    multimodal Art-Director CLI & Studio Web UI
    \\  tau-desktop    client-side Wayland/Hyprland Computer Use service
    \\
    \\  tau heard    -s <id> --bytes <N> [--node <id>] [--branch <name>] [--json]
    \\  tau tasks    [-s <id>] [--json]
    \\  tau task     <task_id> [--json]
    \\  tau task-cancel <task_id> [--json]
    \\  tau events   -s <id> [--after <seq>] [--wait-ms <ms>] [--json]
    \\  tau fork     -s <id> [--name <branch>] [--json]
    \\  tau distill  -s <id> [--image <file>] [--allowed-tools <a,b>] [--json] <task>
    \\  tau compact  -s <id> [--json] [<instructions>]
    \\  tau tree     -s <id> [--json]
    \\  tau show     -s <id> <node_id> [--json]
    \\  tau rollback -s <id> <node_id> [--json]
    \\  tau cancel   -s <id> [--json]
    \\  tau rm       -s <id> [--json]
    \\  tau --version | --help
    \\
;

test {
    _ = args_mod;
    _ = chat;
    _ = chat_models;
    _ = @import("chat_autonomy.zig");
    _ = @import("chat_agents.zig");
    _ = watch_tui;
    _ = @import("chat_desktop.zig");
    _ = @import("chat_render.zig");
    _ = @import("chat_entry.zig");
    _ = @import("chat_steps.zig");
    _ = @import("chat_reel.zig");
    _ = @import("chat_pictures.zig");
    _ = @import("chat_motion.zig");
    _ = @import("doors.zig");
    _ = talk_choices;
    _ = @import("qa_test.zig");
}
