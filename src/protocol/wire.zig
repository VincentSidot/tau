//! Shared low-level HTTP/1.1 wire, chunked transfer, raw FD, and stdio helpers.
//! Pure transport primitives with zero domain or business logic.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Errors returned by `readHttpBodyAlloc`.
pub const HttpBodyError = error{
    OutOfMemory,
    IoFailed,
    HttpError,
};

/// Result of parsing a single HTTP/1.1 chunked transfer-encoding size line.
pub const ChunkSize = union(enum) {
    empty,
    size: usize,
    invalid,
};

/// Reads one `\n`-terminated line (stripping `\r`) from `reader` into an owned slice.
pub fn readLineAlloc(
    gpa: Allocator,
    reader: *std.Io.Reader,
) (Allocator.Error || error{ EndOfStream, ReadFailed })![]u8 {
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

/// Reads one `\n`-terminated line (stripping `\r`) from `reader` into `buf` with zero heap allocations.
pub fn readLineBuf(reader: *std.Io.Reader, buf: []u8) error{ IoFailed, EndOfStream }![]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return if (n == 0) error.EndOfStream else buf[0..n],
            else => return error.IoFailed,
        };
        if (b == '\n') break;
        if (b != '\r') {
            buf[n] = b;
            n += 1;
        }
    }
    return buf[0..n];
}

/// Parses the 3-digit HTTP status code from either a single status line (`"HTTP/1.1 200 OK"`)
/// or a full `\r\n`-delimited HTTP response header block.
pub fn parseHttpStatus(head_or_line: []const u8) ?u16 {
    const line_end = std.mem.find(u8, head_or_line, "\r\n") orelse head_or_line.len;
    const status_line = head_or_line[0..line_end];
    const sp1 = std.mem.findScalar(u8, status_line, ' ') orelse return null;
    const rest = status_line[sp1 + 1 ..];
    const sp2 = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..sp2], 10) catch null;
}

/// Returns `true` if a single HTTP header line declares `Transfer-Encoding: ... chunked`.
pub fn isChunkedHeaderLine(line: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(line, "transfer-encoding:") and
        std.ascii.findIgnoreCase(line, "chunked") != null;
}

/// Returns `true` if a `\r\n`-delimited HTTP header block declares chunked transfer encoding.
pub fn isChunkedHeader(head: []const u8) bool {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (isChunkedHeaderLine(line)) return true;
    }
    return false;
}

/// Parses one HTTP/1.1 chunk size line (ignoring optional `;extension` parameters and whitespace).
pub fn parseChunkSizeLine(size_line: []const u8) ChunkSize {
    const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
    const hex = std.mem.trim(u8, size_line[0..semi], " \t\r");
    if (hex.len == 0) return .empty;
    const n = std.fmt.parseInt(usize, hex, 16) catch return .invalid;
    return .{ .size = n };
}

/// Decodes a buffered HTTP/1.1 `Transfer-Encoding: chunked` body into an owned slice.
pub fn decodeChunkedBody(gpa: Allocator, raw: []const u8) error{ OutOfMemory, Malformed }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < raw.len) {
        const crlf = std.mem.findPos(u8, raw, pos, "\r\n") orelse return error.Malformed;
        const chunk_len = switch (parseChunkSizeLine(raw[pos..crlf])) {
            .size => |n| n,
            .empty, .invalid => return error.Malformed,
        };
        pos = crlf + 2;
        if (chunk_len == 0) break;
        if (pos + chunk_len > raw.len) return error.Malformed;
        try out.appendSlice(gpa, raw[pos .. pos + chunk_len]);
        pos += chunk_len;
        if (pos + 2 <= raw.len and raw[pos] == '\r' and raw[pos + 1] == '\n') pos += 2;
    }
    return out.toOwnedSlice(gpa);
}

/// Reads an HTTP/1.1 `Transfer-Encoding: chunked` stream from `reader` into an owned slice.
pub fn readChunkedStreamAlloc(gpa: Allocator, reader: *std.Io.Reader, max_bytes: usize) HttpBodyError![]u8 {
    var line_buf: [1024]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        const sz_line = readLineBuf(reader, &line_buf) catch return error.IoFailed;
        const chunk_len = switch (parseChunkSizeLine(sz_line)) {
            .empty => continue,
            .invalid => return error.HttpError,
            .size => |n| n,
        };
        if (chunk_len == 0) break;
        if (out.items.len + chunk_len > max_bytes) return error.IoFailed;
        const start = out.items.len;
        try out.resize(gpa, start + chunk_len);
        reader.readSliceAll(out.items[start .. start + chunk_len]) catch return error.IoFailed;
        _ = readLineBuf(reader, &line_buf) catch break;
    }
    return out.toOwnedSlice(gpa);
}

/// Parsed HTTP/1.1 status code and allocated body (caller owns `body`).
pub const HttpResponse = struct {
    status: u16,
    body: []u8,
};

/// Reads an HTTP/1.1 response from `reader` (status line, headers, and Content-Length /
/// chunked / connection-close body bounded by `max_bytes`) without discarding non-2xx
/// error payloads. Caller owns `body`.
pub fn readHttpResponseAlloc(gpa: Allocator, reader: *std.Io.Reader, max_bytes: usize) HttpBodyError!HttpResponse {
    var line_buf: [1024]u8 = undefined;
    const status_line = readLineBuf(reader, &line_buf) catch return error.IoFailed;
    const st = parseHttpStatus(status_line) orelse return error.HttpError;
    var content_length: ?usize = null;
    var is_chunked = false;
    while (true) {
        const hline = readLineBuf(reader, &line_buf) catch return error.IoFailed;
        if (hline.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(hline, "content-length:")) {
            const val = std.mem.trim(u8, hline["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, val, 10) catch null;
        } else if (isChunkedHeaderLine(hline)) {
            is_chunked = true;
        }
    }

    const body: []u8 = if (content_length) |len| blk: {
        if (len > max_bytes) return error.IoFailed;
        const out = try gpa.alloc(u8, len);
        errdefer gpa.free(out);
        if (len > 0) reader.readSliceAll(out) catch return error.IoFailed;
        break :blk out;
    } else if (is_chunked)
        try readChunkedStreamAlloc(gpa, reader, max_bytes)
    else
        reader.allocRemaining(gpa, .limited(max_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
    return .{ .status = st, .body = body };
}

/// Reads an HTTP/1.1 response from `reader` (status line, headers, and Content-Length /
/// chunked / connection-close body bounded by `max_bytes`). Returns `error.HttpError`
/// on non-2xx status codes.
pub fn readHttpBodyAlloc(gpa: Allocator, reader: *std.Io.Reader, max_bytes: usize) HttpBodyError![]u8 {
    const resp = try readHttpResponseAlloc(gpa, reader, max_bytes);
    if (resp.status < 200 or resp.status >= 300) {
        gpa.free(resp.body);
        return error.HttpError;
    }
    return resp.body;
}

/// Writes every byte of `src` to a raw POSIX file descriptor, retrying on `EINTR`.
/// Returns `true` if all bytes were written, or `false` on error/EOF.
pub fn writeAllRawFd(fd: std.posix.fd_t, src: []const u8) bool {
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

/// Reads exactly `dst.len` bytes from a raw POSIX file descriptor, retrying on `EINTR`.
/// Returns `true` if all bytes were read, or `false` on error/EOF.
pub fn readExactRawFd(fd: std.posix.fd_t, dst: []u8) bool {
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

/// Writes `bytes` to `stdout` and flushes immediately (best-effort).
pub fn writeStdout(io: std.Io, bytes: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

/// Writes `bytes` to `stderr` and flushes immediately (best-effort).
pub fn writeStderr(io: std.Io, bytes: []const u8) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

// ---- Unit tests ------------------------------------------------------------

test "parseHttpStatus handles status lines, full headers, and malformed input" {
    try std.testing.expectEqual(@as(?u16, 200), parseHttpStatus("HTTP/1.1 200 OK"));
    try std.testing.expectEqual(@as(?u16, 200), parseHttpStatus("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"));
    try std.testing.expectEqual(@as(?u16, 404), parseHttpStatus("HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expectEqual(@as(?u16, 101), parseHttpStatus("HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(parseHttpStatus("GARBAGE") == null);
    try std.testing.expect(parseHttpStatus("HTTP/1.1 abc OK") == null);
}

test "decodeChunkedBody and readHttpBodyAlloc decode chunked and content-length responses" {
    const gpa = std.testing.allocator;

    const decoded = try decodeChunkedBody(gpa, "5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\n\r\n");
    defer gpa.free(decoded);
    try std.testing.expectEqualStrings("hello world", decoded);
    try std.testing.expectError(error.Malformed, decodeChunkedBody(gpa, "zz\r\n"));

    var r1 = std.Io.Reader.fixed("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ntest");
    const b1 = try readHttpBodyAlloc(gpa, &r1, 1024);
    defer gpa.free(b1);
    try std.testing.expectEqualStrings("test", b1);

    var r2 = std.Io.Reader.fixed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n");
    const b2 = try readHttpBodyAlloc(gpa, &r2, 1024);
    defer gpa.free(b2);
    try std.testing.expectEqualStrings("ok", b2);

    var r3 = std.Io.Reader.fixed("HTTP/1.1 500 Err\r\nContent-Length: 0\r\n\r\n");
    try std.testing.expectError(error.HttpError, readHttpBodyAlloc(gpa, &r3, 1024));
}

test "readLineAlloc and readLineBuf strip CR and handle EOF" {
    const gpa = std.testing.allocator;
    var r = std.Io.Reader.fixed("first\r\nsecond\nlast");
    const l1 = try readLineAlloc(gpa, &r);
    defer gpa.free(l1);
    try std.testing.expectEqualStrings("first", l1);

    var buf: [32]u8 = undefined;
    const l2 = try readLineBuf(&r, &buf);
    try std.testing.expectEqualStrings("second", l2);
    const l3 = try readLineBuf(&r, &buf);
    try std.testing.expectEqualStrings("last", l3);
    try std.testing.expectError(error.EndOfStream, readLineBuf(&r, &buf));
}
