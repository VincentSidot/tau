//! Standalone Studio Web UI server for `tau-imagine studio` (`tau#17`).
//!
//! Serves the embedded zero-dependency Studio HTML (`GET /` and `GET /imagine`),
//! proxies generic routes (`/capabilities`, `/llm/telemetry`, `/sessions*`,
//! `/sessions/:id/artifacts*`) to `tau daemon`, injects the 13 Art-Director
//! `client_tools` on `POST /sessions`, and executes incoming SSE
//! `tool_call_request` events locally before posting `tool_result` back to
//! `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const sfmt = @import("source_format.zig");
const guides = @import("guides.zig");
const executor = @import("executor.zig");

const log = std.log.scoped(.imagine_studio);
const Allocator = std.mem.Allocator;

/// Embedded zero-dependency `tau-imagine` Studio Web UI.
pub const studio_html: []const u8 = @embedFile("studio.html");

const html_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
};
const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};
const sse_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/event-stream" },
    .{ .name = "cache-control", .value = "no-cache" },
};

/// Configuration for running `tau-imagine studio`.
pub const StudioConfig = struct {
    listen: protocol.HostPort,
    daemon_endpoint: protocol.Endpoint,
    taste_dir: []const u8,
    guides_dir: ?[]const u8 = null,
    /// Optional explicit audit model configured on purpose (`TAU_IMAGINE_AUDIT_MODEL`, `#111`).
    audit_model: ?[]const u8 = null,
};

/// Starts the blocking HTTP/1.1 + SSE Studio server on `cfg.listen`.
pub fn serve(gpa: Allocator, io: std.Io, cfg: StudioConfig) u8 {
    const addr = std.Io.net.IpAddress.parse(cfg.listen.host, cfg.listen.port) catch {
        log.err("invalid --listen address '{s}:{d}'", .{ cfg.listen.host, cfg.listen.port });
        return 2;
    };
    var server = addr.listen(io, .{ .reuse_address = true }) catch |err| {
        log.err("failed binding studio server on {s}:{d}: {t}", .{ cfg.listen.host, cfg.listen.port, err });
        return 1;
    };
    defer server.deinit(io);

    var banner_buf: [256]u8 = undefined;
    const banner = std.mem.print(
        &banner_buf,
        "tau-imagine studio listening on http://{s}:{d} (Ctrl-C to stop)\n",
        .{ cfg.listen.host, cfg.listen.port },
    ) catch "tau-imagine studio listening\n";
    var wbuf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &wbuf);
    w.interface.writeAll(banner) catch |err| log.debug("banner write failed: {t}", .{err});
    w.interface.flush() catch |err| log.debug("banner flush failed: {t}", .{err});

    while (true) {
        const stream = server.accept(io) catch |err| {
            log.warn("studio accept failed: {t}", .{err});
            continue;
        };
        const thread = std.Thread.spawn(.{}, handleConnThread, .{ gpa, io, cfg, stream }) catch {
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn handleConnThread(gpa: Allocator, io: std.Io, cfg: StudioConfig, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    var rbuf: [8192]u8 = undefined;
    var wbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);
    var srv = std.http.Server.init(&sr.interface, &sw.interface);

    var req = srv.receiveHead() catch return;
    dispatch(gpa, io, cfg, &req) catch |err| {
        log.warn("studio request error: {t}", .{err});
    };
}

fn dispatch(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const raw_target = try gpa.dupe(u8, req.head.target);
    defer gpa.free(raw_target);
    const q_idx = std.mem.findScalar(u8, raw_target, '?');
    const path = if (q_idx) |q| raw_target[0..q] else raw_target;
    const method = req.head.method;

    if (method == .GET and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/imagine"))) {
        try req.respond(studio_html, .{ .status = .ok, .extra_headers = &html_headers });
        return;
    }

    // Single canonical Art-Director system prompt owned by `tau-imagine` (`#54`).
    if (method == .GET and std.mem.eql(u8, path, "/prompt")) {
        const mode: []const u8 = if (q_idx) |q| (if (std.mem.find(u8, raw_target[q + 1 ..], "mode=edit") != null) "edit" else "generate") else "generate";
        const prompt = try art.buildSystemPrompt(gpa, mode, null);
        defer gpa.free(prompt);
        const resp = try std.json.Stringify.valueAlloc(gpa, .{ .mode = mode, .prompt = prompt }, .{});
        defer gpa.free(resp);
        try req.respond(resp, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    // Ahead-of-time Imagine prefix warm (`POST /modes/imagine/warm`, `#122`, `#125`): preserves
    // caller fields (`cwd`, `model`, `private`, `reasoning_effort`) and attaches the stable prefix + 15 client_tools.
    if (method == .POST and std.mem.eql(u8, path, "/modes/imagine/warm")) {
        const raw_body = (try readBody(gpa, req)) orelse "";
        defer if (raw_body.len > 0) gpa.free(raw_body);
        const warm_body = executor.buildImagineWarmBody(gpa, raw_body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJson => {
                try req.respond("{\"error\":\"invalid JSON payload\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        defer gpa.free(warm_body);
        var resp = http.requestJson(gpa, io, cfg.daemon_endpoint, "POST", "/modes/imagine/warm", warm_body) catch {
            try req.respond("{\"error\":\"cannot reach tau daemon\"}", .{ .status = .bad_gateway, .extra_headers = &json_headers });
            return;
        };
        defer resp.deinit(gpa);
        try req.respond(resp.body, .{ .status = @fromBackingInt(@intCast(resp.status)), .extra_headers = &json_headers });
        return;
    }

    // Per-model image prompting guides CRUD (`GET /image-guides`, `GET|PUT|DELETE /image-guides/:id`, `#61`).
    if (std.mem.eql(u8, path, "/image-guides") or std.mem.startsWith(u8, path, "/image-guides/")) {
        try handleImageGuides(gpa, io, cfg, req, method, path);
        return;
    }

    // Intercept `POST /sessions` to inject the 15 Art-Director `client_tools`.
    if (method == .POST and std.mem.eql(u8, path, "/sessions")) {
        try handleCreateSession(gpa, io, cfg, req);
        return;
    }

    // Serve `GET /sessions/:id/plan` directly from durable `plan.json` (`#68`).
    if (method == .GET and std.mem.startsWith(u8, path, "/sessions/") and std.mem.endsWith(u8, path, "/plan")) {
        const mid = path["/sessions/".len .. path.len - "/plan".len];
        if (mid.len > 0 and std.mem.findScalar(u8, mid, '/') == null) {
            const art_path = try gpa.print("/sessions/{s}/artifacts/plan.json", .{mid});
            defer gpa.free(art_path);
            try handleGenericProxy(gpa, io, cfg, req, art_path);
            return;
        }
    }

    // Intercept `POST /sessions/:id/turns` to bridge SSE events + execute `tool_call_request`.
    if (method == .POST and std.mem.startsWith(u8, path, "/sessions/") and std.mem.endsWith(u8, path, "/turns")) {
        const mid = path["/sessions/".len .. path.len - "/turns".len];
        if (mid.len > 0 and std.mem.findScalar(u8, mid, '/') == null) {
            try handleTurnProxy(gpa, io, cfg, req, mid);
            return;
        }
    }

    // Generic pass-through proxy to `tau daemon` for `/capabilities`, `/llm/telemetry`,
    // `/sessions*`, `/sessions/:id/artifacts*`, `/vram`, `/health`.
    try handleGenericProxy(gpa, io, cfg, req, raw_target);
}

fn handleCreateSession(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(gpa, req)) orelse {
        try req.respond("{\"error\":\"request too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
        return;
    };
    defer gpa.free(body);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var cwd: ?[]const u8 = ".";
    var opts: executor.CreateSessionOpts = .{ .system_prompt = "" };

    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0) {
        var parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch {
            try req.respond("{\"error\":\"invalid JSON payload\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            try req.respond("{\"error\":\"POST /sessions body must be a JSON object\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
            return;
        }
        const obj = parsed.value.object;
        const allowed = [_][]const u8{ "cwd", "mode", "model", "private", "plain", "persona", "profile", "skills", "system" };
        var kit = obj.iterator();
        while (kit.next()) |kv| {
            var known = false;
            for (allowed) |k| {
                if (std.mem.eql(u8, kv.key_ptr.*, k)) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                const msg = try a.print("unknown field '{s}' in POST /sessions", .{kv.key_ptr.*});
                const err_json = try std.json.Stringify.valueAlloc(a, .{ .@"error" = msg }, .{});
                try req.respond(err_json, .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            }
        }
        if (obj.get("cwd")) |v| switch (v) {
            .string => |s| cwd = if (s.len > 0) s else null,
            .null => cwd = null,
            else => {
                try req.respond("{\"error\":\"cwd must be a string or null\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        if (obj.get("mode")) |v| switch (v) {
            .string, .null => {},
            else => {
                try req.respond("{\"error\":\"mode must be a string\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        if (obj.get("model")) |v| switch (v) {
            .string => |s| opts.model = if (s.len > 0) s else null,
            .null => {},
            else => {
                try req.respond("{\"error\":\"model must be a string or null\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        if (obj.get("private")) |v| switch (v) {
            .bool => |b| opts.private = b,
            .null => {},
            else => {
                try req.respond("{\"error\":\"private must be a boolean\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        if (obj.get("plain")) |v| switch (v) {
            .bool => |b| opts.plain = b,
            .null => {},
            else => {
                try req.respond("{\"error\":\"plain must be a boolean\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        if (obj.get("persona")) |v| switch (v) {
            .string => |s| opts.persona = if (s.len > 0) s else null,
            .null => {},
            else => {
                try req.respond("{\"error\":\"persona must be a string or null\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
        if (obj.get("profile")) |v| {
            opts.profile_specified = true;
            switch (v) {
                .string => |s| opts.profile = if (s.len > 0) s else null,
                .null => opts.profile = null,
                else => {
                    try req.respond("{\"error\":\"profile must be a string or null\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                    return;
                },
            }
        }
        if (obj.get("skills")) |v| switch (v) {
            .array => |arr| {
                const list = try a.alloc([]const u8, arr.items.len);
                for (arr.items, 0..) |it, idx| {
                    if (it != .string) {
                        try req.respond("{\"error\":\"skills must be an array of strings\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                        return;
                    }
                    list[idx] = it.string;
                }
                opts.skills = list;
            },
            .null => {},
            else => {
                try req.respond("{\"error\":\"skills must be an array of strings\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
        };
    }

    // Canonical stable Art-Director system prompt owned by `tau-imagine` (`#54`, `#125`):
    // identical across `edit`, `generate`, and `POST /modes/imagine/warm` so 100% of tools,
    // system rules, and MCP instructions are KV-cached.
    opts.cwd = cwd;
    opts.system_prompt = art.stable_system_prefix;

    const fwd = try executor.buildCreateSessionBodyOpts(gpa, opts);
    defer gpa.free(fwd);

    var resp = http.requestJson(gpa, io, cfg.daemon_endpoint, "POST", "/sessions", fwd) catch {
        try req.respond("{\"error\":\"cannot reach tau daemon\"}", .{ .status = .bad_gateway, .extra_headers = &json_headers });
        return;
    };
    defer resp.deinit(gpa);
    try req.respond(resp.body, .{ .status = @fromBackingInt(@intCast(resp.status)), .extra_headers = &json_headers });
}

fn handleTurnProxy(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
    sid: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try readBody(gpa, req)) orelse {
        try req.respond("{\"error\":\"request too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
        return;
    };
    defer gpa.free(body);

    var http_be: dc.HttpBackend = .{ .io = io, .endpoint = cfg.daemon_endpoint };
    var caps = try http_be.fetchCapabilities(gpa);
    defer caps.deinit(gpa);

    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = sid,
        .taste_dir = cfg.taste_dir,
        .guides_dir = cfg.guides_dir,
        .audit_model = cfg.audit_model,
        .caps = &caps,
        .backend = http_be.backend(),
    };
    defer tool_ctx.deinit(gpa);

    // Rebuild durable director state (plan, versions, depths, audits, stop-rule streak)
    // from the daemon's Artifact Store before starting the turn (`#54`, `#113`).
    try dstore.rebuildTrackerFromArtifacts(gpa, http_be.backend(), sid, &tool_ctx.tracker);
    tool_ctx.tracker.beginRequest();

    // Parse optional `limits` and `image` orders from the turn request (`#57.4`, `#60`, `#68`).
    var req_content: []const u8 = "";
    var parsed_turn = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch {
        try req.respond("{\"error\":\"invalid JSON turn request\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
        return;
    };
    defer parsed_turn.deinit();
    if (parsed_turn.value != .object) {
        try req.respond("{\"error\":\"turn request body must be a JSON object\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
        return;
    }
    const req_obj = parsed_turn.value.object;
    if (req_obj.get("content")) |cv| {
        if (cv == .string) req_content = cv.string;
    }
    if (req_obj.get("image")) |img_val| {
        // Reject unknown fields in `image` with 400 (never silent ignore, `#63.2`).
        if (try iprefs.validateImageJsonKeys(gpa, img_val)) |key_err| {
            defer gpa.free(key_err);
            const err_json = try std.json.Stringify.valueAlloc(gpa, .{ .@"error" = key_err }, .{});
            defer gpa.free(err_json);
            try req.respond(err_json, .{ .status = .bad_request, .extra_headers = &json_headers });
            return;
        }
        var merged = try iprefs.mergeImagePrefsFromJson(gpa, tool_ctx.tracker.imagePrefs(), img_val);
        defer merged.deinit();
        // Validate BEFORE any model call: impossible choice or LoRA range conflict -> clear 400 (`#60`, `#69.7`, `#92`).
        if (try iprefs.validateImagePrefsDetailed(gpa, &caps, merged.prefs)) |fail_val| {
            var fail = fail_val;
            defer fail.deinit(gpa);
            const err_json = try fail.toErrorJsonAlloc(gpa);
            defer gpa.free(err_json);
            try req.respond(err_json, .{ .status = .bad_request, .extra_headers = &json_headers });
            return;
        }
        try iprefs.resolveLoraDefaults(merged.arena.allocator(), &merged.prefs, &caps);
        try dstore.applyTurnImagePrefsWithCaps(gpa, http_be.backend(), sid, &tool_ctx.tracker, merged.prefs, req_content, &caps);
    }
    if (req_obj.get("limits")) |lim_val| {
        // Strictly validate `limits` (never silently drop or clamp out-of-range numbers, `#68`).
        if (try applyTurnLimitsFromJson(gpa, http_be.backend(), sid, &tool_ctx.tracker, lim_val, req_content)) |err_msg| {
            defer gpa.free(err_msg);
            const err_json = try std.json.Stringify.valueAlloc(gpa, .{ .@"error" = err_msg }, .{});
            defer gpa.free(err_json);
            try req.respond(err_json, .{ .status = .bad_request, .extra_headers = &json_headers });
            return;
        }
    }

    // Ensure `detach: true` and append active user-limits + image + source-size + starting-source directives to turn note (`#47`, `#54`, `#57.4`, `#60`, `#101`, `#119`).
    var has_base_photo = false;
    const src_ctx_line: ?[]u8 = blk: {
        const base_bytes = http_be.backend().getArtifact(gpa, sid, "base.png") catch break :blk null;
        defer gpa.free(base_bytes);
        has_base_photo = true;
        const dims = sfmt.readImageDimensions(base_bytes) orelse break :blk null;
        const eff_model = if (iprefs.isExplicit(tool_ctx.tracker.imagePrefs().model))
            tool_ctx.tracker.imagePrefs().model
        else
            caps.default_image_model;
        break :blk try sfmt.formatSourceContextLineAlloc(gpa, &caps, eff_model, dims.width, dims.height);
    };
    defer if (src_ctx_line) |s| gpa.free(s);
    const start_src_line = try dstore.formatStartingSourceDirective(gpa, &tool_ctx.tracker, has_base_photo);
    defer if (start_src_line) |s| gpa.free(s);
    const fwd_body = try prepareTurnBodyFull(gpa, body, tool_ctx.tracker.user_limits, tool_ctx.tracker.imagePrefs(), &caps, src_ctx_line, start_src_line);
    defer gpa.free(fwd_body);

    var stream_buf: [4096]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{ .status = .ok, .extra_headers = &sse_headers },
    });

    var worker: executor.ToolWorker = .{
        .gpa = gpa,
        .io = io,
        .tool_ctx = &tool_ctx,
        .sid = sid,
        .submit_ctx = &http_be,
        .submitToolResultFn = submitHttpToolResult,
    };
    worker.start();
    defer worker.finishAndJoin();

    var relay: TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = sid,
        .write_ctx = &bw,
        .writeSseFn = writeBodyWriterSse,
        .submit_ctx = &http_be,
        .submitToolResultFn = submitHttpToolResult,
        .worker = &worker,
    };

    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    http.postSse(gpa, io, cfg.daemon_endpoint, turn_path, fwd_body, .{
        .ctx = &relay,
        .onJsonLineFn = TurnRelay.onLine,
    }) catch {
        if (!relay.browser_gone) {
            relay.forwardSse("{\"type\":\"error\",\"message\":\"tau daemon SSE stream failed\"}");
        }
    };

    // Wait for any in-flight tool when not cancelled so the last tool finishes cleanly;
    // when cancelled, end the browser response immediately without waiting for the drawing (`#71`).
    if (!worker.cancelled.load(.acquire)) {
        worker.waitForIdle();
    }
    if (!relay.browser_gone) {
        bw.end() catch |err| log.debug("studio SSE end failed: {t}", .{err});
    }
}

/// Validates and applies a `limits` JSON value from `POST /sessions/:id/turns` (`#68`).
/// Returns a caller-owned error message for HTTP 400 if unreadable, unknown key, or out-of-range;
/// returns `null` on success after persisting `plan.json`.
pub fn applyTurnLimitsFromJson(
    gpa: Allocator,
    backend: dc.Backend,
    sid: []const u8,
    tracker: *v1.DirectorTracker,
    lim_val: std.json.Value,
    req_content: []const u8,
) Allocator.Error!?[]u8 {
    switch (try dstore.parseAndValidateLimits(gpa, tracker.user_limits, lim_val)) {
        .ok => |valid| {
            try dstore.applyTurnLimits(gpa, backend, sid, tracker, valid, req_content);
            return null;
        },
        .err_msg => |msg| return msg,
    }
}

/// SSE relay that forwards events to the browser when connected AND dispatches
/// `tool_call_request`s onto a dedicated FIFO `ToolWorker` so live events stream
/// uninterrupted during drawings (`#54`, `#71`).
pub const TurnRelay = struct {
    gpa: Allocator,
    tool_ctx: *v1.ToolContext,
    sid: []const u8,
    write_ctx: *anyopaque,
    writeSseFn: *const fn (ctx: *anyopaque, json_line: []const u8) bool,
    submit_ctx: *anyopaque,
    submitToolResultFn: *const fn (ctx: *anyopaque, gpa: Allocator, sid: []const u8, req: protocol.ToolResultRequest) bool,
    worker: ?*executor.ToolWorker = null,
    browser_gone: bool = false,
    tools_executed: u32 = 0,
    saw_image_kept: bool = false,
    last_stop_reason: ?[]const u8 = null,

    /// Handles one SSE JSON line from `tau daemon` (always runs on the single SSE reader thread).
    pub fn onLine(ctx_ptr: *anyopaque, json_line: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
        const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{
            .ignore_unknown_fields = true,
        }) catch {
            if (!self.browser_gone) self.forwardSse(json_line);
            return;
        };
        defer parsed.deinit();
        const ev = parsed.value;

        if (ev.type == .image_kept) {
            self.saw_image_kept = true;
            if (ev.reason) |r| {
                if (dstore.isValidStopReason(r)) self.last_stop_reason = r;
            }
        } else if (ev.type == .turn_done) {
            // Ensure the last tool completes before forwarding `turn_done` so `turn_done` stays last (`#71.5`).
            if (self.worker) |w| w.waitForIdle();
            if (ev.max_steps_reached orelse false) {
                self.last_stop_reason = "step_limit";
                if (!self.saw_image_kept and !self.browser_gone) {
                    self.forwardSse("{\"type\":\"image_kept\",\"status\":\"stopped\",\"reason\":\"step_limit\"}");
                    self.saw_image_kept = true;
                }
            }
        } else if (ev.type == .@"error") {
            const is_cancelled = (if (ev.reason) |r| std.mem.eql(u8, r, "cancelled") else false) or
                (if (ev.message) |m| std.mem.find(u8, m, "cancelled") != null else false);
            if (is_cancelled) {
                // Cancel worker immediately without waiting for the drawing (`#71.3`).
                if (self.worker) |w| w.cancelNow();
                self.last_stop_reason = "cancelled";
                if (!self.saw_image_kept and !self.browser_gone) {
                    self.forwardSse("{\"type\":\"image_kept\",\"status\":\"stopped\",\"reason\":\"cancelled\"}");
                    self.saw_image_kept = true;
                }
            }
        }

        // Single-writer SSE forwarding (`#71.2`): NEVER abort tool execution when browser leaves (`#54`).
        if (!self.browser_gone) {
            self.forwardSse(json_line);
        }

        if (ev.type == .tool_call_request) {
            const cid = ev.call_id orelse return;
            const name = ev.name orelse return;
            const args_json = ev.arguments orelse "{}";
            self.tools_executed += 1;
            if (self.worker) |w| {
                w.enqueue(cid, name, args_json);
                return;
            }
            self.tool_ctx.call_id = cid;
            defer self.tool_ctx.call_id = null;
            var out = executor.dispatchTool(self.gpa, self.tool_ctx, name, args_json) catch |err| {
                log.warn("studio client_tool '{s}' error: {t}", .{ name, err });
                _ = self.submitToolResultFn(self.submit_ctx, self.gpa, self.sid, .{
                    .call_id = cid,
                    .output = "error: internal studio tool execution failure",
                    .exit_code = 1,
                });
                return;
            };
            defer out.deinit(self.gpa);
            const imgs_const: []const []const u8 = @ptrCast(out.images);
            _ = self.submitToolResultFn(self.submit_ctx, self.gpa, self.sid, .{
                .call_id = cid,
                .output = out.output,
                .images = imgs_const,
                .exit_code = out.exit_code,
            });
        }
    }

    fn forwardSse(self: *@This(), json_line: []const u8) void {
        if (!self.writeSseFn(self.write_ctx, json_line)) {
            self.browser_gone = true;
        }
    }
};

fn writeBodyWriterSse(ctx_ptr: *anyopaque, json_line: []const u8) bool {
    const bw: *std.http.BodyWriter = @ptrCast(@alignCast(ctx_ptr));
    bw.writer.writeAll("data: ") catch return false;
    bw.writer.writeAll(json_line) catch return false;
    bw.writer.writeAll("\n\n") catch return false;
    bw.writer.flush() catch return false;
    bw.flush() catch return false;
    return true;
}

fn submitHttpToolResult(ctx_ptr: *anyopaque, gpa: Allocator, sid: []const u8, req: protocol.ToolResultRequest) bool {
    const http_be: *dc.HttpBackend = @ptrCast(@alignCast(ctx_ptr));
    return http_be.submitToolResult(gpa, sid, req);
}

/// Rewrites a turn JSON body to ensure `detach: true` (unless explicitly set) and appends
/// the user's active `limits` directive to `content` without mutating position-0 prompt (`#57.4`).
pub fn prepareTurnBody(gpa: Allocator, raw_body: []const u8, active_limits: dstore.PlanLimits) Allocator.Error![]u8 {
    const empty_caps: dc.CapabilitiesInfo = .{};
    return prepareTurnBodyWithImage(gpa, raw_body, active_limits, .{}, &empty_caps);
}

/// Rewrites a turn JSON body with `detach: true`, scaled/unlimited `max_steps`, and puts
/// active `limits` + `image` directives into `note` (combining with any client-provided `note`),
/// leaving user `content` untouched byte for byte (`#57.4`, `#60`, `#68`, `#70`).
pub fn prepareTurnBodyWithImage(
    gpa: Allocator,
    raw_body: []const u8,
    active_limits: dstore.PlanLimits,
    active_image: iprefs.ImagePrefs,
    caps: *const dc.CapabilitiesInfo,
) Allocator.Error![]u8 {
    return prepareTurnBodyWithImageAndSource(gpa, raw_body, active_limits, active_image, caps, null);
}

/// Like `prepareTurnBodyWithImage`, also appending an optional source-size / edit-limit line (`#101`).
pub fn prepareTurnBodyWithImageAndSource(
    gpa: Allocator,
    raw_body: []const u8,
    active_limits: dstore.PlanLimits,
    active_image: iprefs.ImagePrefs,
    caps: *const dc.CapabilitiesInfo,
    source_context_line: ?[]const u8,
) Allocator.Error![]u8 {
    return prepareTurnBodyFull(gpa, raw_body, active_limits, active_image, caps, source_context_line, null);
}

/// Like `prepareTurnBodyWithImageAndSource`, also appending an optional starting-source directive (`#119`).
pub fn prepareTurnBodyFull(
    gpa: Allocator,
    raw_body: []const u8,
    active_limits: dstore.PlanLimits,
    active_image: iprefs.ImagePrefs,
    caps: *const dc.CapabilitiesInfo,
    source_context_line: ?[]const u8,
    starting_source_line: ?[]const u8,
) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_body, .{}) catch {
        return ensureDetachTrue(gpa, raw_body);
    };
    if (parsed.value != .object) return ensureDetachTrue(gpa, raw_body);

    const obj = &parsed.value.object;
    if (obj.get("detach") == null) {
        try obj.put(a, "detach", .{ .bool = true });
    }
    // Scale or clear `max_steps` from user `limits.rounds` (`#68`):
    // - `rounds == null` -> unlimited (`max_steps` omitted so daemon never cuts the turn).
    // - `rounds == N` -> ensure `max_steps` is at least `stepBudgetForLimits(active_limits)` (never cut at 16).
    if (dstore.stepBudgetForLimits(active_limits)) |needed| {
        const existing_steps: i64 = if (obj.get("max_steps")) |ms|
            (if (ms == .integer and ms.integer > 0) ms.integer else 0)
        else
            0;
        const eff_steps: i64 = @max(existing_steps, @as(i64, @intCast(needed)));
        try obj.put(a, "max_steps", .{ .integer = eff_steps });
    } else {
        _ = obj.swapRemove("max_steps");
    }

    // Keep user `content` untouched byte-for-byte; append limits & image orders to `note` (`#70`).
    const lim_dir = std.mem.trim(u8, try dstore.formatLimitsDirective(a, active_limits), " \t\r\n");
    const img_dir = std.mem.trim(u8, try iprefs.formatImageDirective(a, active_image, caps), " \t\r\n");
    const existing_note: []const u8 = if (obj.get("note")) |nv|
        (if (nv == .string) std.mem.trim(u8, nv.string, " \t\r\n") else "")
    else
        "";

    var note_buf: std.ArrayList(u8) = .empty;
    defer note_buf.deinit(a);
    if (existing_note.len > 0) try note_buf.appendSlice(a, existing_note);
    if (lim_dir.len > 0) {
        if (note_buf.items.len > 0) try note_buf.append(a, '\n');
        try note_buf.appendSlice(a, lim_dir);
    }
    if (img_dir.len > 0) {
        if (note_buf.items.len > 0) try note_buf.append(a, '\n');
        try note_buf.appendSlice(a, img_dir);
    }
    if (source_context_line) |scl| {
        if (scl.len > 0) {
            if (note_buf.items.len > 0) try note_buf.append(a, '\n');
            try note_buf.appendSlice(a, scl);
        }
    }
    if (starting_source_line) |ssl| {
        if (ssl.len > 0) {
            if (note_buf.items.len > 0) try note_buf.append(a, '\n');
            try note_buf.appendSlice(a, ssl);
        }
    }
    if (note_buf.items.len > 0) {
        try obj.put(a, "note", .{ .string = note_buf.items });
    }
    return std.json.Stringify.valueAlloc(gpa, parsed.value, .{});
}

fn ensureDetachTrue(gpa: Allocator, raw_body: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        return gpa.dupe(u8, raw_body);
    }
    if (std.mem.find(u8, trimmed, "\"detach\"") != null) {
        return gpa.dupe(u8, trimmed);
    }
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    if (inner.len == 0) return gpa.dupe(u8, "{\"detach\":true}");
    return gpa.print("{{{s},\"detach\":true}}", .{inner});
}

fn handleImageGuides(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    if (std.mem.eql(u8, path, "/image-guides")) {
        if (method != .GET) {
            try req.respond("{\"error\":\"method not allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &json_headers });
            return;
        }
        var listed = try guides.listGuides(gpa, io, cfg.guides_dir);
        defer listed.deinit();
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .guides = listed.guides }, .{});
        defer gpa.free(body);
        try req.respond(body, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    const id = path["/image-guides/".len..];
    if (id.len == 0 or std.mem.findScalar(u8, id, '/') != null) {
        try req.respond("{\"error\":\"invalid guide id\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
        return;
    }

    if (method == .GET) {
        var g = guides.loadGuide(gpa, io, cfg.guides_dir, id) catch |err| {
            const st: std.http.Status = switch (err) {
                error.InvalidId => .bad_request,
                error.NotFound => .not_found,
                else => .internal_server_error,
            };
            try req.respond("{\"error\":\"guide not found\"}", .{ .status = st, .extra_headers = &json_headers });
            return;
        };
        defer g.deinit();
        const body = try std.json.Stringify.valueAlloc(gpa, g.doc, .{});
        defer gpa.free(body);
        try req.respond(body, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    if (method == .PUT) {
        const raw = (try readBody(gpa, req)) orelse {
            try req.respond("{\"error\":\"guide body too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
            return;
        };
        defer gpa.free(raw);

        // Accept either raw markdown OR JSON `{"raw":"..."}` / `{"content":"..."}`.
        const GuidePutJson = struct { raw: ?[]const u8 = null, content: ?[]const u8 = null };
        var content: []const u8 = raw;
        var parsed_opt: ?std.json.Parsed(GuidePutJson) = null;
        defer if (parsed_opt) |p| p.deinit();
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '{') {
            if (std.json.parseFromSlice(GuidePutJson, gpa, trimmed, .{ .ignore_unknown_fields = true }) catch null) |p| {
                parsed_opt = p;
                if (p.value.raw) |r| content = r else if (p.value.content) |c| content = c;
            }
        }
        guides.putUserGuide(gpa, io, cfg.guides_dir, id, content) catch |err| {
            const st: std.http.Status = if (err == error.InvalidId) .bad_request else .internal_server_error;
            try req.respond("{\"error\":\"failed saving guide\"}", .{ .status = st, .extra_headers = &json_headers });
            return;
        };
        var g = guides.loadGuide(gpa, io, cfg.guides_dir, id) catch {
            try req.respond("{\"ok\":true}", .{ .status = .ok, .extra_headers = &json_headers });
            return;
        };
        defer g.deinit();
        const body = try std.json.Stringify.valueAlloc(gpa, g.doc, .{});
        defer gpa.free(body);
        try req.respond(body, .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    if (method == .DELETE) {
        guides.deleteUserGuide(gpa, io, cfg.guides_dir, id) catch |err| switch (err) {
            error.NotFound => {
                try req.respond("{\"error\":\"no user override to delete\"}", .{ .status = .not_found, .extra_headers = &json_headers });
                return;
            },
            error.InvalidId => {
                try req.respond("{\"error\":\"invalid guide id\"}", .{ .status = .bad_request, .extra_headers = &json_headers });
                return;
            },
            else => {
                try req.respond("{\"error\":\"failed deleting guide override\"}", .{ .status = .internal_server_error, .extra_headers = &json_headers });
                return;
            },
        };
        // If embedded guide exists, return it so UI sees the restored embedded version immediately!
        if (guides.loadGuide(gpa, io, cfg.guides_dir, id) catch null) |g_val| {
            var g = g_val;
            defer g.deinit();
            const body = try std.json.Stringify.valueAlloc(gpa, g.doc, .{});
            defer gpa.free(body);
            try req.respond(body, .{ .status = .ok, .extra_headers = &json_headers });
            return;
        }
        try req.respond("{\"ok\":true}", .{ .status = .ok, .extra_headers = &json_headers });
        return;
    }

    try req.respond("{\"error\":\"method not allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &json_headers });
}

fn handleGenericProxy(
    gpa: Allocator,
    io: std.Io,
    cfg: StudioConfig,
    req: *std.http.Server.Request,
    raw_target: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const method_str = @tagName(req.head.method);
    const ct = if (req.head.content_type) |c| try gpa.dupe(u8, c) else try gpa.dupe(u8, "application/json");
    defer gpa.free(ct);

    var body_opt: ?[]u8 = null;
    defer if (body_opt) |b| gpa.free(b);
    if (req.head.method == .POST or req.head.method == .PUT or req.head.method == .PATCH) {
        body_opt = (try readBody(gpa, req)) orelse {
            try req.respond("{\"error\":\"request body too large\"}", .{ .status = .payload_too_large, .extra_headers = &json_headers });
            return;
        };
    }

    var resp = http.requestRaw(gpa, io, cfg.daemon_endpoint, method_str, raw_target, ct, body_opt, 32 << 20) catch {
        try req.respond("{\"error\":\"cannot reach tau daemon\"}", .{ .status = .bad_gateway, .extra_headers = &json_headers });
        return;
    };
    defer resp.deinit(gpa);

    const ct_resp: []const u8 = if (req.head.method == .GET and std.mem.find(u8, raw_target, ".png") != null)
        "image/png"
    else if (req.head.method == .GET and (std.mem.find(u8, raw_target, ".jpg") != null or std.mem.find(u8, raw_target, ".jpeg") != null))
        "image/jpeg"
    else if (req.head.method == .GET and std.mem.find(u8, raw_target, ".webp") != null)
        "image/webp"
    else
        "application/json";
    if (std.mem.startsWith(u8, raw_target, "/sessions/p-")) {
        const hdrs = [_]std.http.Header{
            .{ .name = "content-type", .value = ct_resp },
            .{ .name = "cache-control", .value = "no-store" },
        };
        try req.respond(resp.body, .{ .status = @fromBackingInt(@intCast(resp.status)), .extra_headers = &hdrs });
        return;
    }
    const hdrs = [_]std.http.Header{.{ .name = "content-type", .value = ct_resp }};
    try req.respond(resp.body, .{ .status = @fromBackingInt(@intCast(resp.status)), .extra_headers = &hdrs });
}

fn readBody(
    gpa: Allocator,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!?[]u8 {
    var transfer_buf: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&transfer_buf);
    return reader.allocRemaining(gpa, .limited(32 << 20)) catch |err| switch (err) {
        error.StreamTooLong => null,
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => error.ReadFailed,
    };
}

test "studio embeds Studio HTML referencing /capabilities and tool_call_request" {
    try std.testing.expect(std.mem.startsWith(u8, studio_html, "<!doctype html>"));
    try std.testing.expect(std.mem.find(u8, studio_html, "/capabilities") != null);
    try std.testing.expect(std.mem.find(u8, studio_html, "tool_call_request") != null);
}

test "studio #54: browser disconnect mid-turn still executes client_tool and posts result" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var caps: dc.CapabilitiesInfo = .{ .image_enabled = true };
    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-gone",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer tool_ctx.deinit(gpa);

    const Sink = struct {
        writes_attempted: u32 = 0,
        submitted: u32 = 0,
        last_exit: i32 = -1,
        fn failWrite(ctx: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes_attempted += 1;
            return false; // Simulate closed browser socket!
        }
        fn recordSubmit(ctx: *anyopaque, _: Allocator, _: []const u8, req: protocol.ToolResultRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.submitted += 1;
            self.last_exit = req.exit_code;
            return true;
        }
    };
    var sink: Sink = .{};
    var relay: TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = "s-gone",
        .write_ctx = &sink,
        .writeSseFn = Sink.failWrite,
        .submit_ctx = &sink,
        .submitToolResultFn = Sink.recordSubmit,
    };

    // First delta detects browser disconnect.
    TurnRelay.onLine(&relay, "{\"type\":\"delta\",\"text\":\"hello\"}");
    try std.testing.expect(relay.browser_gone);
    try std.testing.expectEqual(@as(u32, 1), sink.writes_attempted);

    // Subsequent tool_call_request STILL executes and posts result back to daemon!
    TurnRelay.onLine(&relay,
        \\{"type":"tool_call_request","call_id":"c1","name":"set_plan","arguments":"{\"request\":\"red mug\",\"checklist\":[{\"id\":\"c1\",\"text\":\"red mug\"}]}"}
    );
    try std.testing.expectEqual(@as(u32, 1), relay.tools_executed);
    try std.testing.expectEqual(@as(u32, 1), sink.submitted);
    try std.testing.expectEqual(@as(i32, 0), sink.last_exit);
    try std.testing.expectEqual(@as(u32, 1), sink.writes_attempted);

    // Verify plan.json was durably persisted even though the browser was gone!
    var plan_opt = try dstore.loadPlan(gpa, mock.backend(), "s-gone");
    defer if (plan_opt) |*p| p.deinit();
    try std.testing.expect(plan_opt != null);
    try std.testing.expectEqualStrings("red mug", plan_opt.?.record.request);

    // Verify ensureDetachTrue injects detach:true without duplicating it.
    const d1 = try ensureDetachTrue(gpa, "{\"content\":\"hi\"}");
    defer gpa.free(d1);
    try std.testing.expect(std.mem.find(u8, d1, "\"detach\":true") != null);
    const d2 = try ensureDetachTrue(gpa, "{\"content\":\"hi\",\"detach\":false}");
    defer gpa.free(d2);
    try std.testing.expectEqualStrings("{\"content\":\"hi\",\"detach\":false}", d2);

    // `#85`: prepareTurnBodyWithImage forwards `dictated` unchanged alongside `content`.
    const fwd_dict = try prepareTurnBody(gpa, "{\"content\":\"draw a cat\",\"dictated\":[{\"start\":0,\"end\":10}]}", .{});
    defer gpa.free(fwd_dict);
    try std.testing.expect(std.mem.find(u8, fwd_dict, "\"content\":\"draw a cat\"") != null);
    try std.testing.expect(std.mem.find(u8, fwd_dict, "\"dictated\":[{\"start\":0,\"end\":10}]") != null);
}
