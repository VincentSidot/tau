//! Minimal HTTP/1.1 + SSE client used by the stateless `tau` CLI to talk to
//! `tau daemon` over either a Unix domain socket or TCP.

const std = @import("std");
const protocol = @import("protocol");
const http_audio = @import("http_audio.zig");
const http_ws = @import("http_ws.zig");
const wire = protocol.wire;

const Allocator = std.mem.Allocator;

/// One frame received from upgraded full-duplex `POST /v1/audio/speech/stream` (`#80`).
pub const TtsStreamFrame = http_audio.TtsStreamFrame;
/// Full-duplex binary client for upgraded `POST /v1/audio/speech/stream` (`#80`).
pub const TtsStreamClient = http_audio.TtsStreamClient;
/// Callback invoked for each raw PCM byte chunk streamed by `streamAudioPcm`.
pub const PcmCallback = http_audio.PcmCallback;
/// Executes a `POST` with WAV audio bytes (e.g. `POST /v1/audio/transcriptions`).
pub const postAudioWav = http_audio.postAudioWav;
/// Parsed result from `POST /v1/audio/decide?preset=<eou|barge_in|mood>`.
pub const AudioDecideResult = http_audio.AudioDecideResult;
/// Sends raw `audio/wav` bytes to `POST /v1/audio/decide?preset=<preset>`.
pub const postAudioDecide = http_audio.postAudioDecide;
/// Streams raw `s16le` PCM audio from `POST /v1/audio/speech`.
pub const streamAudioPcm = http_audio.streamAudioPcm;

/// Client side of a door that stays open both ways.
pub const WebSocket = http_ws.WebSocket;

/// Owned HTTP response payload for non-streaming requests.
pub const HttpResponse = struct {
    status: u16,
    body: []u8,

    /// Releases the response body buffer.
    pub fn deinit(self: *HttpResponse, gpa: Allocator) void {
        gpa.free(self.body);
    }
};

/// Errors returned while communicating with `tau daemon`.
pub const ClientError = error{
    OutOfMemory,
    InvalidAddress,
    SocketPathTooLong,
    DaemonNotRunning,
    HttpError,
    IoFailed,
    MalformedResponse,
};

/// Connects a `std.Io.net.Stream` to `endpoint` (Unix socket or TCP).
pub fn connectEndpoint(io: std.Io, endpoint: protocol.Endpoint) ClientError!std.Io.net.Stream {
    return switch (endpoint) {
        .unix => |p| blk: {
            const ua = std.Io.net.UnixAddress.init(p) catch return error.SocketPathTooLong;
            break :blk ua.connect(io) catch |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => return error.DaemonNotRunning,
                else => return error.IoFailed,
            };
        },
        .tcp => |hp| blk: {
            const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidAddress;
            break :blk addr.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
                error.ConnectionRefused => return error.DaemonNotRunning,
                else => return error.IoFailed,
            };
        },
    };
}

/// Executes a non-streaming HTTP/1.1 JSON request (up to 8 MiB response) and returns status + body.
pub fn requestJson(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    method: []const u8,
    path: []const u8,
    body_opt: ?[]const u8,
) ClientError!HttpResponse {
    return requestRaw(gpa, io, endpoint, method, path, "application/json", body_opt, 8 << 20);
}

/// Executes a non-streaming HTTP/1.1 JSON request with an explicit `max_resp_bytes` ceiling
/// (e.g. `64 << 20` for multi-seed `/v1/images/*` base64 PNG payloads).
pub fn requestJsonLimited(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    method: []const u8,
    path: []const u8,
    body_opt: ?[]const u8,
    max_resp_bytes: usize,
) ClientError!HttpResponse {
    return requestRaw(gpa, io, endpoint, method, path, "application/json", body_opt, max_resp_bytes);
}

/// The answer to a `GET`, read as `T` in the arena `a`: nothing of it is freed alone.
pub fn getLeaky(
    T: type,
    a: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
) (ClientError || error{ Refused, UnexpectedAnswer })!T {
    const resp = try requestJson(a, io, endpoint, "GET", path, null);
    if (resp.status != 200) return error.Refused;
    return std.json.parseFromSliceLeaky(T, a, resp.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnexpectedAnswer,
    };
}

/// Executes a non-streaming HTTP/1.1 request with an arbitrary `content_type` and body limit
/// (used for binary artifact uploads/downloads and large media JSON responses).
pub fn requestRaw(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    method: []const u8,
    path: []const u8,
    content_type: []const u8,
    body_opt: ?[]const u8,
    max_resp_bytes: usize,
) ClientError!HttpResponse {
    const stream = try connectEndpoint(io, endpoint);
    defer stream.close(io);

    const body = body_opt orelse "";
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    // Written piece by piece: a path holds a folder, which can be long.
    (if (body_opt != null)
        sw.interface.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, content_type, body.len },
        )
    else
        sw.interface.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .{ method, path },
        )) catch return error.IoFailed;
    if (body.len > 0) sw.interface.writeAll(body) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const raw = sr.interface.allocRemaining(gpa, .limited(max_resp_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.MalformedResponse;
    const head_slice = raw[0..sep];
    const status = wire.parseHttpStatus(head_slice) orelse return error.MalformedResponse;
    const raw_body = raw[sep + 4 ..];
    const out_body = if (wire.isChunkedHeader(head_slice))
        wire.decodeChunkedBody(gpa, raw_body) catch return error.MalformedResponse
    else
        gpa.dupe(u8, raw_body) catch return error.OutOfMemory;
    return .{ .status = status, .body = out_body };
}

/// Callback invoked for each raw JSON event line streamed over SSE.
pub const LineCallback = struct {
    ctx: *anyopaque,
    onJsonLineFn: *const fn (ctx: *anyopaque, json_payload: []const u8) void,
    /// Number of the event that follows (`id:`), to ask for the rest after a lost link.
    onSeqFn: ?*const fn (ctx: *anyopaque, seq: u64) void = null,
    /// What a refusal says, before `error.HttpError`.
    onRefusedFn: ?*const fn (ctx: *anyopaque, status: u16, body: []const u8) void = null,
};

/// Executes a streaming SSE `POST` request and delivers each `data:` payload live.
pub fn postSse(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    body: []const u8,
    cb: LineCallback,
) ClientError!void {
    return streamSse(gpa, io, endpoint, "POST", path, body, null, cb);
}

/// Executes a cancelable streaming SSE `POST` request.
pub fn postSseCancelable(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    body: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
    cb: LineCallback,
) ClientError!void {
    return streamSse(gpa, io, endpoint, "POST", path, body, cancel_flag, cb);
}

/// Executes a streaming SSE `GET` request (e.g. `GET /sessions/:id/events`).
pub fn getSse(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    cb: LineCallback,
) ClientError!void {
    return streamSse(gpa, io, endpoint, "GET", path, null, null, cb);
}

/// Executes a cancelable streaming SSE `GET` request.
pub fn getSseCancelable(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
    cb: LineCallback,
) ClientError!void {
    return streamSse(gpa, io, endpoint, "GET", path, null, cancel_flag, cb);
}

fn streamSse(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    method: []const u8,
    path: []const u8,
    body_opt: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    cb: LineCallback,
) ClientError!void {
    if (cancel_flag) |cf| {
        if (cf.load(.acquire)) return;
    }
    const stream = try connectEndpoint(io, endpoint);
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const head = if (body_opt) |body|
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
            .{ method, path, body.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
            .{ method, path },
        ) catch return error.IoFailed;
    sw.interface.writeAll(head) catch return error.IoFailed;
    if (body_opt) |body| {
        if (body.len > 0) sw.interface.writeAll(body) catch return error.IoFailed;
    }
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);

    const status_line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = wire.parseHttpStatus(status_line) orelse return error.MalformedResponse;

    var is_chunked = false;
    var length: usize = 0;
    while (true) {
        const hline = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (wire.isChunkedHeaderLine(hline)) is_chunked = true;
        if (std.ascii.startsWithIgnoreCase(hline, "content-length:")) length = std.fmt.parseInt(usize, std.mem.trim(u8, hline["content-length:".len..], " \t\r"), 10) catch 0;
    }
    if (status < 200 or status >= 300) {
        var said: [4096]u8 = undefined;
        const n = sr.interface.readSliceShort(said[0..@min(length, said.len)]) catch 0;
        if (cb.onRefusedFn) |f| f(cb.ctx, @intCast(status), said[0..n]);
        return error.HttpError;
    }

    if (is_chunked) {
        try readChunkedLines(gpa, &sr.interface, cancel_flag, cb);
    } else {
        while (true) {
            if (cancel_flag) |cf| {
                if (cf.load(.acquire)) break;
            }
            const line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                error.EndOfStream => break,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            };
            defer gpa.free(line);
            dispatchSseLine(line, cb);
        }
    }
}

fn dispatchSseLine(raw_line: []const u8, cb: LineCallback) void {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (std.mem.cutPrefix(u8, line, "id:")) |id| {
        const seq = std.fmt.parseInt(u64, std.mem.trim(u8, id, " \t"), 10) catch return;
        if (cb.onSeqFn) |f| f(cb.ctx, seq);
        return;
    }
    if (!std.mem.startsWith(u8, line, "data:")) return;
    const payload = std.mem.trim(u8, line["data:".len..], " \t");
    if (payload.len == 0 or std.mem.eql(u8, payload, "[DONE]")) return;
    cb.onJsonLineFn(cb.ctx, payload);
}

fn readChunkedLines(
    gpa: Allocator,
    reader: *std.Io.Reader,
    cancel_flag: ?*const std.atomic.Value(bool),
    cb: LineCallback,
) ClientError!void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    while (true) {
        if (cancel_flag) |cf| {
            if (cf.load(.acquire)) break;
        }
        const size_line = wire.readLineAlloc(gpa, reader) catch |err| switch (err) {
            error.EndOfStream => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(size_line);
        const chunk_len = switch (wire.parseChunkSizeLine(size_line)) {
            .empty => continue,
            .invalid => return error.MalformedResponse,
            .size => |n| n,
        };
        if (chunk_len == 0) break;

        var rem = chunk_len;
        var tmp: [4096]u8 = undefined;
        while (rem > 0) {
            const want = @min(rem, tmp.len);
            reader.readSliceAll(tmp[0..want]) catch return error.IoFailed;
            rem -= want;
            var start: usize = 0;
            for (tmp[0..want], 0..) |b, idx| {
                if (b == '\n') {
                    line_buf.appendSlice(gpa, tmp[start..idx]) catch return error.OutOfMemory;
                    dispatchSseLine(line_buf.items, cb);
                    line_buf.clearRetainingCapacity();
                    start = idx + 1;
                }
            }
            if (start < want) {
                line_buf.appendSlice(gpa, tmp[start..want]) catch return error.OutOfMemory;
            }
        }
        var crlf: [2]u8 = undefined;
        reader.readSliceAll(&crlf) catch return error.IoFailed;
    }
    if (line_buf.items.len > 0) dispatchSseLine(line_buf.items, cb);
}

test "parseHttpStatus parses valid and malformed HTTP status lines" {
    try std.testing.expectEqual(@as(?u16, 200), wire.parseHttpStatus("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"));
    try std.testing.expectEqual(@as(?u16, 404), wire.parseHttpStatus("HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expectEqual(@as(?u16, 101), wire.parseHttpStatus("HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(wire.parseHttpStatus("GARBAGE") == null);
    try std.testing.expect(wire.parseHttpStatus("HTTP/1.1 abc OK") == null);
}

test "http client handles requestJson, chunked SSE streaming, audio decide & DaemonNotRunning" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Nonexistent Unix socket returns DaemonNotRunning cleanly.
    try std.testing.expectError(
        error.DaemonNotRunning,
        requestJson(gpa, io, .{ .unix = "/tmp/tau-nonexistent-http-test.sock" }, "GET", "/health", null),
    );

    // 2. Spin up an ephemeral loopback TCP server serving 3 requests:
    //    (a) GET /health (Content-Length JSON)
    //    (b) POST /sessions/s1/turns (Transfer-Encoding: chunked SSE)
    //    (c) POST /v1/audio/decide?preset=eou (JSON)
    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    const ep: protocol.Endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = port } };

    const MockSrv = struct {
        srv: *std.Io.net.Server,
        io: std.Io,

        fn run(ctx: *@This()) void {
            const responses = [_][]const u8{
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"status\":\"ok\"}",
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
                    "1d\r\ndata: {\"type\":\"delta\",\"x\":1}\n\r\n" ++
                    "1f\r\ndata: {\"type\":\"turn_done\"}\n\n\r\n" ++
                    "0\r\n\r\n",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 55\r\nConnection: close\r\n\r\n{\"preset\":\"eou\",\"probability\":0.88,\"elapsed_ms\":8.5}",
            };
            for (responses) |resp| {
                const conn = ctx.srv.accept(ctx.io) catch return;
                defer conn.close(ctx.io);
                var rbuf: [1024]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                _ = sr.interface.peekGreedy(1) catch {};
                var wbuf: [1024]u8 = undefined;
                var sw = conn.writer(ctx.io, &wbuf);
                sw.interface.writeAll(resp) catch return;
                sw.interface.flush() catch return;
            }
        }
    };

    var ms: MockSrv = .{ .srv = &srv, .io = io };
    const th = try std.Thread.spawn(.{}, MockSrv.run, .{&ms});
    defer th.join();

    // (a) requestJson
    var r1 = try requestJson(gpa, io, ep, "GET", "/health", null);
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), r1.status);
    try std.testing.expectEqualStrings("{\"status\":\"ok\"}", r1.body);

    // (b) postSseCancelable over chunked SSE
    const Collector = struct {
        count: usize = 0,
        saw_done: bool = false,

        fn onLine(ctx: *anyopaque, payload: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (std.mem.find(u8, payload, "turn_done") != null) self.saw_done = true;
        }
    };
    var col: Collector = .{};
    var cancel = std.atomic.Value(bool).init(false);
    try postSseCancelable(gpa, io, ep, "/sessions/s1/turns", "{}", &cancel, .{
        .ctx = &col,
        .onJsonLineFn = Collector.onLine,
    });
    try std.testing.expectEqual(@as(usize, 2), col.count);
    try std.testing.expect(col.saw_done);

    // (c) postAudioDecide
    const dec = try postAudioDecide(gpa, io, ep, "eou", "RIFF");
    try std.testing.expectApproxEqAbs(@as(f32, 0.88), dec.probability, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 8.5), dec.elapsed_ms, 0.01);
}

test {
    _ = http_ws;
}
