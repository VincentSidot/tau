//! Shared Unix-socket HTTP/1.1 test client helpers used by `src/daemon/` unit
//! and QA tests.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Errors returned by Unix-socket HTTP test client calls.
pub const Error = error{
    OutOfMemory,
    IoFailed,
};

/// Sends `raw_req` over Unix socket `addr` and returns the full raw HTTP response.
pub fn sendRaw(
    gpa: Allocator,
    io: std.Io,
    addr: std.Io.net.UnixAddress,
    raw_req: []const u8,
) Error![]u8 {
    const stream = addr.connect(io) catch return error.IoFailed;
    defer stream.close(io);
    var wbuf: [2048]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.writeAll(raw_req) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;
    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    return sr.interface.allocRemaining(gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
}

/// Sends an HTTP/1.1 request with optional `content_type` and `body` over `addr`.
pub fn request(
    gpa: Allocator,
    io: std.Io,
    addr: std.Io.net.UnixAddress,
    method: []const u8,
    path: []const u8,
    content_type: ?[]const u8,
    body_opt: ?[]const u8,
) Error![]u8 {
    const raw_req = if (body_opt) |body|
        if (content_type) |ct|
            try gpa.print(
                "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ method, path, ct, body.len, body },
            )
        else
            try gpa.print(
                "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ method, path, body.len, body },
            )
    else
        try gpa.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .{ method, path },
        );
    defer gpa.free(raw_req);
    return sendRaw(gpa, io, addr, raw_req);
}

/// Convenience helper for `GET <path>` over `addr`.
pub fn get(gpa: Allocator, io: std.Io, addr: std.Io.net.UnixAddress, path: []const u8) Error![]u8 {
    return request(gpa, io, addr, "GET", path, null, null);
}

/// Convenience helper for `POST <path>` with `Content-Type: application/json`.
pub fn postJson(
    gpa: Allocator,
    io: std.Io,
    addr: std.Io.net.UnixAddress,
    path: []const u8,
    body: []const u8,
) Error![]u8 {
    return request(gpa, io, addr, "POST", path, "application/json", body);
}

/// Returns the HTTP response body slice following `\r\n\r\n`, or `null` if malformed.
pub fn bodyOf(raw_resp: []const u8) ?[]const u8 {
    const sep = std.mem.find(u8, raw_resp, "\r\n\r\n") orelse return null;
    return raw_resp[sep + 4 ..];
}
