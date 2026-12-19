//! Audio & TTS HTTP/1.1 streaming helpers (`POST /v1/audio/speech`,
//! `POST /v1/audio/speech/stream`, `POST /v1/audio/transcriptions`,
//! `POST /v1/audio/decide`) shared between `tau` CLI and `apps/tau-assistant`.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http.zig");

const Allocator = std.mem.Allocator;
const wire = protocol.wire;
const ClientError = http.ClientError;
const HttpResponse = http.HttpResponse;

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
        const stream = try http.connectEndpoint(io, endpoint);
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
        if (!wire.writeAllRawFd(fd, req_head)) return error.IoFailed;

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
        const status = wire.parseHttpStatus(hdr_buf[0..hlen]) orelse return error.MalformedResponse;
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
        return wire.writeAllRawFd(fd, &hdr) and wire.writeAllRawFd(fd, text);
    }

    /// Signals end-of-text (`0x02`) so VoXtream3 finishes speaking cleanly to EOS.
    pub fn sendFinish(self: *const TtsStreamClient) bool {
        if (self.closed.load(.acquire)) return false;
        var hdr: [9]u8 = undefined;
        hdr[0] = 0x02;
        std.mem.writeInt(u32, hdr[1..5], 0, .little);
        std.mem.writeInt(u32, hdr[5..9], 0, .little);
        return wire.writeAllRawFd(self.stream.socket.handle, &hdr);
    }

    /// Reads the next server frame (`0x10 PCM`, `0x11 DONE`, `0x12 ERR`) into `scratch`.
    pub fn readFrame(self: *const TtsStreamClient, gpa: Allocator, scratch: *std.ArrayList(u8)) ?TtsStreamFrame {
        if (self.closed.load(.acquire)) return null;
        const fd = self.stream.socket.handle;
        var hdr: [9]u8 = undefined;
        if (!wire.readExactRawFd(fd, &hdr)) return null;
        const tag = hdr[0];
        const len = std.mem.readInt(u32, hdr[1..5], .little);
        const spoken_src_end = std.mem.readInt(u32, hdr[5..9], .little);
        if (len > (4 << 20)) return null;
        scratch.clearRetainingCapacity();
        if (len > 0) {
            scratch.resize(gpa, len) catch return null;
            if (!wire.readExactRawFd(fd, scratch.items)) return null;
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
    const stream = try http.connectEndpoint(io, endpoint);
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
    const status = wire.parseHttpStatus(head_slice) orelse return error.MalformedResponse;
    const raw_body = raw[sep + 4 ..];
    const out_body = if (wire.isChunkedHeader(head_slice))
        wire.decodeChunkedBody(gpa, raw_body) catch return error.MalformedResponse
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
    const stream = try http.connectEndpoint(io, endpoint);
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

    const status_line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = wire.parseHttpStatus(status_line) orelse return error.MalformedResponse;

    var is_chunked = false;
    while (true) {
        const hline = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (wire.isChunkedHeaderLine(hline)) is_chunked = true;
    }
    if (status < 200 or status >= 300) return error.HttpError;

    var tmp: [4096]u8 = undefined;
    if (is_chunked) {
        while (!cancel_flag.load(.acquire)) {
            const size_line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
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
