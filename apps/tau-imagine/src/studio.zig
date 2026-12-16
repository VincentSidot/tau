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

    // Intercept `POST /sessions` to inject the 13 Art-Director `client_tools`.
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
        system: ?[]const u8 = null,
        model: ?[]const u8 = null,
    };
    var parsed_opt: ?std.json.Parsed(InReq) = null;
    defer if (parsed_opt) |p| p.deinit();
    var cwd: []const u8 = ".";
    var sys_opt: ?[]const u8 = null;
    var model_opt: ?[]const u8 = null;
    if (std.json.parseFromSlice(InReq, gpa, body, .{ .ignore_unknown_fields = true }) catch null) |p| {
        parsed_opt = p;
        cwd = p.value.cwd;
        sys_opt = p.value.system;
        model_opt = p.value.model;
    }

    var owned_sys: ?[]u8 = null;
    defer if (owned_sys) |s| gpa.free(s);
    const eff_sys = sys_opt orelse blk: {
        owned_sys = try art.buildSystemPrompt(gpa, "generate", null);
        break :blk owned_sys.?;
    };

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

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{ .status = .ok, .extra_headers = &sse_headers },
    });

    const Relay = struct {
        gpa: Allocator,
        bw: *std.http.BodyWriter,
        http_be: *dc.HttpBackend,
        tool_ctx: *v1.ToolContext,
        sid: []const u8,
        failed: bool = false,

        fn onLine(ctx_ptr: *anyopaque, json_line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (self.failed) return;
            self.writeSse(json_line);

            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{
                .ignore_unknown_fields = true,
            }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;
            if (ev.type == .tool_call_request) {
                const cid = ev.call_id orelse return;
                const name = ev.name orelse return;
                const args_json = ev.arguments orelse "{}";
                var out = executor.dispatchTool(self.gpa, self.tool_ctx, name, args_json) catch |err| {
                    log.warn("studio client_tool '{s}' error: {t}", .{ name, err });
                    _ = self.http_be.submitToolResult(self.gpa, self.sid, .{
                        .call_id = cid,
                        .output = "error: internal studio tool execution failure",
                        .exit_code = 1,
                    });
                    return;
                };
                defer out.deinit(self.gpa);
                const imgs_const: []const []const u8 = @ptrCast(out.images);
                _ = self.http_be.submitToolResult(self.gpa, self.sid, .{
                    .call_id = cid,
                    .output = out.output,
                    .images = imgs_const,
                    .exit_code = out.exit_code,
                });
            }
        }

        fn writeSse(self: *@This(), json_line: []const u8) void {
            self.bw.writer.writeAll("data: ") catch {
                self.failed = true;
                return;
            };
            self.bw.writer.writeAll(json_line) catch {
                self.failed = true;
                return;
            };
            self.bw.writer.writeAll("\n\n") catch {
                self.failed = true;
                return;
            };
            self.bw.writer.flush() catch {
                self.failed = true;
                return;
            };
            self.bw.flush() catch {
                self.failed = true;
                return;
            };
        }
    };

    var relay: Relay = .{
        .gpa = gpa,
        .bw = &bw,
        .http_be = &http_be,
        .tool_ctx = &tool_ctx,
        .sid = sid,
    };

    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    http.postSse(gpa, io, cfg.daemon_endpoint, turn_path, body, .{
        .ctx = &relay,
        .onJsonLineFn = Relay.onLine,
    }) catch {
        if (!relay.failed) {
            relay.writeSse("{\"type\":\"error\",\"message\":\"tau daemon SSE stream failed\"}");
        }
    };

    if (!relay.failed) {
        bw.end() catch |err| log.debug("studio SSE end failed: {t}", .{err});
    }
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
