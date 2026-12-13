//! Stateless scriptable CLI client (`tau`) and `tau daemon` command dispatcher.
//! Never auto-starts the daemon: fails fast with a clear message if unreachable.

const std = @import("std");
const protocol = @import("protocol");
const daemon = @import("daemon");
const http = @import("http.zig");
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
    const cmd = args_mod.parseArgs(argv) catch |err| {
        writeStderr(io, switch (err) {
            error.UnknownCommand => "tau: unknown command (try: tau --help)\n",
            error.UnknownFlag => "tau: unknown flag (try: tau --help)\n",
            error.MissingValue => "tau: missing value for argument\n",
            error.MissingSessionId => "tau: missing session id (-s <id>)\n",
            error.InvalidNumber => "tau: invalid numeric flag value\n",
        });
        return 2;
    };

    return switch (cmd) {
        .help => blk: {
            writeStdout(io, usage_text);
            break :blk 0;
        },
        .version => blk: {
            var buf: [64]u8 = undefined;
            const line = std.mem.print(&buf, "tau {s}\n", .{protocol.version}) catch "tau\n";
            writeStdout(io, line);
            break :blk 0;
        },
        .daemon => |cfg| runDaemon(gpa, io, environ_map, cfg.socket, cfg.listen, cfg.data_dir, cfg.neutrino_url, cfg.default_model),
        .health => |conn| runSimpleGet(gpa, io, environ_map, conn, "/health"),
        .tools => |conn| runSimpleGet(gpa, io, environ_map, conn, "/tools"),
        .ls => |conn| runListSessions(gpa, io, environ_map, conn),
        .new_session => |opt| runNewSession(gpa, io, environ_map, opt.conn, opt.cwd, opt.system, opt.model, opt.quiet),
        .tree => |opt| runTree(gpa, io, environ_map, opt.conn, opt.session_id),
        .fork => |opt| runFork(gpa, io, environ_map, opt.conn, opt.session_id, opt.name),
        .distill => |opt| runDistill(gpa, io, environ_map, opt),
        .compact => |opt| runCompact(gpa, io, environ_map, opt.conn, opt.session_id, opt.instructions),
        .rollback => |opt| runRollback(gpa, io, environ_map, opt.conn, opt.session_id, opt.node_id),
        .rm => |opt| runDelete(gpa, io, environ_map, opt.conn, opt.session_id),
        .cancel => |opt| runCancel(gpa, io, environ_map, opt.conn, opt.session_id),
        .send => |opt| runSend(gpa, io, environ_map, opt),
    };
}

const ResolvedEndpoint = struct {
    endpoint: protocol.Endpoint,
    owned_sock: ?[]u8 = null,

    fn deinit(self: *ResolvedEndpoint, gpa: Allocator) void {
        if (self.owned_sock) |p| gpa.free(p);
    }
};

fn resolveEndpoint(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts) ?ResolvedEndpoint {
    const effective_host = conn.host orelse environ_map.get("TAU_HOST");
    if (conn.socket) |s| return .{ .endpoint = .{ .unix = s } };
    if (effective_host) |raw_h| {
        const hp = protocol.parseHostPort(raw_h) catch {
            writeStderr(io, "tau: invalid --host / TAU_HOST (expected host:port)\n");
            return null;
        };
        return .{ .endpoint = .{ .tcp = hp } };
    }
    const sock = protocol.defaultSocketPath(gpa, environ_map) catch {
        writeStderr(io, "tau: out of memory\n");
        return null;
    };
    return .{ .endpoint = .{ .unix = sock }, .owned_sock = sock };
}

fn reportClientError(io: std.Io, err: http.ClientError) u8 {
    writeStderr(io, switch (err) {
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

fn encodeImageFileToDataUri(gpa: Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, ReadFailed }![]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    defer gpa.free(raw);

    const mime: []const u8 = if (std.ascii.endsWithIgnoreCase(path, ".png"))
        "image/png"
    else if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg"))
        "image/jpeg"
    else if (std.ascii.endsWithIgnoreCase(path, ".bmp"))
        "image/bmp"
    else
        "application/octet-stream";

    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    const prefix = try gpa.print("data:{s};base64,", .{mime});
    defer gpa.free(prefix);

    const out = try gpa.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], raw);
    return out;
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
            writeStderr(io, "tau: invalid --listen address (expected host:port)\n");
            return 2;
        };
        break :blk .{ .tcp = hp };
    } else blk: {
        const sock = socket_opt orelse (protocol.defaultSocketPath(gpa, environ_map) catch {
            writeStderr(io, "tau: out of memory\n");
            return 1;
        });
        if (socket_opt == null) owned_sock = @constCast(sock);
        break :blk .{ .unix = sock };
    };

    const sessions_dir = data_dir_opt orelse blk: {
        const p = protocol.defaultSessionsDir(gpa, environ_map) catch {
            writeStderr(io, "tau: out of memory\n");
            return 1;
        };
        owned_data = p;
        break :blk p;
    };

    const cfg_dir = protocol.defaultConfigDir(gpa, environ_map) catch {
        writeStderr(io, "tau: out of memory\n");
        return 1;
    };
    defer gpa.free(cfg_dir);

    var d = daemon.Daemon.bind(gpa, io, .{
        .endpoint = endpoint,
        .sessions_dir = sessions_dir,
        .global_config_dir = cfg_dir,
        .neutrino_url = neutrino_url,
        .default_model = default_model,
    }) catch |err| {
        writeStderr(io, switch (err) {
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
    writeStderr(io, banner);
    d.serveForever();
    return 0;
}

fn runSimpleGet(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, path: []const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);

    if (conn.json or resp.status != 200) {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    if (std.mem.eql(u8, path, "/health")) {
        const parsed = std.json.parseFromSlice(protocol.HealthResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
            writeStdout(io, resp.body);
            writeStdout(io, "\n");
            return 0;
        };
        defer parsed.deinit();
        var buf: [256]u8 = undefined;
        const line = std.mem.print(&buf, "status={s} version={s} sessions={d} tools={d} neutrino={s}\n", .{
            parsed.value.status, parsed.value.version, parsed.value.sessions, parsed.value.tools, parsed.value.neutrino_url,
        }) catch "ok\n";
        writeStdout(io, line);
        return 0;
    }
    const parsed = std.json.parseFromSlice(protocol.ToolsResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    var line_buf: [256]u8 = undefined;
    for (parsed.value.tools) |t| {
        const line = std.mem.print(&line_buf, "{s}\t[{s}]\t{s}\n", .{ t.name, t.source, t.description }) catch continue;
        writeStdout(io, line);
    }
    return 0;
}

fn runNewSession(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, cwd_opt: ?[]const u8, system_opt: ?[]const u8, model_opt: ?[]const u8, quiet: bool) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_cwd: ?[:0]u8 = null;
    defer if (owned_cwd) |c| gpa.free(c);
    const cwd = cwd_opt orelse blk: {
        owned_cwd = std.process.currentPathAlloc(io, gpa) catch {
            writeStderr(io, "tau: cannot determine current working directory\n");
            return 1;
        };
        break :blk owned_cwd.?;
    };

    const body = std.json.Stringify.valueAlloc(gpa, protocol.CreateSessionRequest{
        .cwd = cwd,
        .system = system_opt,
        .model = model_opt,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", "/sessions", body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);

    if (conn.json or (resp.status != 200 and resp.status != 201)) {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return if (resp.status == 200 or resp.status == 201) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.SessionSummary, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    if (quiet) {
        writeStdout(io, parsed.value.id);
        writeStdout(io, "\n");
    } else {
        var buf: [256]u8 = undefined;
        const line = std.mem.print(&buf, "{s}\tbranch={s}\thead={s}\tcwd={s}\n", .{
            parsed.value.id, parsed.value.branch, parsed.value.head, parsed.value.cwd,
        }) catch "created\n";
        writeStdout(io, line);
    }
    return 0;
}

fn runListSessions(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    var resp = http.requestJson(gpa, io, ep.endpoint, "GET", "/sessions", null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);

    if (conn.json or resp.status != 200) {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.SessionsListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    var buf: [320]u8 = undefined;
    for (parsed.value.sessions) |s| {
        const line = std.mem.print(&buf, "{s}\tbranch={s}\thead={s}\tnodes={d}\tcwd={s}\n", .{
            s.id, s.branch, s.head, s.node_count, s.cwd,
        }) catch continue;
        writeStdout(io, line);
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
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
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
        writeStdout(io, line);
    }
    return 0;
}

fn runFork(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, name: ?[]const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}/fork", .{sid}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.ForkRequest{ .name = name }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", path, body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    writeStdout(io, resp.body);
    writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runDistill(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, opt: anytype) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, opt.conn) orelse return 2;
    defer ep.deinit(gpa);

    var owned_img: ?[]u8 = null;
    defer if (owned_img) |im| gpa.free(im);
    var imgs_slice: []const []const u8 = &.{};
    var img_arr: [1][]const u8 = undefined;
    if (opt.image_path) |p| {
        owned_img = encodeImageFileToDataUri(gpa, io, p) catch {
            writeStderr(io, "tau: failed to read image file\n");
            return 1;
        };
        img_arr[0] = owned_img.?;
        imgs_slice = &img_arr;
    }

    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(gpa);
    if (opt.allowed_tools_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |item| {
            const t = std.mem.trim(u8, item, " \t");
            if (t.len > 0) allowed_list.append(gpa, t) catch return 1;
        }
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
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.DistillResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    writeStdout(io, parsed.value.summary);
    writeStdout(io, "\n");
    return 0;
}

fn runCompact(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, instructions: ?[]const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}/compact", .{sid}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.CompactRequest{ .instructions = instructions }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", path, body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    writeStdout(io, resp.body);
    writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runRollback(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8, node_id: []const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}/rollback", .{sid}) catch return 1;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.RollbackRequest{ .node_id = node_id }, .{}) catch return 1;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", path, body) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    writeStdout(io, resp.body);
    writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runDelete(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}", .{sid}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, ep.endpoint, "DELETE", path, null) catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
    }
    return if (resp.status == 200) 0 else 1;
}

fn runCancel(gpa: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, conn: ConnOpts, sid: []const u8) u8 {
    var ep = resolveEndpoint(gpa, io, environ_map, conn) orelse return 2;
    defer ep.deinit(gpa);
    const path = gpa.print("/sessions/{s}/cancel", .{sid}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, ep.endpoint, "POST", path, "{}") catch |err| return reportClientError(io, err);
    defer resp.deinit(gpa);
    if (conn.json or resp.status != 200) {
        writeStdout(io, resp.body);
        writeStdout(io, "\n");
    }
    return if (resp.status == 200) 0 else 1;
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
            writeStderr(io, "tau: failed reading stdin\n");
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
        writeStderr(io, "tau: send requires a message, --image, or piped stdin\n");
        return 2;
    }

    var owned_img: ?[]u8 = null;
    defer if (owned_img) |im| gpa.free(im);
    var imgs_slice: []const []const u8 = &.{};
    var img_arr: [1][]const u8 = undefined;
    if (opt.image_path) |p| {
        owned_img = encodeImageFileToDataUri(gpa, io, p) catch {
            writeStderr(io, "tau: failed to read image file\n");
            return 1;
        };
        img_arr[0] = owned_img.?;
        imgs_slice = &img_arr;
    }

    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(gpa);
    if (opt.allowed_tools_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |item| {
            const t = std.mem.trim(u8, item, " \t");
            if (t.len > 0) allowed_list.append(gpa, t) catch return 1;
        }
    }

    const body = std.json.Stringify.valueAlloc(gpa, protocol.TurnRequest{
        .content = prompt_buf.items,
        .images = imgs_slice,
        .branch = opt.branch,
        .tool_mode = opt.tool_mode,
        .allowed_tools = if (opt.allowed_tools_csv != null) allowed_list.items else null,
        .reasoning_effort = opt.reasoning_effort,
        .max_steps = opt.max_steps,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    const path = gpa.print("/sessions/{s}/turns", .{opt.session_id}) catch return 1;
    defer gpa.free(path);

    const Renderer = struct {
        gpa: Allocator,
        io: std.Io,
        json: bool,
        had_error: bool = false,
        in_delta: bool = false,

        fn onLine(ctx: *anyopaque, json_line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.json) {
                writeStdout(self.io, json_line);
                writeStdout(self.io, "\n");
                return;
            }
            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;
            switch (ev.type) {
                .reasoning => {},
                .delta => {
                    if (ev.text) |t| {
                        writeStdout(self.io, t);
                        self.in_delta = true;
                    }
                },
                .tool_start => {
                    if (self.in_delta) {
                        writeStdout(self.io, "\n");
                        self.in_delta = false;
                    }
                    var buf: [256]u8 = undefined;
                    const msg = std.mem.print(&buf, "[tool:{s}] {s}\n", .{ ev.name orelse "?", ev.arguments orelse "" }) catch "[tool]\n";
                    writeStderr(self.io, msg);
                },
                .tool_end => {
                    var buf: [128]u8 = undefined;
                    const msg = std.mem.print(&buf, "[tool:{s} exit={d}]\n", .{ ev.name orelse "?", ev.exit_code orelse 0 }) catch "[tool done]\n";
                    writeStderr(self.io, msg);
                },
                .turn_done => {
                    if (self.in_delta) writeStdout(self.io, "\n");
                    var buf: [160]u8 = undefined;
                    const msg = std.mem.print(&buf, "[done head={s} steps={d} prompt={d} cached={d} gen={d}]\n", .{
                        ev.head orelse "?",
                        ev.steps orelse 0,
                        ev.prompt_tokens orelse 0,
                        ev.cached_tokens orelse 0,
                        ev.completion_tokens orelse 0,
                    }) catch "[done]\n";
                    writeStderr(self.io, msg);
                },
                .@"error" => {
                    self.had_error = true;
                    writeStderr(self.io, "tau: error: ");
                    writeStderr(self.io, ev.message orelse "unknown error");
                    writeStderr(self.io, "\n");
                },
            }
        }
    };

    var renderer: Renderer = .{ .gpa = gpa, .io = io, .json = opt.conn.json };
    http.postSse(gpa, io, ep.endpoint, path, body, .{
        .ctx = &renderer,
        .onJsonLineFn = Renderer.onLine,
    }) catch |err| return reportClientError(io, err);

    return if (renderer.had_error) 1 else 0;
}

fn writeStdout(io: std.Io, bytes: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

fn writeStderr(io: std.Io, bytes: []const u8) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

const usage_text =
    \\tau - minimal neutrino-first agent harness (single static binary)
    \\
    \\Usage:
    \\  tau daemon   [--socket <path> | --listen <host:port>] [--neutrino <url>] [--data-dir <dir>]
    \\  tau health   [--socket <path> | --host <host:port>] [--json]
    \\  tau tools    [--socket <path> | --host <host:port>] [--json]
    \\  tau new      [--cwd <dir>] [--system <text>] [--model <id>] [--quiet] [--json]
    \\  tau ls       [--json]
    \\  tau send     -s <id> [-b <branch>] [--image <file>] [--tool-mode <m>] [--allowed-tools <a,b>] [--reasoning <lvl>] [--json] [<msg>]
    \\  tau fork     -s <id> [--name <branch>] [--json]
    \\  tau distill  -s <id> [--image <file>] [--allowed-tools <a,b>] [--json] <task>
    \\  tau compact  -s <id> [--json] [<instructions>]
    \\  tau tree     -s <id> [--json]
    \\  tau rollback -s <id> <node_id> [--json]
    \\  tau cancel   -s <id> [--json]
    \\  tau rm       -s <id> [--json]
    \\  tau --version | --help
    \\
;

test {
    _ = args_mod;
}
