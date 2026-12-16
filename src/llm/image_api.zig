//! Upstream `neutrino-serve` capability discovery (`GET /v1/capabilities`) and
//! image generation/editing HTTP helpers (`POST /v1/images/{generations,edits}`) (`tau#12`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Maximum response body accepted from `/v1/images/*` (64 MiB for multi-seed base64 PNGs).
pub const max_image_response_bytes: usize = 64 << 20;

/// Metadata for one image generation model advertised by `GET /v1/capabilities`.
pub const ImageModelInfo = struct {
    id: []u8,
    family: []u8,
    prompt_format: []u8,
    supports_rgba: bool = false,
    supports_denoise: bool = false,
    default_steps: u32 = 6,

    /// Releases all owned strings.
    pub fn deinit(self: *ImageModelInfo, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.family);
        gpa.free(self.prompt_format);
    }
};

/// Parsed capability snapshot from `GET /v1/capabilities`.
pub const CapabilitiesInfo = struct {
    vision: bool = false,
    vision_vqa_score: bool = false,
    image_enabled: bool = false,
    default_image_model: ?[]u8 = null,
    image_models: []ImageModelInfo = &.{},

    /// Releases all owned strings and slices.
    pub fn deinit(self: *CapabilitiesInfo, gpa: Allocator) void {
        if (self.default_image_model) |m| gpa.free(m);
        for (self.image_models) |*im| im.deinit(gpa);
        if (self.image_models.len > 0) gpa.free(self.image_models);
        self.* = .{};
    }

    /// Returns `true` if `model_id` (or default when null) uses Ideogram `"json_bbox"` prompting.
    pub fn isJsonBboxModel(self: *const CapabilitiesInfo, requested_model: ?[]const u8) bool {
        const target = if (requested_model) |rm|
            if (rm.len > 0 and !std.ascii.eqlIgnoreCase(rm, "auto")) rm else (self.default_image_model orelse "")
        else
            (self.default_image_model orelse "");
        for (self.image_models) |im| {
            if (std.ascii.eqlIgnoreCase(im.id, target) or std.ascii.eqlIgnoreCase(im.family, target) or
                (target.len > 0 and im.id.len >= target.len and std.ascii.eqlIgnoreCase(im.id[0..target.len], target)))
            {
                return std.mem.eql(u8, im.prompt_format, "json_bbox");
            }
        }
        return false;
    }
};

/// Parses a `GET /v1/capabilities` JSON payload into an owned `CapabilitiesInfo`.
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
            if (iv.object.get("default_model")) |dm| {
                if (dm == .string and dm.string.len > 0) {
                    out.default_image_model = try gpa.dupe(u8, dm.string);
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
                        try list.append(gpa, .{
                            .id = id_dup,
                            .family = fam_dup,
                            .prompt_format = pf_dup,
                            .supports_rgba = rgba,
                            .supports_denoise = denoise,
                            .default_steps = steps,
                        });
                    }
                    out.image_models = try list.toOwnedSlice(gpa);
                }
            }
        }
    }
    return out;
}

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

/// Issues `POST /v1/vision/score` (1-pass `VQAScore` on resident Qwen4-35B-A3B, `neutrino#113`).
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

test "parseCapabilities extracts dual image models and json_bbox format" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"llm":{"model":"qwen4","vision":true},"vision":{"vqa_score":false},
        \\"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\{"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_denoise":false,"default_steps":6},
        \\{"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_denoise":false,"default_steps":12}
        \\]}}
    ;
    var caps = try parseCapabilities(gpa, raw);
    defer caps.deinit(gpa);
    try std.testing.expect(caps.vision);
    try std.testing.expect(caps.image_enabled);
    try std.testing.expectEqualStrings("qwen-image-2.1-turbo", caps.default_image_model.?);
    try std.testing.expectEqual(@as(usize, 2), caps.image_models.len);
    try std.testing.expect(!caps.isJsonBboxModel(null));
    try std.testing.expect(caps.isJsonBboxModel("ideogram-4.6"));
    try std.testing.expect(caps.isJsonBboxModel("ideogram"));
}
