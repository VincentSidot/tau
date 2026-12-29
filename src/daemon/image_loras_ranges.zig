//! Parsing and per-model limit validation helpers for LoRA `steps` and `guidance`
//! ranges stored in `~/.config/tau/image-loras.zon` (`#92`).

const std = @import("std");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const image_loras = @import("image_loras.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

/// Errors returned while parsing a `steps` or `guidance` JSON range object.
pub const RangeParseError = error{
    BadType,
    UnknownKey,
    OutOfRange,
};

/// Per-model `steps` and `guidance` bounds advertised by Neutrino `GET /v1/capabilities` (`#92`).
pub const ModelParamLimits = struct {
    id: []const u8,
    steps_min: ?u32 = null,
    steps_max: ?u32 = null,
    guidance_min: ?f32 = null,
    guidance_max: ?f32 = null,
};

fn isAllowedRangeKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "min") or std.mem.eql(u8, key, "max") or std.mem.eql(u8, key, "usual");
}

/// Parses JSON `"steps"` (`null` or `{"min":N,"max":M,"usual"?:U}`) with strict bounds validation.
pub fn parseStepsJson(v: std.json.Value) RangeParseError!?image_loras.StepsRange {
    if (v == .null) return null;
    if (v != .object) return error.BadType;
    const o = v.object;
    var kit = o.iterator();
    while (kit.next()) |kv| {
        if (!isAllowedRangeKey(kv.key_ptr.*)) return error.UnknownKey;
    }
    const min_v = o.get("min") orelse return error.BadType;
    const max_v = o.get("max") orelse return error.BadType;
    if (min_v != .integer or max_v != .integer) return error.BadType;
    if (min_v.integer < 1 or max_v.integer < min_v.integer or max_v.integer > 1000) return error.OutOfRange;
    var usual_opt: ?u32 = null;
    if (o.get("usual")) |uv| switch (uv) {
        .null => {},
        .integer => |n| {
            if (n < min_v.integer or n > max_v.integer) return error.OutOfRange;
            usual_opt = @intCast(n);
        },
        else => return error.BadType,
    };
    return .{
        .min = @intCast(min_v.integer),
        .max = @intCast(max_v.integer),
        .usual = usual_opt,
    };
}

fn jsonNumber(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |f| if (std.math.isFinite(f)) f else null,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

/// Parses JSON `"guidance"` (`null` or `{"min":X,"max":Y,"usual"?:U}`) with strict bounds validation.
pub fn parseGuidanceJson(v: std.json.Value) RangeParseError!?image_loras.GuidanceRange {
    if (v == .null) return null;
    if (v != .object) return error.BadType;
    const o = v.object;
    var kit = o.iterator();
    while (kit.next()) |kv| {
        if (!isAllowedRangeKey(kv.key_ptr.*)) return error.UnknownKey;
    }
    const min_v = o.get("min") orelse return error.BadType;
    const max_v = o.get("max") orelse return error.BadType;
    const min_f = jsonNumber(min_v) orelse return error.BadType;
    const max_f = jsonNumber(max_v) orelse return error.BadType;
    if (min_f < 0.0 or max_f < min_f or max_f > 100.0) return error.OutOfRange;
    var usual_opt: ?f32 = null;
    if (o.get("usual")) |uv| switch (uv) {
        .null => {},
        else => {
            const uf = jsonNumber(uv) orelse return error.BadType;
            if (uf < min_f or uf > max_f) return error.OutOfRange;
            usual_opt = @floatCast(uf);
        },
    };
    return .{
        .min = @floatCast(min_f),
        .max = @floatCast(max_f),
        .usual = usual_opt,
    };
}

/// Fetches per-model `steps` / `guidance` limits from Neutrino `GET /v1/capabilities` (best-effort).
pub fn fetchModelParamLimits(a: Allocator, d: *const daemon_mod.Daemon) Allocator.Error![]ModelParamLimits {
    if (d.config.image_caps_json_override) |raw| {
        return parseModelParamLimits(a, raw);
    }
    var resp = llm.image_api.proxyGetRaw(d.io, d.config.neutrino_url, a, "/v1/capabilities", 2 << 20) catch |err| {
        log.debug("fetchModelParamLimits upstream unavailable: {t}", .{err});
        return &.{};
    };
    defer resp.deinit(a);
    if (resp.status < 200 or resp.status >= 300) return &.{};
    return parseModelParamLimits(a, resp.body);
}

/// Parses `image.models[]` steps/guidance min/max bounds from a `/v1/capabilities` JSON payload.
pub fn parseModelParamLimits(a: Allocator, raw_json: []const u8) Allocator.Error![]ModelParamLimits {
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_json, .{}) catch return &.{};
    defer parsed.deinit();
    if (parsed.value != .object) return &.{};
    const img_v = parsed.value.object.get("image") orelse return &.{};
    if (img_v != .object) return &.{};
    const mv = img_v.object.get("models") orelse return &.{};
    if (mv != .array) return &.{};

    var out: std.ArrayList(ModelParamLimits) = .empty;
    errdefer out.deinit(a);
    for (mv.array.items) |entry| {
        if (entry != .object) continue;
        const eo = entry.object;
        const id_s = if (eo.get("id")) |v| (if (v == .string) v.string else "") else "";
        if (id_s.len == 0) continue;
        var lim: ModelParamLimits = .{ .id = try a.dupe(u8, id_s) };
        if (eo.get("steps")) |sv| if (sv == .object) {
            if (sv.object.get("min")) |v| if (v == .integer and v.integer >= 1) {
                lim.steps_min = @intCast(v.integer);
            };
            if (sv.object.get("max")) |v| if (v == .integer and v.integer >= 1) {
                lim.steps_max = @intCast(v.integer);
            };
        };
        if (eo.get("min_steps")) |v| if (v == .integer and v.integer >= 1) {
            lim.steps_min = @intCast(v.integer);
        };
        if (eo.get("max_steps")) |v| if (v == .integer and v.integer >= 1) {
            lim.steps_max = @intCast(v.integer);
        };
        if (eo.get("guidance")) |gv| if (gv == .object) {
            if (gv.object.get("min")) |v| if (jsonNumber(v)) |f| if (f >= 0.0) {
                lim.guidance_min = @floatCast(f);
            };
            if (gv.object.get("max")) |v| if (jsonNumber(v)) |f| if (f >= 0.0) {
                lim.guidance_max = @floatCast(f);
            };
        };
        if (eo.get("min_guidance")) |v| if (jsonNumber(v)) |f| if (f >= 0.0) {
            lim.guidance_min = @floatCast(f);
        };
        if (eo.get("max_guidance")) |v| if (jsonNumber(v)) |f| if (f >= 0.0) {
            lim.guidance_max = @floatCast(f);
        };
        try out.append(a, lim);
    }
    return out.toOwnedSlice(a);
}

/// Validates LoRA `steps` / `guidance` ranges against advertised limits of `eff_models`.
/// Returns an owned error string when out of bounds, or `null` when valid.
pub fn validateRangesAgainstModels(
    a: Allocator,
    steps_opt: ?image_loras.StepsRange,
    guidance_opt: ?image_loras.GuidanceRange,
    eff_models: []const []const u8,
    mlimits: []const ModelParamLimits,
) Allocator.Error!?[]u8 {
    for (eff_models) |mid| {
        for (mlimits) |ml| {
            if (!std.ascii.eqlIgnoreCase(ml.id, mid)) continue;
            if (steps_opt) |sr| {
                if (ml.steps_min) |mmin| {
                    if (sr.min < mmin) {
                        return try a.print("steps min {d} is below model '{s}' limit ({d}..{d})", .{
                            sr.min, ml.id, mmin, ml.steps_max orelse 1000,
                        });
                    }
                }
                if (ml.steps_max) |mmax| {
                    if (sr.max > mmax) {
                        return try a.print("steps max {d} exceeds model '{s}' limit ({d}..{d})", .{
                            sr.max, ml.id, ml.steps_min orelse 1, mmax,
                        });
                    }
                }
            }
            if (guidance_opt) |gr| {
                if (ml.guidance_min) |mmin| {
                    if (gr.min < mmin - 1e-5) {
                        return try a.print("guidance min {d} is below model '{s}' limit ({d}..{d})", .{
                            gr.min, ml.id, mmin, ml.guidance_max orelse 100.0,
                        });
                    }
                }
                if (ml.guidance_max) |mmax| {
                    if (gr.max > mmax + 1e-5) {
                        return try a.print("guidance max {d} exceeds model '{s}' limit ({d}..{d})", .{
                            gr.max, ml.id, ml.guidance_min orelse 0.0, mmax,
                        });
                    }
                }
            }
        }
    }
    return null;
}
