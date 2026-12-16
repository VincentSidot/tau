//! Embedded `tau imagine` Studio Web UI (`GET /imagine`) and session Artifact
//! HTTP routes (`GET /sessions/:id/artifacts`, `GET /sessions/:id/artifacts/*`,
//! `POST /sessions/:id/artifacts/upload`) (`tau#15`).

const std = @import("std");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const tools = @import("tools");

const Allocator = std.mem.Allocator;

/// Embedded zero-dependency `tau imagine` Studio Web UI (`GET /imagine`).
pub const imagine_html: []const u8 = @embedFile("imagine.html");

const html_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
};
const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};
const png_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "image/png" },
};

/// Serves `GET /imagine` (and `GET /`) with the embedded `tau imagine` Web UI.
pub fn handleUi(
    req: *std.http.Server.Request,
) std.http.Server.Request.ExpectContinueError!void {
    try req.respond(imagine_html, .{ .status = .ok, .extra_headers = &html_headers });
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
    const root = try d.gpa.print("{s}/{s}.artifacts", .{ d.engine.store.dir_path, sid });
    defer d.gpa.free(root);

    const has_base = fileExists(d.io, d.gpa, root, "base.png");
    const has_final = fileExists(d.io, d.gpa, root, "final.png");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(d.gpa);
    try out.print(d.gpa, "{{\"base\":{},\"final\":{},\"refs\":[", .{ has_base, has_final });
    try appendDirPngList(d.gpa, d.io, &out, root, "refs", false);
    try out.appendSlice(d.gpa, "],\"iters\":[");
    try appendDirPngList(d.gpa, d.io, &out, root, "iters", true);
    try out.appendSlice(d.gpa, "],\"crops\":[");
    try appendDirPngList(d.gpa, d.io, &out, root, "crops", false);
    try out.appendSlice(d.gpa, "]}\n");
    try req.respond(out.items, .{ .status = .ok, .extra_headers = &json_headers });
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

    var art = tools.image.ArtifactStore.init(d.gpa, d.io, d.engine.store.dir_path, sid) catch {
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to initialize artifact store");
        return;
    };
    defer art.deinit(d.gpa);

    const is_base = std.mem.find(u8, query, "kind=base") != null;
    if (is_base) {
        const p = try d.gpa.print("{s}/base.png", .{art.root_dir});
        defer d.gpa.free(p);
        const f = std.Io.Dir.cwd().createFile(d.io, p, .{ .truncate = true }) catch {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to save base.png");
            return;
        };
        defer f.close(d.io);
        f.writeStreamingAll(d.io, body) catch {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to write base.png");
            return;
        };
        const resp = try d.gpa.print("{{\"id\":\"0\",\"file\":\"base.png\",\"url\":\"/sessions/{s}/artifacts/base.png\"}}\n", .{sid});
        defer d.gpa.free(resp);
        try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    const ref_id = art.saveRef(d.gpa, body) catch {
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to save ref image");
        return;
    };
    defer d.gpa.free(ref_id);
    const resp = try d.gpa.print("{{\"id\":\"{s}\",\"file\":\"{s}.png\",\"url\":\"/sessions/{s}/artifacts/refs/{s}.png\"}}\n", .{
        ref_id, ref_id, sid, ref_id,
    });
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
    const full = try d.gpa.print("{s}/{s}.artifacts/{s}", .{ d.engine.store.dir_path, sid, rel });
    defer d.gpa.free(full);

    const bytes = std.Io.Dir.cwd().readFileAlloc(d.io, full, d.gpa, .limited(32 << 20)) catch {
        try routes.respondError(d.gpa, req, .not_found, "artifact not found");
        return;
    };
    defer d.gpa.free(bytes);

    const hdrs: []const std.http.Header = if (std.mem.endsWith(u8, rel, ".json")) &json_headers else &png_headers;
    try req.respond(bytes, .{ .status = .ok, .extra_headers = hdrs });
}

fn isSafeToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return std.mem.find(u8, s, "..") == null;
}

/// Validates that `rel` is strictly one of `base.png`, `final.png`, or `{refs,iters,crops}/<safe_name>`.
pub fn isSafeRelArtifactPath(rel: []const u8) bool {
    if (std.mem.eql(u8, rel, "base.png") or std.mem.eql(u8, rel, "final.png")) return true;
    const slash = std.mem.findScalar(u8, rel, '/') orelse return false;
    const sub = rel[0..slash];
    const file = rel[slash + 1 ..];
    if (std.mem.findScalar(u8, file, '/') != null) return false;
    const sub_ok = std.mem.eql(u8, sub, "refs") or std.mem.eql(u8, sub, "iters") or std.mem.eql(u8, sub, "crops");
    return sub_ok and isSafeToken(file);
}

fn fileExists(io: std.Io, gpa: Allocator, root: []const u8, name: []const u8) bool {
    const p = gpa.print("{s}/{s}", .{ root, name }) catch return false;
    defer gpa.free(p);
    const f = std.Io.Dir.cwd().openFile(io, p, .{}) catch return false;
    f.close(io);
    return true;
}

fn appendDirPngList(
    gpa: Allocator,
    io: std.Io,
    out: *std.ArrayList(u8),
    root: []const u8,
    sub: []const u8,
    as_iter_objects: bool,
) Allocator.Error!void {
    const dir_path = try gpa.print("{s}/{s}", .{ root, sub });
    defer gpa.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".png")) {
            try names.append(gpa, try gpa.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    for (names.items, 0..) |name, idx| {
        if (idx > 0) try out.append(gpa, ',');
        if (as_iter_objects) {
            try out.print(gpa, "{{\"n\":{d},\"file\":\"{s}\"}}", .{ idx + 1, name });
        } else {
            try out.print(gpa, "\"{s}\"", .{name});
        }
    }
}

test "imagine_routes embeds HTML and rejects path traversal" {
    try std.testing.expect(std.mem.startsWith(u8, imagine_html, "<!doctype html>"));
    try std.testing.expect(std.mem.find(u8, imagine_html, "/capabilities") != null);
    try std.testing.expect(isSafeRelArtifactPath("base.png"));
    try std.testing.expect(isSafeRelArtifactPath("iters/iter_01.png"));
    try std.testing.expect(!isSafeRelArtifactPath("../secret.txt"));
    try std.testing.expect(!isSafeRelArtifactPath("iters/../../etc/passwd"));
    try std.testing.expect(!isSafeRelArtifactPath("unknown/foo.png"));
}
