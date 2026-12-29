//! Production HTTP/1.1 `tau daemon` transport (`HttpBackend`) and SSE image
//! response normalization for `tau-imagine` (split from `daemon_client.zig`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const dc = @import("daemon_client.zig");

const Allocator = std.mem.Allocator;

/// Normalizes either a plain JSON `/v1/images/*` response or a streamed Neutrino SSE response
/// (`stage`, `step`, `image`, `done`) into a single OpenAI/Neutrino JSON response object (`#66`).
pub fn extractImageResponseJson(gpa: Allocator, raw_body: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == '{') return gpa.dupe(u8, raw_body);

    var collected_images: std.ArrayList([]u8) = .empty;
    defer {
        for (collected_images.items) |s| gpa.free(s);
        collected_images.deinit(gpa);
    }
    var done_json: ?[]u8 = null;
    defer if (done_json) |dj| gpa.free(dj);
    var err_json: ?[]u8 = null;
    defer if (err_json) |ej| gpa.free(ej);
    var model_s: ?[]u8 = null;
    defer if (model_s) |m| gpa.free(m);
    var width_v: i64 = 0;
    var height_v: i64 = 0;
    var seed_v: i64 = 0;

    var lines = std.mem.splitScalar(u8, raw_body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) continue;

        var parsed = std.json.parseFromSlice(std.json.Value, gpa, data, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const o = parsed.value.object;
        const ev_type = if (o.get("type")) |v| (if (v == .string) v.string else "") else "";

        if (std.mem.eql(u8, ev_type, "error")) {
            if (err_json) |old| gpa.free(old);
            err_json = try gpa.dupe(u8, data);
            continue;
        }
        if (std.mem.eql(u8, ev_type, "image")) {
            if (o.get("model")) |v| if (v == .string and model_s == null) {
                model_s = try gpa.dupe(u8, v.string);
            };
            if (o.get("width")) |v| if (v == .integer and width_v == 0) {
                width_v = v.integer;
            };
            if (o.get("height")) |v| if (v == .integer and height_v == 0) {
                height_v = v.integer;
            };
            if (o.get("seed")) |v| if (v == .integer and seed_v == 0) {
                seed_v = v.integer;
            };
            if (o.get("b64_json")) |bv| if (bv == .string and bv.string.len > 0) {
                try collected_images.append(gpa, try gpa.dupe(u8, data));
            };
            continue;
        }
        if (std.mem.eql(u8, ev_type, "done")) {
            if (o.get("model")) |v| if (v == .string and model_s == null) {
                model_s = try gpa.dupe(u8, v.string);
            };
            if (o.get("width")) |v| if (v == .integer and width_v == 0) {
                width_v = v.integer;
            };
            if (o.get("height")) |v| if (v == .integer and height_v == 0) {
                height_v = v.integer;
            };
            if (o.get("seed")) |v| if (v == .integer and seed_v == 0) {
                seed_v = v.integer;
            };
            if (o.get("data")) |dv| {
                if (dv == .array and dv.array.items.len > 0) {
                    if (done_json) |old| gpa.free(old);
                    done_json = try gpa.dupe(u8, data);
                }
            }
        }
    }

    if (done_json) |dj| {
        // If Neutrino's `done` event omitted `"model"` while an earlier `image` event had it, preserve `"model"` (`#72.3`).
        if (model_s != null and std.mem.find(u8, dj, "\"model\"") == null and dj.len >= 2 and dj[dj.len - 1] == '}') {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.appendSlice(gpa, dj[0 .. dj.len - 1]);
            try out.appendSlice(gpa, ",\"model\":");
            try protocol.appendJsonString(gpa, &out, model_s.?);
            try out.append(gpa, '}');
            return out.toOwnedSlice(gpa);
        }
        const ret = dj;
        done_json = null;
        return ret;
    }
    if (collected_images.items.len > 0) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "{\"data\":[");
        for (collected_images.items, 0..) |item, idx| {
            if (idx > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, item);
        }
        try out.append(gpa, ']');
        if (model_s) |m| {
            try out.appendSlice(gpa, ",\"model\":");
            try protocol.appendJsonString(gpa, &out, m);
        }
        if (width_v > 0) try out.print(gpa, ",\"width\":{d}", .{width_v});
        if (height_v > 0) try out.print(gpa, ",\"height\":{d}", .{height_v});
        if (seed_v != 0) try out.print(gpa, ",\"seed\":{d}", .{seed_v});
        try out.append(gpa, '}');
        return out.toOwnedSlice(gpa);
    }
    if (err_json) |ej| {
        const ret = ej;
        err_json = null;
        return ret;
    }
    return gpa.dupe(u8, raw_body);
}

/// Production HTTP/1.1 backend talking to `tau daemon` over Unix socket or TCP.
pub const HttpBackend = struct {
    io: std.Io,
    endpoint: protocol.Endpoint,

    /// Returns a `Backend` handle backed by this `HttpBackend`.
    pub fn backend(self: *HttpBackend) dc.Backend {
        return .{
            .ctx = self,
            .postImageFn = postImageImpl,
            .postVisionScoreFn = postVisionScoreImpl,
            .completeFn = completeImpl,
            .completeDetailedFn = completeDetailedImpl,
            .putArtifactFn = putArtifactImpl,
            .getArtifactFn = getArtifactImpl,
            .listArtifactsFn = listArtifactsImpl,
            .getSessionModelFn = getSessionModelImpl,
            .getModelVisionFn = getModelVisionImpl,
        };
    }

    /// Fetches and parses `GET /capabilities`, then loads curated offered LoRAs strictly
    /// from `tau daemon`'s `GET /image-loras` (and `?all=1` for `refine_image` legacy fallback, `#69`).
    pub fn fetchCapabilities(self: *const HttpBackend, gpa: Allocator) Allocator.Error!dc.CapabilitiesInfo {
        var resp = http.requestJson(gpa, self.io, self.endpoint, "GET", "/capabilities", null) catch return .{};
        defer resp.deinit(gpa);
        if (resp.status >= 400) return .{};
        var caps = try dc.parseCapabilities(gpa, resp.body);
        errdefer caps.deinit(gpa);
        if (http.requestJson(gpa, self.io, self.endpoint, "GET", "/image-loras", null)) |lresp_val| {
            var lresp = lresp_val;
            defer lresp.deinit(gpa);
            if (lresp.status >= 200 and lresp.status < 300) {
                try dc.replaceOfferedLoras(gpa, &caps, lresp.body);
            }
        } else |err| {
            std.log.scoped(.imagine).debug("GET /image-loras skipped: {t}", .{err});
        }
        if (http.requestJson(gpa, self.io, self.endpoint, "GET", "/image-loras?all=1", null)) |aresp_val| {
            var aresp = aresp_val;
            defer aresp.deinit(gpa);
            if (aresp.status >= 200 and aresp.status < 300) {
                try dc.replaceCatalogueLoras(gpa, &caps, aresp.body);
            }
        } else |err| {
            std.log.scoped(.imagine).debug("GET /image-loras?all=1 skipped: {t}", .{err});
        }
        return caps;
    }

    /// Submits a `client_tool` result back to `POST /sessions/:id/tool_result`.
    pub fn submitToolResult(
        self: *const HttpBackend,
        gpa: Allocator,
        sid: []const u8,
        req: protocol.ToolResultRequest,
    ) bool {
        const path = gpa.print("/sessions/{s}/tool_result", .{sid}) catch return false;
        defer gpa.free(path);
        const body = std.json.Stringify.valueAlloc(gpa, req, .{ .emit_null_optional_fields = false }) catch return false;
        defer gpa.free(body);
        var resp = http.requestJson(gpa, self.io, self.endpoint, "POST", path, body) catch return false;
        defer resp.deinit(gpa);
        return resp.status < 400;
    }

    fn postImageImpl(ctx: *anyopaque, gpa: Allocator, is_edit: bool, json_body: []const u8) dc.BackendError![]u8 {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = if (is_edit) "/v1/images/edits" else "/v1/images/generations";
        var resp = http.requestJsonLimited(gpa, self.io, self.endpoint, "POST", path, json_body, dc.max_image_response_bytes) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        defer resp.deinit(gpa);
        if (resp.status >= 400) {
            const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') return gpa.dupe(u8, resp.body);
            return error.DaemonError;
        }
        return extractImageResponseJson(gpa, resp.body);
    }

    fn postVisionScoreImpl(ctx: *anyopaque, gpa: Allocator, json_body: []const u8) dc.BackendError![]u8 {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        var resp = http.requestJson(gpa, self.io, self.endpoint, "POST", "/v1/vision/score", json_body) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        if (resp.status >= 400) {
            resp.deinit(gpa);
            return error.DaemonError;
        }
        return resp.body;
    }

    fn completeImpl(ctx: *anyopaque, gpa: Allocator, req: protocol.CompleteRequest) dc.BackendError![]u8 {
        const rep = try completeDetailedImpl(ctx, gpa, req);
        if (rep.finish_reason) |fr| gpa.free(fr);
        return rep.content;
    }

    fn completeDetailedImpl(ctx: *anyopaque, gpa: Allocator, req: protocol.CompleteRequest) dc.BackendError!dc.CompleteReply {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const body = try std.json.Stringify.valueAlloc(gpa, req, .{ .emit_null_optional_fields = false });
        defer gpa.free(body);
        var resp = http.requestJson(gpa, self.io, self.endpoint, "POST", "/complete", body) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        defer resp.deinit(gpa);
        if (resp.status >= 400) return error.DaemonError;
        const parsed = std.json.parseFromSlice(protocol.CompleteResponse, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch return error.DaemonError;
        defer parsed.deinit();
        const content = try gpa.dupe(u8, parsed.value.content);
        errdefer gpa.free(content);
        const fr = if (parsed.value.finish_reason) |r|
            (if (r.len > 0) try gpa.dupe(u8, r) else null)
        else
            null;
        return .{
            .content = content,
            .completion_tokens = parsed.value.completion_tokens,
            .finish_reason = fr,
        };
    }

    fn putArtifactImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) dc.BackendError!void {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = try gpa.print("/sessions/{s}/artifacts/{s}", .{ sid, rel });
        defer gpa.free(path);
        const ct: []const u8 = if (std.mem.endsWith(u8, rel, ".json")) "application/json" else "image/png";
        var resp = http.requestRaw(gpa, self.io, self.endpoint, "PUT", path, ct, bytes, 1 << 20) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        defer resp.deinit(gpa);
        if (resp.status >= 400) return error.DaemonError;
    }

    fn getArtifactImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8) dc.BackendError![]u8 {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = try gpa.print("/sessions/{s}/artifacts/{s}", .{ sid, rel });
        defer gpa.free(path);
        var resp = http.requestRaw(gpa, self.io, self.endpoint, "GET", path, "application/octet-stream", null, 32 << 20) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        if (resp.status == 404) {
            resp.deinit(gpa);
            return error.NotFound;
        }
        if (resp.status >= 400) {
            resp.deinit(gpa);
            return error.DaemonError;
        }
        return resp.body;
    }

    fn listArtifactsImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8) dc.BackendError![]u8 {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = try gpa.print("/sessions/{s}/artifacts", .{sid});
        defer gpa.free(path);
        var resp = http.requestJson(gpa, self.io, self.endpoint, "GET", path, null) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        if (resp.status >= 400) {
            resp.deinit(gpa);
            return error.DaemonError;
        }
        return resp.body;
    }

    fn getSessionModelImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8) dc.BackendError!?[]u8 {
        if (sid.len == 0) return null;
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = try gpa.print("/sessions/{s}?summary=1", .{sid});
        defer gpa.free(path);
        var resp = http.requestJson(gpa, self.io, self.endpoint, "GET", path, null) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        defer resp.deinit(gpa);
        if (resp.status == 404) return error.NotFound;
        if (resp.status >= 400) return error.DaemonError;
        const WireSummary = struct {
            summary: struct {
                model: []const u8 = "",
            } = .{},
        };
        const parsed = std.json.parseFromSlice(WireSummary, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();
        const m = std.mem.trim(u8, parsed.value.summary.model, " \t\r\n");
        if (m.len == 0) return null;
        return try gpa.dupe(u8, m);
    }

    fn getModelVisionImpl(ctx: *anyopaque, gpa: Allocator, model_id: []const u8) dc.BackendError!?bool {
        if (model_id.len == 0) return null;
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        var resp = http.requestJson(gpa, self.io, self.endpoint, "GET", "/models", null) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        defer resp.deinit(gpa);
        if (resp.status >= 400) return error.DaemonError;
        const parsed = std.json.parseFromSlice(protocol.ModelsListResponse, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();
        for (parsed.value.models) |m| {
            if (std.mem.eql(u8, m.id, model_id)) return m.vision;
        }
        for (parsed.value.models) |m| {
            if (std.ascii.eqlIgnoreCase(m.id, model_id)) return m.vision;
        }
        return null;
    }
};
