//! HTTP CRUD routes for named modes (`GET/PUT/DELETE /modes/:id`) and per-model
//! execution profiles (`GET /profiles/:model`, `GET/PUT/DELETE /profiles/:model/:id`) (`#52`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("core");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

const modes_mod = core.modes_mod;
const modes_wire = protocol.modes;
const Allocator = std.mem.Allocator;

/// Dispatches `/modes` and `/modes/:id`.
pub fn dispatchModes(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (std.mem.eql(u8, path, "/modes")) {
        if (method != .GET) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        var listed = try modes_mod.listModes(d.gpa, d.io, d.config.global_config_dir);
        defer listed.deinit();
        try routes.respondJson(d.gpa, req, .ok, modes_wire.ModesListResponse{
            .modes = listed.modes,
            .errors = listed.errors,
        });
        return true;
    }

    if (!std.mem.startsWith(u8, path, "/modes/")) return false;
    const rest = path["/modes/".len..];
    if (std.mem.endsWith(u8, rest, "/warm")) {
        const warm_id = rest[0 .. rest.len - "/warm".len];
        if (warm_id.len == 0 or std.mem.findScalar(u8, warm_id, '/') != null) {
            try routes.respondError(d.gpa, req, .bad_request, "invalid mode id");
            return true;
        }
        if (method != .POST) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        try daemon_mod.mode_warm.handleWarmMode(d, req, warm_id);
        return true;
    }
    const id = rest;
    if (id.len == 0 or std.mem.findScalar(u8, id, '/') != null) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid mode id");
        return true;
    }

    if (method == .GET) {
        var owned = modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, id) catch |err| {
            try respondModeErr(d.gpa, req, err);
            return true;
        };
        defer owned.deinit();
        try routes.respondJson(d.gpa, req, .ok, owned.mode);
        return true;
    } else if (method == .PUT) {
        const body = (try routes.readBody(d.gpa, req)) orelse {
            try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
            return true;
        };
        defer d.gpa.free(body);
        const parsed = std.json.parseFromSlice(modes_wire.ModePutRequest, d.gpa, body, .{
            .ignore_unknown_fields = true,
        }) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid mode JSON payload");
            return true;
        };
        defer parsed.deinit();
        modes_mod.putMode(d.gpa, d.io, d.config.global_config_dir, id, parsed.value) catch |err| {
            try respondModeErr(d.gpa, req, err);
            return true;
        };
        d.warmer.invalidateMode(d, id);
        var owned = modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, id) catch |err| {
            try respondModeErr(d.gpa, req, err);
            return true;
        };
        defer owned.deinit();
        try routes.respondJson(d.gpa, req, .ok, owned.mode);
        return true;
    } else if (method == .DELETE) {
        modes_mod.deleteMode(d.gpa, d.io, d.config.global_config_dir, id) catch |err| {
            try respondModeErr(d.gpa, req, err);
            return true;
        };
        d.warmer.invalidateMode(d, id);
        try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
        return true;
    } else {
        try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
        return true;
    }
}

/// Dispatches `/profiles/:model` and `/profiles/:model/:id`.
pub fn dispatchProfiles(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (!std.mem.startsWith(u8, path, "/profiles/")) return false;
    const rest = path["/profiles/".len..];
    if (rest.len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "missing model id");
        return true;
    }

    if (std.mem.findScalar(u8, rest, '/')) |slash| {
        const model = rest[0..slash];
        const id = rest[slash + 1 ..];
        if (model.len == 0 or id.len == 0 or std.mem.findScalar(u8, id, '/') != null) {
            try routes.respondError(d.gpa, req, .bad_request, "invalid profile path");
            return true;
        }
        if (method == .GET) {
            var owned = modes_mod.getProfile(d.gpa, d.io, d.config.global_config_dir, model, id) catch |err| {
                try respondModeErr(d.gpa, req, err);
                return true;
            };
            defer owned.deinit();
            try routes.respondJson(d.gpa, req, .ok, owned.profile);
            return true;
        } else if (method == .PUT) {
            const body = (try routes.readBody(d.gpa, req)) orelse {
                try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
                return true;
            };
            defer d.gpa.free(body);
            const parsed = std.json.parseFromSlice(modes_wire.ProfilePutRequest, d.gpa, body, .{
                .ignore_unknown_fields = true,
            }) catch {
                try routes.respondError(d.gpa, req, .bad_request, "invalid profile JSON payload");
                return true;
            };
            defer parsed.deinit();
            modes_mod.putProfile(d.gpa, d.io, d.config.global_config_dir, model, id, parsed.value) catch |err| {
                try respondModeErr(d.gpa, req, err);
                return true;
            };
            var owned = modes_mod.getProfile(d.gpa, d.io, d.config.global_config_dir, model, id) catch |err| {
                try respondModeErr(d.gpa, req, err);
                return true;
            };
            defer owned.deinit();
            try routes.respondJson(d.gpa, req, .ok, owned.profile);
            return true;
        } else if (method == .DELETE) {
            modes_mod.deleteProfile(d.gpa, d.io, d.config.global_config_dir, model, id) catch |err| {
                try respondModeErr(d.gpa, req, err);
                return true;
            };
            try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
            return true;
        } else {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
    }

    // `PUT /profiles/:model` sets or clears the model's default profile (`#73.1`).
    if (method == .PUT) {
        const body = (try routes.readBody(d.gpa, req)) orelse {
            try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
            return true;
        };
        defer d.gpa.free(body);

        var parsed = std.json.parseFromSlice(std.json.Value, d.gpa, body, .{}) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload (expected {\"default\": \"<id>\" | null})");
            return true;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            try routes.respondError(d.gpa, req, .bad_request, "expected JSON object with 'default' field");
            return true;
        }
        const def_val = parsed.value.object.get("default") orelse {
            try routes.respondError(d.gpa, req, .bad_request, "missing required 'default' field");
            return true;
        };
        const def_id: ?[]const u8 = switch (def_val) {
            .null => null,
            .string => |s| if (s.len > 0) s else null,
            else => {
                try routes.respondError(d.gpa, req, .bad_request, "'default' must be a profile id string or null");
                return true;
            },
        };
        modes_mod.setDefaultProfile(d.gpa, d.io, d.config.global_config_dir, rest, def_id) catch |err| {
            if (err == error.NotFound) {
                const msg = try d.gpa.print("unknown profile '{s}' for model '{s}'", .{ def_id orelse "", rest });
                defer d.gpa.free(msg);
                try routes.respondError(d.gpa, req, .bad_request, msg);
                return true;
            }
            try respondModeErr(d.gpa, req, err);
            return true;
        };
        var out_put: std.ArrayList(u8) = .empty;
        defer out_put.deinit(d.gpa);
        try out_put.appendSlice(d.gpa, "{\"model\":");
        try protocol.appendJsonString(d.gpa, &out_put, rest);
        try out_put.appendSlice(d.gpa, ",\"default\":");
        if (def_id) |did| {
            try protocol.appendJsonString(d.gpa, &out_put, did);
        } else {
            try out_put.appendSlice(d.gpa, "null");
        }
        try out_put.append(d.gpa, '}');
        try req.respond(out_put.items, .{ .status = .ok, .extra_headers = &routes.json_headers });
        return true;
    }

    // `GET /profiles/:model`
    if (method != .GET) {
        try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
        return true;
    }
    var listed = modes_mod.listProfiles(d.gpa, d.io, d.config.global_config_dir, rest) catch |err| {
        try respondModeErr(d.gpa, req, err);
        return true;
    };
    defer listed.deinit();

    const default_profile = try modes_mod.getDefaultProfile(d.gpa, d.io, d.config.global_config_dir, rest);
    defer if (default_profile) |dp| d.gpa.free(dp);

    // Query Neutrino `GET /v1/models` (<= 2 s, zero autoload) for advised defaults (`#57.1`).
    // Degrades gracefully to `{"available":false}` with status 200 when down/old/unknown.
    const advised_json = blk: {
        const raw_models = d.activeLlmClient().fetchModelsRaw(d.gpa) catch null;
        if (raw_models) |rm| {
            defer d.gpa.free(rm);
            break :blk try llm.models.extractModelAdvisedJson(d.gpa, rm, rest);
        }
        break :blk try d.gpa.dupe(u8, "{\"available\":false}");
    };
    defer d.gpa.free(advised_json);

    const profiles_json = try std.json.Stringify.valueAlloc(d.gpa, listed.profiles, .{ .emit_null_optional_fields = false });
    defer d.gpa.free(profiles_json);
    const errors_json = try std.json.Stringify.valueAlloc(d.gpa, listed.errors, .{ .emit_null_optional_fields = false });
    defer d.gpa.free(errors_json);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(d.gpa);
    try out.appendSlice(d.gpa, "{\"model\":");
    try protocol.appendJsonString(d.gpa, &out, rest);
    try out.appendSlice(d.gpa, ",\"default\":");
    if (default_profile) |dp| {
        try protocol.appendJsonString(d.gpa, &out, dp);
    } else {
        try out.appendSlice(d.gpa, "null");
    }
    try out.print(d.gpa, ",\"advised\":{s},\"profiles\":{s},\"errors\":{s}}}", .{
        advised_json,
        profiles_json,
        errors_json,
    });
    try req.respond(out.items, .{ .status = .ok, .extra_headers = &routes.json_headers });
    return true;
}

fn respondModeErr(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: modes_mod.ModeError,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidId => try routes.respondError(gpa, req, .bad_request, "invalid mode or profile identifier"),
        error.InvalidGuard => try routes.respondError(gpa, req, .bad_request, "invalid profile guard (expected ask|auto|strict)"),
        error.BuiltinReadOnly => try routes.respondError(gpa, req, .forbidden, "built-in modes are read-only; copy to a new id"),
        error.NotFound => try routes.respondError(gpa, req, .not_found, "mode or profile not found"),
        error.InvalidFile => try routes.respondError(gpa, req, .unprocessable_entity, "invalid .zon mode/profile file"),
        error.IoFailed => try routes.respondError(gpa, req, .internal_server_error, "mode/profile storage I/O error"),
    }
}

test "mode_routes #57.1 & #57.2: neutrino advised defaults verbatim, 0 preserved, down fallback, and profile guard enforcement" {
    const test_http = @import("test_http.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const store_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(store_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{root_path});
    defer gpa.free(cfg_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_path});
    defer gpa.free(sock_path);

    // 1. Spin up a real loopback mock Neutrino server serving `/v1/models` with 2 models + 1 without defaults.
    const mock_models_json =
        \\{"object":"list","data":[
        \\  {"id":"model-a","status":{"value":"unloaded"},"defaults":{"reasoning_effort":"high","reasoning_efforts":["off","low","high","xhigh"],"sampling":{"thinking":{"temperature":1,"top_p":0.95,"top_k":20,"min_p":0},"non_thinking":{"temperature":0.7,"top_p":0.8,"top_k":20,"min_p":0}},"source":{"thinking":"family","non_thinking":"family"},"vram":{"budget_mib":13312,"elastic":true,"min_mib":0,"max_mib":16640},"vendor_extra":"keep_me"}},
        \\  {"id":"model-b","status":{"value":"unloaded"},"defaults":{"reasoning_effort":"off","reasoning_efforts":["off","low","medium","high","max"],"sampling":{"thinking":{"temperature":0.9,"top_p":0.92,"top_k":40,"min_p":0.05},"non_thinking":{"temperature":0.6,"top_p":0.85,"top_k":0,"min_p":0}},"max_tokens":4096}},
        \\  {"id":"model-old","status":{"value":"unloaded"}}
        \\]}
    ;
    const mock_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var mock_srv = try mock_addr.listen(io, .{ .reuse_address = true });
    const mock_port = mock_srv.socket.address.getPort();
    const mock_url = try gpa.print("http://127.0.0.1:{d}", .{mock_port});
    defer gpa.free(mock_url);

    const MockNeutrino = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        body: []const u8,
        fn run(self: @This()) void {
            var count: usize = 0;
            while (count < 3) : (count += 1) {
                var stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [2048]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var sw = stream.writer(self.io, &wbuf);
                var http_srv = std.http.Server.init(&sr.interface, &sw.interface);
                var req = http_srv.receiveHead() catch continue;
                const hdrs = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};
                req.respond(self.body, .{ .status = .ok, .extra_headers = &hdrs }) catch continue;
            }
        }
    };
    const mock_th = try std.Thread.spawn(.{}, MockNeutrino.run, .{MockNeutrino{
        .srv = &mock_srv,
        .io = io,
        .body = mock_models_json,
    }});

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .global_config_dir = cfg_dir,
        .neutrino_url = mock_url,
    });
    defer d.deinit();

    const srv_th = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *daemon_mod.Daemon) void {
            var n: usize = 0;
            while (n < 17) : (n += 1) {
                _ = daemon.serveOne();
            }
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // Save one user profile on model-old so we prove profiles are still listed when defaults are absent or neutrino is down.
    const r_put_old = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-old/fast", "application/json", "{\"temperature\":0.2}");
    defer gpa.free(r_put_old);
    try std.testing.expect(std.mem.startsWith(u8, r_put_old, "HTTP/1.1 200"));

    // #57.1a: model-a (thinking effort="high", min_p=0 preserved, vendor_extra & reasoning_efforts unchanged, max_tokens=null).
    const r_a = try test_http.get(gpa, io, ua, "/profiles/model-a");
    defer gpa.free(r_a);
    try std.testing.expect(std.mem.startsWith(u8, r_a, "HTTP/1.1 200"));
    const body_a = test_http.bodyOf(r_a).?;
    try std.testing.expect(std.mem.find(u8, body_a, "\"available\":true") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"temperature\":1") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"top_p\":0.95") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"top_k\":20") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"min_p\":0") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"max_tokens\":null") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"xhigh\"") != null);
    try std.testing.expect(std.mem.find(u8, body_a, "\"vendor_extra\":\"keep_me\"") != null);

    // #57.1b: model-b (reasoning_effort="off" -> picks non_thinking sampling set with top_k=0, min_p=0, reasoning_efforts has "max").
    const r_b = try test_http.get(gpa, io, ua, "/profiles/model-b");
    defer gpa.free(r_b);
    const body_b = test_http.bodyOf(r_b).?;
    try std.testing.expect(std.mem.find(u8, body_b, "\"reasoning_effort\":\"off\"") != null);
    try std.testing.expect(std.mem.find(u8, body_b, "\"temperature\":0.6") != null);
    try std.testing.expect(std.mem.find(u8, body_b, "\"top_k\":0") != null);
    try std.testing.expect(std.mem.find(u8, body_b, "\"min_p\":0") != null);
    try std.testing.expect(std.mem.find(u8, body_b, "\"max_tokens\":4096") != null);
    try std.testing.expect(std.mem.find(u8, body_b, "\"max\"") != null);

    // #57.1c: model-old without defaults -> available:false, HTTP 200, profiles still listed!
    const r_old = try test_http.get(gpa, io, ua, "/profiles/model-old");
    defer gpa.free(r_old);
    try std.testing.expect(std.mem.startsWith(u8, r_old, "HTTP/1.1 200"));
    const body_old = test_http.bodyOf(r_old).?;
    try std.testing.expect(std.mem.find(u8, body_old, "\"advised\":{\"available\":false}") != null);
    try std.testing.expect(std.mem.find(u8, body_old, "\"id\":\"fast\"") != null);

    // Close mock Neutrino so it is now DOWN!
    mock_th.join();
    mock_srv.deinit(io);

    // #57.1d: Neutrino down -> available:false, HTTP 200, profiles still listed!
    const r_down = try test_http.get(gpa, io, ua, "/profiles/model-old");
    defer gpa.free(r_down);
    try std.testing.expect(std.mem.startsWith(u8, r_down, "HTTP/1.1 200"));
    const body_down = test_http.bodyOf(r_down).?;
    try std.testing.expect(std.mem.find(u8, body_down, "\"advised\":{\"available\":false}") != null);
    try std.testing.expect(std.mem.find(u8, body_down, "\"id\":\"fast\"") != null);

    // #57.2: PUT /profiles rejects `disabled` and bogus guard with 400.
    const r_bad_g = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a/bad", "application/json", "{\"guard\":\"disabled\"}");
    defer gpa.free(r_bad_g);
    try std.testing.expect(std.mem.startsWith(u8, r_bad_g, "HTTP/1.1 400"));

    // Create strict profile & looser auto profile on model-a.
    const r_p_strict = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a/lockdown", "application/json", "{\"guard\":\"strict\"}");
    defer gpa.free(r_p_strict);
    try std.testing.expect(std.mem.startsWith(u8, r_p_strict, "HTTP/1.1 200"));

    const r_p_auto = try test_http.request(gpa, io, ua, "PUT", "/profiles/model-a/loose", "application/json", "{\"guard\":\"auto\"}");
    defer gpa.free(r_p_auto);
    try std.testing.expect(std.mem.startsWith(u8, r_p_auto, "HTTP/1.1 200"));

    // Create session with strict profile (default config guard is `ask`).
    const s_body = try gpa.print("{{\"cwd\":\"{s}\",\"model\":\"model-a\",\"profile\":\"lockdown\"}}", .{root_path});
    defer gpa.free(s_body);
    const r_sess = try test_http.postJson(gpa, io, ua, "/sessions", s_body);
    defer gpa.free(r_sess);
    const sp = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(r_sess).?, .{ .ignore_unknown_fields = true });
    defer sp.deinit();
    const sid = sp.value.id;

    const perms_path = try gpa.print("/sessions/{s}/permissions", .{sid});
    defer gpa.free(perms_path);
    const sess_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(sess_path);

    // Effective guard is `strict` from `profile`.
    const r_perm1 = try test_http.get(gpa, io, ua, perms_path);
    defer gpa.free(r_perm1);
    const b_perm1 = test_http.bodyOf(r_perm1).?;
    try std.testing.expect(std.mem.find(u8, b_perm1, "\"guard\":\"strict\"") != null);
    try std.testing.expect(std.mem.find(u8, b_perm1, "\"guard_source\":\"profile\"") != null);

    // Switch to looser `auto` profile -> ignored because config is `ask`!
    const r_patch_loose = try test_http.request(gpa, io, ua, "PATCH", sess_path, "application/json", "{\"profile\":\"loose\"}");
    defer gpa.free(r_patch_loose);
    const r_perm2 = try test_http.get(gpa, io, ua, perms_path);
    defer gpa.free(r_perm2);
    const b_perm2 = test_http.bodyOf(r_perm2).?;
    try std.testing.expect(std.mem.find(u8, b_perm2, "\"guard\":\"ask\"") != null);
    try std.testing.expect(std.mem.find(u8, b_perm2, "\"guard_source\":\"config\"") != null);
    try std.testing.expect(std.mem.find(u8, b_perm2, "\"guard_ignored\":\"auto\"") != null);

    // Remove profile (`profile: null`) -> back to `config`, no `guard_ignored`.
    const r_patch_rm = try test_http.request(gpa, io, ua, "PATCH", sess_path, "application/json", "{\"profile\":null}");
    defer gpa.free(r_patch_rm);
    const r_perm3 = try test_http.get(gpa, io, ua, perms_path);
    defer gpa.free(r_perm3);
    const b_perm3 = test_http.bodyOf(r_perm3).?;
    try std.testing.expect(std.mem.find(u8, b_perm3, "\"guard\":\"ask\"") != null);
    try std.testing.expect(std.mem.find(u8, b_perm3, "\"guard_source\":\"config\"") != null);
    try std.testing.expect(std.mem.find(u8, b_perm3, "guard_ignored") == null);

    // Explicit session choice (`auto`) survives switching back to `lockdown` profile!
    const r_set_sess = try test_http.postJson(gpa, io, ua, perms_path, "{\"guard\":\"auto\"}");
    defer gpa.free(r_set_sess);
    const b_set_sess = test_http.bodyOf(r_set_sess).?;
    try std.testing.expect(std.mem.find(u8, b_set_sess, "\"guard\":\"auto\"") != null);
    try std.testing.expect(std.mem.find(u8, b_set_sess, "\"guard_source\":\"session\"") != null);

    const r_patch_back = try test_http.request(gpa, io, ua, "PATCH", sess_path, "application/json", "{\"profile\":\"lockdown\"}");
    defer gpa.free(r_patch_back);
    const r_perm4 = try test_http.get(gpa, io, ua, perms_path);
    defer gpa.free(r_perm4);
    const b_perm4 = test_http.bodyOf(r_perm4).?;
    try std.testing.expect(std.mem.find(u8, b_perm4, "\"guard\":\"auto\"") != null);
    try std.testing.expect(std.mem.find(u8, b_perm4, "\"guard_source\":\"session\"") != null);

    srv_th.join();
}

test "mode_routes #103: GET /modes has no 3D/mesh leftovers and POST /sessions mode=forge uses updated prompt" {
    const test_http = @import("test_http.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const store_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(store_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{root_path});
    defer gpa.free(cfg_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_path});
    defer gpa.free(sock_path);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = store_dir,
        .global_config_dir = cfg_dir,
        .llm_override = mock.client(),
        .auto_title = false,
    });
    defer d.deinit();

    const srv_th = try std.Thread.spawn(.{}, struct {
        fn run(daemon: *daemon_mod.Daemon) void {
            var n: usize = 0;
            while (n < 3) : (n += 1) {
                _ = daemon.serveOne();
            }
        }
    }.run, .{&d});

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. `GET /modes` must contain no mention of 3D, mesh, .stl, .obj, or .glb.
    const r_modes = try test_http.get(gpa, io, ua, "/modes");
    defer gpa.free(r_modes);
    const b_modes = test_http.bodyOf(r_modes).?;
    const lower = try std.ascii.allocLowerString(gpa, b_modes);
    defer gpa.free(lower);
    try std.testing.expect(std.mem.find(u8, lower, "3d") == null);
    try std.testing.expect(std.mem.find(u8, lower, "mesh") == null);
    try std.testing.expect(std.mem.find(u8, lower, ".stl") == null);
    try std.testing.expect(std.mem.find(u8, lower, ".obj") == null);
    try std.testing.expect(std.mem.find(u8, lower, ".glb") == null);

    // #109: `GET /modes` exposes kerr tools on chat/writer/web/tutor and leaves eval_only unchanged.
    const parsed_modes = try std.json.parseFromSlice(modes_wire.ModesListResponse, gpa, b_modes, .{ .ignore_unknown_fields = true });
    defer parsed_modes.deinit();
    var checked_modes: usize = 0;
    for (parsed_modes.value.modes) |m| {
        if (std.mem.eql(u8, m.id, "chat") or std.mem.eql(u8, m.id, "writer")) {
            try std.testing.expect(m.tool_mode == null);
            try std.testing.expectEqual(@as(usize, 3), m.allowed_tools.?.len);
            try std.testing.expectEqualStrings("mcp_kerr_knowledge", m.allowed_tools.?[0]);
            try std.testing.expectEqualStrings("mcp_kerr_propose", m.allowed_tools.?[1]);
            try std.testing.expectEqualStrings("mcp_kerr_signal", m.allowed_tools.?[2]);
            checked_modes += 1;
        } else if (std.mem.eql(u8, m.id, "web") or std.mem.eql(u8, m.id, "tutor")) {
            try std.testing.expectEqual(@as(usize, 6), m.allowed_tools.?.len);
            try std.testing.expectEqualStrings("mcp_kerr_knowledge", m.allowed_tools.?[3]);
            try std.testing.expectEqualStrings("mcp_kerr_propose", m.allowed_tools.?[4]);
            try std.testing.expectEqualStrings("mcp_kerr_signal", m.allowed_tools.?[5]);
            checked_modes += 1;
        } else if (std.mem.eql(u8, m.id, "eval_only")) {
            try std.testing.expectEqual(@as(usize, 1), m.allowed_tools.?.len);
            try std.testing.expectEqualStrings("eval", m.allowed_tools.?[0]);
            checked_modes += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), checked_modes);

    // 2. `POST /sessions` with `{"mode":"forge"}` and no `system` starts with the exact Forge prompt.
    const r_create = try test_http.postJson(gpa, io, ua, "/sessions", "{\"mode\":\"forge\"}");
    defer gpa.free(r_create);
    try std.testing.expect(std.mem.find(u8, r_create, "201 Created") != null);
    const b_create = test_http.bodyOf(r_create).?;
    const id_key = "\"id\":\"";
    const s0 = (std.mem.find(u8, b_create, id_key) orelse return error.TestUnexpectedResult) + id_key.len;
    const s1 = std.mem.findScalarPos(u8, b_create, s0, '"') orelse return error.TestUnexpectedResult;
    const sid = b_create[s0..s1];

    const get_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(get_path);
    const r_sess = try test_http.get(gpa, io, ua, get_path);
    defer gpa.free(r_sess);
    const b_sess = test_http.bodyOf(r_sess).?;

    var parsed = try std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, b_sess, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const expected_prompt =
        \\You are tau in Forge Mini-App Builder mode, working inside the user's dedicated Forge workspace (`~/.local/share/tau/forge`). Always read `README.md` first before creating a new app. Build self-contained HTML/CSS/JS mini-apps under `apps/<slug>/` (`app.json` + `index.html`) using `/forge-shared/tau-ui.css` (CSS variables so Dark & Light mode work automatically) and `/sdk/tau-sdk.js` (`window.tau.storage`, `tau.artifacts`, `tau.onIntent`, `tau.openWith`, `tau.ai.ask`, `tau.ai.imagine`, `tau.sendToChat`). To publish a file to the Shared Library, run `node shared/publish_artifact.mjs --title "<name>" --file <path>`. Keep UI touch-friendly for iPhone & iPad, verify cleanly, and report concisely.
    ;
    try std.testing.expect(parsed.value.nodes.len >= 2);
    try std.testing.expectEqual(protocol.NodeKind.meta, parsed.value.nodes[0].kind);
    try std.testing.expectEqual(protocol.NodeKind.system, parsed.value.nodes[1].kind);
    try std.testing.expectEqualStrings(expected_prompt, parsed.value.nodes[1].content.?);

    srv_th.join();
}
