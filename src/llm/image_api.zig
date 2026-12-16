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

/// Issues `POST /v1/images/generations` or `POST /v1/images/edits` and returns the raw JSON body.
pub fn postImageJson(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    is_edit: bool,
    json_body: []const u8,
) llm.Error![]u8 {
    const path = if (is_edit) "/v1/images/edits" else "/v1/images/generations";
    return httpRequestJson(io, base_url, gpa, "POST", path, json_body, max_image_response_bytes);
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
