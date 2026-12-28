//! Generic media, vision, stateless 1-shot completion, and per-session artifact
//! HTTP routes for `tau daemon` (`tau#17`).
//!
//! Keeps all AI backend communication inside `tau daemon` so downstream `tau-xxx`
//! apps (`tau-assistant`, `tau-imagine`, etc.) talk exclusively to `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const grants = @import("grants.zig");

const Allocator = std.mem.Allocator;

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};
const png_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "image/png" },
};

/// Handles `POST /complete`: stateless ephemeral 1-shot LLM/VLM completion
/// (`tool_mode = "none"`, `cache_policy = "ephemeral"`) without creating or
/// polluting any persistent session.
pub fn handleComplete(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "complete request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.CompleteRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();
    const cr = parsed.value;

    var nodes_buf: [2]protocol.SessionNode = undefined;
    var node_count: usize = 0;
    if (cr.system) |sys| {
        if (sys.len > 0) {
            nodes_buf[node_count] = .{ .id = "c-sys", .kind = .system, .content = sys };
            node_count += 1;
        }
    }
    nodes_buf[node_count] = .{
        .id = "c-usr",
        .kind = .user,
        .content = cr.prompt,
        .images = cr.images,
    };
    node_count += 1;

    var cancel = std.atomic.Value(bool).init(false);
    var comp = d.activeLlmClient().completeStream(d.gpa, .{
        .model = cr.model orelse d.config.default_model,
        .nodes = nodes_buf[0..node_count],
        .tool_mode = "none",
        .reasoning_effort = cr.reasoning_effort,
        .temperature = cr.temperature,
        .top_p = cr.top_p,
        .top_k = cr.top_k,
        .min_p = cr.min_p,
        .response_format_json = cr.response_format_json,
        .cache_policy = "ephemeral",
        .max_tokens = cr.max_tokens orelse 1024,
    }, null, &cancel) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /complete request failed");
        return;
    };
    defer comp.deinit(d.gpa);

    try routes.respondJson(d.gpa, req, .ok, protocol.CompleteResponse{
        .content = comp.content,
        .reasoning = if (comp.reasoning.len > 0) comp.reasoning else null,
        .prompt_tokens = comp.prompt_tokens,
        .completion_tokens = comp.completion_tokens,
    });
}

/// Thin pass-through proxy for Neutrino VRAM arbiter endpoints (`/v1/vram/status`,
/// `/v1/vram/policy`, `/v1/vram/workflows`), preserving upstream JSON and status (`#45`).
pub fn handleVramArbiter(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    upstream_path: []const u8,
    forbid_grant: bool,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (forbid_grant and grants.isShareGrantRequest(req, query)) {
        try routes.respondError(d.gpa, req, .forbidden, "share grant not permitted on this endpoint");
        return;
    }
    var post_body: ?[]u8 = null;
    defer if (post_body) |b| d.gpa.free(b);
    if (method == .POST) {
        post_body = (try routes.readBodyLimited(d.gpa, req, 1 << 20)) orelse {
            try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
            return;
        };
    }
    var raw = d.http_llm.proxyJsonEndpoint(
        d.gpa,
        if (method == .POST) "POST" else "GET",
        upstream_path,
        post_body,
        256 * 1024,
    ) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream neutrino vram arbiter request failed");
        return;
    };
    defer raw.deinit(d.gpa);
    if (method == .POST and raw.status >= 200 and raw.status < 300) {
        d.notify.emitVramChanged();
    }
    const st: std.http.Status = @fromBackingInt(@intCast(raw.status));
    try req.respond(raw.body, .{ .status = st, .extra_headers = &json_headers });
}

/// Proxies `GET /vram` or `POST /vram` to upstream `neutrino-serve` `/v1/vram/budget`.
pub fn handleVram(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (method == .GET) {
        const raw_json = d.http_llm.proxyVramBudget(d.gpa, null) catch |err| {
            try respondUpstreamError(d.gpa, req, err, "upstream neutrino /v1/vram/budget request failed");
            return;
        };
        defer d.gpa.free(raw_json);
        d.notify.emitVramChanged();
        try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }
    if (method == .POST) {
        const body = (try routes.readBody(d.gpa, req)) orelse {
            try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
            return;
        };
        defer d.gpa.free(body);
        const raw_json = d.http_llm.proxyVramBudget(d.gpa, body) catch |err| {
            try respondUpstreamError(d.gpa, req, err, "upstream neutrino /v1/vram/budget request failed");
            return;
        };
        defer d.gpa.free(raw_json);
        d.notify.emitVramChanged();
        try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }
    try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
}

/// Proxies `POST /v1/images/generations` or `POST /v1/images/edits` to upstream `neutrino-serve`.
/// When the request body includes `"stream": true`, streams SSE denoising steps live without
/// buffering, strips optional `session_id`/`call_id` before forwarding upstream, publishes
/// `image_step` events onto the session's active run (`#47`), cancels upstream via `X-Request-Id`
/// + `/v1/cancel` if the run cancels, and falls back to JSON for older Neutrino (`#55`).
pub fn handleImageProxy(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    is_edit: bool,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 64 << 20)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "image request body exceeds 64 MiB limit");
        return;
    };
    defer d.gpa.free(body);

    var env = try parseImageStreamEnvelope(d.gpa, body);
    defer env.deinit(d.gpa);

    if (!env.stream) {
        const raw_json = d.activeLlmClient().postImage(d.gpa, is_edit, env.clean_body) catch |err| {
            try respondUpstreamError(d.gpa, req, err, "upstream /v1/images request failed");
            return;
        };
        defer d.gpa.free(raw_json);
        try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    try handleImageProxyStream(d, req, is_edit, &env);
}

const ImageStreamEnvelope = struct {
    stream: bool = false,
    session_id: ?[]u8 = null,
    call_id: ?[]u8 = null,
    clean_body: []u8,

    fn deinit(self: *ImageStreamEnvelope, gpa: Allocator) void {
        if (self.session_id) |s| gpa.free(s);
        if (self.call_id) |c| gpa.free(c);
        gpa.free(self.clean_body);
    }
};

fn parseImageStreamEnvelope(gpa: Allocator, raw_body: []const u8) Allocator.Error!ImageStreamEnvelope {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, raw_body, .{}) catch {
        return .{ .clean_body = try gpa.dupe(u8, raw_body) };
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .clean_body = try gpa.dupe(u8, raw_body) };

    var obj = parsed.value.object;
    const is_stream: bool = if (obj.get("stream")) |sv| (sv == .bool and sv.bool) else false;
    var sid_copy: ?[]u8 = null;
    errdefer if (sid_copy) |s| gpa.free(s);
    var cid_copy: ?[]u8 = null;
    errdefer if (cid_copy) |c| gpa.free(c);

    var removed_any = false;
    if (obj.fetchSwapRemove("session_id")) |kv| {
        removed_any = true;
        if (kv.value == .string and kv.value.string.len > 0) {
            sid_copy = try gpa.dupe(u8, kv.value.string);
        }
    }
    if (obj.fetchSwapRemove("call_id")) |kv| {
        removed_any = true;
        if (kv.value == .string and kv.value.string.len > 0) {
            cid_copy = try gpa.dupe(u8, kv.value.string);
        }
    }
    const clean = if (removed_any)
        try std.json.Stringify.valueAlloc(gpa, std.json.Value{ .object = obj }, .{})
    else
        try gpa.dupe(u8, raw_body);

    return .{
        .stream = is_stream,
        .session_id = sid_copy,
        .call_id = cid_copy,
        .clean_body = clean,
    };
}

fn handleImageProxyStream(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    is_edit: bool,
    env: *const ImageStreamEnvelope,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const run: ?*daemon_mod.runs_mod.SessionRun = if (env.session_id) |sid| d.runs.latestForSession(sid) else null;
    defer if (run) |r| r.release();

    const ts_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(d.io).nanoseconds, std.time.ns_per_ms));
    var req_id_buf: [64]u8 = undefined;
    const req_id = std.mem.print(&req_id_buf, "img-{d}", .{ts_ms}) catch "img-stream";

    var stream_buf: [4096]u8 = undefined;
    var bw_storage: std.http.BodyWriter = undefined;
    const StreamBridge = struct {
        gpa: Allocator,
        req: *std.http.Server.Request,
        stream_buf: *[4096]u8,
        run: ?*daemon_mod.runs_mod.SessionRun,
        call_id: ?[]const u8,
        bw_ptr: *std.http.BodyWriter,
        has_bw: bool = false,
        status: u16 = 200,
        responded: bool = false,
        failed: bool = false,

        fn isCancelled(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.failed) return true;
            if (self.run) |r| return r.cancel_flag.load(.acquire);
            return false;
        }

        fn onHeaders(raw: *anyopaque, status: u16, is_sse: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.status = status;
            if (isCancelled(raw)) return false;
            if (is_sse) {
                const st: std.http.Status = @fromBackingInt(@intCast(status));
                self.bw_ptr.* = self.req.respondStreaming(self.stream_buf, .{
                    .respond_options = .{ .status = st, .extra_headers = &routes.sse_headers },
                }) catch {
                    self.failed = true;
                    return false;
                };
                self.has_bw = true;
                self.responded = true;
            }
            return true;
        }

        fn onDataLine(raw: *anyopaque, data: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (isCancelled(raw)) return false;
            if (self.has_bw) {
                self.bw_ptr.writer.print("data: {s}\n\n", .{data}) catch {
                    self.failed = true;
                    return false;
                };
                self.bw_ptr.writer.flush() catch {
                    self.failed = true;
                    return false;
                };
                self.bw_ptr.flush() catch {
                    self.failed = true;
                    return false;
                };
            }
            if (self.run) |r| {
                if (r.status == .running) publishImageStepToRun(self.gpa, r, self.call_id, data);
            }
            return !isCancelled(raw);
        }

        fn onJsonBody(raw: *anyopaque, body: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const st: std.http.Status = @fromBackingInt(@intCast(self.status));
            self.req.respond(body, .{ .status = st, .extra_headers = &json_headers }) catch {
                self.failed = true;
                return;
            };
            self.responded = true;
        }
    };

    var bridge: StreamBridge = .{
        .gpa = d.gpa,
        .req = req,
        .stream_buf = &stream_buf,
        .run = run,
        .call_id = env.call_id,
        .bw_ptr = &bw_storage,
    };
    const res = @import("llm").image_api.streamImagePost(
        d.io,
        d.config.neutrino_url,
        d.gpa,
        is_edit,
        env.clean_body,
        req_id,
        .{
            .ctx = &bridge,
            .onHeadersFn = StreamBridge.onHeaders,
            .onDataLineFn = StreamBridge.onDataLine,
            .onJsonBodyFn = StreamBridge.onJsonBody,
            .isCancelledFn = StreamBridge.isCancelled,
        },
    );
    if (bridge.has_bw and !bridge.failed) {
        bw_storage.end() catch |err| std.log.scoped(.daemon).debug("image SSE end: {t}", .{err});
    }
    if (res) |_| {
        if (!bridge.responded) {
            try routes.respondError(d.gpa, req, .bad_gateway, "upstream image stream ended before headers");
        }
    } else |err| {
        if (!bridge.responded) {
            try respondUpstreamError(d.gpa, req, err, "upstream /v1/images stream request failed");
        }
    }
}

fn publishImageStepToRun(gpa: Allocator, run: *daemon_mod.runs_mod.SessionRun, call_id: ?[]const u8, data: []const u8) void {
    const StepDoc = struct {
        type: ?[]const u8 = null,
        image: ?u32 = null,
        images: ?u32 = null,
        step: ?u32 = null,
        steps: ?u32 = null,
        preview: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(StepDoc, gpa, data, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const s = parsed.value;
    if (s.step == null) return;
    run.pushEvent(.{
        .type = .image_step,
        .call_id = call_id,
        .image = s.image orelse 0,
        .images = s.images orelse 1,
        .step = .{ .num = s.step.? },
        .steps = s.steps,
        .preview = s.preview,
    });
}

/// Proxies `GET /v1/images/loras` and `GET /v1/images/loras/*` (including thumbnails)
/// to upstream `neutrino-serve` so clients only ever talk to `tau daemon` (`#60`).
pub fn handleImageLorasProxy(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    path: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (std.mem.find(u8, path, "..") != null or std.mem.findAny(u8, path, "\r\n") != null) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid image loras path");
        return;
    }
    const target = if (query.len > 0)
        try d.gpa.print("{s}?{s}", .{ path, query })
    else
        try d.gpa.dupe(u8, path);
    defer d.gpa.free(target);

    var raw = @import("llm").image_api.proxyGetRaw(d.io, d.config.neutrino_url, d.gpa, target, 8 << 20) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /v1/images/loras request failed");
        return;
    };
    defer raw.deinit(d.gpa);

    const hdrs = [_]std.http.Header{.{ .name = "content-type", .value = raw.content_type }};
    const st: std.http.Status = @fromBackingInt(@intCast(raw.status));
    try req.respond(raw.body, .{ .status = st, .extra_headers = &hdrs });
}

/// Proxies `POST /v1/vision/score` (1-pass `VQAScore`) to upstream `neutrino-serve`.
pub fn handleVisionScore(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "vision score body too large");
        return;
    };
    defer d.gpa.free(body);

    const raw_json = d.activeLlmClient().postVisionScore(d.gpa, body) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /v1/vision/score request failed");
        return;
    };
    defer d.gpa.free(raw_json);
    try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
}

/// Serves `GET /sessions/:id/media/<file>` for externalized sidecar session images (`#31`).
/// Works seamlessly for both disk-backed (`s-*`) and RAM-only `--private` (`p-*`) sessions.
pub fn handleSessionMedia(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    filename: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (!isSafeToken(sid) or !@import("store").media.isSafeMediaFilename(filename)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid media path");
        return;
    }
    const bytes = d.engine.store.readMedia(d.gpa, sid, filename) catch |err| switch (err) {
        error.SessionNotFound, error.NodeNotFound => {
            try routes.respondError(d.gpa, req, .not_found, "media file not found");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed reading media file");
            return;
        },
    };
    defer d.gpa.free(bytes);

    const ct = @import("store").media.mimeFromFilename(filename);
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = ct },
        .{ .name = "cache-control", .value = "public, max-age=31536000, immutable" },
    };
    try req.respond(bytes, .{ .status = .ok, .extra_headers = &headers });
}

/// Dispatches `/sessions/:id/artifacts*` routes cleanly with strict path-traversal guards.
pub fn handleArtifacts(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    sid: []const u8,
    action: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (!isSafeToken(sid)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid session id");
        return;
    }

    if (method == .GET and std.mem.eql(u8, action, "artifacts")) {
        try handleListArtifacts(d, req, sid);
        return;
    }
    if (method == .POST and std.mem.eql(u8, action, "artifacts/upload")) {
        try handleUploadArtifact(d, req, sid, query);
        return;
    }
    if (method == .PUT and std.mem.startsWith(u8, action, "artifacts/")) {
        const rel = action["artifacts/".len..];
        try handlePutArtifactFile(d, req, sid, rel);
        return;
    }
    if (method == .GET and std.mem.startsWith(u8, action, "artifacts/")) {
        const rel = action["artifacts/".len..];
        try handleServeArtifactFile(d, req, sid, rel);
        return;
    }
    try routes.respondError(d.gpa, req, .not_found, "unknown artifact route");
}

fn handleListArtifacts(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const manifest = store.artifacts.listArtifactsJson(&d.engine.store, d.gpa, sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(manifest);
    try req.respond(manifest, .{ .status = .ok, .extra_headers = &json_headers });
}

fn handleUploadArtifact(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "artifact upload exceeds limit");
        return;
    };
    defer d.gpa.free(body);
    if (body.len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "empty upload body");
        return;
    }

    const is_base = std.mem.find(u8, query, "kind=base") != null;
    if (is_base) {
        store.artifacts.writeArtifact(&d.engine.store, sid, "base.png", body) catch |err| {
            try routes.respondStoreError(d.gpa, req, err);
            return;
        };
        const resp = try d.gpa.print("{{\"id\":\"0\",\"file\":\"base.png\",\"url\":\"/sessions/{s}/artifacts/base.png\"}}\n", .{sid});
        defer d.gpa.free(resp);
        try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    const next_n = store.artifacts.nextRefNumber(&d.engine.store, sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    const ref_id = try d.gpa.print("ref_r{d:0>2}", .{next_n});
    defer d.gpa.free(ref_id);
    const rel = try d.gpa.print("refs/{s}.png", .{ref_id});
    defer d.gpa.free(rel);
    store.artifacts.writeArtifact(&d.engine.store, sid, rel, body) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    const resp = try d.gpa.print("{{\"id\":\"{s}\",\"file\":\"{s}.png\",\"url\":\"/sessions/{s}/artifacts/refs/{s}.png\"}}\n", .{
        ref_id, ref_id, sid, ref_id,
    });
    defer d.gpa.free(resp);
    try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
}

fn handlePutArtifactFile(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    rel: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (!isSafeRelArtifactPath(rel)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid artifact path");
        return;
    }
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "artifact exceeds 32 MiB limit");
        return;
    };
    defer d.gpa.free(body);

    store.artifacts.writeArtifact(&d.engine.store, sid, rel, body) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };

    // Emit typed director run events onto the session's active run (`#54`).
    emitArtifactRunEvents(d, sid, rel, body);

    const resp = try d.gpa.print("{{\"ok\":true,\"path\":\"{s}\",\"url\":\"/sessions/{s}/artifacts/{s}\"}}\n", .{ rel, sid, rel });
    defer d.gpa.free(resp);
    try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
}

fn handleServeArtifactFile(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    rel: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (!isSafeRelArtifactPath(rel)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid artifact path");
        return;
    }
    const bytes = store.artifacts.readArtifact(&d.engine.store, d.gpa, sid, rel) catch |err| switch (err) {
        error.NodeNotFound, error.SessionNotFound => {
            try routes.respondError(d.gpa, req, .not_found, "artifact not found");
            return;
        },
        else => {
            try routes.respondStoreError(d.gpa, req, err);
            return;
        },
    };
    defer d.gpa.free(bytes);

    const hdrs: []const std.http.Header = if (std.mem.endsWith(u8, rel, ".json")) &json_headers else &png_headers;
    try req.respond(bytes, .{ .status = .ok, .extra_headers = hdrs });
}

fn respondUpstreamError(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: anytype,
    fallback_msg: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ConnectionFailed => try routes.respondError(gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
        else => try routes.respondError(gpa, req, .bad_gateway, fallback_msg),
    }
}

fn isSafeToken(s: []const u8) bool {
    return store.artifacts.isSafeToken(s);
}

/// Validates that `rel` is strictly one of `base.png`, `final.png`, `plan.json`,
/// `left_defects.json`, or `{refs,iters,crops,audits}/<safe_name>`.
pub fn isSafeRelArtifactPath(rel: []const u8) bool {
    return store.artifacts.isSafeRelArtifactPath(rel);
}

fn emitArtifactRunEvents(d: *daemon_mod.Daemon, sid: []const u8, rel: []const u8, body: []const u8) void {
    const run = d.runs.latestForSession(sid) orelse return;
    defer run.release();
    if (run.status != .running) return;

    if (std.mem.eql(u8, rel, "plan.json")) {
        run.pushEvent(.{ .type = .image_plan, .name = rel, .output = body });
    } else if (std.mem.startsWith(u8, rel, "iters/") and std.mem.endsWith(u8, rel, ".json")) {
        run.pushEvent(.{ .type = .image_version, .name = rel, .output = body });
        if (std.mem.find(u8, body, "\"status\":\"kept\"") != null or std.mem.find(u8, body, "\"status\":\"final\"") != null) {
            run.pushEvent(.{ .type = .image_kept, .name = rel, .output = body });
        }
    } else if (std.mem.startsWith(u8, rel, "audits/") and std.mem.endsWith(u8, rel, ".json")) {
        run.pushEvent(.{ .type = .image_audit, .name = rel, .output = body });
    } else if (std.mem.eql(u8, rel, "final.png")) {
        run.pushEvent(.{ .type = .image_kept, .name = rel, .status = "final" });
    }
}

test "media_routes validates artifact paths and rejects path traversal" {
    try std.testing.expect(isSafeRelArtifactPath("base.png"));
    try std.testing.expect(isSafeRelArtifactPath("final.png"));
    try std.testing.expect(isSafeRelArtifactPath("plan.json"));
    try std.testing.expect(isSafeRelArtifactPath("left_defects.json"));
    try std.testing.expect(isSafeRelArtifactPath("iters/iter_01.png"));
    try std.testing.expect(isSafeRelArtifactPath("iters/iter_01.json"));
    try std.testing.expect(isSafeRelArtifactPath("audits/iter_01.json"));
    try std.testing.expect(isSafeRelArtifactPath("refs/ref_locked_hero.png"));
    try std.testing.expect(!isSafeRelArtifactPath("../secret.txt"));
    try std.testing.expect(!isSafeRelArtifactPath("iters/../../etc/passwd"));
    try std.testing.expect(!isSafeRelArtifactPath("unknown/foo.png"));
}

test "VRAM arbiter proxies #45: status/policy/workflows pass-through, errors, oversized & share-grant denial" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_http = @import("test_http.zig");

    // 1. Spin up mock upstream Neutrino HTTP server on ephemeral localhost port.
    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    const UpstreamCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(self: @This()) void {
            for (0..4) |_| {
                const stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch return;
                var line_buf: [512]u8 = undefined;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &line_buf) catch return;
                    if (hl.len == 0) break;
                }
                var wbuf: [2048]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/vram/status") != null) {
                    const body = "{\"card_total_mib\":24576,\"vram_ceiling_mib\":22000,\"resources\":[]}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                } else if (std.mem.find(u8, req_line, "/v1/vram/policy") != null) {
                    const body = "{\"error\":\"bad_policy\"}";
                    sw.interface.print("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                } else if (std.mem.find(u8, req_line, "/v1/vram/workflows") != null) {
                    // Send oversized Content-Length (> 256 KiB) to verify cap enforcement.
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 999999\r\nConnection: close\r\n\r\n", .{}) catch return;
                } else {
                    const body = "{\"ok\":true}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                }
                sw.interface.flush() catch return;
            }
        }
    };
    const up_thread = try std.Thread.spawn(.{}, UpstreamCtx.run, .{UpstreamCtx{ .srv = &up_srv, .io = io }});
    defer up_thread.join();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = up_url,
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DaemonCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..5) |_| _ = self.d.serveOne();
        }
    };
    const d_thread = try std.Thread.spawn(.{}, DaemonCtx.run, .{DaemonCtx{ .d = &d }});
    defer d_thread.join();

    // 1. GET /vram/status passes through 200 + untouched JSON body.
    const r1 = try test_http.get(gpa, io, ua, "/vram/status");
    defer gpa.free(r1);
    try std.testing.expect(std.mem.find(u8, r1, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"card_total_mib\":24576") != null);

    // 2. POST /vram/policy passes through upstream 400 + error body untouched.
    const r2 = try test_http.postJson(gpa, io, ua, "/vram/policy", "{\"mode\":\"bad\"}");
    defer gpa.free(r2);
    try std.testing.expect(std.mem.find(u8, r2, "400 Bad Request") != null);
    try std.testing.expect(std.mem.find(u8, r2, "\"error\":\"bad_policy\"") != null);

    // 3. POST /vram/workflows rejects oversized upstream answer with 502.
    const r3 = try test_http.postJson(gpa, io, ua, "/vram/workflows", "{\"preset\":\"image\"}");
    defer gpa.free(r3);
    try std.testing.expect(std.mem.find(u8, r3, "502 Bad Gateway") != null);

    // 4. POST /vram/policy with a share grant token is refused with 403 (never touches upstream).
    const r4 = try test_http.postJson(gpa, io, ua, "/vram/policy?token=tau_share_0123456789abcdef0123456789abcdef", "{}");
    defer gpa.free(r4);
    try std.testing.expect(std.mem.find(u8, r4, "403 Forbidden") != null);

    // 5. Consume 4th upstream connection via GET /vram/status.
    const r5 = try test_http.get(gpa, io, ua, "/vram/status");
    defer gpa.free(r5);
    try std.testing.expect(std.mem.find(u8, r5, "200 OK") != null);
}

test "streaming image proxy #55: SSE order, run image_step relay, JSON fallback & mid-stream cancel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_http = @import("test_http.zig");

    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    var saw_cancel = std.atomic.Value(bool).init(false);
    var saw_stripped = std.atomic.Value(bool).init(true);
    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        saw_cancel: *std.atomic.Value(bool),
        saw_stripped: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            for (0..4) |idx| {
                const stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch return;
                var clen: usize = 0;
                var line_buf: [512]u8 = undefined;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &line_buf) catch return;
                    if (hl.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var body_buf: [1024]u8 = undefined;
                const blen = @min(clen, body_buf.len);
                if (blen > 0) sr.interface.readSliceAll(body_buf[0..blen]) catch continue;
                const req_body = body_buf[0..blen];
                if (std.mem.find(u8, req_body, "session_id") != null or std.mem.find(u8, req_body, "call_id") != null) {
                    self.saw_stripped.store(false, .release);
                }

                var wbuf: [2048]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/cancel") != null) {
                    self.saw_cancel.store(true, .release);
                    sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch return;
                    sw.interface.flush() catch return;
                    continue;
                }
                if (idx == 0) {
                    // SSE streaming response with 2 steps + done.
                    sw.interface.writeAll(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                            "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":1,\"steps\":2,\"preview\":\"P1\"}\n\n" ++
                            "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":2,\"steps\":2,\"preview\":\"P2\"}\n\n" ++
                            "data: {\"type\":\"done\",\"data\":[{\"b64_json\":\"AAAA\"}]}\n\n",
                    ) catch continue;
                } else if (idx == 1) {
                    // Older Neutrino fallback: plain application/json despite stream=true.
                    const jb = "{\"data\":[{\"b64_json\":\"LEGACY\"}]}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ jb.len, jb }) catch continue;
                } else {
                    // Mid-stream cancel test: client disconnects on cancel, then sends POST /v1/cancel.
                    sw.interface.writeAll(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                            "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":1,\"steps\":5}\n\n",
                    ) catch continue;
                }
                sw.interface.flush() catch continue;
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .saw_cancel = &saw_cancel,
        .saw_stripped = &saw_stripped,
    }});
    var up_joined = false;
    defer if (!up_joined) up_th.join();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = up_url,
    });
    defer d.deinit();

    // Start an active run on s-img-live so `image_step` events attach to it.
    const run = try d.runs.beginRun("s-img-live", .turn, "draw cat", true, false);
    defer run.release();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..3) |_| _ = self.d.serveOne();
        }
    };
    const d_th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var d_joined = false;
    defer if (!d_joined) d_th.join();

    // 1. Streaming SSE passes through + publishes `image_step` onto active run (keeping latest P2).
    const r1 = try test_http.postJson(gpa, io, ua, "/v1/images/generations", "{\"prompt\":\"cat\",\"stream\":true,\"session_id\":\"s-img-live\",\"call_id\":\"c1\"}");
    defer gpa.free(r1);

    // 2. Older Neutrino JSON fallback passes through cleanly.
    const r2 = try test_http.postJson(gpa, io, ua, "/v1/images/generations", "{\"prompt\":\"dog\",\"stream\":true}");
    defer gpa.free(r2);

    // 3. Cancelled run aborts upstream image stream via POST /v1/cancel!
    const run2 = try d.runs.beginRun("s-img-can", .turn, "draw bird", true, false);
    defer run2.release();
    run2.cancel();
    const r3 = try test_http.postJson(gpa, io, ua, "/v1/images/generations", "{\"prompt\":\"bird\",\"stream\":true,\"session_id\":\"s-img-can\",\"call_id\":\"c2\"}");
    defer gpa.free(r3);
    d.runs.completeRun(run2, .cancelled);

    // Join both threads before asserting so any failure reports cleanly without deadlocking.
    d_th.join();
    d_joined = true;
    up_th.join();
    up_joined = true;

    try std.testing.expect(std.mem.find(u8, r1, "text/event-stream") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"step\":1") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"step\":2") != null);
    try std.testing.expect(saw_stripped.load(.acquire));

    var run_out: std.Io.Writer.Allocating = .init(gpa);
    defer run_out.deinit();
    d.runs.completeRun(run, .done);
    run.streamToWriter(gpa, &run_out.writer, null, null, null, 0, false, null);
    try std.testing.expect(std.mem.find(u8, run_out.written(), "\"type\":\"image_step\"") != null);
    try std.testing.expect(std.mem.find(u8, run_out.written(), "\"preview\":\"P2\"") != null);
    try std.testing.expect(std.mem.find(u8, run_out.written(), "\"preview\":\"P1\"") == null);

    try std.testing.expect(std.mem.find(u8, r2, "LEGACY") != null);
    try std.testing.expect(saw_cancel.load(.acquire));
}
