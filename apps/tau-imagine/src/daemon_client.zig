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

/// Optional denoising steps range required by a LoRA (`min == max` for a fixed value, `#92`).
pub const StepsRange = struct {
    min: u32,
    max: u32,
    usual: ?u32 = null,
};

/// Optional CFG / guidance range required by a LoRA (`min == max` for a fixed value, `#92`).
pub const GuidanceRange = struct {
    min: f32,
    max: f32,
    usual: ?f32 = null,
};

/// Metadata for one image LoRA advertised by `GET /image-loras` or `GET /v1/images/loras` (`#60`, `#69`, `#92`).
pub const LoraInfo = struct {
    id: []u8,
    title: []u8,
    family: []u8 = &.{},
    models: [][]u8 = &.{},
    trigger_words: [][]u8 = &.{},
    note: []u8 = &.{},
    about: []u8 = &.{},
    /// Optional on-disk path returned by `GET /image-loras?all=1` (CLI display only; never injected in prompts, `#75`).
    file: []u8 = &.{},
    default_strength: f32 = 1.0,
    strength_min: f32 = 0.0,
    strength_max: f32 = 1.5,
    by_itself: bool = false,
    offered: bool = true,
    missing: bool = false,
    /// Optional user-accepted steps range from `GET /image-loras` (`#92`, never auto-filled from `suggests`).
    steps: ?StepsRange = null,
    /// Optional user-accepted guidance range from `GET /image-loras` (`#92`, never auto-filled from `suggests`).
    guidance: ?GuidanceRange = null,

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
        if (self.about.len > 0) gpa.free(self.about);
        if (self.file.len > 0) gpa.free(self.file);
    }
};

/// Model-announced resolution constraints (`neutrino#177` / `#63`).
pub const SizeConstraints = struct {
    multiple: u32 = 16,
    min_side: u32 = 256,
    max_side: u32 = 2048,
    max_pixels: u64 = 4_194_304,
    /// Optional VRAM-adjusted current pixel ceiling advertised by Neutrino (`#97`).
    max_pixels_now: ?u64 = null,
    /// Optional VRAM-adjusted current pixel ceiling for edits (`neutrino#182`, `#101`).
    max_pixels_now_edit: ?u64 = null,
    max_ratio: f64 = 6.0,
    default_w: u32 = 1024,
    default_h: u32 = 1024,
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
    steps_min: ?u32 = null,
    steps_max: ?u32 = null,
    default_guidance: ?f32 = null,
    guidance_min: ?f32 = null,
    guidance_max: ?f32 = null,
    has_sizes: bool = false,
    constraints: SizeConstraints = .{},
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
    image_step_events: bool = false,
    image_previews: bool = false,
    image_region_edit: bool = false,
    loras_configured: bool = false,
    /// When `true`, `loras` came from daemon `GET /image-loras` (opt-in list; empty means none offered, `#69`).
    offered_loras_enforced: bool = false,
    default_image_model: ?[]u8 = null,
    image_models: []ImageModelInfo = &.{},
    loras: []LoraInfo = &.{},
    /// Full catalogue (`GET /image-loras?all=1`) retained ONLY so `refine_image` can redraw
    /// old sessions whose LoRA was later hidden (`#69.7`).
    catalogue_loras: []LoraInfo = &.{},

    /// Releases all owned strings and slices.
    pub fn deinit(self: *CapabilitiesInfo, gpa: Allocator) void {
        if (self.default_image_model) |m| gpa.free(m);
        for (self.image_models) |*im| im.deinit(gpa);
        if (self.image_models.len > 0) gpa.free(self.image_models);
        for (self.loras) |*lr| lr.deinit(gpa);
        if (self.loras.len > 0) gpa.free(self.loras);
        for (self.catalogue_loras) |*lr| lr.deinit(gpa);
        if (self.catalogue_loras.len > 0) gpa.free(self.catalogue_loras);
        self.* = .{};
    }

    /// Returns `true` when `id` exactly matches the `id` of a served image model (case-sensitive, `#94`).
    pub fn hasExactModelId(self: *const CapabilitiesInfo, id: []const u8) bool {
        if (id.len == 0) return false;
        for (self.image_models) |im| {
            if (std.mem.eql(u8, im.id, id)) return true;
        }
        return false;
    }

    /// Finds an `ImageModelInfo` by `requested_model` (or `default_image_model` when null/`"auto"`).
    /// Searches exact `id` across the full list first, then exact `family`, then `id` prefix (`#94`).
    pub fn findModel(self: *const CapabilitiesInfo, requested_model: ?[]const u8) ?ImageModelInfo {
        const target = if (requested_model) |rm|
            if (rm.len > 0 and !std.ascii.eqlIgnoreCase(rm, "auto")) rm else (self.default_image_model orelse "")
        else
            (self.default_image_model orelse "");
        if (target.len == 0) return null;
        for (self.image_models) |im| {
            if (std.mem.eql(u8, im.id, target)) return im;
        }
        for (self.image_models) |im| {
            if (std.ascii.eqlIgnoreCase(im.id, target)) return im;
        }
        for (self.image_models) |im| {
            if (std.ascii.eqlIgnoreCase(im.family, target)) return im;
        }
        for (self.image_models) |im| {
            if (im.id.len >= target.len and std.ascii.eqlIgnoreCase(im.id[0..target.len], target)) {
                return im;
            }
        }
        return null;
    }

    /// Finds an offered, non-missing `LoraInfo` by exact or case-insensitive `id`.
    pub fn findLora(self: *const CapabilitiesInfo, id: []const u8) ?LoraInfo {
        for (self.loras) |l| {
            if (!l.offered or l.missing) continue;
            if (std.ascii.eqlIgnoreCase(l.id, id)) return l;
        }
        return null;
    }

    /// Finds a `LoraInfo` in offered list first, then in full catalogue (used ONLY by `refine_image`
    /// so old sessions using a LoRA since hidden can still be redrawn, `#69.7`).
    pub fn findAnyLora(self: *const CapabilitiesInfo, id: []const u8) ?LoraInfo {
        if (self.findLora(id)) |l| return l;
        for (self.catalogue_loras) |l| {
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

    /// Returns `true` if `image.region_edit` (global capability) or the model advertises region edit (`#63`).
    pub fn supportsRegionEdit(self: *const CapabilitiesInfo, requested_model: ?[]const u8) bool {
        if (self.image_region_edit) return true;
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
            if (iv.object.get("step_events")) |sev| {
                if (sev == .bool) out.image_step_events = sev.bool;
            }
            if (iv.object.get("previews")) |pv| {
                if (pv == .bool) out.image_previews = pv.bool;
            }
            if (iv.object.get("region_edit")) |rv| {
                if (rv == .bool) out.image_region_edit = rv.bool;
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
                        var steps: u32 = if (eo.get("default_steps")) |v|
                            (if (v == .integer and v.integer > 0) @intCast(v.integer) else 6)
                        else
                            6;
                        var steps_min: ?u32 = if (eo.get("min_steps")) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else null) else null;
                        var steps_max: ?u32 = if (eo.get("max_steps")) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else null) else null;
                        if (eo.get("steps")) |sv| if (sv == .object) {
                            if (sv.object.get("default")) |v| if (v == .integer and v.integer > 0) {
                                steps = @intCast(v.integer);
                            };
                            if (sv.object.get("min")) |v| if (v == .integer and v.integer > 0) {
                                steps_min = @intCast(v.integer);
                            };
                            if (sv.object.get("max")) |v| if (v == .integer and v.integer > 0) {
                                steps_max = @intCast(v.integer);
                            };
                        };
                        var def_guid: ?f32 = jsonOptF32(eo.get("default_guidance"));
                        var guid_min: ?f32 = jsonOptF32(eo.get("min_guidance"));
                        var guid_max: ?f32 = jsonOptF32(eo.get("max_guidance"));
                        if (eo.get("guidance")) |gv| if (gv == .object) {
                            if (jsonOptF32(gv.object.get("default"))) |f| def_guid = f;
                            if (jsonOptF32(gv.object.get("min"))) |f| guid_min = f;
                            if (jsonOptF32(gv.object.get("max"))) |f| guid_max = f;
                        };
                        const id_dup = try gpa.dupe(u8, id_s);
                        errdefer gpa.free(id_dup);
                        const fam_dup = try gpa.dupe(u8, fam_s);
                        errdefer gpa.free(fam_dup);
                        const pf_dup = try gpa.dupe(u8, pf_s);
                        errdefer gpa.free(pf_dup);
                        var has_sizes = false;
                        var constraints: SizeConstraints = .{};
                        const sizes: []SizePreset = if (eo.get("sizes")) |szv| switch (szv) {
                            .object => |so| blk: {
                                has_sizes = true;
                                constraints = parseSizeConstraints(so);
                                if (so.get("presets")) |pv| {
                                    if (pv == .array) break :blk try parseSizesArray(gpa, pv.array.items);
                                }
                                break :blk &.{};
                            },
                            .array => |arr| blk: {
                                has_sizes = arr.items.len > 0;
                                break :blk try parseSizesArray(gpa, arr.items);
                            },
                            else => &.{},
                        } else &.{};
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
                            .steps_min = steps_min,
                            .steps_max = steps_max,
                            .default_guidance = def_guid,
                            .guidance_min = guid_min,
                            .guidance_max = guid_max,
                            .has_sizes = has_sizes,
                            .constraints = constraints,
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

/// Parses a `GET /v1/images/loras` JSON payload (`{"loras":[...]}`) into an owned `[]LoraInfo` (`#63`).
pub fn parseLorasJson(gpa: Allocator, raw_json: []const u8) Allocator.Error![]LoraInfo {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw_json, .{}) catch return &.{};
    defer parsed.deinit();
    if (parsed.value == .array) return parseLoraArray(gpa, parsed.value.array.items);
    if (parsed.value != .object) return &.{};
    if (parsed.value.object.get("loras")) |lv| {
        if (lv == .array) return parseLoraArray(gpa, lv.array.items);
    }
    return &.{};
}

/// Replaces `caps.loras` with the detailed catalogue returned by `GET /v1/images/loras` when non-empty (`#63`).
pub fn mergeLorasCatalogue(gpa: Allocator, caps: *CapabilitiesInfo, raw_loras_json: []const u8) Allocator.Error!void {
    const detailed = try parseLorasJson(gpa, raw_loras_json);
    if (detailed.len == 0) return;
    for (caps.loras) |*old| old.deinit(gpa);
    if (caps.loras.len > 0) gpa.free(caps.loras);
    caps.loras = detailed;
    caps.loras_configured = true;
}

/// Replaces `caps.loras` with the daemon's curated `GET /image-loras` offered list (`#69`).
/// ALWAYS replaces even when empty (`[]` means zero LoRAs are offered).
pub fn replaceOfferedLoras(gpa: Allocator, caps: *CapabilitiesInfo, raw_offered_json: []const u8) Allocator.Error!void {
    const offered = try parseLorasJson(gpa, raw_offered_json);
    for (caps.loras) |*old| old.deinit(gpa);
    if (caps.loras.len > 0) gpa.free(caps.loras);
    caps.loras = offered;
    caps.offered_loras_enforced = true;
}

/// Populates `caps.catalogue_loras` from `GET /image-loras?all=1` (used ONLY by `refine_image` legacy fallback, `#69.7`).
pub fn replaceCatalogueLoras(gpa: Allocator, caps: *CapabilitiesInfo, raw_all_json: []const u8) Allocator.Error!void {
    const all = try parseLorasJson(gpa, raw_all_json);
    for (caps.catalogue_loras) |*old| old.deinit(gpa);
    if (caps.catalogue_loras.len > 0) gpa.free(caps.catalogue_loras);
    caps.catalogue_loras = all;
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
            const about_s = if (eo.get("about")) |v| (if (v == .string) v.string else "") else "";
            const file_s = if (eo.get("file")) |v| (if (v == .string) v.string else "") else "";
            const by_itself = if (eo.get("by_itself")) |v| (if (v == .bool) v.bool else false) else false;
            const offered = if (eo.get("offered")) |v| (if (v == .bool) v.bool else true) else true;
            const missing = if (eo.get("missing")) |v| (if (v == .bool) v.bool else false) else false;
            var def_str: f32 = 1.0;
            var min_str: f32 = 0.0;
            var max_str: f32 = 1.5;
            if (eo.get("strength")) |sv| {
                if (sv == .object) {
                    if (sv.object.get("default")) |dv| {
                        def_str = switch (dv) {
                            .float => |f| @floatCast(f),
                            .integer => |n| @floatFromInt(n),
                            else => 1.0,
                        };
                    }
                    if (sv.object.get("min")) |mv| {
                        min_str = switch (mv) {
                            .float => |f| @floatCast(f),
                            .integer => |n| @floatFromInt(n),
                            else => 0.0,
                        };
                    }
                    if (sv.object.get("max")) |xv| {
                        max_str = switch (xv) {
                            .float => |f| @floatCast(f),
                            .integer => |n| @floatFromInt(n),
                            else => 1.5,
                        };
                    }
                } else if (sv == .float) {
                    def_str = @floatCast(sv.float);
                } else if (sv == .integer) {
                    def_str = @floatFromInt(sv.integer);
                }
            } else if (eo.get("default_strength")) |v| {
                def_str = switch (v) {
                    .float => |f| @floatCast(f),
                    .integer => |n| @floatFromInt(n),
                    else => 1.0,
                };
            }

            var info: LoraInfo = .{
                .id = try gpa.dupe(u8, id_s),
                .title = try gpa.dupe(u8, title_s),
                .default_strength = def_str,
                .strength_min = min_str,
                .strength_max = max_str,
                .by_itself = by_itself,
                .offered = offered,
                .missing = missing,
                .steps = parseLoraStepsRange(eo.get("steps")),
                .guidance = parseLoraGuidanceRange(eo.get("guidance")),
            };
            errdefer info.deinit(gpa);
            if (fam_s.len > 0) info.family = try gpa.dupe(u8, fam_s);
            if (note_s.len > 0) info.note = try gpa.dupe(u8, note_s);
            if (about_s.len > 0) info.about = try gpa.dupe(u8, about_s);
            if (file_s.len > 0) info.file = try gpa.dupe(u8, file_s);
            if (eo.get("models")) |mv| {
                if (mv == .array) info.models = try dupStringArray(gpa, mv.array.items);
            }
            if (eo.get("triggers")) |tv| {
                if (tv == .array) info.trigger_words = try dupStringArray(gpa, tv.array.items);
            } else if (eo.get("trigger_words")) |tv| {
                if (tv == .array) info.trigger_words = try dupStringArray(gpa, tv.array.items);
            }
            try list.append(gpa, info);
        }
    }
    return list.toOwnedSlice(gpa);
}

fn jsonOptF32(v_opt: ?std.json.Value) ?f32 {
    const v = v_opt orelse return null;
    return switch (v) {
        .float => |f| if (std.math.isFinite(f)) @floatCast(f) else null,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn parseLoraStepsRange(v_opt: ?std.json.Value) ?StepsRange {
    const v = v_opt orelse return null;
    if (v != .object) return null;
    const min_v = v.object.get("min") orelse return null;
    const max_v = v.object.get("max") orelse return null;
    if (min_v != .integer or max_v != .integer) return null;
    if (min_v.integer < 1 or max_v.integer < min_v.integer) return null;
    const usual_opt: ?u32 = if (v.object.get("usual")) |uv|
        (if (uv == .integer and uv.integer >= min_v.integer and uv.integer <= max_v.integer) @intCast(uv.integer) else null)
    else
        null;
    return .{ .min = @intCast(min_v.integer), .max = @intCast(max_v.integer), .usual = usual_opt };
}

fn parseLoraGuidanceRange(v_opt: ?std.json.Value) ?GuidanceRange {
    const v = v_opt orelse return null;
    if (v != .object) return null;
    const min_f = jsonOptF32(v.object.get("min")) orelse return null;
    const max_f = jsonOptF32(v.object.get("max")) orelse return null;
    if (min_f < 0.0 or max_f < min_f) return null;
    const usual_opt: ?f32 = if (jsonOptF32(v.object.get("usual"))) |uf|
        (if (uf >= min_f and uf <= max_f) uf else null)
    else
        null;
    return .{ .min = min_f, .max = max_f, .usual = usual_opt };
}

fn parseSizeConstraints(so: std.json.ObjectMap) SizeConstraints {
    var c: SizeConstraints = .{};
    if (so.get("multiple")) |v| if (v == .integer and v.integer > 0) {
        c.multiple = @intCast(v.integer);
    };
    if (so.get("min_side")) |v| if (v == .integer and v.integer > 0) {
        c.min_side = @intCast(v.integer);
    };
    if (so.get("max_side")) |v| if (v == .integer and v.integer > 0) {
        c.max_side = @intCast(v.integer);
    };
    if (so.get("max_pixels")) |v| if (v == .integer and v.integer > 0) {
        c.max_pixels = @intCast(v.integer);
    };
    if (so.get("max_pixels_now")) |v| if (v == .integer and v.integer > 0) {
        c.max_pixels_now = @intCast(v.integer);
    };
    if (so.get("max_pixels_now_edit")) |v| if (v == .integer and v.integer > 0) {
        c.max_pixels_now_edit = @intCast(v.integer);
    };
    if (so.get("max_ratio")) |v| switch (v) {
        .float => |f| if (f > 0) {
            c.max_ratio = f;
        },
        .integer => |n| if (n > 0) {
            c.max_ratio = @floatFromInt(n);
        },
        else => {},
    };
    if (so.get("default")) |dv| if (dv == .object) {
        if (dv.object.get("w") orelse dv.object.get("width")) |wv| if (wv == .integer and wv.integer > 0) {
            c.default_w = @intCast(wv.integer);
        };
        if (dv.object.get("h") orelse dv.object.get("height")) |hv| if (hv == .integer and hv.integer > 0) {
            c.default_h = @intCast(hv.integer);
        };
    };
    return c;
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
        const w_val = eo.get("w") orelse eo.get("width");
        const h_val = eo.get("h") orelse eo.get("height");
        const w: u32 = if (w_val) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else 0) else 0;
        const h: u32 = if (h_val) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else 0) else 0;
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

/// Appends `"stream":true`, optional `"preview":"auto"`, `"session_id"`, and `"call_id"`
/// onto an outgoing `/v1/images/*` JSON request object when the daemon advertises `step_events` (`#66`).
pub fn appendImageStreamFields(
    gpa: Allocator,
    body: *std.ArrayList(u8),
    caps: *const CapabilitiesInfo,
    sid: []const u8,
    call_id_opt: ?[]const u8,
) Allocator.Error!void {
    if (!caps.image_step_events) return;
    try body.appendSlice(gpa, ",\"stream\":true");
    if (caps.image_previews) {
        try body.appendSlice(gpa, ",\"preview\":\"auto\"");
    }
    if (sid.len > 0) {
        try body.appendSlice(gpa, ",\"session_id\":");
        try protocol.appendJsonString(gpa, body, sid);
    }
    if (call_id_opt) |cid| {
        if (cid.len > 0) {
            try body.appendSlice(gpa, ",\"call_id\":");
            try protocol.appendJsonString(gpa, body, cid);
        }
    }
}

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

    /// Fetches and parses `GET /capabilities`, then loads curated offered LoRAs strictly
    /// from `tau daemon`'s `GET /image-loras` (and `?all=1` for `refine_image` legacy fallback, `#69`).
    pub fn fetchCapabilities(self: *const HttpBackend, gpa: Allocator) Allocator.Error!CapabilitiesInfo {
        var resp = http.requestJson(gpa, self.io, self.endpoint, "GET", "/capabilities", null) catch return .{};
        defer resp.deinit(gpa);
        if (resp.status >= 400) return .{};
        var caps = try parseCapabilities(gpa, resp.body);
        errdefer caps.deinit(gpa);
        if (http.requestJson(gpa, self.io, self.endpoint, "GET", "/image-loras", null)) |lresp_val| {
            var lresp = lresp_val;
            defer lresp.deinit(gpa);
            if (lresp.status >= 200 and lresp.status < 300) {
                try replaceOfferedLoras(gpa, &caps, lresp.body);
            }
        } else |err| {
            std.log.scoped(.imagine).debug("GET /image-loras skipped: {t}", .{err});
        }
        if (http.requestJson(gpa, self.io, self.endpoint, "GET", "/image-loras?all=1", null)) |aresp_val| {
            var aresp = aresp_val;
            defer aresp.deinit(gpa);
            if (aresp.status >= 200 and aresp.status < 300) {
                try replaceCatalogueLoras(gpa, &caps, aresp.body);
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

    fn postImageImpl(ctx: *anyopaque, gpa: Allocator, is_edit: bool, json_body: []const u8) BackendError![]u8 {
        const self: *HttpBackend = @ptrCast(@alignCast(ctx));
        const path = if (is_edit) "/v1/images/edits" else "/v1/images/generations";
        var resp = http.requestJsonLimited(gpa, self.io, self.endpoint, "POST", path, json_body, max_image_response_bytes) catch |err| {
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
