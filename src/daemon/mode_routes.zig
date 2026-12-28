//! HTTP CRUD routes for named modes (`GET/PUT/DELETE /modes/:id`) and per-model
//! execution profiles (`GET /profiles/:model`, `GET/PUT/DELETE /profiles/:model/:id`) (`#52`).

const std = @import("std");
const protocol = @import("protocol");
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
    const id = path["/modes/".len..];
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

    // Best-effort advised defaults (neutrino#173); degrades gracefully when older neutrino runs.
    const advised: modes_wire.ProfileAdvised = .{};
    try routes.respondJson(d.gpa, req, .ok, modes_wire.ProfilesListResponse{
        .model = rest,
        .advised = advised,
        .profiles = listed.profiles,
        .errors = listed.errors,
    });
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
        error.BuiltinReadOnly => try routes.respondError(gpa, req, .forbidden, "built-in modes are read-only; copy to a new id"),
        error.NotFound => try routes.respondError(gpa, req, .not_found, "mode or profile not found"),
        error.InvalidFile => try routes.respondError(gpa, req, .unprocessable_entity, "invalid .zon mode/profile file"),
        error.IoFailed => try routes.respondError(gpa, req, .internal_server_error, "mode/profile storage I/O error"),
    }
}
