//! Model catalog discovery and live hot-swap HTTP handlers (`GET /models`,
//! `POST /models/load`, `POST /models/unload`) against Neutrino Unified AI Daemon (`#27`).

const std = @import("std");
const protocol = @import("protocol");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Handles `GET /models`: returns configured Neutrino presets and residency status (`loaded|loading|unloaded`).
pub fn handleListModels(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var owned = d.activeLlmClient().listModels(d.gpa) catch |err| {
        log.warn("GET /models upstream failed: {t}", .{err});
        try routes.respondError(d.gpa, req, .bad_gateway, "failed to query upstream /v1/models");
        return;
    };
    defer owned.deinit();

    // Sync daemon active model cache from authoritative upstream status.
    d.setActiveModel(owned.active_model);

    const payload: protocol.ModelsListResponse = .{
        .active_model = owned.active_model,
        .models = owned.models,
    };
    try routes.respondJson(d.gpa, req, .ok, payload);
}

/// Handles `POST /models/load`: swaps the active LLM preset on Neutrino and updates the session's model.
/// Blocks with `409 Conflict` if turns or sub-agents are running unless `force == true`.
pub fn handleLoadModel(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.ModelLoadRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload (expected {\"model\": \"<id>\"})");
        return;
    };
    defer parsed.deinit();

    const model_id = std.mem.trim(u8, parsed.value.model, " \t\r\n");
    if (model_id.len == 0) {
        try routes.respondError(d.gpa, req, .bad_request, "model id must not be empty");
        return;
    }

    d.preemptWarm();
    if (d.hasAnyActiveTurn() or d.engine.tasks.runningCount() > 0) {
        if (!parsed.value.force) {
            try routes.respondError(
                d.gpa,
                req,
                .conflict,
                "active turn or sub-agent running; pass force=true to cancel and swap",
            );
            return;
        }
        d.cancelAllWork();
    }

    d.warmer.invalidateAll(d);
    d.notify.emitModel("model_loading", model_id);
    d.activeLlmClient().loadModel(d.gpa, model_id) catch |err| switch (err) {
        error.OutOfMemory => {
            d.notify.emitModelFailed(model_id, "out of memory");
            return error.OutOfMemory;
        },
        error.ModelBusy => {
            const msg = "upstream model swap blocked by in-flight request";
            d.notify.emitModelFailed(model_id, msg);
            try routes.respondError(d.gpa, req, .conflict, msg);
            return;
        },
        error.ModelNotFound => {
            const msg = "unknown model preset";
            d.notify.emitModelFailed(model_id, msg);
            try routes.respondError(d.gpa, req, .not_found, msg);
            return;
        },
        error.ConnectionFailed => {
            const msg = "cannot connect to upstream neutrino daemon";
            d.notify.emitModelFailed(model_id, msg);
            try routes.respondError(d.gpa, req, .bad_gateway, msg);
            return;
        },
        else => {
            const msg = "upstream model load failed";
            d.notify.emitModelFailed(model_id, msg);
            try routes.respondError(d.gpa, req, .internal_server_error, msg);
            return;
        },
    };

    d.setActiveModel(model_id);
    d.notify.emitModel("model_ready", model_id);
    if (d.isAutoWarmEnabled()) {
        d.warmer.triggerAfterModelLoad(d);
    }
    if (parsed.value.session_id) |sid| {
        if (sid.len > 0) {
            d.engine.store.setSessionModel(sid, model_id) catch |err| {
                log.warn("failed updating session {s} model to {s}: {t}", .{ sid, model_id, err });
            };
            // `#73.5`: if the session's profile does not exist for the new model, replace it with the new model's default.
            if (d.engine.store.loadRefs(sid)) |refs_val| {
                var refs = refs_val;
                defer refs.deinit();
                if (refs.refs.profile) |cur_prof| {
                    const exists_on_new = if (@import("core").modes_mod.getProfile(d.gpa, d.io, d.config.global_config_dir, model_id, cur_prof)) |pr_val| blk: {
                        var pr = pr_val;
                        pr.deinit();
                        break :blk true;
                    } else |_| false;
                    if (!exists_on_new) {
                        const new_def = try @import("core").modes_mod.getDefaultProfile(d.gpa, d.io, d.config.global_config_dir, model_id);
                        defer if (new_def) |nd| d.gpa.free(nd);
                        d.engine.store.patchMetadata(sid, .{
                            .profile = if (new_def) |nd| .{ .set = nd } else .clear,
                        }) catch |err| {
                            log.debug("session profile fallback on model swap skipped: {t}", .{err});
                        };
                        d.notify.emitSession("session_updated", sid, refs.refs.title);
                    }
                }
            } else |err| {
                log.debug("loadRefs after setSessionModel skipped: {t}", .{err});
            }
        }
    }

    try routes.respondJson(d.gpa, req, .ok, protocol.ModelActionResponse{
        .success = true,
        .model = model_id,
        .message = "loaded",
    });
}

/// Handles `POST /models/unload`: unloads the active LLM preset on Neutrino to reclaim VRAM.
/// Blocks with `409 Conflict` if turns or sub-agents are running unless `force == true`.
pub fn handleUnloadModel(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var unload_req: protocol.ModelUnloadRequest = .{};
    var parsed_opt: ?std.json.Parsed(protocol.ModelUnloadRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.ModelUnloadRequest, d.gpa, body, .{
            .ignore_unknown_fields = true,
        }) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        parsed_opt = p;
        unload_req = p.value;
    }

    d.preemptWarm();
    if (d.hasAnyActiveTurn() or d.engine.tasks.runningCount() > 0) {
        if (!unload_req.force) {
            try routes.respondError(
                d.gpa,
                req,
                .conflict,
                "active turn or sub-agent running; pass force=true to cancel and unload",
            );
            return;
        }
        d.cancelAllWork();
    }

    d.warmer.invalidateAll(d);
    d.activeLlmClient().unloadModel(d.gpa, unload_req.model, unload_req.force) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ModelBusy => {
            try routes.respondError(d.gpa, req, .conflict, "upstream model unload blocked by in-flight request");
            return;
        },
        error.ConnectionFailed => {
            try routes.respondError(d.gpa, req, .bad_gateway, "cannot connect to upstream neutrino daemon");
            return;
        },
        else => {
            try routes.respondError(d.gpa, req, .internal_server_error, "upstream model unload failed");
            return;
        },
    };

    d.setActiveModel("none");
    d.notify.emitModel("model_unloaded", unload_req.model orelse "none");
    try routes.respondJson(d.gpa, req, .ok, protocol.ModelActionResponse{
        .success = true,
        .model = "none",
        .message = "unloaded",
    });
}
