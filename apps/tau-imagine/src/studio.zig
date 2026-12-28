//! Standalone Studio Web UI server for `tau-imagine studio` (`tau#17`).
//!
//! Serves the embedded zero-dependency Studio HTML (`GET /` and `GET /imagine`),
//! proxies generic routes (`/capabilities`, `/llm/telemetry`, `/sessions*`,
//! `/sessions/:id/artifacts*`) to `tau daemon`, injects the 13 Art-Director
//! `client_tools` on `POST /sessions`, and executes incoming SSE
//! `tool_call_request` events locally before posting `tool_result` back to
//! `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const executor = @import("executor.zig");

const log = std.log.scoped(.imagine_studio);
const Allocator = std.mem.Allocator;

/// Embedded zero-dependency `tau-imagine` Studio Web UI.
pub const studio_html: []const u8 = @embedFile("studio.html");

const html_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
};
const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};
const png_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "image/png" },
};
const sse_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/event-stream" },
    .{ .name = "cache-control", .value = "no-cache" },
};

/// Configuration for running `tau-imagine studio`.
pub const StudioConfig = struct {
    listen: protocol.HostPort,
    daemon_endpoint: protocol.Endpoint,
    taste_dir: []const u8,
};

/// Starts the blocking HTTP/1.1 + SSE Studio server on `cfg.listen`.
pub fn serve(gpa: Allocator, io: std.Io, cfg: StudioConfig) u8 {
    const addr = std.Io.net.IpAddress.parse(cfg.listen.host, cfg.listen.port) catch {
        log.err("invalid --listen address '{s}:{d}'", .{ cfg.listen.host, cfg.listen.port });
        return 2;
    };
    var server = addr.listen(io, .{ .reuse_address = true }) catch |err| {
        log.err("failed binding studio server on {s}:{d}: {t}", .{ cfg.listen.host, cfg.listen.port, err });
        return 1;
    };
    defer server.deinit(io);

    var banner_buf: [256]u8 = undefined;
    const banner = std.mem.print(
        &banner_buf,
        "tau-imagine studio listening on http://{s}:{d} (Ctrl-C to stop)\n",
        .{ cfg.listen.host, cfg.listen.port },
    ) catch "tau-imagine studio listening\n";
    var wbuf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &wbuf);
    w.interface.writeAll(banner) catch |err| log.debug("banner write failed: {t}", .{err});
    w.interface.flush() catch |err| log.debug("banner flush failed: {t}", .{err});

    while (true) {
        const stream = server.accept(io) catch |err| {
            log.warn("studio accept failed: {t}", .{err});
            continue;
        };
        const thread = std.Thread.spawn(.{}, handleConnThread, .{ gpa, io, cfg, stream }) catch {
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn handleConnThread(gpa: Allocator, io: std.Io, cfg: StudioConfig, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    var rbuf: [8192]u8 = undefined;
    var wbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);
    var srv = std.http.Server.init(&sr.interface, &sw.interface);

    var req = srv.receiveHead() catch return;
    dispatch(gpa, io, cfg, &req) catch |err| {
        log.warn("studio request error: {t}", .{err});
    };
}

fn dispatch(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const raw_target = try gpa.dupe(u8, req.head.target);
    defer gpa.free(raw_target);
    const q_idx = std.mem.findScalar(u8, raw_target, '?');
    const path = if (q_idx) |q| raw_target[0..q] else raw_target;
    const method = req.head.method;

    if (method == .GET and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/imagine"))) {
        try req.respond(studio_html, .{ .status = .ok, .extra_headers = &html_headers });
        return;
    }

    // Single canonical Art-Director system prompt owned by `tau-imagine` (`#54`).
    if (method == .GET and std.mem.eql(u8, path, "/prompt")) {
        const mode: []const u8 = if (q_idx) |q| (if (std.mem.find(u8, raw_target[q + 1 ..], "mode=edit") != null) "edit" else "generate") else "generate";
        const prompt = try art.buildSystemPrompt(gpa, mode, null);
        defer gpa.free(prompt);
        const resp = try std.json.Stringify.valueAlloc(gpa, .{ .mode = mode, .prompt = prompt }, .{});
        defer gpa.free(resp);
        try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    // Intercept `POST /sessions` to inject the 15 Art-Director `client_tools`.
    if (method == .POST and std.mem.eql(u8, path, "/sessions")) {
        try handleCreateSession(gpa, io, cfg, req);
        return;
    }

    // Intercept `POST /sessions/:id/turns` to bridge SSE events + execute `tool_call_request`.
    if (method == .POST and std.mem.startsWith(u8, path, "/sessions/") and std.mem.endsWith(u8, path, "/turns")) {
        const mid = path["/sessions/".len .. path.len - "/turns".len];
        if (mid.len > 0 and std.mem.findScalar(u8, mid, '/') == null) {
            try handleTurnProxy(gpa, io, cfg, req, mid);
            return;
        }
    }

    // Generic pass-through proxy to `tau daemon` for `/capabilities`, `/llm/telemetry`,
    // `/sessions*`, `/sessions/:id/artifacts*`, `/vram`, `/health`.
    try handleGenericProxy(gpa, io, cfg, req, raw_target);
}

fn handleCreateSession(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(gpa, req)) orelse {
        try req.respond("{\"error\":\"request too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
        return;
    };
    defer gpa.free(body);

    const InReq = struct {
        cwd: []const u8 = ".",
        mode: []const u8 = "generate",
        model: ?[]const u8 = null,
    };
    var parsed_opt: ?std.json.Parsed(InReq) = null;
    defer if (parsed_opt) |p| p.deinit();
    var cwd: []const u8 = ".";
    var mode: []const u8 = "generate";
    var model_opt: ?[]const u8 = null;
    if (std.json.parseFromSlice(InReq, gpa, body, .{ .ignore_unknown_fields = true }) catch null) |p| {
        parsed_opt = p;
        cwd = p.value.cwd;
        mode = p.value.mode;
        model_opt = p.value.model;
    }

    // Single canonical Art-Director system prompt owned by `tau-imagine` (`#54`).
    const eff_sys = try art.buildSystemPrompt(gpa, mode, model_opt);
    defer gpa.free(eff_sys);

    const fwd = try executor.buildCreateSessionBody(gpa, cwd, eff_sys, model_opt);
    defer gpa.free(fwd);

    var resp = http.requestJson(gpa, io, cfg.daemon_endpoint, "POST", "/sessions", fwd) catch {
        try req.respond("{\"error\":\"cannot reach tau daemon\"}", .{ .status = .bad_gateway, .extra_headers = &json_headers });
        return;
    };
    defer resp.deinit(gpa);
    try req.respond(resp.body, .{ .status = @fromBackingInt(@intCast(resp.status)), .extra_headers = &json_headers });
}

fn handleTurnProxy(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(gpa, req)) orelse {
        try req.respond("{\"error\":\"request too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
        return;
    };
    defer gpa.free(body);

    var http_be: dc.HttpBackend = .{ .io = io, .endpoint = cfg.daemon_endpoint };
    var caps = try http_be.fetchCapabilities(gpa);
    defer caps.deinit(gpa);

    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = sid,
        .taste_dir = cfg.taste_dir,
        .caps = &caps,
        .backend = http_be.backend(),
    };
    defer tool_ctx.deinit(gpa);

    // Rebuild durable director state (plan, versions, depths, audits, stop-rule streak)
    // from the daemon's Artifact Store before starting the turn (`#54`).
    try dstore.rebuildTrackerFromArtifacts(gpa, http_be.backend(), sid, &tool_ctx.tracker);

    // Apply optional user-supplied `limits` ({drafts, check, rounds}) from the turn request:
    // replaces `plan.json` BEFORE the first tool runs, and injects the active ceiling into
    // the user turn content (never mutating position-0 prompt, `#57.4`).
    const TurnMeta = struct {
        content: []const u8 = "",
        limits: ?dstore.PlanLimits = null,
    };
    if (std.json.parseFromSlice(TurnMeta, gpa, body, .{ .ignore_unknown_fields = true }) catch null) |pm| {
        defer pm.deinit();
        if (pm.value.limits) |lim| {
            try dstore.applyTurnLimits(gpa, http_be.backend(), sid, &tool_ctx.tracker, lim, pm.value.content);
        }
    }

    // Ensure `detach: true` and append active user-limits directive to turn content (`#47`, `#54`, `#57.4`).
    const fwd_body = try prepareTurnBody(gpa, body, tool_ctx.tracker.user_limits);
    defer gpa.free(fwd_body);

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{ .status = .ok, .extra_headers = &sse_headers },
    });

    var relay: TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = sid,
        .write_ctx = &bw,
        .writeSseFn = writeBodyWriterSse,
        .submit_ctx = &http_be,
        .submitToolResultFn = submitHttpToolResult,
    };

    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    http.postSse(gpa, io, cfg.daemon_endpoint, turn_path, fwd_body, .{
        .ctx = &relay,
        .onJsonLineFn = TurnRelay.onLine,
    }) catch {
        if (!relay.browser_gone) {
            relay.forwardSse("{\"type\":\"error\",\"message\":\"tau daemon SSE stream failed\"}");
        }
    };

    if (!relay.browser_gone) {
        bw.end() catch |err| log.debug("studio SSE end failed: {t}", .{err});
    }
}

/// SSE relay that forwards events to the browser when connected AND keeps executing
/// `tool_call_request`s even after the browser disconnects (`#54`).
pub const TurnRelay = struct {
    gpa: Allocator,
    tool_ctx: *v1.ToolContext,
    sid: []const u8,
    write_ctx: *anyopaque,
    writeSseFn: *const fn (ctx: *anyopaque, json_line: []const u8) bool,
    submit_ctx: *anyopaque,
    submitToolResultFn: *const fn (ctx: *anyopaque, gpa: Allocator, sid: []const u8, req: protocol.ToolResultRequest) bool,
    browser_gone: bool = false,
    tools_executed: u32 = 0,

    /// Handles one SSE JSON line from `tau daemon`.
    pub fn onLine(ctx_ptr: *anyopaque, json_line: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
        // Best-effort browser streaming; NEVER abort tool execution when browser leaves (`#54`).
        if (!self.browser_gone) {
            self.forwardSse(json_line);
        }

        const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{
            .ignore_unknown_fields = true,
        }) catch return;
        defer parsed.deinit();
        const ev = parsed.value;
        if (ev.type == .tool_call_request) {
            const cid = ev.call_id orelse return;
            const name = ev.name orelse return;
            const args_json = ev.arguments orelse "{}";
            self.tools_executed += 1;
            var out = executor.dispatchTool(self.gpa, self.tool_ctx, name, args_json) catch |err| {
                log.warn("studio client_tool '{s}' error: {t}", .{ name, err });
                _ = self.submitToolResultFn(self.submit_ctx, self.gpa, self.sid, .{
                    .call_id = cid,
                    .output = "error: internal studio tool execution failure",
                    .exit_code = 1,
                });
                return;
            };
            defer out.deinit(self.gpa);
            const imgs_const: []const []const u8 = @ptrCast(out.images);
            _ = self.submitToolResultFn(self.submit_ctx, self.gpa, self.sid, .{
                .call_id = cid,
                .output = out.output,
                .images = imgs_const,
                .exit_code = out.exit_code,
            });
        }
    }

    fn forwardSse(self: *@This(), json_line: []const u8) void {
        if (!self.writeSseFn(self.write_ctx, json_line)) {
            self.browser_gone = true;
        }
    }
};

fn writeBodyWriterSse(ctx_ptr: *anyopaque, json_line: []const u8) bool {
    const bw: *std.http.BodyWriter = @ptrCast(@alignCast(ctx_ptr));
    bw.writer.writeAll("data: ") catch return false;
    bw.writer.writeAll(json_line) catch return false;
    bw.writer.writeAll("\n\n") catch return false;
    bw.writer.flush() catch return false;
    bw.flush() catch return false;
    return true;
}

fn submitHttpToolResult(ctx_ptr: *anyopaque, gpa: Allocator, sid: []const u8, req: protocol.ToolResultRequest) bool {
    const http_be: *dc.HttpBackend = @ptrCast(@alignCast(ctx_ptr));
    return http_be.submitToolResult(gpa, sid, req);
}

/// Rewrites a turn JSON body to ensure `detach: true` (unless explicitly set) and appends
/// the user's active `limits` directive to `content` without mutating position-0 prompt (`#57.4`).
pub fn prepareTurnBody(gpa: Allocator, raw_body: []const u8, active_limits: dstore.PlanLimits) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_body, .{}) catch {
        return ensureDetachTrue(gpa, raw_body);
    };
    if (parsed.value != .object) return ensureDetachTrue(gpa, raw_body);

    const obj = &parsed.value.object;
    if (obj.get("detach") == null) {
        try obj.put(a, "detach", .{ .bool = true });
    }
    if (obj.get("content")) |cv| {
        if (cv == .string) {
            const dir = try dstore.formatLimitsDirective(a, active_limits);
            const merged = try a.print("{s}{s}", .{ cv.string, dir });
            try obj.put(a, "content", .{ .string = merged });
        }
    }
    return std.json.Stringify.valueAlloc(gpa, parsed.value, .{});
}

fn ensureDetachTrue(gpa: Allocator, raw_body: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        return gpa.dupe(u8, raw_body);
    }
    if (std.mem.find(u8, trimmed, "\"detach\"") != null) {
        return gpa.dupe(u8, trimmed);
    }
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    if (inner.len == 0) return gpa.dupe(u8, "{\"detach\":true}");
    return gpa.print("{{{s},\"detach\":true}}", .{inner});
}

fn handleGenericProxy(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
    raw_target: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const method_str = @tagName(req.head.method);
    const ct = if (req.head.content_type) |c| try gpa.dupe(u8, c) else try gpa.dupe(u8, "application/json");
    defer gpa.free(ct);

    var body_opt: ?[]u8 = null;
    defer if (body_opt) |b| gpa.free(b);
    if (req.head.method == .POST or req.head.method == .PUT or req.head.method == .PATCH) {
        body_opt = (try readBody(gpa, req)) orelse {
            try req.respond("{\"error\":\"request body too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
            return;
        };
    }

    var resp = http.requestRaw(gpa, io, cfg.daemon_endpoint, method_str, raw_target, ct, body_opt, 32 << 20) catch {
        try req.respond("{\"error\":\"cannot reach tau daemon\"}", .{ .status = .bad_gateway, .extra_headers = &json_headers });
        return;
    };
    defer resp.deinit(gpa);

    const is_png = std.mem.find(u8, raw_target, ".png") != null and req.head.method == .GET;
    const hdrs: []const std.http.Header = if (is_png) &png_headers else &json_headers;
    try req.respond(resp.body, .{ .status = @fromBackingInt(@intCast(resp.status)), .extra_headers = hdrs });
}

fn readBody(
    gpa: Allocator,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!?[]u8 {
    var transfer_buf: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&transfer_buf);
    return reader.allocRemaining(gpa, .limited(32 << 20)) catch |err| switch (err) {
        error.StreamTooLong => null,
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => error.ReadFailed,
    };
}

test "studio embeds Studio HTML referencing /capabilities and tool_call_request" {
    try std.testing.expect(std.mem.startsWith(u8, studio_html, "<!doctype html>"));
    try std.testing.expect(std.mem.find(u8, studio_html, "/capabilities") != null);
    try std.testing.expect(std.mem.find(u8, studio_html, "tool_call_request") != null);
}

test "studio #54: browser disconnect mid-turn still executes client_tool and posts result" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var caps: dc.CapabilitiesInfo = .{ .image_enabled = true };
    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-gone",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer tool_ctx.deinit(gpa);

    const Sink = struct {
        writes_attempted: u32 = 0,
        submitted: u32 = 0,
        last_exit: i32 = -1,
        fn failWrite(ctx: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes_attempted += 1;
            return false; // Simulate closed browser socket!
        }
        fn recordSubmit(ctx: *anyopaque, _: Allocator, _: []const u8, req: protocol.ToolResultRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.submitted += 1;
            self.last_exit = req.exit_code;
            return true;
        }
    };
    var sink: Sink = .{};
    var relay: TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = "s-gone",
        .write_ctx = &sink,
        .writeSseFn = Sink.failWrite,
        .submit_ctx = &sink,
        .submitToolResultFn = Sink.recordSubmit,
    };

    // First delta detects browser disconnect.
    TurnRelay.onLine(&relay, "{\"type\":\"delta\",\"text\":\"hello\"}");
    try std.testing.expect(relay.browser_gone);
    try std.testing.expectEqual(@as(u32, 1), sink.writes_attempted);

    // Subsequent tool_call_request STILL executes and posts result back to daemon!
    TurnRelay.onLine(&relay,
        \\{"type":"tool_call_request","call_id":"c1","name":"set_plan","arguments":"{\"request\":\"red mug\",\"checklist\":[{\"id\":\"c1\",\"text\":\"red mug\"}]}"}
    );
    try std.testing.expectEqual(@as(u32, 1), relay.tools_executed);
    try std.testing.expectEqual(@as(u32, 1), sink.submitted);
    try std.testing.expectEqual(@as(i32, 0), sink.last_exit);
    try std.testing.expectEqual(@as(u32, 1), sink.writes_attempted);

    // Verify plan.json was durably persisted even though the browser was gone!
    var plan_opt = try dstore.loadPlan(gpa, mock.backend(), "s-gone");
    defer if (plan_opt) |*p| p.deinit();
    try std.testing.expect(plan_opt != null);
    try std.testing.expectEqualStrings("red mug", plan_opt.?.record.request);

    // Verify ensureDetachTrue injects detach:true without duplicating it.
    const d1 = try ensureDetachTrue(gpa, "{\"content\":\"hi\"}");
    defer gpa.free(d1);
    try std.testing.expect(std.mem.find(u8, d1, "\"detach\":true") != null);
    const d2 = try ensureDetachTrue(gpa, "{\"content\":\"hi\",\"detach\":false}");
    defer gpa.free(d2);
    try std.testing.expectEqualStrings("{\"content\":\"hi\",\"detach\":false}", d2);
}
