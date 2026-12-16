//! Minimal HTTP/1.1 + SSE client used by the stateless `tau` CLI to talk to
//! `tau daemon` over either a Unix domain socket or TCP.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Owned HTTP response payload for non-streaming requests.
pub const HttpResponse = struct {
    status: u16,
    body: []u8,

    /// Releases the response body buffer.
    pub fn deinit(self: *HttpResponse, gpa: Allocator) void {
        gpa.free(self.body);
    }
};

/// One frame received from upgraded full-duplex `POST /v1/audio/speech/stream` (`#80`).
pub const TtsStreamFrame = struct {
    tag: u8, // 0x10 = PCM, 0x11 = DONE, 0x12 = ERR
    spoken_src_end: u32,
    payload: []u8,
};

/// Full-duplex binary client for upgraded `POST /v1/audio/speech/stream` (`#80`).
pub const TtsStreamClient = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    closed: std.atomic.Value(bool) = .init(false),

    /// Connects to `tau daemon` and upgrades to the binary word-in / PCM-out TTS stream.
    pub fn open(
        io: std.Io,
        endpoint: protocol.Endpoint,
        voice: []const u8,
        lang: []const u8,
        speed: f32,
        style: ?[]const u8,
    ) ClientError!TtsStreamClient {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.IoFailed;
        const stream = try connectEndpoint(io, endpoint);
        errdefer stream.close(io);
        const fd = stream.socket.handle;

        var req_buf: [512]u8 = undefined;
        const req_head = if (style) |st|
            std.mem.print(
                &req_buf,
                "POST /v1/audio/speech/stream?voice={s}&lang={s}&speed={d:.2}&style={s} HTTP/1.1\r\nHost: localhost\r\nUpgrade: neutrino-tts-stream\r\nConnection: Upgrade\r\n\r\n",
                .{ voice, lang, speed, st },
            ) catch return error.IoFailed
        else
            std.mem.print(
                &req_buf,
                "POST /v1/audio/speech/stream?voice={s}&lang={s}&speed={d:.2} HTTP/1.1\r\nHost: localhost\r\nUpgrade: neutrino-tts-stream\r\nConnection: Upgrade\r\n\r\n",
                .{ voice, lang, speed },
            ) catch return error.IoFailed;
        if (!writeAllRawFd(fd, req_head)) return error.IoFailed;

        // Read response head byte-by-byte until `\r\n\r\n` so zero binary frame bytes are consumed.
        var hdr_buf: [1024]u8 = undefined;
        var hlen: usize = 0;
        while (hlen < hdr_buf.len) {
            var b: [1]u8 = undefined;
            const rc = std.posix.system.read(fd, &b, 1);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) return error.IoFailed;
            hdr_buf[hlen] = b[0];
            hlen += 1;
            if (hlen >= 4 and std.mem.eql(u8, hdr_buf[hlen - 4 .. hlen], "\r\n\r\n")) break;
        }
        const status = parseStatus(hdr_buf[0..hlen]) orelse return error.MalformedResponse;
        if (status != 101) return error.HttpError;

        return .{ .io = io, .stream = stream };
    }

    /// Sends one incremental word delta (`0x01`) with its exclusive source UTF-8 end offset.
    pub fn sendText(self: *const TtsStreamClient, text: []const u8, src_end: u32) bool {
        if (self.closed.load(.acquire) or text.len == 0) return false;
        var hdr: [9]u8 = undefined;
        hdr[0] = 0x01;
        std.mem.writeInt(u32, hdr[1..5], @intCast(text.len), .little);
        std.mem.writeInt(u32, hdr[5..9], src_end, .little);
        const fd = self.stream.socket.handle;
        return writeAllRawFd(fd, &hdr) and writeAllRawFd(fd, text);
    }

    /// Signals end-of-text (`0x02`) so VoXtream3 finishes speaking cleanly to EOS.
    pub fn sendFinish(self: *const TtsStreamClient) bool {
        if (self.closed.load(.acquire)) return false;
        var hdr: [9]u8 = undefined;
        hdr[0] = 0x02;
        std.mem.writeInt(u32, hdr[1..5], 0, .little);
        std.mem.writeInt(u32, hdr[5..9], 0, .little);
        return writeAllRawFd(self.stream.socket.handle, &hdr);
    }

    /// Reads the next server frame (`0x10 PCM`, `0x11 DONE`, `0x12 ERR`) into `scratch`.
    pub fn readFrame(self: *const TtsStreamClient, gpa: Allocator, scratch: *std.ArrayList(u8)) ?TtsStreamFrame {
        if (self.closed.load(.acquire)) return null;
        const fd = self.stream.socket.handle;
        var hdr: [9]u8 = undefined;
        if (!readExactRawFd(fd, &hdr)) return null;
        const tag = hdr[0];
        const len = std.mem.readInt(u32, hdr[1..5], .little);
        const spoken_src_end = std.mem.readInt(u32, hdr[5..9], .little);
        if (len > (4 << 20)) return null;
        scratch.clearRetainingCapacity();
        if (len > 0) {
            scratch.resize(gpa, len) catch return null;
            if (!readExactRawFd(fd, scratch.items)) return null;
        }
        return .{
            .tag = tag,
            .spoken_src_end = spoken_src_end,
            .payload = scratch.items,
        };
    }

    /// Immediately shuts down the socket (`< 5 ms` barge-in abort on GPU).
    pub fn abort(self: *TtsStreamClient) void {
        if (!self.closed.swap(true, .acq_rel)) {
            if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
                _ = std.posix.system.shutdown(self.stream.socket.handle, std.posix.SHUT.RDWR);
            }
        }
    }

    /// Closes the underlying socket cleanly.
    pub fn close(self: *TtsStreamClient) void {
        self.abort();
        self.stream.close(self.io);
    }
};

fn readExactRawFd(fd: std.posix.fd_t, dst: []u8) bool {
    var off: usize = 0;
    while (off < dst.len) {
        const rc = std.posix.system.read(fd, dst[off..].ptr, dst.len - off);
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return false;
        off += @intCast(rc);
    }
    return true;
}

fn writeAllRawFd(fd: std.posix.fd_t, src: []const u8) bool {
    var off: usize = 0;
    while (off < src.len) {
        const rc = std.posix.system.write(fd, src[off..].ptr, src.len - off);
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return false;
        off += @intCast(rc);
    }
    return true;
}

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
fn connectEndpoint(io: std.Io, endpoint: protocol.Endpoint) ClientError!std.Io.net.Stream {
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
    var hbuf: [512]u8 = undefined;
    const head = if (body_opt != null)
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, content_type, body.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hbuf,
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .{ method, path },
        ) catch return error.IoFailed;

    sw.interface.writeAll(head) catch return error.IoFailed;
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
    const status = parseStatus(head_slice) orelse return error.MalformedResponse;
    const raw_body = raw[sep + 4 ..];
    const out_body = if (isChunkedHeader(head_slice))
        decodeChunkedBody(gpa, raw_body) catch return error.MalformedResponse
    else
        gpa.dupe(u8, raw_body) catch return error.OutOfMemory;
    return .{ .status = status, .body = out_body };
}

fn isChunkedHeader(head: []const u8) bool {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding:") and
            std.ascii.findIgnoreCase(line, "chunked") != null)
        {
            return true;
        }
    }
    return false;
}

fn decodeChunkedBody(gpa: Allocator, raw: []const u8) error{ OutOfMemory, Malformed }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < raw.len) {
        const crlf = std.mem.findPos(u8, raw, pos, "\r\n") orelse return error.Malformed;
        const size_line = raw[pos..crlf];
        const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
        const hex = std.mem.trim(u8, size_line[0..semi], " \t");
        const len = std.fmt.parseInt(usize, hex, 16) catch return error.Malformed;
        pos = crlf + 2;
        if (len == 0) break;
        if (pos + len > raw.len) return error.Malformed;
        try out.appendSlice(gpa, raw[pos .. pos + len]);
        pos += len;
        if (pos + 2 <= raw.len and raw[pos] == '\r' and raw[pos + 1] == '\n') pos += 2;
    }
    return out.toOwnedSlice(gpa);
}

/// Callback invoked for each raw PCM byte chunk streamed by `streamAudioPcm`.
/// Returning `false` aborts the HTTP stream immediately (barge-in).
pub const PcmCallback = struct {
    ctx: *anyopaque,
    onBytesFn: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};

/// Executes a `POST` with WAV audio bytes (e.g. `POST /v1/audio/transcriptions`),
/// wrapping in `multipart/form-data` with a `language` part whenever `language` is
/// provided (non-empty and not `"auto"`), and returns the JSON response payload.
pub fn postAudioWav(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    wav_bytes: []const u8,
    language: ?[]const u8,
) ClientError!HttpResponse {
    const stream = try connectEndpoint(io, endpoint);
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;

    const eff_lang: ?[]const u8 = if (language) |l| blk: {
        const trimmed = std.mem.trim(u8, l, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "auto")) break :blk null;
        break :blk trimmed;
    } else null;

    if (eff_lang) |lang| {
        const boundary = "----TauAudioBoundary7f9a";
        const part1_pre =
            "--" ++ boundary ++ "\r\n" ++
            "Content-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\n" ++
            "Content-Type: audio/wav\r\n\r\n";
        var tbuf: [256]u8 = undefined;
        const trailer = std.mem.print(
            &tbuf,
            "\r\n--" ++ boundary ++ "\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{s}\r\n--" ++ boundary ++ "--\r\n",
            .{lang},
        ) catch return error.IoFailed;
        const total_len = part1_pre.len + wav_bytes.len + trailer.len;
        const head = std.mem.print(
            &hbuf,
            "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary=" ++ boundary ++ "\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ path, total_len },
        ) catch return error.IoFailed;
        sw.interface.writeAll(head) catch return error.IoFailed;
        sw.interface.writeAll(part1_pre) catch return error.IoFailed;
        if (wav_bytes.len > 0) sw.interface.writeAll(wav_bytes) catch return error.IoFailed;
        sw.interface.writeAll(trailer) catch return error.IoFailed;
    } else {
        const head = std.mem.print(
            &hbuf,
            "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: audio/wav\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ path, wav_bytes.len },
        ) catch return error.IoFailed;
        sw.interface.writeAll(head) catch return error.IoFailed;
        if (wav_bytes.len > 0) sw.interface.writeAll(wav_bytes) catch return error.IoFailed;
    }
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const raw = sr.interface.allocRemaining(gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.MalformedResponse;
    const head_slice = raw[0..sep];
    const status = parseStatus(head_slice) orelse return error.MalformedResponse;
    const raw_body = raw[sep + 4 ..];
    const out_body = if (isChunkedHeader(head_slice))
        decodeChunkedBody(gpa, raw_body) catch return error.MalformedResponse
    else
        gpa.dupe(u8, raw_body) catch return error.OutOfMemory;
    return .{ .status = status, .body = out_body };
}

/// Parsed result from `POST /v1/audio/decide?preset=<eou|barge_in|mood>`.
pub const AudioDecideResult = struct {
    probability: f32 = 0.0,
    noul_logit: f32 = 0.0,
    elapsed_ms: f64 = 0.0,
};

/// Sends raw `audio/wav` bytes to `POST /v1/audio/decide?preset=<preset>` (`~10 ms` on GPU)
/// and parses the resulting probability & logit without heap retention.
pub fn postAudioDecide(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    preset: []const u8,
    wav_bytes: []const u8,
) ClientError!AudioDecideResult {
    var pbuf: [64]u8 = undefined;
    const path = std.mem.print(&pbuf, "/v1/audio/decide?preset={s}", .{preset}) catch return error.IoFailed;
    var resp = try postAudioWav(gpa, io, endpoint, path, wav_bytes, null);
    defer resp.deinit(gpa);
    if (resp.status != 200) return error.MalformedResponse;

    const JsonShape = struct {
        probability: f32 = 0.0,
        noul_logit: f32 = 0.0,
        elapsed_ms: f64 = 0.0,
    };
    var parsed = std.json.parseFromSlice(JsonShape, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return error.MalformedResponse;
    defer parsed.deinit();
    return .{
        .probability = parsed.value.probability,
        .noul_logit = parsed.value.noul_logit,
        .elapsed_ms = parsed.value.elapsed_ms,
    };
}

/// Streams raw `s16le` PCM audio from `POST /v1/audio/speech`, delivering chunks
/// incrementally to `cb` and closing the socket immediately if `cancel_flag` trips
/// or `cb` returns `false`.
pub fn streamAudioPcm(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    json_body: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
    cb: PcmCallback,
) ClientError!void {
    if (cancel_flag.load(.acquire)) return;
    const stream = try connectEndpoint(io, endpoint);
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hbuf: [512]u8 = undefined;
    const head = std.mem.print(
        &hbuf,
        "POST {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ path, json_body.len },
    ) catch return error.IoFailed;
    sw.interface.writeAll(head) catch return error.IoFailed;
    if (json_body.len > 0) sw.interface.writeAll(json_body) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);

    const status_line = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = parseStatus(status_line) orelse return error.MalformedResponse;

    var is_chunked = false;
    while (true) {
        const hline = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(hline, "transfer-encoding:") and
            std.ascii.findIgnoreCase(hline, "chunked") != null)
        {
            is_chunked = true;
        }
    }
    if (status < 200 or status >= 300) return error.HttpError;

    var tmp: [4096]u8 = undefined;
    if (is_chunked) {
        while (!cancel_flag.load(.acquire)) {
            const size_line = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                error.EndOfStream => break,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            };
            defer gpa.free(size_line);
            const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
            const hex = std.mem.trim(u8, size_line[0..semi], " \t\r");
            if (hex.len == 0) continue;
            const chunk_len = std.fmt.parseInt(usize, hex, 16) catch return error.MalformedResponse;
            if (chunk_len == 0) break;

            var rem = chunk_len;
            while (rem > 0) {
                if (cancel_flag.load(.acquire)) return;
                const want = @min(rem, tmp.len);
                const n = sr.interface.readSliceShort(tmp[0..want]) catch return error.IoFailed;
                if (n == 0) return error.IoFailed;
                rem -= n;
                if (!cb.onBytesFn(cb.ctx, tmp[0..n])) return;
            }
            var crlf: [2]u8 = undefined;
            sr.interface.readSliceAll(&crlf) catch return error.IoFailed;
        }
    } else {
        while (!cancel_flag.load(.acquire)) {
            const n = sr.interface.readSliceShort(&tmp) catch return error.IoFailed;
            if (n == 0) break;
            if (!cb.onBytesFn(cb.ctx, tmp[0..n])) return;
        }
    }
}

/// Callback invoked for each raw JSON event line streamed over SSE.
pub const LineCallback = struct {
    ctx: *anyopaque,
    onJsonLineFn: *const fn (ctx: *anyopaque, json_payload: []const u8) void,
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

    const status_line = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = parseStatus(status_line) orelse return error.MalformedResponse;

    var is_chunked = false;
    while (true) {
        const hline = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(hline, "transfer-encoding:") and
            std.ascii.findIgnoreCase(hline, "chunked") != null)
        {
            is_chunked = true;
        }
    }
    if (status < 200 or status >= 300) return error.HttpError;

    if (is_chunked) {
        try readChunkedLines(gpa, &sr.interface, cancel_flag, cb);
    } else {
        while (true) {
            if (cancel_flag) |cf| {
                if (cf.load(.acquire)) break;
            }
            const line = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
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
        const size_line = readLineAlloc(gpa, reader) catch |err| switch (err) {
            error.EndOfStream => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(size_line);
        const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
        const hex = std.mem.trim(u8, size_line[0..semi], " \t\r");
        if (hex.len == 0) continue;
        const chunk_len = std.fmt.parseInt(usize, hex, 16) catch return error.MalformedResponse;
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

fn readLineAlloc(gpa: Allocator, reader: *std.Io.Reader) (Allocator.Error || error{ EndOfStream, ReadFailed })![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (out.items.len == 0) return error.EndOfStream;
                break;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (b == '\n') break;
        if (b != '\r') try out.append(gpa, b);
    }
    return out.toOwnedSlice(gpa);
}

fn parseStatus(head: []const u8) ?u16 {
    const line_end = std.mem.find(u8, head, "\r\n") orelse head.len;
    const status_line = head[0..line_end];
    const sp1 = std.mem.findScalar(u8, status_line, ' ') orelse return null;
    const rest = status_line[sp1 + 1 ..];
    const sp2 = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..sp2], 10) catch null;
}

test "parseStatus parses valid and malformed HTTP status lines" {
    try std.testing.expectEqual(@as(?u16, 200), parseStatus("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"));
    try std.testing.expectEqual(@as(?u16, 404), parseStatus("HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expectEqual(@as(?u16, 101), parseStatus("HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(parseStatus("GARBAGE") == null);
    try std.testing.expect(parseStatus("HTTP/1.1 abc OK") == null);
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
