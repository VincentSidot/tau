//! Generic media, vision, stateless 1-shot completion, and per-session artifact
//! HTTP routes for `tau daemon` (`tau#17`).
//!
//! Keeps all AI backend communication inside `tau daemon` so downstream `tau-xxx`
//! apps (`tau-assistant`, `tau-imagine`, etc.) talk exclusively to `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

const Allocator = std.mem.Allocator;

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};
const png_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "image/png" },
};

/// Handles `POST /complete`: stateless ephemeral 1-shot LLM/VLM completion
/// (`tool_mode = "none"`, `cache_policy = "ephemeral"`) without creating or
/// polluting any persistent session.
pub fn handleComplete(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "complete request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.CompleteRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();
    const cr = parsed.value;

    var nodes_buf: [2]protocol.SessionNode = undefined;
    var node_count: usize = 0;
    if (cr.system) |sys| {
        if (sys.len > 0) {
            nodes_buf[node_count] = .{ .id = "c-sys", .kind = .system, .content = sys };
            node_count += 1;
        }
    }
    nodes_buf[node_count] = .{
        .id = "c-usr",
        .kind = .user,
        .content = cr.prompt,
        .images = cr.images,
    };
    node_count += 1;

    var cancel = std.atomic.Value(bool).init(false);
    var comp = d.activeLlmClient().completeStream(d.gpa, .{
        .model = cr.model orelse d.config.default_model,
        .nodes = nodes_buf[0..node_count],
        .tool_mode = "none",
        .reasoning_effort = cr.reasoning_effort,
        .temperature = cr.temperature,
        .top_p = cr.top_p,
        .top_k = cr.top_k,
        .min_p = cr.min_p,
        .response_format_json = cr.response_format_json,
        .cache_policy = "ephemeral",
        .max_tokens = cr.max_tokens orelse 1024,
    }, null, &cancel) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /complete request failed");
        return;
    };
    defer comp.deinit(d.gpa);

    try routes.respondJson(d.gpa, req, .ok, protocol.CompleteResponse{
        .content = comp.content,
        .reasoning = if (comp.reasoning.len > 0) comp.reasoning else null,
        .prompt_tokens = comp.prompt_tokens,
        .completion_tokens = comp.completion_tokens,
    });
}

/// Proxies `GET /vram` or `POST /vram` to upstream `neutrino-serve` `/v1/vram/budget`.
pub fn handleVram(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (method == .GET) {
        const raw_json = d.http_llm.proxyVramBudget(d.gpa, null) catch |err| {
            try respondUpstreamError(d.gpa, req, err, "upstream neutrino /v1/vram/budget request failed");
            return;
        };
        defer d.gpa.free(raw_json);
        try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }
    if (method == .POST) {
        const body = (try routes.readBody(d.gpa, req)) orelse {
            try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
            return;
        };
        defer d.gpa.free(body);
        const raw_json = d.http_llm.proxyVramBudget(d.gpa, body) catch |err| {
            try respondUpstreamError(d.gpa, req, err, "upstream neutrino /v1/vram/budget request failed");
            return;
        };
        defer d.gpa.free(raw_json);
        try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }
    try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
}

/// Proxies `POST /v1/images/generations` or `POST /v1/images/edits` to upstream `neutrino-serve`.
pub fn handleImageProxy(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    is_edit: bool,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 64 << 20)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "image request body exceeds 64 MiB limit");
        return;
    };
    defer d.gpa.free(body);

    const raw_json = d.activeLlmClient().postImage(d.gpa, is_edit, body) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /v1/images request failed");
        return;
    };
    defer d.gpa.free(raw_json);
    try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
}

/// Proxies `GET /v1/images/loras` and `GET /v1/images/loras/*` (including thumbnails)
/// to upstream `neutrino-serve` so clients only ever talk to `tau daemon` (`#60`).
pub fn handleImageLorasProxy(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    path: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (std.mem.find(u8, path, "..") != null or std.mem.findAny(u8, path, "\r\n") != null) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid image loras path");
        return;
    }
    const target = if (query.len > 0)
        try d.gpa.print("{s}?{s}", .{ path, query })
    else
        try d.gpa.dupe(u8, path);
    defer d.gpa.free(target);

    var raw = @import("llm").image_api.proxyGetRaw(d.io, d.config.neutrino_url, d.gpa, target, 8 << 20) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /v1/images/loras request failed");
        return;
    };
    defer raw.deinit(d.gpa);

    const hdrs = [_]std.http.Header{.{ .name = "content-type", .value = raw.content_type }};
    const st: std.http.Status = @fromBackingInt(@intCast(raw.status));
    try req.respond(raw.body, .{ .status = st, .extra_headers = &hdrs });
}

/// Proxies `POST /v1/vision/score` (1-pass `VQAScore`) to upstream `neutrino-serve`.
pub fn handleVisionScore(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "vision score body too large");
        return;
    };
    defer d.gpa.free(body);

    const raw_json = d.activeLlmClient().postVisionScore(d.gpa, body) catch |err| {
        try respondUpstreamError(d.gpa, req, err, "upstream /v1/vision/score request failed");
        return;
    };
    defer d.gpa.free(raw_json);
    try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
}

/// Serves `GET /sessions/:id/media/<file>` for externalized sidecar session images (`#31`).
/// Works seamlessly for both disk-backed (`s-*`) and RAM-only `--private` (`p-*`) sessions.
pub fn handleSessionMedia(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    filename: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (!isSafeToken(sid) or !@import("store").media.isSafeMediaFilename(filename)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid media path");
        return;
    }
    const bytes = d.engine.store.readMedia(d.gpa, sid, filename) catch |err| switch (err) {
        error.SessionNotFound, error.NodeNotFound => {
            try routes.respondError(d.gpa, req, .not_found, "media file not found");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed reading media file");
            return;
        },
    };
    defer d.gpa.free(bytes);

    const ct = @import("store").media.mimeFromFilename(filename);
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = ct },
        .{ .name = "cache-control", .value = "public, max-age=31536000, immutable" },
    };
    try req.respond(bytes, .{ .status = .ok, .extra_headers = &headers });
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
    if (method == .PUT and std.mem.startsWith(u8, action, "artifacts/")) {
        const rel = action["artifacts/".len..];
        try handlePutArtifactFile(d, req, sid, rel);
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
    try out.appendSlice(d.gpa, "],\"plan\":");
    try appendOptionalJsonFile(d.gpa, d.io, &out, root, "plan.json", "null");
    try out.appendSlice(d.gpa, ",\"left_defects\":");
    try appendOptionalJsonFile(d.gpa, d.io, &out, root, "left_defects.json", "{\"v\":1,\"ids\":[]}");
    try out.appendSlice(d.gpa, ",\"versions\":[");
    try appendDirJsonList(d.gpa, d.io, &out, root, "iters");
    try out.appendSlice(d.gpa, "],\"audits\":[");
    try appendDirJsonList(d.gpa, d.io, &out, root, "audits");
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

    const root = try d.gpa.print("{s}/{s}.artifacts", .{ d.engine.store.dir_path, sid });
    defer d.gpa.free(root);
    const refs_dir = try d.gpa.print("{s}/refs", .{root});
    defer d.gpa.free(refs_dir);
    std.Io.Dir.cwd().createDirPath(d.io, refs_dir) catch {
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to create artifact directory");
        return;
    };

    const is_base = std.mem.find(u8, query, "kind=base") != null;
    if (is_base) {
        const p = try d.gpa.print("{s}/base.png", .{root});
        defer d.gpa.free(p);
        if (!writeFileAll(d.io, p, body)) {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to save base.png");
            return;
        }
        const resp = try d.gpa.print("{{\"id\":\"0\",\"file\":\"base.png\",\"url\":\"/sessions/{s}/artifacts/base.png\"}}\n", .{sid});
        defer d.gpa.free(resp);
        try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    const next_n = nextRefNumber(d.io, refs_dir);
    const ref_id = try d.gpa.print("ref_r{d:0>2}", .{next_n});
    defer d.gpa.free(ref_id);
    const p = try d.gpa.print("{s}/{s}.png", .{ refs_dir, ref_id });
    defer d.gpa.free(p);
    if (!writeFileAll(d.io, p, body)) {
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to save ref image");
        return;
    }
    const resp = try d.gpa.print("{{\"id\":\"{s}\",\"file\":\"{s}.png\",\"url\":\"/sessions/{s}/artifacts/refs/{s}.png\"}}\n", .{
        ref_id, ref_id, sid, ref_id,
    });
    defer d.gpa.free(resp);
    try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
}

fn handlePutArtifactFile(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    rel: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (!isSafeRelArtifactPath(rel)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid artifact path");
        return;
    }
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "artifact exceeds 32 MiB limit");
        return;
    };
    defer d.gpa.free(body);

    const root = try d.gpa.print("{s}/{s}.artifacts", .{ d.engine.store.dir_path, sid });
    defer d.gpa.free(root);
    if (std.mem.findScalar(u8, rel, '/')) |slash| {
        const sub_dir = try d.gpa.print("{s}/{s}", .{ root, rel[0..slash] });
        defer d.gpa.free(sub_dir);
        std.Io.Dir.cwd().createDirPath(d.io, sub_dir) catch {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to create artifact subdir");
            return;
        };
    } else {
        std.Io.Dir.cwd().createDirPath(d.io, root) catch {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to create artifact root");
            return;
        };
    }

    const full = try d.gpa.print("{s}/{s}", .{ root, rel });
    defer d.gpa.free(full);
    if (!writeFileAll(d.io, full, body)) {
        try routes.respondError(d.gpa, req, .internal_server_error, "failed to write artifact file");
        return;
    }

    // Emit typed director run events onto the session's active run (`#54`).
    emitArtifactRunEvents(d, sid, rel, body);

    const resp = try d.gpa.print("{{\"ok\":true,\"path\":\"{s}\",\"url\":\"/sessions/{s}/artifacts/{s}\"}}\n", .{ rel, sid, rel });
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

fn respondUpstreamError(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: anytype,
    fallback_msg: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ConnectionFailed => try routes.respondError(gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
        else => try routes.respondError(gpa, req, .bad_gateway, fallback_msg),
    }
}

fn writeFileAll(io: std.Io, path: []const u8, bytes: []const u8) bool {
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return false;
    defer f.close(io);
    f.writeStreamingAll(io, bytes) catch return false;
    return true;
}

fn nextRefNumber(io: std.Io, refs_dir: []const u8) u32 {
    var max_n: u32 = 0;
    var dir = std.Io.Dir.cwd().openDir(io, refs_dir, .{ .iterate = true }) catch return 1;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.startsWith(u8, entry.name, "ref_r") and std.mem.endsWith(u8, entry.name, ".png")) {
            const digits = entry.name["ref_r".len .. entry.name.len - ".png".len];
            if (std.fmt.parseInt(u32, digits, 10) catch null) |n| {
                if (n > max_n) max_n = n;
            }
        }
    }
    return max_n + 1;
}

fn isSafeToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return std.mem.find(u8, s, "..") == null;
}

/// Validates that `rel` is strictly one of `base.png`, `final.png`, `plan.json`,
/// `left_defects.json`, or `{refs,iters,crops,audits}/<safe_name>`.
pub fn isSafeRelArtifactPath(rel: []const u8) bool {
    if (std.mem.eql(u8, rel, "base.png") or
        std.mem.eql(u8, rel, "final.png") or
        std.mem.eql(u8, rel, "plan.json") or
        std.mem.eql(u8, rel, "left_defects.json")) return true;
    const slash = std.mem.findScalar(u8, rel, '/') orelse return false;
    const sub = rel[0..slash];
    const file = rel[slash + 1 ..];
    if (std.mem.findScalar(u8, file, '/') != null) return false;
    const sub_ok = std.mem.eql(u8, sub, "refs") or
        std.mem.eql(u8, sub, "iters") or
        std.mem.eql(u8, sub, "crops") or
        std.mem.eql(u8, sub, "audits");
    return sub_ok and isSafeToken(file);
}

fn emitArtifactRunEvents(d: *daemon_mod.Daemon, sid: []const u8, rel: []const u8, body: []const u8) void {
    const run = d.runs.latestForSession(sid) orelse return;
    defer run.release();
    if (run.status != .running) return;

    if (std.mem.eql(u8, rel, "plan.json")) {
        run.pushEvent(.{ .type = .image_plan, .name = rel, .output = body });
    } else if (std.mem.startsWith(u8, rel, "iters/") and std.mem.endsWith(u8, rel, ".json")) {
        run.pushEvent(.{ .type = .image_version, .name = rel, .output = body });
        if (std.mem.find(u8, body, "\"status\":\"kept\"") != null or std.mem.find(u8, body, "\"status\":\"final\"") != null) {
            run.pushEvent(.{ .type = .image_kept, .name = rel, .output = body });
        }
    } else if (std.mem.startsWith(u8, rel, "audits/") and std.mem.endsWith(u8, rel, ".json")) {
        run.pushEvent(.{ .type = .image_audit, .name = rel, .output = body });
    } else if (std.mem.eql(u8, rel, "final.png")) {
        run.pushEvent(.{ .type = .image_kept, .name = rel, .status = "final" });
    }
}

fn appendOptionalJsonFile(
    gpa: Allocator,
    io: std.Io,
    out: *std.ArrayList(u8),
    root: []const u8,
    name: []const u8,
    fallback: []const u8,
) Allocator.Error!void {
    const p = try gpa.print("{s}/{s}", .{ root, name });
    defer gpa.free(p);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1 << 20)) catch {
        try out.appendSlice(gpa, fallback);
        return;
    };
    defer gpa.free(bytes);
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        try out.appendSlice(gpa, trimmed);
    } else {
        try out.appendSlice(gpa, fallback);
    }
}

fn appendDirJsonList(
    gpa: Allocator,
    io: std.Io,
    out: *std.ArrayList(u8),
    root: []const u8,
    sub: []const u8,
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
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) {
            try names.append(gpa, try gpa.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var wrote: usize = 0;
    for (names.items) |name| {
        const fpath = try gpa.print("{s}/{s}", .{ dir_path, name });
        defer gpa.free(fpath);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, fpath, gpa, .limited(1 << 20)) catch continue;
        defer gpa.free(bytes);
        const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '{') continue;
        if (wrote > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, trimmed);
        wrote += 1;
    }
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

test "media_routes validates artifact paths and rejects path traversal" {
    try std.testing.expect(isSafeRelArtifactPath("base.png"));
    try std.testing.expect(isSafeRelArtifactPath("final.png"));
    try std.testing.expect(isSafeRelArtifactPath("plan.json"));
    try std.testing.expect(isSafeRelArtifactPath("left_defects.json"));
    try std.testing.expect(isSafeRelArtifactPath("iters/iter_01.png"));
    try std.testing.expect(isSafeRelArtifactPath("iters/iter_01.json"));
    try std.testing.expect(isSafeRelArtifactPath("audits/iter_01.json"));
    try std.testing.expect(isSafeRelArtifactPath("refs/ref_locked_hero.png"));
    try std.testing.expect(!isSafeRelArtifactPath("../secret.txt"));
    try std.testing.expect(!isSafeRelArtifactPath("iters/../../etc/passwd"));
    try std.testing.expect(!isSafeRelArtifactPath("unknown/foo.png"));
}
