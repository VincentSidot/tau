//! Control, telemetry, VRAM budget, and audio proxy helpers for `HttpClient`
//! targeting upstream `neutrino-serve`.

const std = @import("std");
const protocol = @import("protocol");
const wire = protocol.wire;
const llm = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Callback invoked for each raw audio chunk streamed by `proxyAudioSpeechStream`.
/// Returning `false` aborts the upstream connection immediately (barge-in).
pub const AudioChunkCallback = struct {
    ctx: *anyopaque,
    onChunkFn: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};

/// Reads an HTTP/1.1 response body, mapping `wire.HttpBodyError` to `llm.Error`.
pub fn readHttpBodyAlloc(gpa: Allocator, reader: *std.Io.Reader, max_bytes: usize) llm.Error![]u8 {
    return wire.readHttpBodyAlloc(gpa, reader, max_bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.IoFailed => error.IoFailed,
        error.HttpError => error.HttpError,
    };
}

/// Calls `DELETE /v1/cache/namespace/<namespace>` on `neutrino-serve`.
pub fn evictNamespace(io: std.Io, base_url: []const u8, gpa: Allocator, namespace: []const u8) bool {
    const path = gpa.print("/v1/cache/namespace/{s}", .{namespace}) catch return false;
    defer gpa.free(path);
    return simpleControlRequest(io, base_url, "DELETE", path, null);
}

/// Probes whether `namespace` is still resident in Neutrino's cache (`GET /v1/cache/namespace/<ns>`, `#125`):
/// - `true` when upstream confirms it is still present (`200` without `"present":false`/`"exists":false`/`"tokens":0`),
/// - `false` when evicted, absent (`404`), or upstream unreachable/restarted,
/// - `null` when upstream does not implement `GET` on that route (`405`/`501`).
pub fn checkCacheNamespace(io: std.Io, base_url: []const u8, gpa: Allocator, namespace: []const u8) ?bool {
    const hp = protocol.parseHostPort(base_url) catch return false;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    @import("live_metrics.zig").setSocketTimeout(stream.socket.handle, 350);

    const enc_ns = protocol.urlEncode(gpa, namespace) catch return null;
    defer gpa.free(enc_ns);
    const req_head = gpa.print(
        "GET /v1/cache/namespace/{s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
        .{ enc_ns, hp.host, hp.port },
    ) catch return null;
    defer gpa.free(req_head);

    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.writeAll(req_head) catch return false;
    sw.interface.flush() catch return false;

    var rbuf: [1024]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var line_buf: [512]u8 = undefined;
    const status_line = wire.readLineBuf(&sr.interface, &line_buf) catch return false;
    const status = wire.parseHttpStatus(status_line) orelse return false;
    if (status == 405 or status == 501) return null;
    if (status == 404) return false;
    if (status < 200 or status >= 300) return false;

    while (true) {
        const hl = wire.readLineBuf(&sr.interface, &line_buf) catch break;
        if (hl.len == 0) break;
    }
    const body = readHttpBodyAlloc(gpa, &sr.interface, 16 * 1024) catch return true;
    defer gpa.free(body);
    if (std.mem.find(u8, body, "\"present\":false") != null or
        std.mem.find(u8, body, "\"exists\":false") != null or
        std.mem.find(u8, body, "\"cached\":false") != null or
        std.mem.find(u8, body, "\"tokens\":0") != null or
        std.mem.find(u8, body, "\"entries\":0") != null)
    {
        return false;
    }
    return true;
}

/// Pushes a derived 32-byte L3 KV encryption key (`POST /v1/cache/key`, `neutrino #160`).
/// Key material is formatted strictly on the stack and wiped with `std.crypto.secureZero` before return.
pub fn pushKvKey(io: std.Io, base_url: []const u8, key_b64: []const u8, key_id: []const u8) bool {
    var body_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &body_buf);
    const body = std.mem.print(
        &body_buf,
        "{{\"key_b64\":\"{s}\",\"key_id\":\"{s}\"}}",
        .{ key_b64, key_id },
    ) catch return false;
    return simpleControlRequest(io, base_url, "POST", "/v1/cache/key", body);
}

/// Locks and zeroizes L3 KV key(s) on Neutrino (`DELETE /v1/cache/key`, `neutrino #160`).
pub fn deleteKvKey(io: std.Io, base_url: []const u8, gpa: Allocator, key_id_opt: ?[]const u8) bool {
    if (key_id_opt) |kid| {
        const enc = protocol.urlEncode(gpa, kid) catch return false;
        defer gpa.free(enc);
        const path = gpa.print("/v1/cache/key?key_id={s}", .{enc}) catch return false;
        defer gpa.free(path);
        return simpleControlRequest(io, base_url, "DELETE", path, null);
    }
    return simpleControlRequest(io, base_url, "DELETE", "/v1/cache/key", null);
}

/// Calls `POST /v1/vram/budget` on `neutrino-serve` for GPU tool VRAM handoff.
pub fn setVramFreeMib(io: std.Io, base_url: []const u8, free_mib: ?u64, auto_vram: bool) bool {
    var buf: [128]u8 = undefined;
    const body = if (free_mib) |m|
        std.mem.print(&buf, "{{\"free_mib\":{d},\"auto_vram\":{}}}", .{ m, auto_vram }) catch return false
    else
        std.mem.print(&buf, "{{\"auto_vram\":{}}}", .{auto_vram}) catch return false;
    return simpleControlRequest(io, base_url, "POST", "/v1/vram/budget", body);
}

/// Raw HTTP status + body returned by `proxyJsonEndpoint` (`#45`).
pub const RawProxyResponse = struct {
    status: u16,
    body: []u8,

    /// Releases owned body memory.
    pub fn deinit(self: *RawProxyResponse, gpa: Allocator) void {
        gpa.free(self.body);
    }
};

/// Thin HTTP/1.1 JSON proxy preserving upstream status codes and error bodies (`#45`).
pub fn proxyJsonEndpoint(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    method: []const u8,
    path: []const u8,
    post_body: ?[]const u8,
    max_bytes: usize,
) llm.Error!RawProxyResponse {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    const body = post_body orelse "";
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = if (post_body != null)
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port, body.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port },
        ) catch return error.IoFailed;
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (body.len > 0) sw.interface.writeAll(body) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var line_buf: [512]u8 = undefined;
    const status_line = wire.readLineBuf(&sr.interface, &line_buf) catch return error.IoFailed;
    const status = wire.parseHttpStatus(status_line) orelse return error.HttpError;

    var is_chunked = false;
    var content_len: ?usize = null;
    while (true) {
        const hline = wire.readLineBuf(&sr.interface, &line_buf) catch return error.IoFailed;
        if (hline.len == 0) break;
        if (wire.isChunkedHeaderLine(hline)) is_chunked = true;
        if (std.ascii.startsWithIgnoreCase(hline, "content-length:")) {
            const val = std.mem.trim(u8, hline["content-length:".len..], " \t");
            if (std.fmt.parseInt(usize, val, 10) catch null) |cl| content_len = cl;
        }
    }
    if (content_len) |cl| {
        if (cl > max_bytes) return error.HttpError;
    }

    if (is_chunked) {
        const body_owned = wire.readChunkedStreamAlloc(gpa, &sr.interface, max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.HttpError,
        };
        return .{ .status = status, .body = body_owned };
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (content_len) |cl| {
        try out.resize(gpa, cl);
        var got: usize = 0;
        while (got < cl) {
            const n = sr.interface.readSliceShort(out.items[got..]) catch return error.IoFailed;
            if (n == 0) break;
            got += n;
        }
        out.shrinkRetainingCapacity(got);
    } else {
        var tmp: [4096]u8 = undefined;
        while (true) {
            const n = sr.interface.readSliceShort(&tmp) catch return error.IoFailed;
            if (n == 0) break;
            if (out.items.len + n > max_bytes) return error.HttpError;
            try out.appendSlice(gpa, tmp[0..n]);
        }
    }
    return .{ .status = status, .body = try out.toOwnedSlice(gpa) };
}

/// Proxies `GET /v1/vram/budget` or `POST /v1/vram/budget` to `neutrino-serve`
/// and returns the raw JSON body (caller frees).
pub fn proxyVramBudget(io: std.Io, base_url: []const u8, gpa: Allocator, post_body: ?[]const u8) llm.Error![]u8 {
    var resp = try proxyJsonEndpoint(
        io,
        base_url,
        gpa,
        if (post_body != null) "POST" else "GET",
        "/v1/vram/budget",
        post_body,
        256 * 1024,
    );
    if (resp.status < 200 or resp.status >= 300) {
        resp.deinit(gpa);
        return error.HttpError;
    }
    return resp.body;
}

/// Fetches `GET /health` from upstream `neutrino-serve` and returns the raw JSON body (caller frees).
pub fn proxyHealth(io: std.Io, base_url: []const u8, gpa: Allocator) llm.Error![]u8 {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [256]u8 = undefined;
    const hdr = std.mem.print(
        &hbuf,
        "GET /health HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
        .{ hp.host, hp.port },
    ) catch return error.IoFailed;
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    return readHttpBodyAlloc(gpa, &sr.interface, 64 * 1024);
}

/// Proxies an audio `POST` endpoint (transcriptions or decide) with optional query string.
pub fn proxyAudioPost(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    path: []const u8,
    query: []const u8,
    body: []const u8,
    content_type: []const u8,
) llm.Error![]u8 {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    const ct = if (content_type.len > 0) content_type else "audio/wav";
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = if (query.len > 0)
        std.mem.print(
            &hbuf,
            "POST {s}?{s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ path, query, hp.host, hp.port, ct, body.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hbuf,
            "POST {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ path, hp.host, hp.port, ct, body.len },
        ) catch return error.IoFailed;
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (body.len > 0) sw.interface.writeAll(body) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    return readHttpBodyAlloc(gpa, &sr.interface, 1 << 20);
}

/// Proxies `POST /v1/audio/speech` to `neutrino-serve`, streaming raw audio chunks live to `cb`.
pub fn proxyAudioSpeechStream(
    io: std.Io,
    base_url: []const u8,
    json_body: []const u8,
    cb: AudioChunkCallback,
) llm.Error!void {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = std.mem.print(
        &hbuf,
        "POST /v1/audio/speech HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ hp.host, hp.port, json_body.len },
    ) catch return error.IoFailed;
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (json_body.len > 0) sw.interface.writeAll(json_body) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);

    var line_buf: [512]u8 = undefined;
    const status_line = wire.readLineBuf(&sr.interface, &line_buf) catch return error.IoFailed;
    const st = wire.parseHttpStatus(status_line) orelse return error.HttpError;
    var is_chunked = false;
    while (true) {
        const hline = wire.readLineBuf(&sr.interface, &line_buf) catch return error.IoFailed;
        if (hline.len == 0) break;
        if (wire.isChunkedHeaderLine(hline)) is_chunked = true;
    }
    if (st < 200 or st >= 300) return error.HttpError;

    var chunk_buf: [4096]u8 = undefined;
    if (is_chunked) {
        while (true) {
            const sz_line = wire.readLineBuf(&sr.interface, &line_buf) catch break;
            const chunk_len = switch (wire.parseChunkSizeLine(sz_line)) {
                .empty => continue,
                .invalid => return error.HttpError,
                .size => |n| n,
            };
            if (chunk_len == 0) break;

            var remaining = chunk_len;
            while (remaining > 0) {
                const want = @min(remaining, chunk_buf.len);
                var got: usize = 0;
                while (got < want) {
                    const slice = chunk_buf[got..want];
                    const n = sr.interface.readSliceShort(slice) catch return error.IoFailed;
                    if (n == 0) return error.IoFailed;
                    got += n;
                }
                remaining -= got;
                if (!cb.onChunkFn(cb.ctx, chunk_buf[0..got])) return error.Cancelled;
            }
            _ = wire.readLineBuf(&sr.interface, &line_buf) catch break;
        }
    } else {
        while (true) {
            const n = sr.interface.readSliceShort(&chunk_buf) catch return error.IoFailed;
            if (n == 0) break;
            if (!cb.onChunkFn(cb.ctx, chunk_buf[0..n])) return error.Cancelled;
        }
    }
}

/// Best-effort pre-warm proxy for `POST /v1/audio/warm` (`#79`).
pub fn proxyAudioWarm(io: std.Io, base_url: []const u8, json_body: []const u8) bool {
    return simpleControlRequest(io, base_url, "POST", "/v1/audio/warm", if (json_body.len > 0) json_body else "{}");
}

/// Sends a small JSON/control HTTP request and returns `true` on HTTP 2xx.
pub fn simpleControlRequest(io: std.Io, base_url: []const u8, method: []const u8, path: []const u8, body_opt: ?[]const u8) bool {
    const hp = protocol.parseHostPort(base_url) catch return false;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);

    const body = body_opt orelse "";
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const hdr = if (body_opt != null)
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port, body.len },
        ) catch return false
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port },
        ) catch return false;
    sw.interface.writeAll(hdr) catch return false;
    if (body.len > 0) sw.interface.writeAll(body) catch return false;
    sw.interface.flush() catch return false;

    var rbuf: [1024]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var line_buf: [128]u8 = undefined;
    const status_line = wire.readLineBuf(&sr.interface, &line_buf) catch return false;
    const st = wire.parseHttpStatus(status_line) orelse return false;
    return st >= 200 and st < 300;
}
