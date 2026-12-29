//! Upstream `neutrino-serve` generic HTTP proxy helpers (`GET /v1/capabilities`,
//! `POST /v1/images/{generations,edits}`, and `POST /v1/vision/score`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Maximum response body accepted from `/v1/images/*` (64 MiB for multi-seed base64 PNGs).
pub const max_image_response_bytes: usize = 64 << 20;

/// Issues `GET /v1/capabilities` against `base_url` and returns the raw JSON body.
pub fn proxyCapabilities(io: std.Io, base_url: []const u8, gpa: Allocator) llm.Error![]u8 {
    return httpRequestJson(io, base_url, gpa, "GET", "/v1/capabilities", null, 256 * 1024);
}

/// Raw HTTP response returned by `proxyGetRaw` (preserves upstream status & `content-type`).
pub const ProxyRawResponse = struct {
    status: u16,
    content_type: []u8,
    body: []u8,

    /// Releases owned `content_type` and `body`.
    pub fn deinit(self: *ProxyRawResponse, gpa: Allocator) void {
        gpa.free(self.content_type);
        gpa.free(self.body);
    }
};

/// Proxies a `GET` request (e.g. `/v1/images/loras` or thumbnail images) to `neutrino-serve`,
/// preserving upstream HTTP status code and `Content-Type` header (`#60`).
pub fn proxyGetRaw(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    path: []const u8,
    max_resp_bytes: usize,
) llm.Error!ProxyRawResponse {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    var wbuf: [2048]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const hdr = gpa.print(
        "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
        .{ path, hp.host, hp.port },
    ) catch return error.OutOfMemory;
    defer gpa.free(hdr);
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const status_line = protocol.wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = protocol.wire.parseHttpStatus(status_line) orelse return error.HttpError;

    var is_chunked = false;
    var content_length: ?usize = null;
    var ct_owned: ?[]u8 = null;
    errdefer if (ct_owned) |c| gpa.free(c);

    while (true) {
        const hline = protocol.wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (protocol.wire.isChunkedHeaderLine(hline)) {
            is_chunked = true;
        } else if (std.ascii.startsWithIgnoreCase(hline, "content-length:")) {
            const val = std.mem.trim(u8, hline["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, val, 10) catch null;
        } else if (std.ascii.startsWithIgnoreCase(hline, "content-type:")) {
            const val = std.mem.trim(u8, hline["content-type:".len..], " \t");
            if (ct_owned) |old| gpa.free(old);
            ct_owned = try gpa.dupe(u8, val);
        }
    }

    const body: []u8 = if (content_length) |len| blk: {
        if (len > max_resp_bytes) return error.IoFailed;
        const out = try gpa.alloc(u8, len);
        errdefer gpa.free(out);
        if (len > 0) sr.interface.readSliceAll(out) catch return error.IoFailed;
        break :blk out;
    } else if (is_chunked)
        protocol.wire.readChunkedStreamAlloc(gpa, &sr.interface, max_resp_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        }
    else
        sr.interface.allocRemaining(gpa, .limited(max_resp_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
    errdefer gpa.free(body);

    const ct = ct_owned orelse try gpa.dupe(u8, "application/json");
    ct_owned = null;
    return .{ .status = status, .content_type = ct, .body = body };
}

/// Issues `POST /v1/images/generations` or `POST /v1/images/edits` and returns the raw JSON body
/// (preserving upstream JSON error payloads on 4xx/5xx so callers can surface the exact reason).
pub fn postImageJson(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    is_edit: bool,
    json_body: []const u8,
) llm.Error![]u8 {
    const path = if (is_edit) "/v1/images/edits" else "/v1/images/generations";
    return httpRequestJsonAllowErrorBody(io, base_url, gpa, "POST", path, json_body, max_image_response_bytes);
}

/// Callback invoked for each upstream SSE `data:` payload during `streamImagePost` (`#55`).
/// Returning `false` cancels upstream via `POST /v1/cancel` with `X-Request-Id`.
pub const ImageStreamSink = struct {
    ctx: *anyopaque,
    onHeadersFn: *const fn (ctx: *anyopaque, status: u16, is_sse: bool) bool,
    onDataLineFn: *const fn (ctx: *anyopaque, data: []const u8) bool,
    onJsonBodyFn: *const fn (ctx: *anyopaque, body: []const u8) void,
    isCancelledFn: ?*const fn (ctx: *anyopaque) bool = null,
    onSocketOpenFn: ?*const fn (ctx: *anyopaque, fd: std.posix.fd_t) void = null,
    onSocketCloseFn: ?*const fn (ctx: *anyopaque) void = null,
};

/// Streams `POST /v1/images/{generations,edits}` with `"stream": true` and `X-Request-Id` (`#55`).
/// If upstream returns `text/event-stream`, streams each `data:` line live without buffering
/// the whole response; if an older Neutrino returns `application/json`, falls back cleanly.
/// On cancellation, sends `POST /v1/cancel` with `X-Request-Id` to abort GPU denoising.
pub fn streamImagePost(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    is_edit: bool,
    json_body: []const u8,
    request_id: []const u8,
    sink: ImageStreamSink,
) llm.Error!void {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer {
        if (sink.onSocketCloseFn) |f| f(sink.ctx);
        stream.close(io);
    }
    if (sink.onSocketOpenFn) |f| f(sink.ctx, stream.socket.handle);

    const path = if (is_edit) "/v1/images/edits" else "/v1/images/generations";
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const hdr = gpa.print(
        "POST {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nAccept: text/event-stream, application/json\r\nX-Request-Id: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ path, hp.host, hp.port, request_id, json_body.len },
    ) catch return error.OutOfMemory;
    defer gpa.free(hdr);
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (json_body.len > 0) sw.interface.writeAll(json_body) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const status_line = protocol.wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = protocol.wire.parseHttpStatus(status_line) orelse return error.HttpError;

    var is_sse = false;
    var is_chunked = false;
    var content_length: ?usize = null;
    while (true) {
        const hline = protocol.wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (protocol.wire.isChunkedHeaderLine(hline)) {
            is_chunked = true;
        } else if (std.ascii.startsWithIgnoreCase(hline, "content-length:")) {
            const val = std.mem.trim(u8, hline["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, val, 10) catch null;
        } else if (std.ascii.startsWithIgnoreCase(hline, "content-type:") and
            std.ascii.findIgnoreCase(hline, "text/event-stream") != null)
        {
            is_sse = true;
        }
    }

    if (!sink.onHeadersFn(sink.ctx, status, is_sse)) {
        cancelImageRequest(io, base_url, request_id);
        return;
    }

    if (!is_sse) {
        const body: []u8 = if (content_length) |len| blk: {
            if (len > max_image_response_bytes) return error.IoFailed;
            const out = try gpa.alloc(u8, len);
            errdefer gpa.free(out);
            if (len > 0) sr.interface.readSliceAll(out) catch return error.IoFailed;
            break :blk out;
        } else if (is_chunked)
            protocol.wire.readChunkedStreamAlloc(gpa, &sr.interface, max_image_response_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            }
        else
            sr.interface.allocRemaining(gpa, .limited(max_image_response_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            };
        defer gpa.free(body);
        sink.onJsonBodyFn(sink.ctx, body);
        return;
    }

    // Stream SSE lines live (supporting both raw SSE and HTTP/1.1 chunked SSE).
    if (is_chunked) {
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(gpa);
        while (true) {
            if (sink.isCancelledFn) |cf| {
                if (cf(sink.ctx)) {
                    cancelImageRequest(io, base_url, request_id);
                    return;
                }
            }
            const sz_line = protocol.wire.readLineAlloc(gpa, &sr.interface) catch break;
            defer gpa.free(sz_line);
            const clen = switch (protocol.wire.parseChunkSizeLine(sz_line)) {
                .size => |n| n,
                .empty => continue,
                .invalid => break,
            };
            if (clen == 0) break;
            if (clen > max_image_response_bytes) return error.IoFailed;
            const chunk = try gpa.alloc(u8, clen);
            defer gpa.free(chunk);
            sr.interface.readSliceAll(chunk) catch break;
            _ = protocol.wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            var start: usize = 0;
            for (chunk, 0..) |b, idx| {
                if (b == '\n') {
                    try line_buf.appendSlice(gpa, chunk[start..idx]);
                    const raw_l = std.mem.trimEnd(u8, line_buf.items, "\r");
                    if (std.mem.startsWith(u8, raw_l, "data:")) {
                        const data = std.mem.trim(u8, raw_l["data:".len..], " \t");
                        if (data.len > 0 and !std.mem.eql(u8, data, "[DONE]")) {
                            if (!sink.onDataLineFn(sink.ctx, data)) {
                                cancelImageRequest(io, base_url, request_id);
                                return;
                            }
                        }
                    }
                    line_buf.clearRetainingCapacity();
                    start = idx + 1;
                }
            }
            if (start < chunk.len) try line_buf.appendSlice(gpa, chunk[start..]);
        }
        return;
    }

    while (true) {
        if (sink.isCancelledFn) |cf| {
            if (cf(sink.ctx)) {
                cancelImageRequest(io, base_url, request_id);
                return;
            }
        }
        const line = protocol.wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break,
        };
        defer gpa.free(line);
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) continue;
        if (!sink.onDataLineFn(sink.ctx, data)) {
            cancelImageRequest(io, base_url, request_id);
            return;
        }
    }
}

/// Sends a best-effort `POST /v1/cancel` with `X-Request-Id` to abort upstream image denoising (`#55`).
pub fn cancelImageRequest(io: std.Io, base_url: []const u8, request_id: []const u8) void {
    const hp = protocol.parseHostPort(base_url) catch return;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return;
    defer stream.close(io);
    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [384]u8 = undefined;
    const req = std.mem.print(
        &hbuf,
        "POST /v1/cancel HTTP/1.1\r\nHost: {s}:{d}\r\nX-Request-Id: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{ hp.host, hp.port, request_id },
    ) catch return;
    sw.interface.writeAll(req) catch return;
    sw.interface.flush() catch return;
}

/// Issues `POST /v1/vision/score` (1-pass `VQAScore` on resident Qwen4-35B-A3B).
pub fn postVisionScoreJson(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    json_body: []const u8,
) llm.Error![]u8 {
    return httpRequestJson(io, base_url, gpa, "POST", "/v1/vision/score", json_body, 1 << 20);
}

/// Issues `POST /v1/vram/workflows` to install predictive VRAM transition rules/presets (`neutrino#88/#126`).
pub fn postVramWorkflowsJson(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    json_body: []const u8,
) llm.Error![]u8 {
    return httpRequestJson(io, base_url, gpa, "POST", "/v1/vram/workflows", json_body, 256 * 1024);
}

/// Issues `POST /v1/judge` for 1-pass calibrated shell elevation verdict (`neutrino#141`).
pub fn postJudgeJson(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    json_body: []const u8,
) llm.Error![]u8 {
    return httpRequestJson(io, base_url, gpa, "POST", "/v1/judge", json_body, 64 * 1024);
}

/// Forks a persistent CoW KV session (`POST /v1/sessions/:id/fork`) and returns the child session id.
pub fn forkSession(io: std.Io, base_url: []const u8, gpa: Allocator, session_id: u64) llm.Error!u64 {
    var pbuf: [64]u8 = undefined;
    const path = std.mem.print(&pbuf, "/v1/sessions/{d}/fork", .{session_id}) catch return error.IoFailed;
    const body = try httpRequestJson(io, base_url, gpa, "POST", path, "{}", 64 * 1024);
    defer gpa.free(body);
    const IdResp = struct { id: u64 };
    const parsed = std.json.parseFromSlice(IdResp, gpa, body, .{ .ignore_unknown_fields = true }) catch return error.HttpError;
    defer parsed.deinit();
    return parsed.value.id;
}

/// Merges multiple CoW KV sessions (`POST /v1/sessions/merge`) and returns the merged session id.
pub fn mergeSessions(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    session_ids: []const u64,
    separator: ?[]const u8,
) llm.Error!u64 {
    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(gpa);
    try req_buf.appendSlice(gpa, "{\"session_ids\":[");
    for (session_ids, 0..) |sid, i| {
        if (i > 0) try req_buf.append(gpa, ',');
        try req_buf.print(gpa, "{d}", .{sid});
    }
    try req_buf.append(gpa, ']');
    if (separator) |sep| {
        try req_buf.appendSlice(gpa, ",\"separator\":");
        try protocol.appendJsonString(gpa, &req_buf, sep);
    }
    try req_buf.append(gpa, '}');

    const body = try httpRequestJson(io, base_url, gpa, "POST", "/v1/sessions/merge", req_buf.items, 64 * 1024);
    defer gpa.free(body);
    const IdResp = struct { id: u64 };
    const parsed = std.json.parseFromSlice(IdResp, gpa, body, .{ .ignore_unknown_fields = true }) catch return error.HttpError;
    defer parsed.deinit();
    return parsed.value.id;
}

/// Parses a `GET /v1/capabilities` JSON payload into a typed `llm.Capabilities` struct.
pub fn parseCapabilities(gpa: Allocator, json_body: []const u8) llm.Capabilities {
    const LlmCaps = struct {
        max_ctx: ?u32 = null,
        max_slots: ?u32 = null,
        vision: ?bool = null,
        elastic_vram: ?bool = null,
        vram_ceiling_mib: ?u64 = null,
        cancel_by_request_id: ?bool = null,
        judge: ?bool = null,
        latent_steps: ?bool = null,
        json_schema: ?bool = null,
        kv_encryption: ?bool = null,
        no_disk_cache: ?bool = null,
    };
    const VisionCaps = struct {
        vqa_score: ?bool = null,
        vqa_score_batch: ?bool = null,
        file_urls: ?bool = null,
        media_refs: ?bool = null,
    };
    const RagCaps = struct {
        embeddings: ?bool = null,
        rerank: ?bool = null,
    };
    const GuardCaps = struct {
        prompt_injection: ?bool = null,
    };
    const ImgCaps = struct {
        enabled: ?bool = null,
    };
    const CapsDoc = struct {
        llm: ?LlmCaps = null,
        vision: ?VisionCaps = null,
        rag: ?RagCaps = null,
        guard: ?GuardCaps = null,
        image: ?ImgCaps = null,
        kv_encryption: ?bool = null,
        no_disk_cache: ?bool = null,
    };
    var out: llm.Capabilities = .{};
    const parsed = std.json.parseFromSlice(CapsDoc, gpa, json_body, .{ .ignore_unknown_fields = true }) catch return out;
    defer parsed.deinit();
    if (parsed.value.llm) |lc| {
        out.neutrino_native = true;
        out.sessions = true;
        out.max_ctx = lc.max_ctx orelse 0;
        out.max_slots = @max(@as(u32, 1), lc.max_slots orelse 1);
        out.vision = lc.vision orelse false;
        out.elastic_vram = lc.elastic_vram orelse false;
        out.vram_ceiling_mib = lc.vram_ceiling_mib orelse 0;
        out.cancel_by_request_id = lc.cancel_by_request_id orelse false;
        out.judge = lc.judge orelse false;
        out.latent_steps = lc.latent_steps orelse false;
        out.json_schema = lc.json_schema orelse false;
        if (lc.kv_encryption) |v| out.kv_encryption = v;
        if (lc.no_disk_cache) |v| out.no_disk_cache = v;
    }
    if (parsed.value.kv_encryption) |v| out.kv_encryption = v;
    if (parsed.value.no_disk_cache) |v| out.no_disk_cache = v;
    if (parsed.value.vision) |vc| {
        out.vqa_score = vc.vqa_score orelse false;
        out.vqa_score_batch = vc.vqa_score_batch orelse false;
        out.vision_file_urls = vc.file_urls orelse false;
        out.vision_media_refs = vc.media_refs orelse false;
    }
    if (parsed.value.rag) |rc| {
        out.rag_embeddings = rc.embeddings orelse false;
        out.rag_rerank = rc.rerank orelse false;
    }
    if (parsed.value.guard) |gc| {
        out.guard_prompt_injection = gc.prompt_injection orelse false;
    }
    if (parsed.value.image) |ic| {
        out.image_enabled = ic.enabled orelse false;
    }
    return out;
}

/// Ensures raw image bytes identified by `sha256_hex` are present in Neutrino's
/// host-RAM `/v1/media` store (`neutrino#159`): checks `HEAD /v1/media/<sha256>`
/// first (0 bytes uploaded on cache hit) and falls back to `POST /v1/media` raw
/// binary upload on miss. Returns `true` when `neutrino://media/<sha256>` is ready.
pub fn ensureMediaUploaded(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    sha256_hex: []const u8,
    raw_bytes: []const u8,
) bool {
    _ = gpa;
    if (sha256_hex.len != 64 or raw_bytes.len == 0) return false;
    var path_buf: [80]u8 = undefined;
    const head_path = std.mem.print(&path_buf, "/v1/media/{s}", .{sha256_hex}) catch return false;
    if (httpStatusOnly(io, base_url, "HEAD", head_path, null, null)) |st| {
        if (st == 200) return true;
    }
    if (httpStatusOnly(io, base_url, "POST", "/v1/media", "application/octet-stream", raw_bytes)) |st| {
        return st >= 200 and st < 300;
    }
    return false;
}

/// Best-effort `DELETE /v1/media/<sha256>` asking Neutrino to forget media owned solely
/// by a deleted private session (`#91`). Returns `true` on 2xx/404, `false` if unreachable.
pub fn deleteMedia(io: std.Io, base_url: []const u8, sha256_hex: []const u8) bool {
    if (sha256_hex.len != 64) return false;
    var path_buf: [80]u8 = undefined;
    const del_path = std.mem.print(&path_buf, "/v1/media/{s}", .{sha256_hex}) catch return false;
    if (httpStatusOnly(io, base_url, "DELETE", del_path, null, null)) |st| {
        return (st >= 200 and st < 300) or st == 404;
    }
    return false;
}

fn httpStatusOnly(
    io: std.Io,
    base_url: []const u8,
    method: []const u8,
    path: []const u8,
    content_type: ?[]const u8,
    body: ?[]const u8,
) ?u16 {
    const hp = protocol.parseHostPort(base_url) catch return null;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return null;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return null;
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = if (body) |b|
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port, content_type orelse "application/octet-stream", b.len },
        ) catch return null
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port },
        ) catch return null;

    sw.interface.writeAll(hdr) catch return null;
    if (body) |b| sw.interface.writeAll(b) catch return null;
    sw.interface.flush() catch return null;

    var rbuf: [1024]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const status_line = (sr.interface.takeDelimiter('\n') catch return null) orelse return null;
    const trimmed = std.mem.trimEnd(u8, status_line, "\r");
    const sp1 = std.mem.findScalar(u8, trimmed, ' ') orelse return null;
    const rest = trimmed[sp1 + 1 ..];
    if (rest.len < 3) return null;
    return std.fmt.parseInt(u16, rest[0..3], 10) catch null;
}

fn httpRequestJson(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    method: []const u8,
    path: []const u8,
    body: ?[]const u8,
    max_resp_bytes: usize,
) llm.Error![]u8 {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = if (body) |b|
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port, b.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port },
        ) catch return error.IoFailed;

    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (body) |b| sw.interface.writeAll(b) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    return llm.readHttpBodyAllocPublic(gpa, &sr.interface, max_resp_bytes);
}

fn httpRequestJsonAllowErrorBody(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    method: []const u8,
    path: []const u8,
    body: ?[]const u8,
    max_resp_bytes: usize,
) llm.Error![]u8 {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = if (body) |b|
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port, b.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port },
        ) catch return error.IoFailed;

    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (body) |b| sw.interface.writeAll(b) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const resp = protocol.wire.readHttpResponseAlloc(gpa, &sr.interface, max_resp_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IoFailed => return error.IoFailed,
        error.HttpError => return error.HttpError,
    };
    if (resp.status >= 200 and resp.status < 300) return resp.body;
    const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') return resp.body;
    gpa.free(resp.body);
    return error.HttpError;
}

test "parseCapabilities extracts neutrino #141/#143/#144 capability flags" {
    const gpa = std.testing.allocator;
    const sample =
        \\{
        \\  "llm": {
        \\    "model": "qwen4-35b-a3b",
        \\    "max_ctx": 262144,
        \\    "max_slots": 4,
        \\    "vision": true,
        \\    "elastic_vram": true,
        \\    "vram_ceiling_mib": 22000,
        \\    "cancel_by_request_id": true,
        \\    "judge": true,
        \\    "latent_steps": true,
        \\    "json_schema": true
        \\  },
        \\  "vision": { "vqa_score": true, "vqa_score_batch": true, "file_urls": true, "media_refs": true },
        \\  "rag": { "embeddings": true, "rerank": true },
        \\  "guard": { "prompt_injection": true },
        \\  "image": { "enabled": true }
        \\}
    ;
    const caps = parseCapabilities(gpa, sample);
    try std.testing.expect(caps.neutrino_native);
    try std.testing.expectEqual(@as(u32, 4), caps.max_slots);
    try std.testing.expectEqual(@as(u32, 262144), caps.max_ctx);
    try std.testing.expect(caps.cancel_by_request_id);
    try std.testing.expect(caps.judge);
    try std.testing.expect(caps.latent_steps);
    try std.testing.expect(caps.json_schema);
    try std.testing.expect(caps.vqa_score);
    try std.testing.expect(caps.vqa_score_batch);
    try std.testing.expect(caps.vision_file_urls);
    try std.testing.expect(caps.vision_media_refs);
    try std.testing.expect(caps.rag_embeddings);
    try std.testing.expect(caps.rag_rerank);
    try std.testing.expect(caps.guard_prompt_injection);
    try std.testing.expect(caps.image_enabled);
}
