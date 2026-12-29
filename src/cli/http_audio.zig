//! Audio & TTS HTTP/1.1 streaming helpers (`POST /v1/audio/speech`,
//! `POST /v1/audio/transcriptions`) used by `tau chat` dictation and `bench-talk`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http.zig");

const Allocator = std.mem.Allocator;
const wire = protocol.wire;
const ClientError = http.ClientError;
const HttpResponse = http.HttpResponse;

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
