//! Generic media, vision, stateless 1-shot completion, and per-session artifact
//! HTTP routes for `tau daemon` (`tau#17`).
//!
//! Keeps all AI backend communication inside `tau daemon` so downstream `tau-xxx`
//! apps (`tau-imagine`, `tau-desktop`, etc.) talk exclusively to `tau daemon`.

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
    d.preemptWarm();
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

    var model_buf: [128]u8 = undefined;
    const eff_model = d.resolveModelSlice(cr.model, &model_buf);
    var cancel = std.atomic.Value(bool).init(false);
    var comp = d.activeLlmClient().completeStream(d.gpa, .{
        .model = eff_model,
        .nodes = nodes_buf[0..node_count],
        .tool_mode = "none",
        .reasoning_effort = cr.reasoning_effort,
        .thinking_budget_tokens = cr.thinking_budget_tokens,
        .temperature = cr.temperature,
        .top_p = cr.top_p,
        .top_k = cr.top_k,
        .min_p = cr.min_p,
        .response_format_json = cr.response_format_json,
        .cache_policy = "ephemeral",
        .max_tokens = cr.max_tokens orelse 1024,
    }, null, &cancel) catch |err| {
        if (err == error.InsufficientVram) {
            const msg = if (cr.images.len > 0)
                try d.gpa.print("{s} could not look at the picture: not enough room on the card", .{eff_model})
            else
                try d.gpa.print("{s} could not answer: not enough room on the card", .{eff_model});
            defer d.gpa.free(msg);
            try routes.respondError(d.gpa, req, .insufficient_storage, msg);
            return;
        }
        try respondUpstreamError(d.gpa, req, err, "upstream /complete request failed");
        return;
    };
    defer comp.deinit(d.gpa);

    const finish_reason: ?[]const u8 = if (comp.stop_reason) |sr| switch (sr) {
        .max_tokens => "length",
        .eos, .stop_sequence => "stop",
        .tool_calls => "tool_calls",
        .repetition_loop => "repetition_loop",
        .unreadable_tool_calls => "unreadable_tool_calls",
        .cancelled => "cancelled",
    } else null;

    try routes.respondJson(d.gpa, req, .ok, protocol.CompleteResponse{
        .content = comp.content,
        .reasoning = if (comp.reasoning.len > 0) comp.reasoning else null,
        .prompt_tokens = comp.prompt_tokens,
        .completion_tokens = comp.completion_tokens,
        .finish_reason = finish_reason,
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
    req_images: u32 = 1,
    req_w: ?u32 = null,
    req_h: ?u32 = null,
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
    const req_images: u32 = @max(@as(u32, 1), jsonU32(obj.get("n")) orelse 1);
    const req_w: ?u32 = jsonU32(obj.get("width"));
    const req_h: ?u32 = jsonU32(obj.get("height"));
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
        .req_images = req_images,
        .req_w = req_w,
        .req_h = req_h,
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
    const seq = d.image_req_seq.fetchAdd(1, .acq_rel);
    var req_id_buf: [64]u8 = undefined;
    const req_id = std.mem.print(&req_id_buf, "img-{d}-{d}", .{ ts_ms, seq }) catch "img-stream";

    var img_cancel = std.atomic.Value(bool).init(false);
    if (env.session_id) |sid| {
        try d.registerActiveImage(sid, req_id, &img_cancel);
    }
    defer if (env.session_id != null) d.unregisterActiveImage(req_id);

    var stream_buf: [4096]u8 = undefined;
    var bw_storage: std.http.BodyWriter = undefined;
    const StreamBridge = struct {
        daemon: *daemon_mod.Daemon,
        req_id: []const u8,
        img_cancel: *std.atomic.Value(bool),
        gpa: Allocator,
        req: *std.http.Server.Request,
        stream_buf: *[4096]u8,
        run: ?*daemon_mod.runs_mod.SessionRun,
        session_id: ?[]const u8,
        call_id: ?[]const u8,
        last_images_count: u32,
        req_w: ?u32,
        req_h: ?u32,
        bw_ptr: *std.http.BodyWriter,
        has_bw: bool = false,
        status: u16 = 200,
        responded: bool = false,
        failed: bool = false,
        warned_malformed: bool = false,

        fn isCancelled(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.failed or self.img_cancel.load(.acquire)) return true;
            if (self.run) |r| return r.cancel_flag.load(.acquire);
            return false;
        }

        fn onSocketOpen(raw: *anyopaque, fd: std.posix.fd_t) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.daemon.setActiveImageFd(self.req_id, fd);
        }

        fn onSocketClose(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.daemon.setActiveImageFd(self.req_id, null);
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
            if (self.run) |r| {
                if (r.status == .running) {
                    publishImageEventToRun(
                        self.daemon,
                        self.gpa,
                        r,
                        self.session_id,
                        self.call_id,
                        data,
                        &self.last_images_count,
                        self.req_w,
                        self.req_h,
                        &self.warned_malformed,
                    );
                }
            }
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
        .daemon = d,
        .req_id = req_id,
        .img_cancel = &img_cancel,
        .gpa = d.gpa,
        .req = req,
        .stream_buf = &stream_buf,
        .run = run,
        .session_id = env.session_id,
        .call_id = env.call_id,
        .last_images_count = env.req_images,
        .req_w = env.req_w,
        .req_h = env.req_h,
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
            .onSocketOpenFn = if (env.session_id != null) StreamBridge.onSocketOpen else null,
            .onSocketCloseFn = if (env.session_id != null) StreamBridge.onSocketClose else null,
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

fn publishImageEventToRun(
    d: *daemon_mod.Daemon,
    gpa: Allocator,
    run: *daemon_mod.runs_mod.SessionRun,
    session_id: ?[]const u8,
    call_id: ?[]const u8,
    data: []const u8,
    last_images_count: *u32,
    req_w: ?u32,
    req_h: ?u32,
    warned_malformed: *bool,
) void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, data, .{}) catch |err| {
        if (!warned_malformed.*) {
            warned_malformed.* = true;
            std.log.scoped(.daemon).warn("malformed upstream image SSE event ({t}): {s}", .{ err, protocol.truncateUtf8(data, 120) });
        }
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        if (!warned_malformed.*) {
            warned_malformed.* = true;
            std.log.scoped(.daemon).warn("non-object upstream image SSE event ignored", .{});
        }
        return;
    }
    const obj = parsed.value.object;
    const ev_type: []const u8 = if (obj.get("type")) |tv| (if (tv == .string) tv.string else "") else "";

    if (jsonU32(obj.get("images"))) |cnt| {
        if (cnt > 0) last_images_count.* = cnt;
    }

    if (std.mem.eql(u8, ev_type, "stage")) {
        const stg: []const u8 = if (obj.get("stage")) |sv| (if (sv == .string) sv.string else "") else "";
        if (stg.len == 0) return;
        const img_idx = jsonU32(obj.get("image")) orelse 0;
        const img_cnt = jsonU32(obj.get("images"));
        const part_opt: ?[]const u8 = if (obj.get("part")) |pv| (if (pv == .string and pv.string.len > 0) pv.string else null) else null;
        const done_opt = jsonU64(obj.get("done"));
        const total_opt = jsonU64(obj.get("total"));
        const unit_opt: ?[]const u8 = if (obj.get("unit")) |uv| (if (uv == .string and uv.string.len > 0) uv.string else null) else null;
        const cached_opt: ?protocol.timeline.CachedValue = if (obj.get("cached")) |cv| switch (cv) {
            .bool => |b| .{ .flag = b },
            else => null,
        } else null;
        run.pushEvent(.{
            .type = .image_stage,
            .call_id = call_id,
            .image = img_idx,
            .images = img_cnt,
            .stage = stg,
            .part = part_opt,
            .done = done_opt,
            .total = total_opt,
            .unit = unit_opt,
            .cached = cached_opt,
        });
        return;
    }

    if (std.mem.eql(u8, ev_type, "image")) {
        const sid = session_id orelse return;
        const raw_b64_val = obj.get("b64_json") orelse return;
        if (raw_b64_val != .string or raw_b64_val.string.len == 0) return;
        const dec = decodeImagePayload(gpa, raw_b64_val.string) catch |err| {
            std.log.scoped(.daemon).warn("image_done base64 decode failed: {t}", .{err});
            return;
        };
        defer gpa.free(dec.raw);

        const media_ref = d.engine.store.putMedia(gpa, sid, dec.ext, dec.raw) catch |err| {
            std.log.scoped(.daemon).warn("image_done store.putMedia failed for {s}: {t}", .{ sid, err });
            return;
        };
        defer gpa.free(media_ref);

        const img_idx = jsonU32(obj.get("image")) orelse jsonU32(obj.get("index")) orelse 0;
        const img_cnt = jsonU32(obj.get("images")) orelse @max(last_images_count.*, img_idx + 1);
        var w_opt = jsonU32(obj.get("w")) orelse jsonU32(obj.get("width"));
        var h_opt = jsonU32(obj.get("h")) orelse jsonU32(obj.get("height"));
        if (w_opt == null or h_opt == null) {
            if (protocol.png_meta.parsePngInfo(dec.raw)) |pinfo| {
                if (w_opt == null) w_opt = pinfo.width;
                if (h_opt == null) h_opt = pinfo.height;
            } else |_| {
                if (w_opt == null) w_opt = req_w;
                if (h_opt == null) h_opt = req_h;
            }
        }
        const seed_opt = jsonI64(obj.get("seed"));

        if (call_id) |cid| run.recordCompletedImage(cid, img_idx, media_ref);
        run.pushEvent(.{
            .type = .image_done,
            .call_id = call_id,
            .image = img_idx,
            .images = img_cnt,
            .media = media_ref,
            .w = w_opt,
            .h = h_opt,
            .seed = seed_opt,
        });
        return;
    }

    const step_n = jsonU32(obj.get("step")) orelse return;
    const steps_n = jsonU32(obj.get("steps"));
    const img_idx = jsonU32(obj.get("image")) orelse 0;
    const img_cnt = jsonU32(obj.get("images")) orelse 1;

    var preview_opt: ?protocol.timeline.ImagePreview = null;
    if (obj.get("preview")) |pv| {
        if (pv == .object) {
            const po = pv.object;
            if (po.get("b64")) |bv| {
                if (bv == .string and bv.string.len > 0) {
                    const mime_s = if (po.get("mime")) |mv| (if (mv == .string and mv.string.len > 0) mv.string else "image/png") else "image/png";
                    preview_opt = .{
                        .mime = mime_s,
                        .w = jsonU32(po.get("w")) orelse 0,
                        .h = jsonU32(po.get("h")) orelse 0,
                        .b64 = bv.string,
                    };
                }
            }
            if (preview_opt == null and !warned_malformed.*) {
                warned_malformed.* = true;
                std.log.scoped(.daemon).warn("image_step preview object missing b64; keeping step {d}", .{step_n});
            }
        } else if (pv != .null) {
            if (!warned_malformed.*) {
                warned_malformed.* = true;
                std.log.scoped(.daemon).warn("image_step preview has unexpected JSON type; keeping step {d}", .{step_n});
            }
        }
    }

    run.pushEvent(.{
        .type = .image_step,
        .call_id = call_id,
        .image = img_idx,
        .images = img_cnt,
        .step = .{ .num = step_n },
        .steps = steps_n,
        .preview = preview_opt,
    });
}

const DecodedImagePayload = struct {
    ext: []const u8,
    raw: []u8,
};

fn decodeImagePayload(gpa: Allocator, b64_or_uri: []const u8) !DecodedImagePayload {
    var ext_hint: ?[]const u8 = null;
    var b64_slice = std.mem.trim(u8, b64_or_uri, " \t\r\n");
    if (std.mem.startsWith(u8, b64_slice, "data:image/")) {
        if (std.mem.find(u8, b64_slice, ";base64,")) |pos| {
            const sub = b64_slice["data:image/".len..pos];
            if (std.ascii.eqlIgnoreCase(sub, "png")) {
                ext_hint = "png";
            } else if (std.ascii.eqlIgnoreCase(sub, "jpeg") or std.ascii.eqlIgnoreCase(sub, "jpg")) {
                ext_hint = "jpg";
            } else if (std.ascii.eqlIgnoreCase(sub, "webp")) {
                ext_hint = "webp";
            } else if (std.ascii.eqlIgnoreCase(sub, "gif")) {
                ext_hint = "gif";
            }
            b64_slice = std.mem.trim(u8, b64_slice[pos + ";base64,".len ..], " \t\r\n");
        }
    }
    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(b64_slice);
    if (decoded_len == 0 or decoded_len > store.media.max_media_bytes) return error.InvalidImage;
    const raw = try gpa.alloc(u8, decoded_len);
    errdefer gpa.free(raw);
    try std.base64.standard.Decoder.decode(raw, b64_slice);
    const ext = ext_hint orelse inferImageExt(raw);
    return .{ .ext = ext, .raw = raw };
}

fn inferImageExt(raw: []const u8) []const u8 {
    if (protocol.png_meta.hasSignature(raw)) return "png";
    if (raw.len >= 3 and raw[0] == 0xff and raw[1] == 0xd8 and raw[2] == 0xff) return "jpg";
    if (raw.len >= 12 and std.mem.eql(u8, raw[0..4], "RIFF") and std.mem.eql(u8, raw[8..12], "WEBP")) return "webp";
    if (raw.len >= 4 and std.mem.eql(u8, raw[0..4], "GIF8")) return "gif";
    return "png";
}

fn jsonI64(v_opt: ?std.json.Value) ?i64 {
    const v = v_opt orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}

fn jsonU32(v_opt: ?std.json.Value) ?u32 {
    const v = v_opt orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn jsonU64(v_opt: ?std.json.Value) ?u64 {
    const v = v_opt orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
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
        error.VaultLocked => {
            try routes.respondError(d.gpa, req, .locked, "session vault is locked");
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
    const cc: []const u8 = if (protocol.isPrivateSessionId(sid) or d.engine.store.isSessionEncrypted(sid))
        "no-store"
    else
        "public, max-age=31536000, immutable";
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = ct },
        .{ .name = "cache-control", .value = cc },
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
    if (artifactCacheControl(d, sid)) |cc| {
        const hdrs = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = cc },
        };
        try req.respond(manifest, .{ .status = .ok, .extra_headers = &hdrs });
        return;
    }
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

    const next_n = store.artifacts.uploadNextRef(&d.engine.store, sid, body) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    const ref_id = try d.gpa.print("ref_r{d:0>2}", .{next_n});
    defer d.gpa.free(ref_id);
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

    const ct: []const u8 = if (std.mem.endsWith(u8, rel, ".json")) "application/json" else "image/png";
    if (artifactCacheControl(d, sid)) |cc| {
        const hdrs = [_]std.http.Header{
            .{ .name = "content-type", .value = ct },
            .{ .name = "cache-control", .value = cc },
        };
        try req.respond(bytes, .{ .status = .ok, .extra_headers = &hdrs });
        return;
    }
    const hdrs: []const std.http.Header = if (std.mem.endsWith(u8, rel, ".json")) &json_headers else &png_headers;
    try req.respond(bytes, .{ .status = .ok, .extra_headers = hdrs });
}

fn artifactCacheControl(d: *daemon_mod.Daemon, sid: []const u8) ?[]const u8 {
    if (protocol.isPrivateSessionId(sid) or d.engine.store.isSessionEncrypted(sid)) return "no-store";
    return null;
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

fn extractImageStopReason(body: []const u8) ?[]const u8 {
    const candidates = [_][]const u8{ "accepted", "no_progress", "round_limit", "step_limit", "cancelled" };
    for (candidates) |c| {
        var needle_buf: [64]u8 = undefined;
        const needle = std.mem.print(&needle_buf, "\"stop_reason\":\"{s}\"", .{c}) catch continue;
        if (std.mem.find(u8, body, needle) != null) return c;
    }
    return null;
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
            run.pushEvent(.{
                .type = .image_kept,
                .name = rel,
                .output = body,
                .reason = extractImageStopReason(body),
            });
        }
    } else if (std.mem.startsWith(u8, rel, "audits/") and std.mem.endsWith(u8, rel, ".json")) {
        run.pushEvent(.{ .type = .image_audit, .name = rel, .output = body });
    } else if (std.mem.eql(u8, rel, "final.png")) {
        run.pushEvent(.{ .type = .image_kept, .name = rel, .status = "final" });
    }
}

test {
    _ = @import("media_routes_test.zig");
}
