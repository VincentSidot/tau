//! Headless `tau daemon` HTTP/1.1 + SSE server over Unix domain socket or TCP.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const core = @import("core");
const voice = @import("voice");
const routes = @import("routes.zig");
const autonomy_routes = @import("autonomy_routes.zig");
/// Frontend `client_tools` pending registry and payload parser.
pub const client_tools = @import("client_tools.zig");
/// RAM-only temporary read-only session share grants.
pub const grants_mod = @import("grants.zig");
/// Daemon-owned detached runs with replayable event ring (`#47`).
pub const runs_mod = @import("runs.zig");
/// Daemon-wide `/events` hub and notification manager (`#56`).
pub const notify_mod = @import("notify.zig");
/// Automatic cleanup of abandoned empty sessions older than 24 h (`#104`).
pub const empty_reaper = @import("empty_reaper.zig");
/// Background SSE relay for upstream Neutrino `/v1/vram/events` (`#64`).
pub const vram_relay_mod = @import("vram_relay.zig");
/// Daemon-owned curated image LoRA choices (`~/.config/tau/image-loras.zon`, `#69`).
pub const image_loras_mod = @import("image_loras.zig");
/// WebSocket voice conversation endpoint and per-session connection hub (`#77`).
pub const voice_ws_mod = @import("voice_ws.zig");
/// Low-priority ahead-of-time mode prefix warmer (`POST /modes/:id/warm`, `#122`).
pub const mode_warm = @import("mode_warm.zig");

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
    /// Optional explicit home directory override (`$HOME` when running `tau daemon`, `#87`).
    home_dir: ?[]const u8 = null,
    neutrino_url: []const u8 = protocol.default_neutrino_url,
    default_model: []const u8 = "qwen4-35b-a3b",
    /// Optional LLM override used by unit tests (`null` uses `HttpClient`).
    llm_override: ?llm.Client = null,
    /// Optional fixture JSON replacing upstream `GET /v1/images/loras` in unit tests (`#69`).
    image_loras_json_override: ?[]const u8 = null,
    /// Optional fixture JSON replacing upstream `GET /v1/capabilities` in unit tests (`#92`).
    image_caps_json_override: ?[]const u8 = null,
    /// Enables stateless auto-title after the first complete turn (`null` = enabled unless `llm_override != null`, `#49`).
    auto_title: ?bool = null,
    /// Enables low-priority auto-warming after `POST /models/load` (`null` = enabled unless `llm_override != null`, `#122`).
    auto_warm: ?bool = null,
    /// Maximum incoming WebSocket message size on `GET /sessions/:id/voice` (matches written turns, `#90`).
    voice_max_message_bytes: usize = 32 << 20,
    /// Idle expiration delay (seconds) for RAM-only `--private` sessions (`0` disables, default 12 h, `#91`).
    private_idle_ttl_s: i64 = 12 * 3600,
    /// Maximum combined media + artifact RAM bytes per `--private` session (default 512 MiB, `#91`).
    private_max_session_bytes: usize = store.mem.default_private_session_bytes,
    /// Maximum combined RAM bytes across ALL `--private` sessions together (default 1 GiB, `#91`).
    private_max_total_bytes: usize = store.mem.default_private_total_bytes,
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

const ActiveImage = struct {
    sid: []u8,
    req_id: []u8,
    cancel: *std.atomic.Value(bool),
    fd: ?std.posix.fd_t = null,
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
    loras_mu: std.Io.Mutex = .init,
    turn_cond: std.Io.Condition = .init,
    active_cancels: std.StringHashMap(*std.atomic.Value(bool)),
    active_images: std.ArrayList(ActiveImage) = .empty,
    image_req_seq: std.atomic.Value(u64) = .init(0),
    active_model_buf: [128]u8 = undefined,
    active_model_len: usize = 0,
    pending_calls: client_tools.PendingClientCalls = .{},
    grants: grants_mod.GrantStore = .{},
    runs: runs_mod.RunRegistry,
    notify: notify_mod.NotificationManager,
    voice_hub: voice_ws_mod.VoiceHub = .{},
    voice_catalog: voice.voices.VoiceCatalog = .{},
    warmer: mode_warm.ModeWarmer = .{},
    mcp_cfg_hashes: std.StringHashMapUnmanaged(u64) = .empty,
    session_event_streams: std.StringHashMapUnmanaged(u32) = .empty,
    last_empty_reap_s: i64 = 0,
    test_now_s: ?i64 = null,
    default_folder: ?[]u8 = null,
    vram_relay: ?*vram_relay_mod.VramRelay = null,
    reaper_thread: ?std.Thread = null,
    hooks_installed: std.atomic.Value(bool) = .init(false),
    stop_flag: std.atomic.Value(bool) = .init(false),
    active_workers: std.atomic.Value(u32) = .init(0),

    /// Binds the configured Unix socket or TCP address and opens the session store.
    pub fn bind(gpa: Allocator, io: std.Io, config: Config) Error!Daemon {
        var eng = core.Engine.init(gpa, io, config.sessions_dir, config.global_config_dir) catch return error.StoreInitFailed;
        errdefer eng.deinit();
        eng.store.mem.max_bytes_per_session = config.private_max_session_bytes;
        eng.store.mem.max_total_bytes = config.private_max_total_bytes;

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
            .runs = runs_mod.RunRegistry.init(gpa, io),
            .notify = notify_mod.NotificationManager.initWithConfigDir(gpa, io, config.global_config_dir),
        };
    }

    /// Closes the listener socket, cancels active turns, drains worker threads,
    /// removes the Unix socket file if owned, and frees resources.
    pub fn deinit(self: *Daemon) void {
        self.stop_flag.store(true, .release);
        self.warmer.deinit(self);
        self.mu.lockUncancelable(self.io);
        self.turn_cond.broadcast(self.io);
        const rth = self.reaper_thread;
        self.reaper_thread = null;
        self.mu.unlock(self.io);
        if (rth) |t| t.join();
        if (self.vram_relay) |vr| {
            vr.stop();
            self.gpa.destroy(vr);
            self.vram_relay = null;
        }
        self.cancelAllSessions();
        self.voice_hub.closeAll(self.io);
        self.server.deinit(self.io);
        var waited_ms: u32 = 0;
        while (self.active_workers.load(.acquire) > 0 and waited_ms < 2000) : (waited_ms += 10) {
            self.io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        self.voice_hub.deinit(self.gpa);
        self.voice_catalog.deinit(self.gpa);
        {
            var hit = self.mcp_cfg_hashes.keyIterator();
            while (hit.next()) |k| self.gpa.free(k.*);
            self.mcp_cfg_hashes.deinit(self.gpa);
        }
        {
            var sit = self.session_event_streams.keyIterator();
            while (sit.next()) |k| self.gpa.free(k.*);
            self.session_event_streams.deinit(self.gpa);
        }
        if (self.default_folder) |df| {
            self.gpa.free(df);
            self.default_folder = null;
        }
        self.runs.deinit();
        self.engine.deinit();
        self.notify.deinit();
        self.pending_calls.deinit(self.gpa);
        self.grants.deinit(self.gpa);
        self.active_cancels.deinit();
        for (self.active_images.items) |img| {
            self.gpa.free(img.sid);
            self.gpa.free(img.req_id);
        }
        self.active_images.deinit(self.gpa);
        if (self.unix_path) |p| {
            std.Io.Dir.cwd().deleteFile(self.io, p) catch |err| {
                log.warn("failed to remove socket {s}: {t}", .{ p, err });
            };
            self.gpa.free(p);
            self.unix_path = null;
        }
    }

    /// Returns `true` when the encrypted session vault is initialized and currently locked.
    pub fn isVaultLocked(self: *Daemon) bool {
        const flags = self.engine.store.vaultFlags();
        return flags.initialized and !flags.unlocked;
    }

    /// Returns `true` when automatic post-turn session titling is active (`#49`).
    pub fn isAutoTitleEnabled(self: *const Daemon) bool {
        if (self.config.auto_title) |v| return v;
        return self.config.llm_override == null;
    }

    /// Returns `true` when automatic post-load mode prefix warming is active (`#122`, `#125`).
    /// Off by default until neutrino `#204` supports instant mid-prefill cancel so a real
    /// message right after a model load never waits behind a warm job.
    pub fn isAutoWarmEnabled(self: *const Daemon) bool {
        return self.config.auto_warm orelse false;
    }

    /// Immediately preempts any in-flight low-priority mode prefix warming (`#122`).
    pub fn preemptWarm(self: *Daemon) void {
        self.warmer.preempt(self);
    }

    /// Returns the currently loaded active model slice in `buf`, or `null` when unloaded (`#122`).
    pub fn currentActiveModel(self: *Daemon, buf: *[128]u8) ?[]const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.active_model_len == 0) return null;
        const m = self.active_model_buf[0..self.active_model_len];
        if (std.mem.eql(u8, m, "none")) return null;
        @memcpy(buf[0..m.len], m);
        return buf[0..m.len];
    }

    /// Returns the active LLM client (mock override if configured, else `http_llm`).
    pub fn activeLlmClient(self: *Daemon) llm.Client {
        if (self.config.llm_override) |c| return c;
        return self.http_llm.client();
    }

    /// Registers a per-session cancellation flag while a turn/distill/compact is running.
    /// If an existing turn on `sid` is already being cancelled (`flag == true`), waits briefly
    /// on `turn_cond` for it to unwind so immediate interrupt+resend (`Ctrl+X s`) never hits 409.
    /// Returns `error.SessionBusy` immediately when a non-cancelled turn is active on `sid`.
    pub fn registerActiveTurn(
        self: *Daemon,
        sid: []const u8,
        flag: *std.atomic.Value(bool),
    ) error{ OutOfMemory, SessionBusy }!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const max_wait_ns: i96 = 5_000 * std.time.ns_per_ms;
        while (self.active_cancels.get(sid)) |existing| {
            if (!existing.load(.acquire)) return error.SessionBusy;
            const elapsed = std.Io.Clock.awake.now(self.io).nanoseconds - start_ns;
            if (elapsed >= max_wait_ns) return error.SessionBusy;
            self.turn_cond.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
        try self.active_cancels.put(sid, flag);
    }

    /// True when any session currently has an active turn running.
    pub fn hasAnyActiveTurn(self: *Daemon) bool {
        self.mu.lockUncancelable(self.io);
        const direct = self.active_cancels.count() > 0;
        self.mu.unlock(self.io);
        return direct or self.runs.hasActiveRuns();
    }

    /// Updates the daemon's cached active LLM preset name (e.g. `"none"` or `"qwen4-35b-a3b"`).
    pub fn setActiveModel(self: *Daemon, model: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const n = @min(model.len, self.active_model_buf.len);
        @memcpy(self.active_model_buf[0..n], model[0..n]);
        self.active_model_len = n;
    }

    /// Copies the cached active model into `out` if set, or returns `null`.
    pub fn activeModelSlice(self: *Daemon, out: *[128]u8) ?[]const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.active_model_len == 0) return null;
        @memcpy(out[0..self.active_model_len], self.active_model_buf[0..self.active_model_len]);
        return out[0..self.active_model_len];
    }

    /// Resolves the target LLM model using the shared daemon precedence (`#111`):
    /// `explicit` (when non-empty) -> cached active model (when non-empty and not `"none"`) -> `config.default_model`.
    pub fn resolveModelSlice(self: *Daemon, explicit: ?[]const u8, out: *[128]u8) []const u8 {
        if (explicit) |m| {
            if (m.len > 0) return m;
        }
        if (self.activeModelSlice(out)) |cm| {
            if (cm.len > 0 and !std.mem.eql(u8, cm, "none")) return cm;
        }
        return self.config.default_model;
    }

    /// Cancels every active turn and every running background sub-agent (used on forced model swap/unload).
    pub fn cancelAllWork(self: *Daemon) void {
        self.cancelAllSessions();
        var listed = self.engine.tasks.list(null) catch return;
        defer listed.deinit();
        for (listed.items) |t| {
            if (t.status == .running) _ = self.engine.tasks.cancel(t.id);
        }
    }

    /// True when a turn/distill/compact is currently executing on `sid`.
    pub fn isSessionBusy(self: *Daemon, sid: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        const direct = self.active_cancels.contains(sid);
        self.mu.unlock(self.io);
        return direct or self.runs.hasActiveRunForSession(sid);
    }

    /// Unregisters the cancellation flag once the turn finishes and wakes any waiting handoff.
    pub fn unregisterActiveTurn(self: *Daemon, sid: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        _ = self.active_cancels.remove(sid);
        self.turn_cond.broadcast(self.io);
    }

    /// Registers an in-flight image generation/edit request for `sid` so deleting
    /// or cancelling the session aborts upstream drawing immediately (`#66`, `#67`).
    pub fn registerActiveImage(
        self: *Daemon,
        sid: []const u8,
        req_id: []const u8,
        cancel: *std.atomic.Value(bool),
    ) Allocator.Error!void {
        const sid_dup = try self.gpa.dupe(u8, sid);
        errdefer self.gpa.free(sid_dup);
        const rid_dup = try self.gpa.dupe(u8, req_id);
        errdefer self.gpa.free(rid_dup);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.active_images.append(self.gpa, .{
            .sid = sid_dup,
            .req_id = rid_dup,
            .cancel = cancel,
        });
    }

    /// Associates or clears the live upstream socket descriptor for `req_id` under `mu`.
    pub fn setActiveImageFd(self: *Daemon, req_id: []const u8, fd: ?std.posix.fd_t) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.active_images.items) |*img| {
            if (std.mem.eql(u8, img.req_id, req_id)) {
                img.fd = fd;
                if (fd != null and img.cancel.load(.acquire)) {
                    shutdownFd(fd.?);
                }
                return;
            }
        }
    }

    /// Removes a finished image generation/edit request from tracking.
    pub fn unregisterActiveImage(self: *Daemon, req_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.active_images.items, 0..) |img, i| {
            if (std.mem.eql(u8, img.req_id, req_id)) {
                const removed = self.active_images.swapRemove(i);
                self.gpa.free(removed.sid);
                self.gpa.free(removed.req_id);
                return;
            }
        }
    }

    /// Cancels every in-flight image request belonging to `sid` (or all sessions if `sid == null`),
    /// shutting down any waiting upstream socket and sending `POST /v1/cancel` (`#66`, `#67`).
    pub fn cancelSessionImages(self: *Daemon, sid_opt: ?[]const u8) void {
        var req_ids: std.ArrayList([]u8) = .empty;
        defer {
            for (req_ids.items) |rid| self.gpa.free(rid);
            req_ids.deinit(self.gpa);
        }
        self.mu.lockUncancelable(self.io);
        for (self.active_images.items) |*img| {
            if (sid_opt) |sid| {
                if (!std.mem.eql(u8, img.sid, sid)) continue;
            }
            img.cancel.store(true, .release);
            if (img.fd) |fd| shutdownFd(fd);
            if (self.gpa.dupe(u8, img.req_id)) |dup| {
                req_ids.append(self.gpa, dup) catch self.gpa.free(dup);
            } else |err| {
                log.debug("cancelSessionImages req_id dupe failed: {t}", .{err});
            }
        }
        self.mu.unlock(self.io);

        for (req_ids.items) |rid| {
            llm.image_api.cancelImageRequest(self.io, self.config.neutrino_url, rid);
        }
    }

    fn shutdownFd(fd: std.posix.fd_t) void {
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            _ = std.posix.system.shutdown(fd, std.posix.SHUT.RDWR);
        }
    }

    /// Signals cancellation for any active turn on `sid` and sends a best-effort
    /// upstream `POST /v1/cancel` (`<= 500 ms`) to abort an in-flight prefill.
    pub fn cancelSession(self: *Daemon, sid: []const u8) void {
        self.mu.lockUncancelable(self.io);
        const was_direct = if (self.active_cancels.get(sid)) |flag| blk: {
            flag.store(true, .release);
            break :blk true;
        } else false;
        self.mu.unlock(self.io);
        const was_run = self.runs.cancelSession(sid);
        self.cancelSessionImages(sid);
        self.pending_calls.wakeAll(self.io);
        if (was_direct or was_run) _ = self.activeLlmClient().cancelUpstream();
    }

    /// Signals cancellation for every active turn across all sessions (used on daemon shutdown).
    pub fn cancelAllSessions(self: *Daemon) void {
        self.mu.lockUncancelable(self.io);
        var any_active = false;
        var it = self.active_cancels.valueIterator();
        while (it.next()) |flag_ptr| {
            flag_ptr.*.store(true, .release);
            any_active = true;
        }
        self.mu.unlock(self.io);
        if (self.runs.hasActiveRuns()) {
            self.runs.dropAllOnVaultLock();
            any_active = true;
        }
        self.cancelSessionImages(null);
        self.pending_calls.wakeAll(self.io);
        if (any_active) _ = self.activeLlmClient().cancelUpstream();
    }

    /// Installs `TaskManager` and `McpPool` lifecycle hooks pointing at this daemon's final address (`#64`, `#86`).
    pub fn ensureRuntimeHooks(self: *Daemon) void {
        if (self.hooks_installed.swap(true, .acq_rel)) return;
        self.engine.tasks.setEventHook(.{
            .ctx = self,
            .onEventFn = onTaskLifecycleEvent,
        });
        self.engine.tasks.setProgressHook(.{
            .ctx = self,
            .onProgressFn = onTaskProgressEvent,
        });
        self.engine.mcp_pool.setEventHook(.{
            .ctx = self,
            .onChangedFn = onMcpPoolChanged,
        });
        self.notify.setApprovalPendingCheck(self, isApprovalPendingCallback);
    }

    fn isApprovalPendingCallback(raw: *anyopaque, approval_id: []const u8) bool {
        const self: *Daemon = @ptrCast(@alignCast(raw));
        return self.engine.approvals.isPending(approval_id);
    }

    /// Emits any `approval_needed` alerts that were held during quiet hours once quiet hours end (`#102`).
    pub fn flushHeldApprovals(self: *Daemon) void {
        const now_s: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
        _ = self.notify.flushHeldApprovalsAt(now_s, self.isVaultLocked());
    }

    fn onTaskProgressEvent(raw: *anyopaque, session_id: []const u8, ev: protocol.TurnEvent) void {
        const self: *Daemon = @ptrCast(@alignCast(raw));
        if (self.runs.activeForSession(session_id)) |run| {
            defer run.release();
            run.pushEvent(ev);
        }
        self.notify.wakeWaiters();
    }

    fn onMcpPoolChanged(raw: *anyopaque, reason: []const u8, server_name: ?[]const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(raw));
        self.notify.emitMcpChanged(reason, server_name);
    }

    fn onTaskLifecycleEvent(
        raw: *anyopaque,
        ev_type: []const u8,
        session_id: []const u8,
        task_id: []const u8,
        goal_opt: ?[]const u8,
        status_opt: ?[]const u8,
    ) void {
        const self: *Daemon = @ptrCast(@alignCast(raw));
        self.notify.emitTask(ev_type, session_id, task_id, goal_opt, status_opt);
        if (std.mem.eql(u8, ev_type, "task_done")) {
            if (self.engine.tasks.getSummaryForAnnounceAlloc(self.gpa, task_id) catch null) |summary| {
                defer self.gpa.free(summary);
                self.voice_hub.notifyTaskDone(self.io, session_id, task_id, status_opt orelse "done", summary);
            }
        }
    }

    /// Returns current Unix timestamp in seconds (or `test_now_s` override in deterministic tests).
    pub fn currentUnixSec(self: *Daemon) i64 {
        if (self.test_now_s) |t| return t;
        return @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
    }

    /// Marks an open per-session `/events` SSE stream on `sid` so background reapers skip it (`#104`).
    pub fn enterSessionEventStream(self: *Daemon, sid: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.session_event_streams.getPtr(sid)) |cnt| {
            cnt.* += 1;
            return;
        }
        const key = self.gpa.dupe(u8, sid) catch return;
        self.session_event_streams.put(self.gpa, key, 1) catch self.gpa.free(key);
    }

    /// Unmarks a closed per-session `/events` SSE stream on `sid` (`#104`).
    pub fn leaveSessionEventStream(self: *Daemon, sid: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.session_event_streams.getPtr(sid)) |cnt| {
            if (cnt.* > 1) {
                cnt.* -= 1;
                return;
            }
        }
        if (self.session_event_streams.fetchRemove(sid)) |kv| {
            self.gpa.free(kv.key);
        }
    }

    /// Returns `true` when at least one `GET /sessions/:id/events` stream is open for `sid` (`#104`).
    pub fn hasSessionEventStream(self: *Daemon, sid: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return (self.session_event_streams.get(sid) orelse 0) > 0;
    }

    /// Runs an immediate empty-session reap sweep (used on vault unlock and tests, `#104`).
    pub fn reapEmptySessionsNow(self: *Daemon) usize {
        if (self.isVaultLocked()) return 0;
        const now_s = self.currentUnixSec();
        self.mu.lockUncancelable(self.io);
        self.last_empty_reap_s = now_s;
        self.mu.unlock(self.io);
        return empty_reaper.reapEmptySessionsAt(self, now_s);
    }

    /// Runs an empty-session reap sweep on startup and then once every 24 h (`#104`).
    pub fn reapEmptySessionsIfDue(self: *Daemon) usize {
        if (self.isVaultLocked()) return 0;
        const now_s = self.currentUnixSec();
        self.mu.lockUncancelable(self.io);
        const due = self.last_empty_reap_s == 0 or (now_s - self.last_empty_reap_s >= empty_reaper.empty_session_ttl_s);
        if (due) self.last_empty_reap_s = now_s;
        self.mu.unlock(self.io);
        if (!due) return 0;
        return empty_reaper.reapEmptySessionsAt(self, now_s);
    }

    /// Deletes any `--private` session idle for at least `config.private_idle_ttl_s` with
    /// no active turn, no SSE subscriber, and no open voice WebSocket (`#91`).
    pub fn reapIdlePrivateSessions(self: *Daemon) usize {
        if (self.config.private_idle_ttl_s <= 0) return 0;
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        self.engine.store.mu.lockUncancelable(self.io);
        const idle_ids = self.engine.store.mem.listIdleSessionsAlloc(self.gpa, now_s, self.config.private_idle_ttl_s) catch {
            self.engine.store.mu.unlock(self.io);
            return 0;
        };
        self.engine.store.mu.unlock(self.io);
        defer {
            for (idle_ids) |id| self.gpa.free(id);
            if (idle_ids.len > 0) self.gpa.free(idle_ids);
        }

        var reaped: usize = 0;
        for (idle_ids) |sid| {
            if (self.isSessionBusy(sid)) continue;
            if (self.runs.hasSubscribersForSession(sid)) continue;
            if (self.voice_hub.hasSession(self.io, sid)) continue;
            @import("session_routes.zig").deleteSessionInternal(self, sid) catch |err| {
                log.debug("idle private session reap skipped for {s}: {t}", .{ sid, err });
                continue;
            };
            reaped += 1;
        }
        return reaped;
    }

    fn startPrivateReaper(self: *Daemon) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.reaper_thread != null) return;
        self.reaper_thread = std.Thread.spawn(.{}, privateReaperWorker, .{self}) catch null;
    }

    fn privateReaperWorker(self: *Daemon) void {
        _ = self.reapEmptySessionsIfDue();
        const ttl_ms: i64 = if (self.config.private_idle_ttl_s > 0) self.config.private_idle_ttl_s * 1000 else 30_000;
        const step_ms: i64 = @min(@as(i64, 30_000), @max(@as(i64, 500), ttl_ms));
        while (!self.stop_flag.load(.acquire)) {
            self.mu.lockUncancelable(self.io);
            if (!self.stop_flag.load(.acquire)) {
                self.turn_cond.waitTimeout(self.io, &self.mu, .{
                    .duration = .{ .raw = .fromMilliseconds(step_ms), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
            }
            self.mu.unlock(self.io);
            if (self.stop_flag.load(.acquire)) break;
            self.flushHeldApprovals();
            _ = self.reapEmptySessionsIfDue();
            if (self.config.private_idle_ttl_s > 0) _ = self.reapIdlePrivateSessions();
        }
    }

    fn startVramRelay(self: *Daemon) void {
        if (self.vram_relay != null or self.config.llm_override != null) return;
        const vr = self.gpa.create(vram_relay_mod.VramRelay) catch return;
        vr.* = .{
            .gpa = self.gpa,
            .io = self.io,
            .neutrino_url = self.config.neutrino_url,
            .notify = &self.notify,
            .on_disconnect_ctx = self,
            .onDisconnectFn = onVramRelayDisconnect,
        };
        vr.start();
        self.vram_relay = vr;
    }

    fn onVramRelayDisconnect(raw: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(raw));
        self.warmer.clearAllLocal(self.io);
    }

    /// Accepts and handles one client connection synchronously (used in unit tests).
    pub fn serveOne(self: *Daemon) bool {
        self.ensureRuntimeHooks();
        const stream = self.server.accept(self.io) catch |err| {
            log.warn("accept error: {t}", .{err});
            return false;
        };
        self.handleConnection(stream);
        return true;
    }

    /// Runs the blocking multi-threaded accept loop until `SIGINT`/`SIGTERM`.
    pub fn serveForever(self: *Daemon) void {
        self.ensureRuntimeHooks();
        self.startVramRelay();
        autonomy_routes.startScheduler(self);
        self.startPrivateReaper();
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
        self.ensureRuntimeHooks();
        self.startVramRelay();
        autonomy_routes.startScheduler(self);
        self.startPrivateReaper();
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
        self.mu.lockUncancelable(self.io);
        self.turn_cond.broadcast(self.io);
        self.mu.unlock(self.io);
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
        var read_buf: [16384]u8 = undefined;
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

test {
    _ = routes;
    _ = client_tools;
    _ = runs_mod;
    _ = @import("runs_test.zig");
    _ = @import("media_89_test.zig");
    _ = @import("media_127_test.zig");
    _ = notify_mod;
    _ = vram_relay_mod;
    _ = @import("mode_routes.zig");
    _ = @import("mode_warm_122_test.zig");
    _ = image_loras_mod;
    _ = voice_ws_mod;
    _ = @import("voice_turn_settings.zig");
    _ = @import("voice_playback.zig");
    _ = @import("voice_features.zig");
    _ = @import("voice_ws_test.zig");
    _ = @import("voice_ws_79_test.zig");
    _ = @import("voice_ws_80_test.zig");
    _ = @import("voice_ws_82_test.zig");
    _ = @import("voice_ws_90_test.zig");
    _ = @import("voice_ws_93_test.zig");
    _ = @import("voice_ws_126_test.zig");
    _ = @import("mcp_86_test.zig");
    _ = @import("dictated_85_test.zig");
    _ = @import("folders_87_test.zig");
    _ = @import("folders_titles_95_96_test.zig");
    _ = @import("private_91_test.zig");
    _ = @import("empty_reaper_test.zig");
    _ = @import("progress_100_test.zig");
    _ = @import("media_routes.zig");
    _ = @import("vault_routes.zig");
    _ = grants_mod;
    _ = @import("vault_test.zig");
    _ = @import("artifacts_test.zig");
    _ = @import("turn_note_test.zig");
    _ = @import("profiles_73_test.zig");
    _ = @import("root_test.zig");
    _ = @import("qa_test.zig");
}
