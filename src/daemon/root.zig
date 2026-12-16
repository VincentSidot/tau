//! Headless `tau daemon` HTTP/1.1 + SSE server over Unix domain socket or TCP.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("core");
const routes = @import("routes.zig");
/// Frontend `client_tools` pending registry and payload parser.
pub const client_tools = @import("client_tools.zig");

const log = std.log.scoped(.daemon);
const Allocator = std.mem.Allocator;

/// Signal-safe shutdown state for clean `SIGINT`/`SIGTERM` socket cleanup.
const signal_stop = struct {
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static atomic
    var stop_flag = std.atomic.Value(bool).init(false);
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires static listen fd to unblock accept
    var listen_fd = std.atomic.Value(i32).init(-1);

    fn install(fd: std.posix.fd_t) void {
        stop_flag.store(false, .release);
        listen_fd.store(@intCast(fd), .release);
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const act = std.posix.Sigaction{
                .handler = .{ .handler = handleSignal },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            std.posix.sigaction(std.posix.SIG.INT, &act, null);
            std.posix.sigaction(std.posix.SIG.TERM, &act, null);
        }
    }

    fn clear() void {
        listen_fd.store(-1, .release);
    }

    fn handleSignal(_: std.posix.SIG) callconv(.c) void {
        stop_flag.store(true, .release);
        const fd = listen_fd.swap(-1, .acq_rel);
        if (fd >= 0 and comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            _ = std.posix.system.shutdown(fd, std.posix.SHUT.RDWR);
        }
    }
};

/// Configuration for running `tau daemon`.
pub const Config = struct {
    endpoint: protocol.Endpoint,
    sessions_dir: []const u8,
    global_config_dir: ?[]const u8 = null,
    neutrino_url: []const u8 = "http://127.0.0.1:8081",
    default_model: []const u8 = "qwen4-35b-a3b",
    /// Optional LLM override used by unit tests (`null` uses `HttpClient`).
    llm_override: ?llm.Client = null,
};

/// Errors returned while starting or serving the daemon listener.
pub const Error = error{
    OutOfMemory,
    InvalidAddress,
    SocketPathTooLong,
    AlreadyRunning,
    BindFailed,
    CreateDirFailed,
    StoreInitFailed,
};

/// Bound daemon listener and shared session engine.
pub const Daemon = struct {
    gpa: Allocator,
    io: std.Io,
    config: Config,
    server: std.Io.net.Server,
    unix_path: ?[]u8 = null,
    engine: core.Engine,
    http_llm: llm.HttpClient,
    mu: std.Io.Mutex = .init,
    active_cancels: std.StringHashMap(*std.atomic.Value(bool)),
    pending_calls: client_tools.PendingClientCalls = .{},
    stop_flag: std.atomic.Value(bool) = .init(false),
    active_workers: std.atomic.Value(u32) = .init(0),

    /// Binds the configured Unix socket or TCP address and opens the session store.
    pub fn bind(gpa: Allocator, io: std.Io, config: Config) Error!Daemon {
        var eng = core.Engine.init(gpa, io, config.sessions_dir, config.global_config_dir) catch return error.StoreInitFailed;
        errdefer eng.deinit();

        var unix_path: ?[]u8 = null;
        errdefer if (unix_path) |p| gpa.free(p);

        const srv = switch (config.endpoint) {
            .unix => |path| blk: {
                unix_path = gpa.dupe(u8, path) catch return error.OutOfMemory;
                if (std.Io.Dir.path.dirname(path)) |parent| {
                    if (parent.len > 0) {
                        std.Io.Dir.cwd().createDirPath(io, parent) catch return error.CreateDirFailed;
                    }
                }
                const ua = std.Io.net.UnixAddress.init(path) catch return error.SocketPathTooLong;
                if (ua.connect(io)) |probe| {
                    probe.close(io);
                    return error.AlreadyRunning;
                } else |_| {
                    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return error.BindFailed,
                    };
                }
                break :blk ua.listen(io, .{}) catch return error.BindFailed;
            },
            .tcp => |hp| blk: {
                const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidAddress;
                break :blk addr.listen(io, .{ .reuse_address = true }) catch return error.BindFailed;
            },
        };

        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .server = srv,
            .unix_path = unix_path,
            .engine = eng,
            .http_llm = llm.HttpClient.init(io, config.neutrino_url),
            .active_cancels = std.StringHashMap(*std.atomic.Value(bool)).init(gpa),
        };
    }

    /// Closes the listener socket, removes the Unix socket file if owned, and frees resources.
    pub fn deinit(self: *Daemon) void {
        self.server.deinit(self.io);
        self.pending_calls.deinit(self.gpa);
        self.active_cancels.deinit();
        self.engine.deinit();
        if (self.unix_path) |p| {
            std.Io.Dir.cwd().deleteFile(self.io, p) catch |err| {
                log.warn("failed to remove socket {s}: {t}", .{ p, err });
            };
            self.gpa.free(p);
            self.unix_path = null;
        }
    }

    /// Returns the active LLM client (mock override if configured, else `http_llm`).
    pub fn activeLlmClient(self: *Daemon) llm.Client {
        if (self.config.llm_override) |c| return c;
        return self.http_llm.client();
    }

    /// Registers a per-session cancellation flag while a turn/distill/compact is running.
    /// Returns `error.SessionBusy` if another mutating turn is already active on `sid`.
    pub fn registerActiveTurn(
        self: *Daemon,
        sid: []const u8,
        flag: *std.atomic.Value(bool),
    ) error{ OutOfMemory, SessionBusy }!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.active_cancels.contains(sid)) return error.SessionBusy;
        try self.active_cancels.put(sid, flag);
    }

    /// True when a turn/distill/compact is currently executing on `sid`.
    pub fn isSessionBusy(self: *Daemon, sid: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.active_cancels.contains(sid);
    }

    /// Unregisters the cancellation flag once the turn finishes.
    pub fn unregisterActiveTurn(self: *Daemon, sid: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        _ = self.active_cancels.remove(sid);
    }

    /// Signals cancellation for any active turn on `sid`.
    pub fn cancelSession(self: *Daemon, sid: []const u8) void {
        self.mu.lockUncancelable(self.io);
        if (self.active_cancels.get(sid)) |flag| {
            flag.store(true, .release);
        }
        self.mu.unlock(self.io);
        self.pending_calls.wakeAll(self.io);
    }

    /// Accepts and handles one client connection synchronously (used in unit tests).
    pub fn serveOne(self: *Daemon) bool {
        const stream = self.server.accept(self.io) catch |err| {
            log.warn("accept error: {t}", .{err});
            return false;
        };
        self.handleConnection(stream);
        return true;
    }

    /// Runs the blocking multi-threaded accept loop until `SIGINT`/`SIGTERM`.
    pub fn serveForever(self: *Daemon) void {
        signal_stop.install(self.server.socket.handle);
        defer signal_stop.clear();
        while (!signal_stop.stop_flag.load(.acquire) and !self.stop_flag.load(.acquire)) {
            const stream = self.server.accept(self.io) catch |err| {
                if (signal_stop.stop_flag.load(.acquire) or self.stop_flag.load(.acquire)) break;
                log.warn("accept error: {t}", .{err});
                break;
            };
            if (signal_stop.stop_flag.load(.acquire) or self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.spawnWorker(stream);
        }
    }

    /// Runs the multi-threaded accept loop without installing process signal handlers
    /// (for in-process `--no-daemon` mode where the caller owns `SIGINT` / terminal state).
    pub fn serveUntilStopped(self: *Daemon) void {
        while (!self.stop_flag.load(.acquire)) {
            const stream = self.server.accept(self.io) catch |err| {
                if (self.stop_flag.load(.acquire)) break;
                log.warn("embedded accept error: {t}", .{err});
                break;
            };
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.spawnWorker(stream);
        }
    }

    /// Signals `serveUntilStopped` / `serveForever` to stop and wakes a blocked `accept()`.
    pub fn requestStop(self: *Daemon) void {
        if (self.stop_flag.swap(true, .acq_rel)) return;
        // Portable wakeup across Linux and macOS: self-connect unblocks `accept()`
        // even on BSD/Darwin where `shutdown()` on a listening socket may return ENOTCONN.
        if (self.unix_path) |p| {
            if (std.Io.net.UnixAddress.init(p)) |ua| {
                if (ua.connect(self.io)) |s| {
                    s.close(self.io);
                } else |err| {
                    log.debug("wakeup self-connect ignored: {t}", .{err});
                }
            } else |err| {
                log.debug("wakeup socket address ignored: {t}", .{err});
            }
        }
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            _ = std.posix.system.shutdown(self.server.socket.handle, std.posix.SHUT.RDWR);
        }
    }

    fn spawnWorker(self: *Daemon, stream: std.Io.net.Stream) void {
        _ = self.active_workers.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, handleConnectionWorker, .{ self, stream }) catch |err| {
            _ = self.active_workers.fetchSub(1, .acq_rel);
            log.warn("worker spawn failed ({t}), serving inline", .{err});
            self.handleConnection(stream);
            return;
        };
        thread.detach();
    }

    fn handleConnectionWorker(self: *Daemon, stream: std.Io.net.Stream) void {
        defer _ = self.active_workers.fetchSub(1, .acq_rel);
        self.handleConnection(stream);
    }

    fn handleConnection(self: *Daemon, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);

        var req = http_server.receiveHead() catch |err| {
            switch (err) {
                error.HttpConnectionClosing => {},
                else => log.warn("invalid HTTP head: {t}", .{err}),
            }
            return;
        };
        routes.dispatch(self, &req, stream.socket.handle) catch |err| {
            log.warn("request dispatch failed: {t}", .{err});
        };
    }
};

// zlinter-disable-next-line no_global_vars - Monotonic unique socket name counter for embedded daemon instances
var embedded_seq = std.atomic.Value(u32).init(0);

/// Ephemeral in-process daemon handle for explicit `--no-daemon` / `--standalone` runs.
/// Binds a private Unix socket in `/tmp`, serves on a background thread without touching
/// process signal handlers, and tears down cleanly (deleting the socket) on `deinit`.
pub const Embedded = struct {
    gpa: Allocator,
    io: std.Io,
    daemon: *Daemon,
    thread: std.Thread,
    sock_path: []u8,

    /// Starts an ephemeral in-process daemon and returns its handle.
    pub fn start(
        gpa: Allocator,
        io: std.Io,
        sessions_dir: []const u8,
        global_config_dir: ?[]const u8,
        neutrino_url: []const u8,
        llm_override: ?llm.Client,
    ) (Error || error{ThreadSpawnFailed})!Embedded {
        const seq = embedded_seq.fetchAdd(1, .acq_rel);
        const now_u64: u64 = @truncate(@as(u128, @bitCast(@as(i128, std.Io.Clock.awake.now(io).nanoseconds))));
        const tag: u32 = @truncate((now_u64 >> 8) ^ (@as(u64, seq) *% 2654435761));
        const sock_path = gpa.print("/tmp/tau-s-{x:0>8}-{d}.sock", .{ tag, seq }) catch return error.OutOfMemory;
        errdefer gpa.free(sock_path);

        const d = gpa.create(Daemon) catch return error.OutOfMemory;
        errdefer gpa.destroy(d);

        d.* = try Daemon.bind(gpa, io, .{
            .endpoint = .{ .unix = sock_path },
            .sessions_dir = sessions_dir,
            .global_config_dir = global_config_dir,
            .neutrino_url = neutrino_url,
            .llm_override = llm_override,
        });
        errdefer d.deinit();

        const thread = std.Thread.spawn(.{}, Daemon.serveUntilStopped, .{d}) catch return error.ThreadSpawnFailed;
        return .{
            .gpa = gpa,
            .io = io,
            .daemon = d,
            .thread = thread,
            .sock_path = sock_path,
        };
    }

    /// Returns the ephemeral Unix socket path for clients to connect to.
    pub fn socketPath(self: *const Embedded) []const u8 {
        return self.sock_path;
    }

    /// Stops the accept loop, waits for active request workers, and cleans up the socket.
    pub fn deinit(self: *Embedded) void {
        self.daemon.requestStop();
        self.thread.join();
        var waited_ms: u32 = 0;
        while (self.daemon.active_workers.load(.acquire) > 0 and waited_ms < 2000) {
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
            waited_ms += 5;
        }
        self.daemon.deinit();
        self.gpa.destroy(self.daemon);
        self.gpa.free(self.sock_path);
    }
};

test "daemon serves session create, SSE turn over MockClient, and health over Unix socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sock_path = "/tmp/tau-m1-daemon-test.sock";
    const store_dir = "/tmp/tau-m1-daemon-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const replies = [_]llm.MockReply{.{ .content = "Hello from mock daemon!" }};
    var mock: llm.MockClient = .{ .replies = &replies };

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne(); // POST /sessions
            _ = daemon.serveOne(); // POST /sessions/:id/turns
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Create session
    var sid_owned: []u8 = undefined;
    {
        const stream = try ua.connect(io);
        defer stream.close(io);
        const body = "{\"cwd\":\"/tmp\"}";
        var wbuf: [512]u8 = undefined;
        var sw = stream.writer(io, &wbuf);
        var hbuf: [256]u8 = undefined;
        const hdr = try std.mem.print(&hbuf, "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len});
        try sw.interface.writeAll(hdr);
        try sw.interface.writeAll(body);
        try sw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var sr = stream.reader(io, &rbuf);
        const raw = try sr.interface.allocRemaining(gpa, .limited(64 * 1024));
        defer gpa.free(raw);
        const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
        const parsed = try std.json.parseFromSlice(protocol.SessionSummary, gpa, raw[sep + 4 ..], .{});
        defer parsed.deinit();
        sid_owned = try gpa.dupe(u8, parsed.value.id);
    }
    defer gpa.free(sid_owned);

    // 2. Run SSE turn on created session
    {
        const stream = try ua.connect(io);
        defer stream.close(io);
        const body = "{\"content\":\"Ping\"}";
        var wbuf: [512]u8 = undefined;
        var sw = stream.writer(io, &wbuf);
        var hbuf: [256]u8 = undefined;
        const hdr = try std.mem.print(&hbuf, "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ sid_owned, body.len });
        try sw.interface.writeAll(hdr);
        try sw.interface.writeAll(body);
        try sw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var sr = stream.reader(io, &rbuf);
        const raw = try sr.interface.allocRemaining(gpa, .limited(64 * 1024));
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "Hello from mock daemon!") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"type\":\"turn_done\"") != null);
    }

    srv_thread.join();
}

test "daemon supports PATCH /sessions/:id/heard, GET /tasks, and GET /sessions/:id/events" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sock_path = "/tmp/tau-voice-daemon-test.sock";
    const store_dir = "/tmp/tau-voice-daemon-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const delegate_calls = [_]protocol.ToolCall{.{
        .id = "c_del",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Check status\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &delegate_calls, .match_reasoning = "none" },
        .{ .content = "Bonjour voici la longue reponse vocale.", .match_reasoning = "none" },
        .{ .content = "Status green.", .match_reasoning = "high" },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne(); // POST /sessions (persona)
            _ = daemon.serveOne(); // POST /sessions/:id/turns
            _ = daemon.serveOne(); // PATCH /sessions/:id/heard
            _ = daemon.serveOne(); // GET /tasks
            _ = daemon.serveOne(); // GET /sessions/:id/events
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const send_req = struct {
        fn call(alloc: Allocator, io_inst: std.Io, addr: std.Io.net.UnixAddress, raw_req: []const u8) ![]u8 {
            const stream = try addr.connect(io_inst);
            defer stream.close(io_inst);
            var wbuf: [1024]u8 = undefined;
            var sw = stream.writer(io_inst, &wbuf);
            try sw.interface.writeAll(raw_req);
            try sw.interface.flush();
            var rbuf: [4096]u8 = undefined;
            var sr = stream.reader(io_inst, &rbuf);
            return sr.interface.allocRemaining(alloc, .limited(64 * 1024));
        }
    }.call;

    // 1. Create session with `persona`
    var sid_owned: []u8 = undefined;
    {
        const body = "{\"cwd\":\"/tmp\",\"persona\":\"Tu es Jarvis.\"}";
        const req = try gpa.print("POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
        const parsed = try std.json.parseFromSlice(protocol.SessionSummary, gpa, raw[sep + 4 ..], .{});
        defer parsed.deinit();
        sid_owned = try gpa.dupe(u8, parsed.value.id);
    }
    defer gpa.free(sid_owned);

    // 2. Run turn that spawns delegate_async
    {
        const body = "{\"content\":\"Check\",\"reasoning_effort\":\"none\"}";
        const req = try gpa.print("POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sid_owned, body.len, body });
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"type\":\"turn_done\"") != null);
    }

    // 3. PATCH /sessions/:id/heard
    {
        const body = "{\"heard_bytes\":13}";
        const req = try gpa.print("PATCH /sessions/{s}/heard HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sid_owned, body.len, body });
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
        const parsed = try std.json.parseFromSlice(protocol.HeardResponse, gpa, raw[sep + 4 ..], .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 13), parsed.value.heard_bytes);
        try std.testing.expect(parsed.value.truncated);
    }

    // Wait for background task t-1 before querying /tasks and /events.
    try std.testing.expect(d.engine.tasks.waitUntilDone("t-1", 2000));

    // 4. GET /tasks
    {
        const raw = try send_req(gpa, io, ua, "GET /tasks HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "Status green.") != null);
    }

    // 5. GET /sessions/:id/events?wait_ms=100
    {
        const req = try gpa.print("GET /sessions/{s}/events?wait_ms=100 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{sid_owned});
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"type\":\"task_done\"") != null);
        try std.testing.expect(std.mem.find(u8, raw, "Status green.") != null);
    }

    srv_thread.join();
}

test "Daemon relays /v1/audio/transcriptions and streaming /v1/audio/speech to upstream neutrino" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Bind a mock upstream neutrino HTTP server on an ephemeral loopback port.
    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    const up_thread = try std.Thread.spawn(.{}, struct {
        fn drainReqHead(sr: *std.Io.Reader) void {
            var tail: [4]u8 = .{ 0, 0, 0, 0 };
            var n: usize = 0;
            while (n < 4096) : (n += 1) {
                const b = sr.takeByte() catch return;
                tail[0] = tail[1];
                tail[1] = tail[2];
                tail[2] = tail[3];
                tail[3] = b;
                if (std.mem.eql(u8, &tail, "\r\n\r\n")) return;
            }
        }

        fn run(srv: *std.Io.net.Server, io_inst: std.Io) void {
            // Request 1: /v1/audio/transcriptions
            if (srv.accept(io_inst)) |s| {
                defer s.close(io_inst);
                var rbuf: [2048]u8 = undefined;
                var sr = s.reader(io_inst, &rbuf);
                drainReqHead(&sr.interface);
                const resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 23\r\nConnection: close\r\n\r\n{\"text\":\"Bonjour tau!\"}";
                var wbuf: [512]u8 = undefined;
                var sw = s.writer(io_inst, &wbuf);
                sw.interface.writeAll(resp) catch return;
                sw.interface.flush() catch return;
            } else |err| {
                log.warn("mock upstream stt accept failed: {t}", .{err});
            }

            // Request 2: /v1/audio/speech (chunked raw PCM)
            if (srv.accept(io_inst)) |s| {
                defer s.close(io_inst);
                var rbuf: [2048]u8 = undefined;
                var sr = s.reader(io_inst, &rbuf);
                drainReqHead(&sr.interface);
                const resp = "HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\nABCD\r\n4\r\nEFGH\r\n0\r\n\r\n";
                var wbuf: [512]u8 = undefined;
                var sw = s.writer(io_inst, &wbuf);
                sw.interface.writeAll(resp) catch return;
                sw.interface.flush() catch return;
            } else |err| {
                log.warn("mock upstream tts accept failed: {t}", .{err});
            }

            // Request 3: /v1/audio/decide?preset=eou
            if (srv.accept(io_inst)) |s| {
                defer s.close(io_inst);
                var rbuf: [2048]u8 = undefined;
                var sr = s.reader(io_inst, &rbuf);
                drainReqHead(&sr.interface);
                const body_dec = "{\"preset\":\"eou\",\"probability\":0.91,\"noul_logit\":2.3,\"elapsed_ms\":9.7}";
                var resp_buf: [256]u8 = undefined;
                const resp = std.mem.print(
                    &resp_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body_dec.len, body_dec },
                ) catch return;
                var wbuf: [512]u8 = undefined;
                var sw = s.writer(io_inst, &wbuf);
                sw.interface.writeAll(resp) catch return;
                sw.interface.flush() catch return;
            } else |err| {
                log.warn("mock upstream decide accept failed: {t}", .{err});
            }
        }
    }.run, .{ &up_srv, io });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_dir = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(base_dir);
    const sock_path = try gpa.print("{s}/audio_relay.sock", .{base_dir});
    defer gpa.free(sock_path);
    const store_dir = try gpa.print("{s}/sessions", .{base_dir});
    defer gpa.free(store_dir);

    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .neutrino_url = up_url,
    });
    defer d.deinit();

    const d_thread = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *Daemon) void {
            _ = daemon.serveOne(); // /v1/audio/transcriptions?mood=true
            _ = daemon.serveOne(); // /v1/audio/speech
            _ = daemon.serveOne(); // /v1/audio/decide?preset=eou
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const send_req = struct {
        fn call(alloc: Allocator, io_inst: std.Io, addr: std.Io.net.UnixAddress, raw_req: []const u8) ![]u8 {
            const stream = try addr.connect(io_inst);
            defer stream.close(io_inst);
            var wbuf: [1024]u8 = undefined;
            var sw = stream.writer(io_inst, &wbuf);
            try sw.interface.writeAll(raw_req);
            try sw.interface.flush();
            var rbuf: [4096]u8 = undefined;
            var sr = stream.reader(io_inst, &rbuf);
            return sr.interface.allocRemaining(alloc, .limited(64 * 1024));
        }
    }.call;

    // 1. POST /v1/audio/transcriptions?mood=true
    {
        const wav_stub = "RIFF\x00\x00\x00\x00WAVE";
        const req = try gpa.print(
            "POST /v1/audio/transcriptions?mood=true HTTP/1.1\r\nHost: localhost\r\nContent-Type: audio/wav\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ wav_stub.len, wav_stub },
        );
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "Bonjour tau!") != null);
    }

    // 2. POST /v1/audio/speech (streaming PCM relay)
    {
        const body = "{\"input\":\"Salut\",\"response_format\":\"pcm\"}";
        const req = try gpa.print(
            "POST /v1/audio/speech HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ body.len, body },
        );
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "audio/pcm") != null);
        try std.testing.expect(std.mem.find(u8, raw, "ABCD") != null);
        try std.testing.expect(std.mem.find(u8, raw, "EFGH") != null);
    }

    // 3. POST /v1/audio/decide?preset=eou
    {
        const wav_stub = "RIFF\x00\x00\x00\x00WAVE";
        const req = try gpa.print(
            "POST /v1/audio/decide?preset=eou HTTP/1.1\r\nHost: localhost\r\nContent-Type: audio/wav\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ wav_stub.len, wav_stub },
        );
        defer gpa.free(req);
        const raw = try send_req(gpa, io, ua, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"preset\":\"eou\"") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"probability\":0.91") != null);
    }

    d_thread.join();
    up_thread.join();
}

test "Embedded starts ephemeral in-process daemon, serves /health, and cleans up socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-embedded-test-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch {};

    const replies = [_]llm.MockReply{.{ .content = "ok" }};
    var mock: llm.MockClient = .{ .replies = &replies };

    var emb = try Embedded.start(gpa, io, store_dir, null, "http://127.0.0.1:8081", mock.client());
    const sock_copy = try gpa.dupe(u8, emb.socketPath());
    defer gpa.free(sock_copy);

    {
        const ua = try std.Io.net.UnixAddress.init(emb.socketPath());
        const stream = try ua.connect(io);
        defer stream.close(io);
        var wbuf: [512]u8 = undefined;
        var sw = stream.writer(io, &wbuf);
        try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        try sw.interface.flush();
        var rbuf: [1024]u8 = undefined;
        var sr = stream.reader(io, &rbuf);
        const resp = try sr.interface.allocRemaining(gpa, .limited(16 * 1024));
        defer gpa.free(resp);
        try std.testing.expect(std.mem.find(u8, resp, "200 OK") != null);
        try std.testing.expect(std.mem.find(u8, resp, "\"status\":\"ok\"") != null);
    }

    emb.deinit();

    // Verify ephemeral socket file was deleted on shutdown.
    const stat_res = std.Io.Dir.cwd().statFile(io, sock_copy, .{});
    try std.testing.expectError(error.FileNotFound, stat_res);
}

test "daemon client_tools HTTP+SSE: collision 400, live /tool_result + 409/404, and timeout 124" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-client-tools-daemon-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const call_emu = [_]protocol.ToolCall{.{ .id = "call_emu_1", .name = "emu_step", .arguments = "{\"buttons\":[\"A\"]}" }};
    const call_slow = [_]protocol.ToolCall{.{ .id = "call_slow_1", .name = "fast_timeout", .arguments = "{}" }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &call_emu },
        .{ .content = "Emulator stepped!" },
        .{ .tool_calls = &call_slow },
        .{ .content = "Handled timeout." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };

    var emb = try Embedded.start(gpa, io, store_dir, null, "http://127.0.0.1:8081", mock.client());
    defer emb.deinit();

    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());
    const http_call = struct {
        fn post(alloc: Allocator, io_inst: std.Io, addr: std.Io.net.UnixAddress, path: []const u8, body: []const u8) ![]u8 {
            const stream = try addr.connect(io_inst);
            defer stream.close(io_inst);
            var wbuf: [2048]u8 = undefined;
            var sw = stream.writer(io_inst, &wbuf);
            const head = try alloc.print(
                "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{ path, body.len },
            );
            defer alloc.free(head);
            try sw.interface.writeAll(head);
            try sw.interface.writeAll(body);
            try sw.interface.flush();
            var rbuf: [4096]u8 = undefined;
            var sr = stream.reader(io_inst, &rbuf);
            return sr.interface.allocRemaining(alloc, .limited(128 * 1024));
        }
    }.post;

    // 1. Collisions with host tool (`bash`) and reserved builtin (`delegate_async`) return 400.
    {
        const r1 = try http_call(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\",\"client_tools\":[{\"name\":\"bash\",\"description\":\"x\"}]}");
        defer gpa.free(r1);
        try std.testing.expect(std.mem.find(u8, r1, "400 Bad Request") != null);

        const r2 = try http_call(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\",\"client_tools\":[{\"name\":\"delegate_async\",\"description\":\"x\"}]}");
        defer gpa.free(r2);
        try std.testing.expect(std.mem.find(u8, r2, "400 Bad Request") != null);
    }

    // 2. Create session with object `parameters`, `timeout_ms: 0`, and `timeout_ms: 60`.
    const create_body =
        \\{"cwd":"/tmp","client_tools":[
        \\  {"name":"emu_step","description":"Step GBA","parameters":{"type":"object","properties":{"buttons":{"type":"array"}}},"timeout_ms":0},
        \\  {"name":"fast_timeout","description":"Times out","timeout_ms":60}
        \\]}
    ;
    const create_resp = try http_call(gpa, io, ua, "/sessions", create_body);
    defer gpa.free(create_resp);
    try std.testing.expect(std.mem.find(u8, create_resp, "201 Created") != null);
    const sep = std.mem.find(u8, create_resp, "\r\n\r\n").?;
    const parsed_sum = try std.json.parseFromSlice(protocol.SessionSummary, gpa, create_resp[sep + 4 ..], .{ .ignore_unknown_fields = true });
    defer parsed_sum.deinit();
    const sid = parsed_sum.value.id;

    // 3. Unknown call_id on /tool_result returns 404.
    const tr_path = try gpa.print("/sessions/{s}/tool_result", .{sid});
    defer gpa.free(tr_path);
    {
        const r404 = try http_call(gpa, io, ua, tr_path, "{\"call_id\":\"nope\",\"output\":\"x\"}");
        defer gpa.free(r404);
        try std.testing.expect(std.mem.find(u8, r404, "404 Not Found") != null);
    }

    // 4. Live turn: frontend posts /tool_result while SSE turn waits on timeout_ms=0.
    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    const Responder = struct {
        alloc: Allocator,
        io_inst: std.Io,
        addr: std.Io.net.UnixAddress,
        path: []const u8,
        got_200: bool = false,

        fn run(self: *@This()) void {
            // Poll briefly until call_emu_1 is registered, then submit multimodal result.
            var attempts: u32 = 0;
            while (attempts < 40) : (attempts += 1) {
                self.io_inst.sleep(.fromMilliseconds(15), .awake) catch break;
                const resp = http_call(
                    self.alloc,
                    self.io_inst,
                    self.addr,
                    self.path,
                    "{\"call_id\":\"call_emu_1\",\"output\":\"Route 101\",\"images\":[\"data:image/png;base64,AAAA\"],\"exit_code\":0}",
                ) catch continue;
                defer self.alloc.free(resp);
                if (std.mem.find(u8, resp, "200 OK") != null) {
                    self.got_200 = true;
                    break;
                }
            }
        }
    };
    var responder: Responder = .{ .alloc = gpa, .io_inst = io, .addr = ua, .path = tr_path };
    const r_thread = try std.Thread.spawn(.{}, Responder.run, .{&responder});
    const turn1_sse = try http_call(gpa, io, ua, turn_path, "{\"content\":\"Press A\"}");
    defer gpa.free(turn1_sse);
    r_thread.join();

    try std.testing.expect(responder.got_200);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"type\":\"tool_call_request\"") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"call_id\":\"call_emu_1\"") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"timeout_ms\":0") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "\"type\":\"tool_end\"") != null);
    try std.testing.expect(std.mem.find(u8, turn1_sse, "Emulator stepped!") != null);

    // 5. Timeout test: fast_timeout (60 ms) resolves synthetically with exit_code 124.
    const turn2_sse = try http_call(gpa, io, ua, turn_path, "{\"content\":\"Run slow tool\"}");
    defer gpa.free(turn2_sse);
    try std.testing.expect(std.mem.find(u8, turn2_sse, "\"call_id\":\"call_slow_1\"") != null);
    try std.testing.expect(std.mem.find(u8, turn2_sse, "\"exit_code\":124") != null);
    try std.testing.expect(std.mem.find(u8, turn2_sse, "Handled timeout.") != null);
}

test {
    _ = routes;
    _ = client_tools;
    _ = @import("imagine_routes.zig");
    _ = @import("qa_test.zig");
}
