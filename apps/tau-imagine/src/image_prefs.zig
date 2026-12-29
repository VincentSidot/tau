//! User-chosen image format, size tier, model, quality, transparency, seed, and
//! LoRA preferences, built-in aspect/tier preset table, pre-turn validation,
//! trigger-word injection, and reproducible request reconstruction (`#60`).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
/// Image LoRA `steps` / `guidance` range intersection and draw-parameter resolution (`#92`).
pub const lora_ranges = @import("lora_ranges.zig");

const Allocator = std.mem.Allocator;

/// Single LoRA selection in user `image.loras` or tool arguments.
/// `strength == null` resolves to the user's configured default for that LoRA (`#69.7`), never hardcoded `1.0`.
pub const LoraRef = struct {
    id: []const u8,
    strength: ?f32 = null,

    /// Returns explicit strength when specified, else the LoRA's configured default (`#69.7`).
    pub fn effectiveStrength(self: LoraRef, caps: *const dc.CapabilitiesInfo) f32 {
        if (self.strength) |s| return s;
        if (caps.findAnyLora(self.id)) |info| return info.default_strength;
        return 1.0;
    }
};

/// Durable LoRA entry persisted inside `iters/iter_NN.json` and `image_version` events (`#60`).
pub const VersionLora = struct {
    id: []const u8,
    title: []const u8 = "",
    strength: f32 = 1.0,
};

/// User-chosen image orders persisted in `plan.json` (`#60`, `#63`, `#92`).
/// Absent or `"auto"` fields let the director choose; explicit values are hard orders.
pub const ImagePrefs = struct {
    model: ?[]const u8 = null,
    aspect: ?[]const u8 = null,
    tier: ?[]const u8 = null,
    megapixels: ?f64 = null,
    quality: ?[]const u8 = null,
    transparent: ?bool = null,
    seed: ?u64 = null,
    steps: ?u32 = null,
    guidance: ?f32 = null,
    loras: ?[]const LoraRef = null,

    /// True if every field is absent / `"auto"`.
    pub fn isEmpty(self: ImagePrefs) bool {
        return !isExplicit(self.model) and
            !isExplicit(self.aspect) and
            !isExplicit(self.tier) and
            self.megapixels == null and
            !isExplicit(self.quality) and
            self.transparent == null and
            self.seed == null and
            self.steps == null and
            self.guidance == null and
            self.loras == null;
    }
};

/// Arena-owned `ImagePrefs`.
pub const OwnedImagePrefs = struct {
    arena: std.heap.ArenaAllocator,
    prefs: ImagePrefs = .{},

    /// Releases all owned strings and LoRA slices.
    pub fn deinit(self: *OwnedImagePrefs) void {
        self.arena.deinit();
    }
};

/// Returns `true` when `opt` is a non-empty string other than `"auto"`.
pub fn isExplicit(opt: ?[]const u8) bool {
    const s = opt orelse return false;
    const t = std.mem.trim(u8, s, " \t\r\n");
    return t.len > 0 and !std.ascii.eqlIgnoreCase(t, "auto");
}

/// Resolved pixel dimensions and optional step count for one `(aspect, tier)` pair.
pub const ResolvedSize = struct {
    aspect: []const u8,
    tier: []const u8,
    width: u32,
    height: u32,
    steps: ?u32 = null,
};

/// Built-in aspect preset entry (all sides strictly `< 2048`, multiple of 16, used with older Neutrino).
pub const BuiltinAspect = struct {
    aspect: []const u8,
    draft_w: u32,
    draft_h: u32,
    full_w: u32,
    full_h: u32,
};

/// Built-in preset table covering standard aspect ratios under 2048 px per side (`#60`).
pub const builtin_aspects = [_]BuiltinAspect{
    .{ .aspect = "1:1", .draft_w = 768, .draft_h = 768, .full_w = 1328, .full_h = 1328 },
    .{ .aspect = "16:9", .draft_w = 1024, .draft_h = 576, .full_w = 1664, .full_h = 928 },
    .{ .aspect = "9:16", .draft_w = 576, .draft_h = 1024, .full_w = 928, .full_h = 1664 },
    .{ .aspect = "4:3", .draft_w = 896, .draft_h = 672, .full_w = 1472, .full_h = 1104 },
    .{ .aspect = "3:4", .draft_w = 672, .draft_h = 896, .full_w = 1104, .full_h = 1472 },
    .{ .aspect = "3:2", .draft_w = 960, .draft_h = 640, .full_w = 1584, .full_h = 1056 },
    .{ .aspect = "2:3", .draft_w = 640, .draft_h = 960, .full_w = 1056, .full_h = 1584 },
    .{ .aspect = "21:9", .draft_w = 1120, .draft_h = 480, .full_w = 1792, .full_h = 768 },
};

/// Returns the built-in preset for `aspect`, or `null` if unknown.
pub fn findBuiltinAspect(aspect: []const u8) ?BuiltinAspect {
    const clean = std.mem.trim(u8, aspect, " \t\r\n");
    for (builtin_aspects) |b| {
        if (std.mem.eql(u8, b.aspect, clean)) return b;
    }
    return null;
}

/// Parses an `"W:H"` aspect string into positive `(rw, rh)` floats.
pub fn parseAspectRatio(aspect: []const u8) ?struct { rw: f64, rh: f64 } {
    const clean = std.mem.trim(u8, aspect, " \t\r\n");
    const colon = std.mem.findScalar(u8, clean, ':') orelse return null;
    const rw = std.fmt.parseFloat(f64, clean[0..colon]) catch return null;
    const rh = std.fmt.parseFloat(f64, clean[colon + 1 ..]) catch return null;
    if (rw <= 0.0 or rh <= 0.0 or !std.math.isFinite(rw) or !std.math.isFinite(rh)) return null;
    return .{ .rw = rw, .rh = rh };
}

fn roundToMultiple(val: f64, mult: u32, min_side: u32, max_side: u32) u32 {
    const m: f64 = @floatFromInt(@max(mult, 1));
    const rounded = @round(val / m) * m;
    const clamped = std.math.clamp(rounded, @as(f64, @floatFromInt(min_side)), @as(f64, @floatFromInt(max_side)));
    const as_u32: u32 = @intFromFloat(clamped);
    return (as_u32 / @max(mult, 1)) * @max(mult, 1);
}

/// Computes `(width, height)` for `(aspect, megapixels)` respecting model constraints
/// (`multiple`, `min_side`, `max_side`, `max_pixels`, `max_ratio`). At the top of the
/// range, snaps to the model's official `"full"` preset (`#63`).
pub fn computeSizeForMegapixels(
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    aspect: []const u8,
    megapixels: f64,
) ?ResolvedSize {
    const clean_aspect = std.mem.trim(u8, aspect, " \t\r\n");
    const ratio = parseAspectRatio(clean_aspect) orelse return null;
    const model_opt = caps.findModel(model_id);
    const c: dc.SizeConstraints = if (model_opt) |m| m.constraints else .{};

    const aspect_f = @max(ratio.rw / ratio.rh, ratio.rh / ratio.rw);
    if (aspect_f > c.max_ratio) return null;

    const req_px = megapixels * 1_000_000.0;
    // At the top of the range, snap to the model's official `"full"` preset.
    if (model_opt) |m| {
        for (m.sizes) |sz| {
            if (std.mem.eql(u8, sz.aspect, clean_aspect) and std.ascii.eqlIgnoreCase(sz.tier, "full")) {
                const full_px: f64 = @floatFromInt(@as(u64, sz.width) * @as(u64, sz.height));
                if (req_px >= full_px * 0.92 or req_px >= @as(f64, @floatFromInt(c.max_pixels)) * 0.92) {
                    return .{
                        .aspect = sz.aspect,
                        .tier = "full",
                        .width = sz.width,
                        .height = sz.height,
                        .steps = sz.steps,
                    };
                }
            }
        }
    }

    const target_px = @min(req_px, @as(f64, @floatFromInt(c.max_pixels)));
    const ideal_w = @sqrt(target_px * ratio.rw / ratio.rh);
    const ideal_h = @sqrt(target_px * ratio.rh / ratio.rw);
    const mult = @max(c.multiple, 1);
    var w = roundToMultiple(ideal_w, mult, c.min_side, c.max_side);
    var h = roundToMultiple(ideal_h, mult, c.min_side, c.max_side);

    // Ensure w * h <= max_pixels by stepping down the larger side by `multiple`.
    while (@as(u64, w) * @as(u64, h) > c.max_pixels) {
        if (w >= h and w > c.min_side + mult) {
            w -= mult;
        } else if (h > c.min_side + mult) {
            h -= mult;
        } else {
            break;
        }
    }
    if (w == 0 or h == 0) return null;
    const tier_lbl: []const u8 = if (megapixels <= 1.15) "draft" else "full";
    return .{
        .aspect = clean_aspect,
        .tier = tier_lbl,
        .width = w,
        .height = h,
        .steps = null,
    };
}

/// Resolves `(width, height, steps)` for `(model_id, aspect, tier)`:
/// - When the model announces `sizes` (`neutrino#177`), uses ONLY the model's presets and
///   constraints (NEVER the built-in fallback table, `#63`).
/// - Falls back to `builtin_aspects` only for older Neutrino without `sizes`.
pub fn resolveSize(
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    aspect: []const u8,
    tier: []const u8,
) ?ResolvedSize {
    const clean_aspect = std.mem.trim(u8, aspect, " \t\r\n");
    const want_draft = std.ascii.eqlIgnoreCase(tier, "draft");
    const eff_tier: []const u8 = if (want_draft) "draft" else "full";

    if (caps.findModel(model_id)) |m| {
        for (m.sizes) |sz| {
            if (std.mem.eql(u8, sz.aspect, clean_aspect) and std.ascii.eqlIgnoreCase(sz.tier, eff_tier)) {
                return .{
                    .aspect = sz.aspect,
                    .tier = eff_tier,
                    .width = sz.width,
                    .height = sz.height,
                    .steps = sz.steps,
                };
            }
        }
        if (m.has_sizes) {
            // Model announced its own constraints: compute from constraints instead of builtin table!
            const mp: f64 = if (want_draft) 1.0 else @as(f64, @floatFromInt(m.constraints.max_pixels)) / 1_000_000.0;
            return computeSizeForMegapixels(caps, model_id, clean_aspect, mp);
        }
    }
    if (findBuiltinAspect(clean_aspect)) |b| {
        return .{
            .aspect = b.aspect,
            .tier = eff_tier,
            .width = if (want_draft) b.draft_w else b.full_w,
            .height = if (want_draft) b.draft_h else b.full_h,
            .steps = null,
        };
    }
    return null;
}

/// Resolves the target render dimensions for a draft or final pass (`#63`):
/// - Drafts (`is_draft == true`) are ALWAYS small (~1 MP / `"draft"` preset), even if
///   the user requested `tier: "full"` or `megapixels: 4.0`.
/// - Final passes (`is_draft == false`) honor `megapixels` when set, else `tier`.
pub fn resolveTargetSize(
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    aspect: []const u8,
    tier_opt: ?[]const u8,
    megapixels_opt: ?f64,
    is_draft: bool,
) ?ResolvedSize {
    if (is_draft) {
        return resolveSize(caps, model_id, aspect, "draft");
    }
    if (megapixels_opt) |mp| {
        return computeSizeForMegapixels(caps, model_id, aspect, mp);
    }
    const eff_tier = if (isExplicit(tier_opt)) tier_opt.? else "full";
    return resolveSize(caps, model_id, aspect, eff_tier);
}

/// Validates that a JSON `"image"` object contains ONLY known fields (rejecting typos /
/// unknown fields with a clear `400` error instead of ignoring them silently, `#63`).
pub fn validateImageJsonKeys(gpa: Allocator, raw_image_val: std.json.Value) Allocator.Error!?[]u8 {
    if (raw_image_val != .object) {
        return try gpa.dupe(u8, "invalid 'image' field: expected JSON object");
    }
    const allowed = [_][]const u8{
        "model", "aspect", "tier", "megapixels", "quality", "transparent", "seed", "steps", "guidance", "loras",
    };
    var it = raw_image_val.object.iterator();
    while (it.next()) |kv| {
        var ok = false;
        for (allowed) |k| {
            if (std.mem.eql(u8, kv.key_ptr.*, k)) {
                ok = true;
                break;
            }
        }
        if (!ok) {
            return try gpa.print("unknown field '{s}' in image object", .{kv.key_ptr.*});
        }
    }
    if (raw_image_val.object.get("steps")) |sv| switch (sv) {
        .null => {},
        .integer => |n| {
            if (n < 1 or n > 1000) return try gpa.dupe(u8, "invalid image.steps (expected integer between 1 and 1000 or null)");
        },
        else => return try gpa.dupe(u8, "invalid image.steps (expected integer or null)"),
    };
    if (raw_image_val.object.get("guidance")) |gv| switch (gv) {
        .null => {},
        .integer => |n| {
            if (n < 0 or n > 100) return try gpa.dupe(u8, "invalid image.guidance (expected number >= 0 or null)");
        },
        .float => |f| {
            if (!std.math.isFinite(f) or f < 0.0 or f > 100.0) return try gpa.dupe(u8, "invalid image.guidance (expected finite number >= 0 or null)");
        },
        else => return try gpa.dupe(u8, "invalid image.guidance (expected number or null)"),
    };
    return null;
}

/// Returns `true` if `lora` is compatible with `model` (checks explicit `models`/`family`
/// metadata first, then falls back to folder-prefix convention e.g. `qwen21/`, `ideogram46/`).
pub fn isLoraCompatibleWithModel(lora: dc.LoraInfo, model: dc.ImageModelInfo) bool {
    if (!model.supports_lora) return false;
    if (lora.models.len > 0) {
        for (lora.models) |mid| {
            if (std.ascii.eqlIgnoreCase(mid, model.id) or std.ascii.eqlIgnoreCase(mid, model.family)) return true;
        }
        return false;
    }
    if (lora.family.len > 0) {
        return familyMatches(lora.family, model);
    }
    // Infer family from folder prefix when Neutrino only advertises string IDs.
    if (std.mem.findScalar(u8, lora.id, '/')) |slash| {
        const prefix = lora.id[0..slash];
        if (std.ascii.eqlIgnoreCase(prefix, "qwen21") or std.ascii.eqlIgnoreCase(prefix, "qwen")) {
            return containsIgnoreCase(model.id, "qwen") or containsIgnoreCase(model.family, "qwen");
        }
        if (std.ascii.eqlIgnoreCase(prefix, "ideogram46") or std.ascii.eqlIgnoreCase(prefix, "ideogram")) {
            return containsIgnoreCase(model.id, "ideogram") or containsIgnoreCase(model.family, "ideogram");
        }
        if (std.ascii.eqlIgnoreCase(prefix, "krea2") or std.ascii.eqlIgnoreCase(prefix, "moss") or
            std.ascii.eqlIgnoreCase(prefix, "h3img") or std.ascii.eqlIgnoreCase(prefix, "minimax_h3") or
            std.ascii.eqlIgnoreCase(prefix, "sensenova"))
        {
            return containsIgnoreCase(model.id, prefix) or containsIgnoreCase(model.family, prefix);
        }
    }
    return true;
}

fn familyMatches(fam: []const u8, model: dc.ImageModelInfo) bool {
    if (std.ascii.eqlIgnoreCase(fam, model.family) or std.ascii.eqlIgnoreCase(fam, model.id)) return true;
    return containsIgnoreCase(model.family, fam) or containsIgnoreCase(model.id, fam);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Detailed validation error returned by `validateImagePrefsDetailed` (`#92`).
/// When `conflict_on != null`, HTTP 400 callers emit `{"error":..., "conflict":{"on":...,"loras":[a,b]}}`.
pub const ValidationFailure = struct {
    message: []u8,
    conflict_on: ?[]const u8 = null,
    conflict_loras: ?[2][]u8 = null,

    /// Releases all owned strings.
    pub fn deinit(self: *ValidationFailure, gpa: Allocator) void {
        gpa.free(self.message);
        if (self.conflict_loras) |ls| {
            gpa.free(ls[0]);
            gpa.free(ls[1]);
        }
    }

    /// Formats the HTTP 400 JSON body (`{"error":"..."}` or `{"error":"...","conflict":{"on":...,"loras":[a,b]}}`).
    pub fn toErrorJsonAlloc(self: ValidationFailure, gpa: Allocator) Allocator.Error![]u8 {
        if (self.conflict_on) |on| {
            if (self.conflict_loras) |ls| {
                return std.json.Stringify.valueAlloc(gpa, .{
                    .@"error" = self.message,
                    .conflict = .{ .on = on, .loras = ls },
                }, .{});
            }
        }
        return std.json.Stringify.valueAlloc(gpa, .{ .@"error" = self.message }, .{});
    }
};

/// Validates user `ImagePrefs` against `caps` BEFORE any LLM call (`#60`, `#92`).
/// Returns `null` when valid, or an owned clear human error message (`400 Bad Request`).
pub fn validateImagePrefs(gpa: Allocator, caps: *const dc.CapabilitiesInfo, prefs: ImagePrefs) Allocator.Error!?[]u8 {
    const fail = (try validateImagePrefsDetailed(gpa, caps, prefs)) orelse return null;
    const msg = fail.message;
    if (fail.conflict_loras) |ls| {
        gpa.free(ls[0]);
        gpa.free(ls[1]);
    }
    return msg;
}

/// Validates user `ImagePrefs` against `caps`, returning structured LoRA conflict details when ranges are disjoint (`#92`).
pub fn validateImagePrefsDetailed(gpa: Allocator, caps: *const dc.CapabilitiesInfo, prefs: ImagePrefs) Allocator.Error!?ValidationFailure {
    if (prefs.aspect) |asp| {
        if (isExplicit(asp) and resolveSize(caps, prefs.model, asp, "full") == null) {
            return .{ .message = try gpa.print("unknown image aspect ratio '{s}' (supported: 1:1, 16:9, 9:16, 4:3, 3:4, 3:2, 2:3, 21:9)", .{asp}) };
        }
    }
    if (prefs.tier) |t| {
        if (isExplicit(t) and !std.ascii.eqlIgnoreCase(t, "draft") and !std.ascii.eqlIgnoreCase(t, "full")) {
            return .{ .message = try gpa.print("invalid image tier '{s}' (expected auto|draft|full)", .{t}) };
        }
    }
    if (prefs.megapixels) |mp| {
        if (!std.math.isFinite(mp) or mp < 0.25 or mp > 4.3) {
            return .{ .message = try gpa.print("invalid image.megapixels {d:.2} (expected between 0.25 and 4.3)", .{mp}) };
        }
    }
    if (prefs.quality) |q| {
        if (isExplicit(q) and !std.ascii.eqlIgnoreCase(q, "draft") and !std.ascii.eqlIgnoreCase(q, "quality")) {
            return .{ .message = try gpa.print("invalid image quality '{s}' (expected auto|draft|quality)", .{q}) };
        }
    }

    const explicit_model: ?dc.ImageModelInfo = if (isExplicit(prefs.model)) blk: {
        const m = caps.findModel(prefs.model) orelse {
            return .{ .message = try gpa.print("unknown image model '{s}'", .{prefs.model.?}) };
        };
        break :blk m;
    } else null;

    if (prefs.transparent orelse false) {
        if (explicit_model) |m| {
            if (!m.supports_rgba) {
                return .{ .message = try gpa.print("transparent RGBA output is not supported by model '{s}'", .{m.id}) };
            }
        } else if (caps.image_models.len > 0) {
            var any_rgba = false;
            for (caps.image_models) |m| {
                if (m.supports_rgba) any_rgba = true;
            }
            if (!any_rgba) {
                return .{ .message = try gpa.dupe(u8, "transparent RGBA output is not supported by any configured image model") };
            }
        }
    }

    var combined: lora_ranges.CombinedRanges = .{};
    if (prefs.loras) |loras| {
        if (loras.len > 0) {
            if (!caps.anyLoraModel() and !caps.loras_configured) {
                return .{ .message = try gpa.dupe(u8, "LoRAs are not supported by the active image backend (upgrade neutrino for #176)") };
            }
            for (loras) |lr| {
                const info = caps.findLora(lr.id) orelse blk: {
                    if (caps.offered_loras_enforced or caps.loras.len > 0 or caps.loras_configured) {
                        return .{ .message = try gpa.print("LoRA '{s}' is not offered", .{lr.id}) };
                    }
                    break :blk dc.LoraInfo{ .id = @constCast(lr.id), .title = @constCast(lr.id) };
                };
                if (explicit_model) |m| {
                    if (!isLoraCompatibleWithModel(info, m)) {
                        return .{ .message = try gpa.print("LoRA '{s}' is not compatible with model '{s}'", .{ lr.id, m.id }) };
                    }
                } else if (caps.image_models.len > 0) {
                    var ok_any = false;
                    for (caps.image_models) |m| {
                        if ((prefs.transparent orelse false) and !m.supports_rgba) continue;
                        if (isLoraCompatibleWithModel(info, m)) {
                            ok_any = true;
                            break;
                        }
                    }
                    if (!ok_any) {
                        return .{ .message = try gpa.print("LoRA '{s}' is not compatible with any available image model", .{lr.id}) };
                    }
                }
            }
            if (explicit_model == null and caps.image_models.len > 0) {
                if (pickAutoModelForPrefs(caps, prefs) == null) {
                    return .{ .message = try gpa.dupe(u8, "no single image model supports all requested LoRAs and options together") };
                }
            }
            // Intersect steps & guidance ranges across all active LoRAs (`#92`).
            const comb = try lora_ranges.combineLoraRanges(gpa, caps, loras);
            switch (comb) {
                .ok => |r| combined = r,
                .conflict => |c| return .{
                    .message = c.message,
                    .conflict_on = c.on,
                    .conflict_loras = c.loras,
                },
            }
        }
    }

    const eff_model_info: ?dc.ImageModelInfo = explicit_model orelse blk: {
        const auto_id = pickAutoModelForPrefs(caps, prefs);
        break :blk caps.findModel(auto_id);
    };
    if (try lora_ranges.validateUserStepsAndGuidance(gpa, combined, eff_model_info, prefs.steps, prefs.guidance)) |err_msg| {
        return .{ .message = err_msg };
    }
    return null;
}

/// Picks the best compatible model ID when `model` is absent/`"auto"`, restricting to models
/// that accept ALL requested LoRAs and `transparent` (`#60`).
pub fn pickAutoModelForPrefs(caps: *const dc.CapabilitiesInfo, prefs: ImagePrefs) ?[]const u8 {
    if (isExplicit(prefs.model)) return prefs.model;
    const want_rgba = prefs.transparent orelse false;
    const loras = prefs.loras orelse &.{};

    // Prefer default_image_model if it satisfies every constraint.
    if (caps.default_image_model) |dm| {
        if (caps.findModel(dm)) |m| {
            if (modelMatchesConstraints(caps, m, want_rgba, loras)) return m.id;
        }
    }
    for (caps.image_models) |m| {
        if (modelMatchesConstraints(caps, m, want_rgba, loras)) return m.id;
    }
    return null;
}

fn modelMatchesConstraints(caps: *const dc.CapabilitiesInfo, m: dc.ImageModelInfo, want_rgba: bool, loras: []const LoraRef) bool {
    if (want_rgba and !m.supports_rgba) return false;
    for (loras) |lr| {
        const info = caps.findLora(lr.id) orelse dc.LoraInfo{ .id = @constCast(lr.id), .title = @constCast(lr.id) };
        if (!isLoraCompatibleWithModel(info, m)) return false;
    }
    return true;
}

/// Merges an incoming JSON `"image"` object from a turn request onto `base` (`plan.json`):
/// - absent key -> keeps `base`'s value;
/// - explicit `null` -> clears that field to `null`;
/// - explicit value -> replaces that field (`#60`).
pub fn mergeImagePrefsFromJson(
    gpa: Allocator,
    base: ImagePrefs,
    raw_image_val: std.json.Value,
) Allocator.Error!OwnedImagePrefs {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var next = try clonePrefs(a, base);
    if (raw_image_val != .object) return .{ .arena = arena, .prefs = next };
    const obj = raw_image_val.object;

    if (obj.get("model")) |v| next.model = switch (v) {
        .null => null,
        .string => |s| try a.dupe(u8, s),
        else => next.model,
    };
    if (obj.get("aspect")) |v| next.aspect = switch (v) {
        .null => null,
        .string => |s| try a.dupe(u8, s),
        else => next.aspect,
    };
    if (obj.get("tier")) |v| next.tier = switch (v) {
        .null => null,
        .string => |s| try a.dupe(u8, s),
        else => next.tier,
    };
    if (obj.get("megapixels")) |v| next.megapixels = switch (v) {
        .null => null,
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => next.megapixels,
    };
    if (obj.get("quality")) |v| next.quality = switch (v) {
        .null => null,
        .string => |s| try a.dupe(u8, s),
        else => next.quality,
    };
    if (obj.get("transparent")) |v| next.transparent = switch (v) {
        .null => null,
        .bool => |b| b,
        else => next.transparent,
    };
    if (obj.get("seed")) |v| next.seed = switch (v) {
        .null => null,
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => next.seed,
    };
    if (obj.get("steps")) |v| next.steps = switch (v) {
        .null => null,
        .integer => |n| if (n >= 1) @intCast(n) else null,
        else => next.steps,
    };
    if (obj.get("guidance")) |v| next.guidance = switch (v) {
        .null => null,
        .float => |f| if (std.math.isFinite(f) and f >= 0.0) @floatCast(f) else null,
        .integer => |n| if (n >= 0) @floatFromInt(n) else null,
        else => next.guidance,
    };
    if (obj.get("loras")) |v| {
        switch (v) {
            .null => next.loras = null,
            .array => |arr| {
                var list: std.ArrayList(LoraRef) = .empty;
                errdefer list.deinit(a);
                for (arr.items) |item| {
                    if (item == .string and item.string.len > 0) {
                        try list.append(a, .{ .id = try a.dupe(u8, item.string), .strength = null });
                    } else if (item == .object) {
                        const id_v = item.object.get("id") orelse continue;
                        if (id_v != .string or id_v.string.len == 0) continue;
                        const str_opt: ?f32 = if (item.object.get("strength")) |sv| switch (sv) {
                            .float => |f| @floatCast(f),
                            .integer => |n| @floatFromInt(n),
                            else => null,
                        } else null;
                        try list.append(a, .{ .id = try a.dupe(u8, id_v.string), .strength = str_opt });
                    }
                }
                next.loras = try list.toOwnedSlice(a);
            },
            else => {},
        }
    }

    return .{ .arena = arena, .prefs = next };
}

/// Fills in any omitted (`null`) LoRA strengths in `prefs` using the user's configured default
/// from `caps` (`#69.7`) so persisted `plan.json` records the exact resolved strength.
pub fn resolveLoraDefaults(a: Allocator, prefs: *ImagePrefs, caps: *const dc.CapabilitiesInfo) Allocator.Error!void {
    const ls = prefs.loras orelse return;
    if (ls.len == 0) return;
    const out = try a.alloc(LoraRef, ls.len);
    for (ls, 0..) |l, i| {
        out[i] = .{ .id = l.id, .strength = l.effectiveStrength(caps) };
    }
    prefs.loras = out;
}

/// Deep-clones `ImagePrefs` into `a`.
pub fn clonePrefs(a: Allocator, src: ImagePrefs) Allocator.Error!ImagePrefs {
    var loras_copy: ?[]const LoraRef = null;
    if (src.loras) |ls| {
        const out = try a.alloc(LoraRef, ls.len);
        for (ls, 0..) |l, i| {
            out[i] = .{ .id = try a.dupe(u8, l.id), .strength = l.strength };
        }
        loras_copy = out;
    }
    return .{
        .model = if (src.model) |s| try a.dupe(u8, s) else null,
        .aspect = if (src.aspect) |s| try a.dupe(u8, s) else null,
        .tier = if (src.tier) |s| try a.dupe(u8, s) else null,
        .megapixels = src.megapixels,
        .quality = if (src.quality) |s| try a.dupe(u8, s) else null,
        .transparent = src.transparent,
        .seed = src.seed,
        .steps = src.steps,
        .guidance = src.guidance,
        .loras = loras_copy,
    };
}

/// Collects unique trigger words from `caps` for `active_loras` (for `VersionRecord.triggers`, `#63`).
/// Falls back to full catalogue so `refine_image` on older sessions still preserves triggers (`#69.7`).
pub fn collectActiveTriggers(
    a: Allocator,
    caps: *const dc.CapabilitiesInfo,
    active_loras: []const LoraRef,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    for (active_loras) |lr| {
        const info = caps.findAnyLora(lr.id) orelse continue;
        for (info.trigger_words) |tw| {
            const clean = std.mem.trim(u8, tw, " \t\r\n");
            if (clean.len == 0) continue;
            var dup = false;
            for (out.items) |ex| {
                if (std.ascii.eqlIgnoreCase(ex, clean)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try out.append(a, try a.dupe(u8, clean));
        }
    }
    return out.toOwnedSlice(a);
}

/// Appends any missing trigger words of `active_loras` to `prompt` (`#60`, `#69.7`).
pub fn injectLoraTriggerWords(
    gpa: Allocator,
    prompt: []const u8,
    caps: *const dc.CapabilitiesInfo,
    active_loras: []const LoraRef,
) Allocator.Error![]u8 {
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);

    for (active_loras) |lr| {
        const info = caps.findAnyLora(lr.id) orelse continue;
        for (info.trigger_words) |tw| {
            const clean = std.mem.trim(u8, tw, " \t\r\n");
            if (clean.len == 0) continue;
            if (!containsIgnoreCase(prompt, clean)) {
                try missing.append(gpa, clean);
            }
        }
    }
    if (missing.items.len == 0) return gpa.dupe(u8, prompt);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (missing.items) |tw| {
        try out.appendSlice(gpa, tw);
        try out.appendSlice(gpa, ", ");
    }
    try out.appendSlice(gpa, prompt);
    return out.toOwnedSlice(gpa);
}

/// Formats an append-only per-turn directive describing active user `image` orders
/// plus up to 12 compatible LoRAs (title, trigger words, note) when available (`#60`).
pub fn formatImageDirective(
    gpa: Allocator,
    prefs: ImagePrefs,
    caps: *const dc.CapabilitiesInfo,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (!prefs.isEmpty()) {
        try out.appendSlice(gpa, "\n[USER IMAGE ORDERS (strict — tool enforces these over your arguments):");
        if (isExplicit(prefs.model)) try out.print(gpa, " model={s}", .{prefs.model.?});
        if (isExplicit(prefs.aspect)) try out.print(gpa, " aspect={s}", .{prefs.aspect.?});
        if (isExplicit(prefs.tier)) try out.print(gpa, " tier={s}", .{prefs.tier.?});
        if (prefs.megapixels) |mp| try out.print(gpa, " megapixels={d:.2}", .{mp});
        if (isExplicit(prefs.quality)) try out.print(gpa, " quality={s}", .{prefs.quality.?});
        if (prefs.transparent) |tr| try out.print(gpa, " transparent={}", .{tr});
        if (prefs.seed) |sd| try out.print(gpa, " seed={d}", .{sd});
        if (prefs.steps) |st| try out.print(gpa, " steps={d}", .{st});
        if (prefs.guidance) |gd| try out.print(gpa, " guidance={d}", .{gd});
        if (prefs.loras) |ls| {
            if (ls.len > 0) {
                try out.appendSlice(gpa, " loras=");
                for (ls, 0..) |l, i| {
                    if (i > 0) try out.append(gpa, ',');
                    try out.print(gpa, "{s}@{d:.2}", .{ l.id, l.effectiveStrength(caps) });
                }
            }
        }
        try out.append(gpa, ']');
    }

    // Tell the director the active combined LoRA range in ONE short line, ONLY when a range exists (`#92`).
    if (prefs.loras) |ls| {
        if (ls.len > 0) {
            var comb = try lora_ranges.combineLoraRanges(gpa, caps, ls);
            defer comb.deinit(gpa);
            if (comb == .ok and comb.ok.hasAny()) {
                const line = try lora_ranges.formatDirectorRangeLine(gpa, comb.ok);
                defer gpa.free(line);
                try out.appendSlice(gpa, line);
            }
        }
    }

    // List ONLY offered, non-missing LoRAs marked `by_itself == true` (with `about`), `#69.6`.
    // When none exist, emit NOTHING about LoRAs so the prompt is identical to having no LoRA at all.
    const eff_model = pickAutoModelForPrefs(caps, prefs);
    const target_m = caps.findModel(eff_model);
    if (target_m) |m| {
        if (m.supports_lora and caps.loras.len > 0) {
            var shown: usize = 0;
            for (caps.loras) |l| {
                if (!l.offered or l.missing or !l.by_itself) continue;
                if (!isLoraCompatibleWithModel(l, m)) continue;
                if (shown == 0) try out.appendSlice(gpa, "\n[AVAILABLE LORAS (optional, may use on your own when appropriate):");
                if (shown >= 12) break;
                try out.print(gpa, "\n- {s}", .{l.id});
                if (l.title.len > 0 and !std.mem.eql(u8, l.title, l.id)) {
                    try out.print(gpa, " ({s})", .{l.title});
                }
                if (l.trigger_words.len > 0) {
                    try out.appendSlice(gpa, " triggers=[");
                    for (l.trigger_words, 0..) |tw, ti| {
                        if (ti > 0) try out.appendSlice(gpa, ", ");
                        try out.appendSlice(gpa, tw);
                    }
                    try out.append(gpa, ']');
                }
                const desc = if (l.about.len > 0) l.about else l.note;
                if (desc.len > 0) try out.print(gpa, " — {s}", .{desc});
                shown += 1;
            }
            if (shown > 0) try out.append(gpa, ']');
        }
    }

    return out.toOwnedSlice(gpa);
}

/// Rebuilds a reproducible `/v1/images/*` JSON request payload from a saved version record alone (`#60`).
pub fn rebuildImageRequestJson(
    gpa: Allocator,
    prompt: []const u8,
    model: []const u8,
    w: u32,
    h: u32,
    seed: i64,
    steps: ?u32,
    rgba: ?bool,
    region: ?[4]u32,
    loras: []const VersionLora,
) Allocator.Error![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"prompt\":");
    try protocol.appendJsonString(gpa, &body, prompt);
    if (model.len > 0 and !std.mem.eql(u8, model, "unknown")) {
        try body.appendSlice(gpa, ",\"model\":");
        try protocol.appendJsonString(gpa, &body, model);
    }
    try body.print(gpa, ",\"width\":{d},\"height\":{d}", .{ w, h });
    if (seed >= 0) try body.print(gpa, ",\"seed\":{d}", .{seed});
    if (steps) |st| try body.print(gpa, ",\"steps\":{d}", .{st});
    if (rgba) |rg| try body.print(gpa, ",\"rgba\":{}", .{rg});
    if (region) |reg| try body.print(gpa, ",\"region\":[{d},{d},{d},{d}]", .{ reg[0], reg[1], reg[2], reg[3] });
    if (loras.len > 0) {
        try body.appendSlice(gpa, ",\"loras\":[");
        for (loras, 0..) |l, i| {
            if (i > 0) try body.append(gpa, ',');
            try body.appendSlice(gpa, "{\"id\":");
            try protocol.appendJsonString(gpa, &body, l.id);
            try body.print(gpa, ",\"strength\":{d:.2}}}", .{l.strength});
        }
        try body.append(gpa, ']');
    }
    try body.append(gpa, '}');
    return body.toOwnedSlice(gpa);
}

test "image_prefs #60: presets, validation (wrong-model LoRA & Ideogram transparent), tri-state merge & trigger words" {
    const gpa = std.testing.allocator;
    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"loras_configured":true,"default_model":"qwen-image-2.1-turbo",
        \\  "loras":[
        \\    {"id":"qwen21/grainscape","title":"Grainscape","family":"Qwen-Image-2.1","trigger_words":["grainscape film"],"note":"analog grain"},
        \\    {"id":"krea2/portrait_v1","title":"Krea Portrait","family":"Krea-2","trigger_words":["krea_style"]}
        \\  ],
        \\  "models":[
        \\    {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_lora":true,"default_steps":6},
        \\    {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_lora":false,"default_steps":12}
        \\  ]}}
    );
    defer caps.deinit(gpa);

    // 1. Built-in presets < 2048/side: 16:9 draft vs full.
    const d169 = resolveSize(&caps, "qwen-image-2.1-turbo", "16:9", "draft").?;
    const f169 = resolveSize(&caps, "qwen-image-2.1-turbo", "16:9", "full").?;
    try std.testing.expect(d169.width < f169.width and f169.width < 2048);
    try std.testing.expectEqual(@as(u32, 1024), d169.width);
    try std.testing.expectEqual(@as(u32, 576), d169.height);
    try std.testing.expectEqual(@as(u32, 1664), f169.width);
    try std.testing.expectEqual(@as(u32, 928), f169.height);

    // 2. LoRA made for another model (krea2) refused BEFORE any model call!
    const bad_lora = [_]LoraRef{.{ .id = "krea2/portrait_v1", .strength = 0.8 }};
    const err1 = (try validateImagePrefs(gpa, &caps, .{ .model = "qwen-image-2.1-turbo", .loras = &bad_lora })).?;
    defer gpa.free(err1);
    try std.testing.expect(std.mem.find(u8, err1, "not compatible") != null);

    // 3. Transparent on Ideogram refused!
    const err2 = (try validateImagePrefs(gpa, &caps, .{ .model = "ideogram-4.6", .transparent = true })).?;
    defer gpa.free(err2);
    try std.testing.expect(std.mem.find(u8, err2, "transparent") != null);

    // 4. Compatible LoRA passes validation & injects missing trigger words.
    const good_lora = [_]LoraRef{.{ .id = "qwen21/grainscape", .strength = 0.75 }};
    try std.testing.expectEqual(@as(?[]u8, null), try validateImagePrefs(gpa, &caps, .{ .model = "auto", .loras = &good_lora }));
    const p_trig = try injectLoraTriggerWords(gpa, "a foggy forest", &caps, &good_lora);
    defer gpa.free(p_trig);
    try std.testing.expect(std.mem.find(u8, p_trig, "grainscape film") != null);

    // 5. Tri-state merge: absent keeps, `null` clears (`loras: null`).
    var m1_val = try std.json.parseFromSlice(std.json.Value, gpa, "{\"aspect\":\"16:9\",\"loras\":[{\"id\":\"qwen21/grainscape\",\"strength\":0.8}]}", .{});
    defer m1_val.deinit();
    var p1 = try mergeImagePrefsFromJson(gpa, .{}, m1_val.value);
    defer p1.deinit();
    try std.testing.expectEqualStrings("16:9", p1.prefs.aspect.?);
    try std.testing.expectEqual(@as(usize, 1), p1.prefs.loras.?.len);

    var m2_val = try std.json.parseFromSlice(std.json.Value, gpa, "{\"loras\":null}", .{});
    defer m2_val.deinit();
    var p2 = try mergeImagePrefsFromJson(gpa, p1.prefs, m2_val.value);
    defer p2.deinit();
    try std.testing.expectEqualStrings("16:9", p2.prefs.aspect.?);
    try std.testing.expectEqual(@as(?[]const LoraRef, null), p2.prefs.loras);
}

test "image_prefs #60 end-to-end: user 16:9 overrides 1:1, 4 drafts -> full same ratio, plan persistence & rebuild request from iter_NN.json" {
    const v1 = @import("tools_v1.zig");
    const art = @import("artifacts.zig");
    const dstore = @import("director_store.zig");
    const director = @import("tools_director.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 160);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const png_b64 = try gpa.alloc(u8, enc_len);
    defer gpa.free(png_b64);
    _ = std.base64.standard.Encoder.encode(png_b64, png_bytes);

    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock.deinit();

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"loras_configured":true,"default_model":"qwen-image-2.1-turbo",
        \\  "loras":[{"id":"qwen21/grainscape","title":"Grainscape","family":"Qwen-Image-2.1","trigger_words":["grain_look"]}],
        \\  "models":[
        \\    {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text","supports_rgba":true,"supports_lora":true,"default_steps":6},
        \\    {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","supports_rgba":false,"supports_lora":false,"default_steps":12}
        \\  ]}}
    );
    defer caps.deinit(gpa);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-60", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);

    // 1. User chooses 16:9 + LoRA; model asks for 1:1 -> mock Neutrino receives 16:9 (1024x576 for draft batch n=4)!
    const loras = [_]LoraRef{.{ .id = "qwen21/grainscape", .strength = 0.8 }};
    try dstore.applyTurnImagePrefs(gpa, mock.backend(), "s-60", &ctx.tracker, .{
        .aspect = "16:9",
        .loras = &loras,
    }, "wide sunset");

    var r_draft = try v1.execute(gpa, &ctx, "generate_image",
        \\{"prompt":"golden sunset over ocean","aspect":"1:1","n":4,"acceleration":"draft","seed":77}
    );
    defer r_draft.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_draft.exit_code);
    try std.testing.expect(std.mem.find(u8, r_draft.output, "format 16:9 chosen by the user") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"width\":1024,\"height\":576") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "grain_look") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"id\":\"qwen21/grainscape\"") != null);

    // 2. Final pass (refine_image) uses `full` preset of the SAME 16:9 ratio (1664x928)!
    var r_ref = try director.execute(gpa, &ctx, "refine_image", "{\"source\":\"1\"}");
    defer r_ref.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ref.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"width\":1664,\"height\":928") != null);

    // 3. Second turn without `image` keeps `aspect = 16:9` and `loras` from plan.json!
    var rebuilt: v1.DirectorTracker = .{};
    defer rebuilt.deinit(gpa);
    try dstore.rebuildTrackerFromArtifacts(gpa, mock.backend(), "s-60", &rebuilt);
    try std.testing.expectEqualStrings("16:9", rebuilt.imagePrefs().aspect.?);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.imagePrefs().loras.?.len);

    // 4. Rebuild a reproducible request from saved `iters/iter_01.json` alone!
    const v1_raw = try mock.backend().getArtifact(gpa, "s-60", "iters/iter_01.json");
    defer gpa.free(v1_raw);
    const v1_parsed = try std.json.parseFromSlice(dstore.VersionRecord, gpa, v1_raw, .{ .ignore_unknown_fields = true });
    defer v1_parsed.deinit();
    const vr = v1_parsed.value;
    try std.testing.expectEqualStrings("16:9", vr.aspect.?);
    try std.testing.expectEqualStrings("draft", vr.tier.?);
    try std.testing.expectEqual(@as(usize, 1), vr.loras.len);
    try std.testing.expectEqualStrings("Grainscape", vr.loras[0].title);

    const rebuilt_req = try rebuildImageRequestJson(gpa, vr.prompt, vr.model, vr.w, vr.h, vr.seed, vr.steps, vr.rgba, vr.region, vr.loras);
    defer gpa.free(rebuilt_req);
    try std.testing.expect(std.mem.find(u8, rebuilt_req, "grain_look") != null);
    try std.testing.expect(std.mem.find(u8, rebuilt_req, "\"id\":\"qwen21/grainscape\"") != null);
    try std.testing.expect(std.mem.find(u8, rebuilt_req, "\"strength\":0.80") != null);
}
