//! Image LoRA `steps` and `guidance` range intersection, conflict detection,
//! parameter resolution (clamping director requests, honoring `usual` / `quality`),
//! and concise director range hint formatting (`#92`).

const std = @import("std");
const dc = @import("daemon_client.zig");

const Allocator = std.mem.Allocator;

/// Combined effective `steps` and `guidance` ranges across all active LoRAs (`#92`).
pub const CombinedRanges = struct {
    steps: ?dc.StepsRange = null,
    guidance: ?dc.GuidanceRange = null,

    /// Returns `true` when at least one active LoRA imposes a `steps` or `guidance` range.
    pub fn hasAny(self: CombinedRanges) bool {
        return self.steps != null or self.guidance != null;
    }
};

/// Machine-readable conflict details emitted on HTTP 400 when two LoRAs share no valid range (`#92`).
pub const ConflictDetail = struct {
    /// Human-readable message naming both LoRAs and both ranges.
    message: []u8,
    /// Parameter that conflicted (`"steps"` or `"guidance"`).
    on: []const u8,
    /// Exact IDs of the two conflicting LoRAs.
    loras: [2][]u8,

    /// Releases all owned strings.
    pub fn deinit(self: *ConflictDetail, gpa: Allocator) void {
        gpa.free(self.message);
        gpa.free(self.loras[0]);
        gpa.free(self.loras[1]);
    }
};

/// Result of intersecting the ranges of all active LoRAs.
pub const CombineOutcome = union(enum) {
    ok: CombinedRanges,
    conflict: ConflictDetail,

    /// Releases owned memory if this outcome is a conflict.
    pub fn deinit(self: *CombineOutcome, gpa: Allocator) void {
        switch (self.*) {
            .ok => {},
            .conflict => |*c| c.deinit(gpa),
        }
    }
};

/// Effective draw parameters after applying user overrides, LoRA ranges, `quality`, and model defaults (`#92`).
pub const ResolvedDrawParams = struct {
    steps: ?u32 = null,
    guidance: ?f32 = null,
    /// Non-null when the director asked for a `steps` value outside the LoRA range and it was clamped.
    steps_clamped_from: ?u32 = null,
    /// Non-null when the director asked for a `guidance` value outside the LoRA range and it was clamped.
    guidance_clamped_from: ?f32 = null,
    /// Short provenance tag (`"user" | "lora" | "director" | "model"`).
    steps_reason: ?[]const u8 = null,
    /// Short provenance tag (`"user" | "lora" | "director" | "model"`).
    guidance_reason: ?[]const u8 = null,
};

fn displayName(info: dc.LoraInfo) []const u8 {
    return if (info.title.len > 0) info.title else info.id;
}

/// Intersects the `steps` and `guidance` ranges of all `active_loras` (`#92`).
/// LoRAs without ranges constrain nothing; disjoint ranges return `.conflict` naming both LoRAs and ranges.
pub fn combineLoraRanges(
    gpa: Allocator,
    caps: *const dc.CapabilitiesInfo,
    active_loras: anytype,
) Allocator.Error!CombineOutcome {
    var s_min: u32 = 0;
    var s_max: u32 = 0;
    var has_steps = false;
    var s_min_id: []const u8 = "";
    var s_min_name: []const u8 = "";
    var s_min_orig: dc.StepsRange = .{ .min = 1, .max = 1 };
    var s_max_id: []const u8 = "";
    var s_max_name: []const u8 = "";
    var s_max_orig: dc.StepsRange = .{ .min = 1, .max = 1 };
    var s_usual_sum: u64 = 0;
    var s_usual_cnt: u64 = 0;

    var g_min: f32 = 0.0;
    var g_max: f32 = 0.0;
    var has_guid = false;
    var g_min_id: []const u8 = "";
    var g_min_name: []const u8 = "";
    var g_min_orig: dc.GuidanceRange = .{ .min = 0.0, .max = 0.0 };
    var g_max_id: []const u8 = "";
    var g_max_name: []const u8 = "";
    var g_max_orig: dc.GuidanceRange = .{ .min = 0.0, .max = 0.0 };
    var g_usual_sum: f64 = 0.0;
    var g_usual_cnt: usize = 0;

    for (active_loras) |lr| {
        const info = caps.findAnyLora(lr.id) orelse continue;
        if (info.steps) |sr| {
            if (!has_steps) {
                has_steps = true;
                s_min = sr.min;
                s_max = sr.max;
                s_min_id = info.id;
                s_min_name = displayName(info);
                s_min_orig = sr;
                s_max_id = info.id;
                s_max_name = displayName(info);
                s_max_orig = sr;
            } else {
                const cand_min = @max(s_min, sr.min);
                const cand_max = @min(s_max, sr.max);
                if (cand_min > cand_max) {
                    const a_id = if (sr.min > s_max) s_max_id else s_min_id;
                    const a_name = if (sr.min > s_max) s_max_name else s_min_name;
                    const a_r = if (sr.min > s_max) s_max_orig else s_min_orig;
                    const b_id = info.id;
                    const b_name = displayName(info);
                    const msg = try gpa.print(
                        "LoRAs '{s}' (steps {d}..{d}) and '{s}' (steps {d}..{d}) have incompatible steps ranges",
                        .{ a_name, a_r.min, a_r.max, b_name, sr.min, sr.max },
                    );
                    errdefer gpa.free(msg);
                    const id0 = try gpa.dupe(u8, a_id);
                    errdefer gpa.free(id0);
                    const id1 = try gpa.dupe(u8, b_id);
                    return .{ .conflict = .{ .message = msg, .on = "steps", .loras = .{ id0, id1 } } };
                }
                if (sr.min > s_min) {
                    s_min = sr.min;
                    s_min_id = info.id;
                    s_min_name = displayName(info);
                    s_min_orig = sr;
                }
                if (sr.max < s_max) {
                    s_max = sr.max;
                    s_max_id = info.id;
                    s_max_name = displayName(info);
                    s_max_orig = sr;
                }
            }
            if (sr.usual) |u| {
                s_usual_sum += u;
                s_usual_cnt += 1;
            }
        }

        if (info.guidance) |gr| {
            if (!has_guid) {
                has_guid = true;
                g_min = gr.min;
                g_max = gr.max;
                g_min_id = info.id;
                g_min_name = displayName(info);
                g_min_orig = gr;
                g_max_id = info.id;
                g_max_name = displayName(info);
                g_max_orig = gr;
            } else {
                const cand_min = @max(g_min, gr.min);
                const cand_max = @min(g_max, gr.max);
                if (cand_min > cand_max + 1e-5) {
                    const a_id = if (gr.min > g_max) g_max_id else g_min_id;
                    const a_name = if (gr.min > g_max) g_max_name else g_min_name;
                    const a_r = if (gr.min > g_max) g_max_orig else g_min_orig;
                    const b_id = info.id;
                    const b_name = displayName(info);
                    const msg = try gpa.print(
                        "LoRAs '{s}' (guidance {d}..{d}) and '{s}' (guidance {d}..{d}) have incompatible guidance ranges",
                        .{ a_name, a_r.min, a_r.max, b_name, gr.min, gr.max },
                    );
                    errdefer gpa.free(msg);
                    const id0 = try gpa.dupe(u8, a_id);
                    errdefer gpa.free(id0);
                    const id1 = try gpa.dupe(u8, b_id);
                    return .{ .conflict = .{ .message = msg, .on = "guidance", .loras = .{ id0, id1 } } };
                }
                if (gr.min > g_min) {
                    g_min = gr.min;
                    g_min_id = info.id;
                    g_min_name = displayName(info);
                    g_min_orig = gr;
                }
                if (gr.max < g_max) {
                    g_max = gr.max;
                    g_max_id = info.id;
                    g_max_name = displayName(info);
                    g_max_orig = gr;
                }
                if (g_min > g_max) g_min = g_max;
            }
            if (gr.usual) |u| {
                g_usual_sum += u;
                g_usual_cnt += 1;
            }
        }
    }

    var out: CombinedRanges = .{};
    if (has_steps) {
        const comb_usual: ?u32 = if (s_usual_cnt > 0) blk: {
            const avg: u32 = @intCast((s_usual_sum + (s_usual_cnt / 2)) / s_usual_cnt);
            break :blk std.math.clamp(avg, s_min, s_max);
        } else null;
        out.steps = .{ .min = s_min, .max = s_max, .usual = comb_usual };
    }
    if (has_guid) {
        const comb_usual: ?f32 = if (g_usual_cnt > 0) blk: {
            const avg: f32 = @floatCast(g_usual_sum / @as(f64, @floatFromInt(g_usual_cnt)));
            break :blk std.math.clamp(avg, g_min, g_max);
        } else null;
        out.guidance = .{ .min = g_min, .max = g_max, .usual = comb_usual };
    }
    return .{ .ok = out };
}

/// Resolves effective `steps` and `guidance` for any draw pass (draft, edit, retouch, or final) (`#92`).
pub fn resolveDrawParams(
    combined: CombinedRanges,
    model_opt: ?dc.ImageModelInfo,
    preset_steps: ?u32,
    quality_opt: ?[]const u8,
    user_steps: ?u32,
    user_guidance: ?f32,
    director_steps: ?u32,
    director_guidance: ?f32,
) ResolvedDrawParams {
    var out: ResolvedDrawParams = .{};

    // 1. Steps resolution.
    if (user_steps) |us| {
        out.steps = us;
        out.steps_reason = "user";
    } else if (combined.steps) |sr| {
        if (director_steps) |ds| {
            const clamped = std.math.clamp(ds, sr.min, sr.max);
            out.steps = clamped;
            out.steps_reason = "lora";
            if (clamped != ds) out.steps_clamped_from = ds;
        } else {
            const model_def: u32 = preset_steps orelse (if (model_opt) |m| m.default_steps else 6);
            const base: u32 = sr.usual orelse std.math.clamp(model_def, sr.min, sr.max);
            if (quality_opt) |q| {
                if (std.ascii.eqlIgnoreCase(q, "draft")) {
                    out.steps = sr.min;
                } else if (std.ascii.eqlIgnoreCase(q, "quality")) {
                    out.steps = sr.max;
                } else {
                    out.steps = base;
                }
            } else {
                out.steps = base;
            }
            out.steps_reason = "lora";
        }
    } else if (director_steps) |ds| {
        out.steps = ds;
        out.steps_reason = "director";
    } else if (preset_steps) |ps| {
        out.steps = ps;
        out.steps_reason = "model";
    } else if (model_opt) |m| {
        out.steps = m.default_steps;
        out.steps_reason = "model";
    }

    // 2. Guidance resolution.
    if (user_guidance) |ug| {
        out.guidance = ug;
        out.guidance_reason = "user";
    } else if (combined.guidance) |gr| {
        if (director_guidance) |dg| {
            const clamped = std.math.clamp(dg, gr.min, gr.max);
            out.guidance = clamped;
            out.guidance_reason = "lora";
            if (@abs(clamped - dg) > 1e-4) out.guidance_clamped_from = dg;
        } else {
            const model_def: f32 = if (model_opt) |m| (m.default_guidance orelse 3.5) else 3.5;
            out.guidance = gr.usual orelse std.math.clamp(model_def, gr.min, gr.max);
            out.guidance_reason = "lora";
        }
    } else if (director_guidance) |dg| {
        out.guidance = dg;
        out.guidance_reason = "director";
    } else if (model_opt) |m| {
        if (m.default_guidance) |mg| {
            out.guidance = mg;
            out.guidance_reason = "model";
        }
    }

    return out;
}

/// Formats one short range line for the director prompt ONLY when a LoRA range is active (`#92`).
/// Returns an empty slice when no LoRA range applies.
pub fn formatDirectorRangeLine(gpa: Allocator, combined: CombinedRanges) Allocator.Error![]u8 {
    if (!combined.hasAny()) return gpa.dupe(u8, "");
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "\n[LORA RANGE:");
    if (combined.steps) |sr| {
        if (sr.min == sr.max) {
            try buf.print(gpa, " steps={d}", .{sr.min});
        } else {
            try buf.print(gpa, " steps={d}..{d}", .{ sr.min, sr.max });
            if (sr.usual) |u| try buf.print(gpa, " (usual {d})", .{u});
        }
    }
    if (combined.guidance) |gr| {
        if (@abs(gr.max - gr.min) < 1e-5) {
            try buf.print(gpa, " guidance={d}", .{gr.min});
        } else {
            try buf.print(gpa, " guidance={d}..{d}", .{ gr.min, gr.max });
            if (gr.usual) |u| try buf.print(gpa, " (usual {d})", .{u});
        }
    }
    try buf.append(gpa, ']');
    return buf.toOwnedSlice(gpa);
}

/// Convenience helper for draw tools: combines `active_loras` ranges, resolves effective
/// `steps` & `guidance`, and appends a clamp explanation to `notes_opt` if the director's
/// request was brought back into the LoRA range (`#92`).
pub fn resolveForDraw(
    gpa: Allocator,
    caps: *const dc.CapabilitiesInfo,
    active_loras: anytype,
    eff_model: ?[]const u8,
    preset_steps: ?u32,
    quality_opt: ?[]const u8,
    user_steps: ?u32,
    user_guidance: ?f32,
    director_steps: ?u32,
    director_guidance: ?f32,
    notes_opt: ?*std.ArrayList(u8),
) Allocator.Error!ResolvedDrawParams {
    var combined: CombinedRanges = .{};
    if (active_loras.len > 0) {
        var comb = try combineLoraRanges(gpa, caps, active_loras);
        defer comb.deinit(gpa);
        if (comb == .ok) combined = comb.ok;
    }
    const res = resolveDrawParams(
        combined,
        caps.findModel(eff_model),
        preset_steps,
        quality_opt,
        user_steps,
        user_guidance,
        director_steps,
        director_guidance,
    );
    if (notes_opt) |notes| {
        if (res.steps_clamped_from) |from| {
            const sr = combined.steps.?;
            try notes.print(gpa, " (steps adjusted from {d} to {d} for active LoRA range {d}..{d})", .{ from, res.steps.?, sr.min, sr.max });
        }
        if (res.guidance_clamped_from) |from| {
            const gr = combined.guidance.?;
            try notes.print(gpa, " (guidance adjusted from {d} to {d} for active LoRA range {d}..{d})", .{ from, res.guidance.?, gr.min, gr.max });
        }
    }
    return res;
}

/// How well an `ImageModelInfo`'s limits accommodate a combined LoRA range + user overrides (`#94`).
pub const RangeFit = enum {
    none,
    overlap,
    exact,
};

/// Zero-allocation LoRA range intersection used by `pickAutoModelForPrefs` (`#94`).
/// Returns `null` if two LoRAs have disjoint ranges.
pub fn combineRangesNoAlloc(
    caps: *const dc.CapabilitiesInfo,
    active_loras: anytype,
) ?CombinedRanges {
    var s_min: u32 = 0;
    var s_max: u32 = 0;
    var has_steps = false;
    var g_min: f32 = 0.0;
    var g_max: f32 = 0.0;
    var has_guid = false;

    for (active_loras) |lr| {
        const info = caps.findAnyLora(lr.id) orelse continue;
        if (info.steps) |sr| {
            if (!has_steps) {
                has_steps = true;
                s_min = sr.min;
                s_max = sr.max;
            } else {
                s_min = @max(s_min, sr.min);
                s_max = @min(s_max, sr.max);
                if (s_min > s_max) return null;
            }
        }
        if (info.guidance) |gr| {
            if (!has_guid) {
                has_guid = true;
                g_min = gr.min;
                g_max = gr.max;
            } else {
                g_min = @max(g_min, gr.min);
                g_max = @min(g_max, gr.max);
                if (g_min > g_max + 1e-5) return null;
                if (g_min > g_max) g_min = g_max;
            }
        }
    }
    return .{
        .steps = if (has_steps) .{ .min = s_min, .max = s_max } else null,
        .guidance = if (has_guid) .{ .min = g_min, .max = g_max } else null,
    };
}

/// Checks whether `m`'s advertised steps/guidance limits can satisfy `combined` and user overrides (`#94`).
pub fn modelFitsRanges(
    m: dc.ImageModelInfo,
    combined: CombinedRanges,
    user_steps: ?u32,
    user_guidance: ?f32,
) RangeFit {
    var fit: RangeFit = .exact;
    const ms_min: u32 = m.steps_min orelse 1;
    const ms_max: ?u32 = m.steps_max;
    if (user_steps) |us| {
        if (us < ms_min) return .none;
        if (ms_max) |mx| if (us > mx) return .none;
    }
    if (combined.steps) |sr| {
        const eff_max = ms_max orelse std.math.maxInt(u32);
        if (@max(sr.min, ms_min) > @min(sr.max, eff_max)) return .none;
        if (sr.min < ms_min or sr.max > eff_max) fit = .overlap;
    }

    const mg_min: f32 = m.guidance_min orelse 0.0;
    const mg_max: ?f32 = m.guidance_max;
    if (user_guidance) |ug| {
        if (!std.math.isFinite(ug) or ug < mg_min - 1e-5) return .none;
        if (mg_max) |mx| if (ug > mx + 1e-5) return .none;
    }
    if (combined.guidance) |gr| {
        const eff_max = mg_max orelse 1000.0;
        if (@max(gr.min, mg_min) > @min(gr.max, eff_max) + 1e-5) return .none;
        if (gr.min < mg_min - 1e-5 or gr.max > eff_max + 1e-5) fit = .overlap;
    }
    return fit;
}

/// Validates that active LoRA `combined` ranges overlap with an explicit `model`'s advertised limits (`#94`).
pub fn validateCombinedRangesAgainstModel(
    gpa: Allocator,
    combined: CombinedRanges,
    m: dc.ImageModelInfo,
) Allocator.Error!?[]u8 {
    if (combined.steps) |sr| {
        const ms_min = m.steps_min orelse 1;
        const ms_max = m.steps_max orelse std.math.maxInt(u32);
        if (@max(sr.min, ms_min) > @min(sr.max, ms_max)) {
            return try gpa.print("active LoRA steps range ({d}..{d}) is outside model '{s}' range ({d}..{d})", .{
                sr.min, sr.max, m.id, ms_min, ms_max,
            });
        }
    }
    if (combined.guidance) |gr| {
        const mg_min = m.guidance_min orelse 0.0;
        const mg_max = m.guidance_max orelse 1000.0;
        if (@max(gr.min, mg_min) > @min(gr.max, mg_max) + 1e-5) {
            return try gpa.print("active LoRA guidance range ({d}..{d}) is outside model '{s}' range ({d}..{d})", .{
                gr.min, gr.max, m.id, mg_min, mg_max,
            });
        }
    }
    return null;
}

/// Validates user-chosen `steps` and `guidance` against active LoRA ranges AND model limits (`#92`).
/// Returns an owned human error message (including the valid range) when out of bounds, else `null`.
pub fn validateUserStepsAndGuidance(
    gpa: Allocator,
    combined: CombinedRanges,
    model_opt: ?dc.ImageModelInfo,
    user_steps: ?u32,
    user_guidance: ?f32,
) Allocator.Error!?[]u8 {
    if (user_steps) |us| {
        if (us == 0) {
            return try gpa.dupe(u8, "image.steps must be at least 1");
        }
        if (combined.steps) |sr| {
            if (us < sr.min or us > sr.max) {
                return try gpa.print("image.steps={d} is outside the active LoRA range ({d}..{d})", .{ us, sr.min, sr.max });
            }
        }
        if (model_opt) |m| {
            const m_min = m.steps_min orelse 1;
            if (us < m_min) {
                return try gpa.print("image.steps={d} is outside model '{s}' range ({d}..{d})", .{ us, m.id, m_min, m.steps_max orelse 1000 });
            }
            if (m.steps_max) |m_max| {
                if (us > m_max) {
                    return try gpa.print("image.steps={d} is outside model '{s}' range ({d}..{d})", .{ us, m.id, m_min, m_max });
                }
            }
        }
    }
    if (user_guidance) |ug| {
        if (!std.math.isFinite(ug) or ug < 0.0) {
            return try gpa.dupe(u8, "image.guidance must be a finite number >= 0");
        }
        if (combined.guidance) |gr| {
            if (ug < gr.min - 1e-5 or ug > gr.max + 1e-5) {
                return try gpa.print("image.guidance={d} is outside the active LoRA range ({d}..{d})", .{ ug, gr.min, gr.max });
            }
        }
        if (model_opt) |m| {
            const m_min = m.guidance_min orelse 0.0;
            if (ug < m_min - 1e-5) {
                return try gpa.print("image.guidance={d} is outside model '{s}' range ({d}..{d})", .{ ug, m.id, m_min, m.guidance_max orelse 100.0 });
            }
            if (m.guidance_max) |m_max| {
                if (ug > m_max + 1e-5) {
                    return try gpa.print("image.guidance={d} is outside model '{s}' range ({d}..{d})", .{ ug, m.id, m_min, m_max });
                }
            }
        }
    }
    return null;
}
