//! SSE streaming turn execution and `client_tools` callback handlers
//! (`POST /sessions/:id/turns`, `POST /sessions/:id/tool_result`).

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Thread-safe SSE JSON event writer with peer-disconnect detection and cancellation propagation.
pub const SseEmitter = struct {
    gpa: Allocator,
    io: std.Io,
    bw: *std.http.BodyWriter,
    cancel_flag: *std.atomic.Value(bool),
    client_fd: ?std.posix.fd_t = null,
    mu: std.Io.Mutex = .init,
    failed: bool = false,

    /// Emits one `TurnEvent` as an SSE `data: <json>\n\n` frame and flushes immediately.
    pub fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *SseEmitter = @ptrCast(@alignCast(ctx));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.failed) return;
        const json = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch {
            self.abort();
            return;
        };
        defer self.gpa.free(json);
        self.bw.writer.writeAll("data: ") catch {
            self.abort();
            return;
        };
        self.bw.writer.writeAll(json) catch {
            self.abort();
            return;
        };
        self.bw.writer.writeAll("\n\n") catch {
            self.abort();
            return;
        };
        // Zig 0.17 `BodyWriter.flush()` only flushes `http_protocol_output`, not
        // `bw.writer`'s 4 KiB buffer; drain `bw.writer` first for live token streaming.
        self.bw.writer.flush() catch {
            self.abort();
            return;
        };
        self.bw.flush() catch {
            self.abort();
            return;
        };
    }

    /// Emits a comment heartbeat (`: ping\n\n`) and aborts if the SSE client disconnected.
    pub fn sendPing(ctx: *anyopaque) void {
        const self: *SseEmitter = @ptrCast(@alignCast(ctx));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.failed) return;
        if (self.client_fd) |fd| {
            if (daemon_mod.client_tools.isPeerDisconnected(fd)) {
                self.abort();
                return;
            }
        }
        self.bw.writer.writeAll(": ping\n\n") catch {
            self.abort();
            return;
        };
        self.bw.writer.flush() catch {
            self.abort();
            return;
        };
        self.bw.flush() catch {
            self.abort();
            return;
        };
    }

    fn abort(self: *SseEmitter) void {
        self.failed = true;
        // Propagate client disconnect immediately to cancel LLM streaming & tools.
        self.cancel_flag.store(true, .release);
    }
};

/// Bridges `core.AgentLoop` `client_tools` calls to `daemon.pending_calls` with SSE heartbeats.
pub const DaemonClientBridge = struct {
    daemon: *daemon_mod.Daemon,
    session_id: []const u8,
    emitter: *SseEmitter,

    fn register(ctx: *anyopaque, call_id: []const u8, _: u32) Allocator.Error!void {
        const self: *DaemonClientBridge = @ptrCast(@alignCast(ctx));
        try self.daemon.pending_calls.register(self.daemon.gpa, self.daemon.io, self.session_id, call_id);
    }

    fn awaitCall(
        ctx: *anyopaque,
        gpa: Allocator,
        call_id: []const u8,
        timeout_ms: u32,
        cancel_flag: *const std.atomic.Value(bool),
    ) Allocator.Error!core.ClientToolOutput {
        const self: *DaemonClientBridge = @ptrCast(@alignCast(ctx));
        const hb: daemon_mod.client_tools.Heartbeat = .{
            .ctx = self.emitter,
            .pingFn = SseEmitter.sendPing,
        };
        return self.daemon.pending_calls.awaitResult(
            gpa,
            self.daemon.io,
            self.session_id,
            call_id,
            timeout_ms,
            cancel_flag,
            hb,
        );
    }

    /// Returns the generic `core.ClientToolBridge` vtable backed by this bridge.
    pub fn asBridge(self: *DaemonClientBridge) core.ClientToolBridge {
        return .{
            .ctx = self,
            .registerFn = register,
            .awaitFn = awaitCall,
        };
    }
};

/// Handles `POST /sessions/:id/tool_result` (delivers a frontend `client_tool` callback result).
pub fn handleToolResult(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.ToolResultRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    if (parsed.value.call_id.len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "missing call_id");
        return;
    }

    switch (d.pending_calls.submit(d.gpa, d.io, sid, parsed.value)) {
        .delivered => try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{}),
        .not_found => try routes.respondError(d.gpa, req, .not_found, "pending client tool call not found"),
        .already_resolved => try routes.respondError(d.gpa, req, .conflict, "client tool call already resolved"),
        .out_of_memory => return error.OutOfMemory,
    }
}

/// Handles `POST /sessions/:id/turns` (streams live `TurnEvent` SSE frames).
pub fn handleTurn(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.TurnRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    // Verify the session exists before committing to a 200 SSE response.
    var check_refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    check_refs.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    d.registerActiveTurn(sid, &cancel_flag) catch |err| switch (err) {
        error.SessionBusy => {
            try routes.respondError(d.gpa, req, .conflict, "session is busy");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer d.unregisterActiveTurn(sid);

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &routes.sse_headers,
        },
    });
    var emitter: SseEmitter = .{ .gpa = d.gpa, .io = d.io, .bw = &bw, .cancel_flag = &cancel_flag, .client_fd = client_fd };
    const sink: core.EventSink = .{ .ctx = &emitter, .emitFn = SseEmitter.emit };

    defer d.pending_calls.clearSession(d.gpa, d.io, sid);
    var ct_bridge: DaemonClientBridge = .{
        .daemon = d,
        .session_id = sid,
        .emitter = &emitter,
    };

    const client = d.activeLlmClient();
    const res = d.engine.runTurnWithClientBridge(
        d.gpa,
        sid,
        parsed.value,
        client,
        sink,
        &cancel_flag,
        ct_bridge.asBridge(),
    );
    if (res) |*outcome_const| {
        var outcome = outcome_const.*;
        outcome.deinit(d.gpa);
    } else |err| {
        const msg = switch (err) {
            error.Cancelled => "turn cancelled",
            error.ConnectionFailed => "cannot connect to upstream neutrino-serve",
            error.ModelUnloaded => "no model loaded on neutrino (503) — run /model <id> or tau models use <id>",
            error.ModelBusy => "model swap blocked by an active request (409) — wait or retry with --force",
            error.ModelNotFound => "model preset not found on neutrino (404) — run /model to list presets",
            error.HttpError => "upstream LLM returned an HTTP error",
            error.InvalidUrl => "invalid upstream neutrino URL",
            error.SessionNotFound => "session not found",
            else => "turn execution failed",
        };
        SseEmitter.emit(&emitter, .{ .type = .@"error", .message = msg });
    }

    if (!emitter.failed) {
        bw.end() catch |err| {
            log.warn("failed ending SSE response: {t}", .{err});
        };
    }
}
