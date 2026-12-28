//! Typed `tau daemon` client for `tau-imagine` (`tau#17`).
//!
//! Talks EXCLUSIVELY to `tau daemon` (over Unix socket or TCP) using generic
//! primitives: `/capabilities`, `/v1/images/{generations,edits}`,
//! `/v1/vision/score`, `/complete`, `/sessions/:id/artifacts*`, and
//! `/sessions/:id/tool_result`. Never connects to `neutrino-serve` directly.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");

const Allocator = std.mem.Allocator;

/// Maximum response body accepted from `/v1/images/*` (64 MiB for multi-seed base64 PNGs).
pub const max_image_response_bytes: usize = 64 << 20;

/// One size preset advertised by a model under Neutrino `#177`.
pub const SizePreset = struct {
    aspect: []u8,
    tier: []u8,
    width: u32,
    height: u32,
    steps: ?u32 = null,

    /// Releases owned strings.
    pub fn deinit(self: *SizePreset, gpa: Allocator) void {
        gpa.free(self.aspect);
        gpa.free(self.tier);
    }
};

/// Metadata for one image LoRA advertised by `GET /capabilities` or `GET /v1/images/loras` (`#60`).
pub const LoraInfo = struct {
    id: []u8,
    title: []u8,
    family: []u8 = &.{},
    models: [][]u8 = &.{},
    trigger_words: [][]u8 = &.{},
    note: []u8 = &.{},
    default_strength: f32 = 1.0,

    /// Releases all owned strings and slices.
    pub fn deinit(self: *LoraInfo, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.title);
        if (self.family.len > 0) gpa.free(self.family);
        for (self.models) |m| gpa.free(m);
        if (self.models.len > 0) gpa.free(self.models);
        for (self.trigger_words) |t| gpa.free(t);
        if (self.trigger_words.len > 0) gpa.free(self.trigger_words);
        if (self.note.len > 0) gpa.free(self.note);
    }
};

/// Metadata for one image generation model advertised by `GET /capabilities`.
pub const ImageModelInfo = struct {
    id: []u8,
    family: []u8,
    prompt_format: []u8,
    supports_rgba: bool = false,
    supports_denoise: bool = false,
    supports_region: bool = false,
    supports_lora: bool = false,
    default_steps: u32 = 6,
    sizes: []SizePreset = &.{},

    /// Releases all owned strings and size presets.
    pub fn deinit(self: *ImageModelInfo, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.family);
        gpa.free(self.prompt_format);
        for (self.sizes) |*sz| sz.deinit(gpa);
        if (self.sizes.len > 0) gpa.free(self.sizes);
    }
};

/// Parsed capability snapshot from `GET /capabilities`.
pub const CapabilitiesInfo = struct {
    vision: bool = false,
    vision_vqa_score: bool = false,
    image_enabled: bool = false,
    loras_configured: bool = false,
    default_image_model: ?[]u8 = null,
    image_models: []ImageModelInfo = &.{},
    loras: []LoraInfo = &.{},

    /// Releases all owned strings and slices.
    pub fn deinit(self: *CapabilitiesInfo, gpa: Allocator) void {
        if (self.default_image_model) |m| gpa.free(m);
        for (self.image_models) |*im| im.deinit(gpa);
        if (self.image_models.len > 0) gpa.free(self.image_models);
        for (self.loras) |*lr| lr.deinit(gpa);
        if (self.loras.len > 0) gpa.free(self.loras);
        self.* = .{};
    }

    /// Finds an `ImageModelInfo` by `requested_model` (or `default_image_model` when null/`"auto"`).
    pub fn findModel(self: *const CapabilitiesInfo, requested_model: ?[]const u8) ?ImageModelInfo {
        const target = if (requested_model) |rm|
            if (rm.len > 0 and !std.ascii.eqlIgnoreCase(rm, "auto")) rm else (self.default_image_model orelse "")
        else
            (self.default_image_model orelse "");
        for (self.image_models) |im| {
            if (std.ascii.eqlIgnoreCase(im.id, target) or std.ascii.eqlIgnoreCase(im.family, target) or
                (target.len > 0 and im.id.len >= target.len and std.ascii.eqlIgnoreCase(im.id[0..target.len], target)))
            {
                return im;
            }
        }
        return null;
    }

    /// Finds a `LoraInfo` by exact or case-insensitive `id`.
    pub fn findLora(self: *const CapabilitiesInfo, id: []const u8) ?LoraInfo {
        for (self.loras) |l| {
            if (std.ascii.eqlIgnoreCase(l.id, id)) return l;
        }
        return null;
    }

    /// True if at least one configured model advertises `supports_lora == true`.
    pub fn anyLoraModel(self: *const CapabilitiesInfo) bool {
        for (self.image_models) |im| {
            if (im.supports_lora) return true;
        }
        return false;
    }

    /// Returns `true` if `requested_model` (or default when null) advertises `supports_region` (`neutrino#172`).
    pub fn supportsRegionEdit(self: *const CapabilitiesInfo, requested_model: ?[]const u8) bool {
        const im = self.findModel(requested_model) orelse return false;
        return im.supports_region;
    }

    /// Returns `true` if `requested_model` (or default when null) uses Ideogram `"json_bbox"` prompting.
    pub fn isJsonBboxModel(self: *const CapabilitiesInfo, requested_model: ?[]const u8) bool {
        const im = self.findModel(requested_model) orelse return false;
        return std.mem.eql(u8, im.prompt_format, "json_bbox");
    }
};

/// Parses a `GET /capabilities` JSON payload into an owned `CapabilitiesInfo`.
pub fn parseCapabilities(gpa: Allocator, raw_json: []const u8) Allocator.Error!CapabilitiesInfo {
    var out: CapabilitiesInfo = .{};
    errdefer out.deinit(gpa);

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw_json, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    const root = parsed.value.object;

    if (root.get("llm")) |lv| {
        if (lv == .object) {
            if (lv.object.get("vision")) |vv| {
                if (vv == .bool) out.vision = vv.bool;
            }
        }
    }
    if (root.get("vision")) |vv| {
        if (vv == .object) {
            if (vv.object.get("vqa_score")) |sv| {
                if (sv == .bool) out.vision_vqa_score = sv.bool;
            }
        }
    }
    if (root.get("image")) |iv| {
        if (iv == .object) {
            if (iv.object.get("enabled")) |ev| {
                if (ev == .bool) out.image_enabled = ev.bool;
            }
            if (iv.object.get("loras_configured")) |lcv| {
                if (lcv == .bool) out.loras_configured = lcv.bool;
            }
            if (iv.object.get("default_model")) |dm| {
                if (dm == .string and dm.string.len > 0) {
                    out.default_image_model = try gpa.dupe(u8, dm.string);
                }
            }
            if (iv.object.get("loras")) |lv| {
                if (lv == .array) {
                    out.loras = try parseLoraArray(gpa, lv.array.items);
                }
            }
            if (iv.object.get("models")) |mv| {
                if (mv == .array) {
                    var list: std.ArrayList(ImageModelInfo) = .empty;
                    errdefer {
                        for (list.items) |*item| item.deinit(gpa);
                        list.deinit(gpa);
                    }
                    for (mv.array.items) |entry| {
                        if (entry != .object) continue;
                        const eo = entry.object;
                        const id_s = if (eo.get("id")) |v| (if (v == .string) v.string else "") else "";
                        if (id_s.len == 0) continue;
                        const fam_s = if (eo.get("family")) |v| (if (v == .string) v.string else id_s) else id_s;
                        const pf_s = if (eo.get("prompt_format")) |v| (if (v == .string) v.string else "natural_text") else "natural_text";
                        const rgba = if (eo.get("supports_rgba")) |v| (if (v == .bool) v.bool else false) else false;
                        const denoise = if (eo.get("supports_denoise")) |v| (if (v == .bool) v.bool else false) else false;
                        const region = if (eo.get("supports_region")) |v| (if (v == .bool) v.bool else false) else false;
                        const sup_lora = if (eo.get("supports_lora")) |v| (if (v == .bool) v.bool else false) else false;
                        const steps: u32 = if (eo.get("default_steps")) |v|
                            (if (v == .integer and v.integer > 0) @intCast(v.integer) else 6)
                        else
                            6;
                        const id_dup = try gpa.dupe(u8, id_s);
                        errdefer gpa.free(id_dup);
                        const fam_dup = try gpa.dupe(u8, fam_s);
                        errdefer gpa.free(fam_dup);
                        const pf_dup = try gpa.dupe(u8, pf_s);
                        errdefer gpa.free(pf_dup);
                        const sizes: []SizePreset = if (eo.get("sizes")) |szv|
                            (if (szv == .array) try parseSizesArray(gpa, szv.array.items) else &.{})
                        else
                            &.{};
                        errdefer {
                            for (sizes) |*sz| sz.deinit(gpa);
                            if (sizes.len > 0) gpa.free(sizes);
                        }
                        try list.append(gpa, .{
                            .id = id_dup,
                            .family = fam_dup,
                            .prompt_format = pf_dup,
                            .supports_rgba = rgba,
                            .supports_denoise = denoise,
                            .supports_region = region,
                            .supports_lora = sup_lora,
                            .default_steps = steps,
                            .sizes = sizes,
                        });
                    }
                    out.image_models = try list.toOwnedSlice(gpa);
                }
            }
        }
    }
    return out;
}

fn parseLoraArray(gpa: Allocator, items: []const std.json.Value) Allocator.Error![]LoraInfo {
    var list: std.ArrayList(LoraInfo) = .empty;
    errdefer {
        for (list.items) |*l| l.deinit(gpa);
        list.deinit(gpa);
    }
    for (items) |entry| {
        if (entry == .string and entry.string.len > 0) {
            const id_dup = try gpa.dupe(u8, entry.string);
            errdefer gpa.free(id_dup);
            const title_dup = try gpa.dupe(u8, entry.string);
            errdefer gpa.free(title_dup);
            try list.append(gpa, .{ .id = id_dup, .title = title_dup });
        } else if (entry == .object) {
            const eo = entry.object;
            const id_s = if (eo.get("id")) |v| (if (v == .string) v.string else "") else "";
            if (id_s.len == 0) continue;
            const title_s = if (eo.get("title")) |v| (if (v == .string and v.string.len > 0) v.string else id_s) else id_s;
            const fam_s = if (eo.get("family")) |v| (if (v == .string) v.string else "") else "";
            const note_s = if (eo.get("note")) |v| (if (v == .string) v.string else "") else "";
            const def_str: f32 = if (eo.get("default_strength")) |v| switch (v) {
                .float => |f| @floatCast(f),
                .integer => |n| @floatFromInt(n),
                else => 1.0,
            } else 1.0;

            var info: LoraInfo = .{
                .id = try gpa.dupe(u8, id_s),
                .title = try gpa.dupe(u8, title_s),
                .default_strength = def_str,
            };
            errdefer info.deinit(gpa);
            if (fam_s.len > 0) info.family = try gpa.dupe(u8, fam_s);
            if (note_s.len > 0) info.note = try gpa.dupe(u8, note_s);
            if (eo.get("models")) |mv| {
                if (mv == .array) info.models = try dupStringArray(gpa, mv.array.items);
            }
            if (eo.get("trigger_words")) |tv| {
                if (tv == .array) info.trigger_words = try dupStringArray(gpa, tv.array.items);
            }
            try list.append(gpa, info);
        }
    }
    return list.toOwnedSlice(gpa);
}

fn parseSizesArray(gpa: Allocator, items: []const std.json.Value) Allocator.Error![]SizePreset {
    var list: std.ArrayList(SizePreset) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(gpa);
        list.deinit(gpa);
    }
    for (items) |entry| {
        if (entry != .object) continue;
        const eo = entry.object;
        const asp = if (eo.get("aspect")) |v| (if (v == .string) v.string else "") else "";
        const tier = if (eo.get("tier")) |v| (if (v == .string) v.string else "full") else "full";
        const w: u32 = if (eo.get("width")) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else 0) else 0;
        const h: u32 = if (eo.get("height")) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else 0) else 0;
        if (asp.len == 0 or w == 0 or h == 0) continue;
        const steps: ?u32 = if (eo.get("steps")) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else null) else null;
        const asp_dup = try gpa.dupe(u8, asp);
        errdefer gpa.free(asp_dup);
        const tier_dup = try gpa.dupe(u8, tier);
        errdefer gpa.free(tier_dup);
        try list.append(gpa, .{ .aspect = asp_dup, .tier = tier_dup, .width = w, .height = h, .steps = steps });
    }
    return list.toOwnedSlice(gpa);
}

fn dupStringArray(gpa: Allocator, items: []const std.json.Value) Allocator.Error![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| gpa.free(s);
        list.deinit(gpa);
    }
    for (items) |it| {
        if (it == .string and it.string.len > 0) {
            try list.append(gpa, try gpa.dupe(u8, it.string));
        }
    }
    return list.toOwnedSlice(gpa);
}

/// Errors returned by `Backend` calls.
pub const BackendError = error{
    OutOfMemory,
    DaemonError,
    NotFound,
};

/// Vtable interface for `tau daemon` media & artifact calls (implemented by
/// `HttpBackend` in production and mock backends in unit tests).
pub const Backend = struct {
    ctx: *anyopaque,
    postImageFn: *const fn (ctx: *anyopaque, gpa: Allocator, is_edit: bool, json_body: []const u8) BackendError![]u8,
    postVisionScoreFn: *const fn (ctx: *anyopaque, gpa: Allocator, json_body: []const u8) BackendError![]u8,
    completeFn: *const fn (ctx: *anyopaque, gpa: Allocator, req: protocol.CompleteRequest) BackendError![]u8,
    putArtifactFn: *const fn (ctx: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) BackendError!void,
    getArtifactFn: *const fn (ctx: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8) BackendError![]u8,
    listArtifactsFn: *const fn (ctx: *anyopaque, gpa: Allocator, sid: []const u8) BackendError![]u8,

    /// Calls `POST /v1/images/{generations,edits}` via `tau daemon`.
    pub fn postImage(self: Backend, gpa: Allocator, is_edit: bool, json_body: []const u8) BackendError![]u8 {
        return self.postImageFn(self.ctx, gpa, is_edit, json_body);
    }

    /// Calls `POST /v1/vision/score` via `tau daemon`.
    pub fn postVisionScore(self: Backend, gpa: Allocator, json_body: []const u8) BackendError![]u8 {
        return self.postVisionScoreFn(self.ctx, gpa, json_body);
    }

    /// Calls stateless ephemeral 1-shot `POST /complete` via `tau daemon` and returns assistant content.
    pub fn complete(self: Backend, gpa: Allocator, req: protocol.CompleteRequest) BackendError![]u8 {
        return self.completeFn(self.ctx, gpa, req);
    }

    /// Uploads a binary/JSON artifact via `PUT /sessions/:id/artifacts/<rel>`.
    pub fn putArtifact(self: Backend, gpa: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) BackendError!void {
        return self.putArtifactFn(self.ctx, gpa, sid, rel, bytes);
    }

    /// Downloads a binary/JSON artifact via `GET /sessions/:id/artifacts/<rel>`.
    pub fn getArtifact(self: Backend, gpa: Allocator, sid: []const u8, rel: []const u8) BackendError![]u8 {
        return self.getArtifactFn(self.ctx, gpa, sid, rel);
    }

    /// Fetches the artifact listing JSON via `GET /sessions/:id/artifacts`.
    pub fn listArtifacts(self: Backend, gpa: Allocator, sid: []const u8) BackendError![]u8 {
        return self.listArtifactsFn(self.ctx, gpa, sid);
    }
};

/// Production HTTP/1.1 backend talking to `tau daemon` over Unix socket or TCP.
pub const HttpBackend = struct {
    io: std.Io,
    endpoint: protocol.Endpoint,

    /// Returns a `Backend` handle backed by this `HttpBackend`.
    pub fn backend(self: *HttpBackend) Backend {
        return .{
            .ctx = self,
            .postImageFn = postImageImpl,
            .postVisionScoreFn = postVisionScoreImpl,
            .completeFn = completeImpl,
            .putArtifactFn = putArtifactImpl,
            .getArtifactFn = getArtifactImpl,
            .listArtifactsFn = listArtifactsImpl,
        };
    }

    /// Fetches and parses `GET /capabilities` from `tau daemon`.
    pub fn fetchCapabilities(self: *const HttpBackend, gpa: Allocator) Allocator.Error!CapabilitiesInfo {
        var resp = http.requestJson(gpa, self.io, self.endpoint, "GET", "/capabilities", null) catch return .{};
        defer resp.deinit(gpa);
        if (resp.status >= 400) return .{};
        return parseCapabilities(gpa, resp.body);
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

    fn postImageImpl(ctx: *anyopaque, gpa: Allocator, is_edit: bool, json_body: []const u8) BackendError![]u8 {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = if (is_edit) "/v1/images/edits" else "/v1/images/generations";
        var resp = http.requestJsonLimited(gpa, self.io, self.endpoint, "POST", path, json_body, max_image_response_bytes) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.DaemonError;
        };
        if (resp.status >= 400) {
            const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') return resp.body;
            resp.deinit(gpa);
            return error.DaemonError;
        }
        return resp.body;
    }

    fn postVisionScoreImpl(ctx: *anyopaque, gpa: Allocator, json_body: []const u8) BackendError![]u8 {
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

    fn completeImpl(ctx: *anyopaque, gpa: Allocator, req: protocol.CompleteRequest) BackendError![]u8 {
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
        return gpa.dupe(u8, parsed.value.content);
    }

    fn putArtifactImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) BackendError!void {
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

    fn getArtifactImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8) BackendError![]u8 {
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

    fn listArtifactsImpl(ctx: *anyopaque, gpa: Allocator, sid: []const u8) BackendError![]u8 {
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
};

test "parseCapabilities extracts dual image models, vqa_score, and json_bbox format" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"llm":{"model":"qwen4","vision":true},"vision":{"vqa_score":true},
        \\"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_denoise":true,"default_steps":6},
        \\{"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_denoise":false,"default_steps":12}
        \\]}}
    ;
    var caps = try parseCapabilities(gpa, raw);
    defer caps.deinit(gpa);
    try std.testing.expect(caps.vision);
    try std.testing.expect(caps.vision_vqa_score);
    try std.testing.expect(caps.image_enabled);
    try std.testing.expectEqualStrings("qwen-image-2.1-turbo", caps.default_image_model.?);
    try std.testing.expect(!caps.isJsonBboxModel(null));
    try std.testing.expect(caps.isJsonBboxModel("ideogram-4.6"));
    try std.testing.expect(caps.isJsonBboxModel("ideogram"));
}
