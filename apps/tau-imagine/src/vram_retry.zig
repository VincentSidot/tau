//! Structured `vram_too_small` parser, single automatic fit-retry wrapper,
//! numeric failure formatting, and in-memory source downscaling (`#101`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const sfmt = @import("source_format.zig");
const ierr = @import("image_errors.zig");

const Allocator = std.mem.Allocator;

/// Structured details extracted from a Neutrino `507 vram_too_small` JSON or SSE error (`#178`, `#182`, `#189`).
pub const VramRefusal = struct {
    need_mib: ?u64 = null,
    available_mib: ?u64 = null,
    max_pixels_now: ?u64 = null,
    max_pixels_now_edit: ?u64 = null,
    /// `true` when the `"fits"` field was explicitly present in the payload (including `"fits": null`).
    has_fits_field: bool = false,
    fits_w: ?u32 = null,
    fits_h: ?u32 = null,
};

/// Result of `postImageWithVramRetry` (`#101`).
pub const ImageCallOutcome = union(enum) {
    ok: struct {
        resp_json: []u8,
        actual_w: u32,
        actual_h: u32,
        retried: bool = false,
        asked_w: u32 = 0,
        asked_h: u32 = 0,

        /// Releases owned response JSON buffer.
        pub fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.resp_json);
        }
    },
    err: struct {
        cause_key: []const u8,
        message: []u8,

        /// Releases owned error message buffer.
        pub fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.message);
        }
    },
};

/// Extracts structured `vram_too_small` fields from a JSON error response (either
/// `{"error":{"code":"vram_too_small",...}}` or flat `{"type":"error","code":"vram_too_small",...}`).
/// Returns `null` when the payload is not a `vram_too_small` error.
pub fn parseVramRefusal(gpa: Allocator, raw_json: []const u8) Allocator.Error!?VramRefusal {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    return extractVramRefusalFromObj(parsed.value.object);
}

/// Extracts `VramRefusal` from an already-parsed JSON response object.
pub fn extractVramRefusalFromObj(root: std.json.ObjectMap) ?VramRefusal {
    const err_obj: std.json.ObjectMap = if (root.get("error")) |ev|
        (if (ev == .object) ev.object else root)
    else
        root;

    const code = if (err_obj.get("code")) |cv| (if (cv == .string) cv.string else "") else "";
    if (!std.mem.eql(u8, code, "vram_too_small")) return null;

    var out: VramRefusal = .{};
    if (err_obj.get("need_mib")) |v| if (v == .integer and v.integer >= 0) {
        out.need_mib = @intCast(v.integer);
    };
    if (err_obj.get("available_mib")) |v| if (v == .integer and v.integer >= 0) {
        out.available_mib = @intCast(v.integer);
    };
    if (err_obj.get("max_pixels_now")) |v| if (v == .integer and v.integer > 0) {
        out.max_pixels_now = @intCast(v.integer);
    };
    if (err_obj.get("max_pixels_now_edit")) |v| if (v == .integer and v.integer > 0) {
        out.max_pixels_now_edit = @intCast(v.integer);
    };
    if (err_obj.get("fits")) |fv| {
        out.has_fits_field = true;
        if (fv == .object) {
            const wv = fv.object.get("w") orelse fv.object.get("width");
            const hv = fv.object.get("h") orelse fv.object.get("height");
            if (wv != null and hv != null and wv.? == .integer and hv.? == .integer and wv.?.integer > 0 and hv.?.integer > 0) {
                out.fits_w = @intCast(wv.?.integer);
                out.fits_h = @intCast(hv.?.integer);
            }
        }
    }
    return out;
}

/// Computes the largest fitting `(w, h)` advertised by `refusal` for a request originally
/// targeting `(asked_w, asked_h)` (`#101`):
/// - Honors explicit `"fits": {"w","h"}` (`neutrino#189`).
/// - Returns `null` when `"fits": null` (nothing fits).
/// - Falls back to `max_pixels_now_edit` (or `max_pixels_now`) when `"fits"` is absent (older Neutrino).
pub fn resolveRetrySize(
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    is_edit: bool,
    asked_w: u32,
    asked_h: u32,
    refusal: VramRefusal,
) ?sfmt.ImageDims {
    if (refusal.has_fits_field) {
        if (refusal.fits_w != null and refusal.fits_h != null) {
            return .{ .width = refusal.fits_w.?, .height = refusal.fits_h.? };
        }
        return null;
    }
    const px_budget: u64 = if (is_edit)
        (refusal.max_pixels_now_edit orelse refusal.max_pixels_now orelse return null)
    else
        (refusal.max_pixels_now orelse return null);
    const model_opt = caps.findModel(model_id);
    const c: dc.SizeConstraints = if (model_opt) |m| m.constraints else .{};
    return sfmt.fitSizeToPixelBudget(c, asked_w, asked_h, @min(c.max_pixels, px_budget));
}

/// Formats an actionable numeric VRAM refusal message containing the requested size,
/// memory needed vs available, and the largest size that would pass (`#101`).
pub fn formatVramRefusalMessageAlloc(
    gpa: Allocator,
    asked_w: u32,
    asked_h: u32,
    refusal: VramRefusal,
    best_fit: ?sfmt.ImageDims,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.print(gpa, "Not enough GPU memory for {d}x{d}", .{ asked_w, asked_h });
    if (refusal.need_mib != null and refusal.available_mib != null) {
        try out.print(gpa, " (need {d} MiB, {d} MiB free)", .{ refusal.need_mib.?, refusal.available_mib.? });
    } else if (refusal.available_mib) |avail| {
        try out.print(gpa, " ({d} MiB free)", .{avail});
    }
    if (best_fit) |bf| {
        const mp = (@as(f64, @floatFromInt(@as(u64, bf.width) * @as(u64, bf.height)))) / 1_000_000.0;
        try out.print(gpa, ". Largest size that fits with these proportions: {d}x{d} (~{d:.2} MP).", .{ bf.width, bf.height, mp });
    } else {
        try out.appendSlice(gpa, ". Nothing fits in GPU memory right now.");
    }
    return out.toOwnedSlice(gpa);
}

/// Downscales `primary_src_bytes` in memory to `(target_w, target_h)` when it is a larger
/// PNG with matching proportions (`<= 3%` aspect delta) and NOT a region edit (`#101`).
/// Never writes to disk; returns `null` when no resize is needed or possible.
pub fn maybeDownscalePrimaryPngDataUri(
    gpa: Allocator,
    primary_src_bytes: ?[]const u8,
    target_w: u32,
    target_h: u32,
    is_region_edit: bool,
) Allocator.Error!?[]u8 {
    if (is_region_edit) return null;
    const raw = primary_src_bytes orelse return null;
    const dims = art.png.readPngDimensions(raw) orelse return null;
    if (dims.width <= target_w and dims.height <= target_h) return null;

    const src_r = @as(f64, @floatFromInt(dims.width)) / @as(f64, @floatFromInt(dims.height));
    const tgt_r = @as(f64, @floatFromInt(target_w)) / @as(f64, @floatFromInt(target_h));
    if (@abs(src_r - tgt_r) / @max(src_r, 1e-6) > 0.03) return null;

    var dec = art.png.decodePngRgb(gpa, raw) catch return null;
    defer dec.deinit(gpa);
    var resized = art.png.resizeRgb(gpa, dec, target_w, target_h) catch return null;
    defer resized.deinit(gpa);
    const png_bytes = art.png.encodePngRgb(gpa, resized) catch return null;
    defer gpa.free(png_bytes);
    return try art.encodePngDataUri(gpa, png_bytes);
}

/// Rewrites `"width"`, `"height"`, and optionally `images[0]` inside a `/v1/images/*` JSON body
/// while preserving every other field (`prompt`, `seed`, `steps`, `guidance`, `loras`, `denoise`, etc.).
fn rewriteBodyForRetryAlloc(
    gpa: Allocator,
    raw_body: []const u8,
    new_w: u32,
    new_h: u32,
    new_primary_uri: ?[]const u8,
) Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_body, .{}) catch return null;
    if (parsed.value != .object) return null;
    const obj = &parsed.value.object;
    try obj.put(a, "width", .{ .integer = @intCast(new_w) });
    try obj.put(a, "height", .{ .integer = @intCast(new_h) });
    if (new_primary_uri) |uri| {
        if (obj.getPtr("images")) |iv| {
            if (iv.* == .array and iv.array.items.len > 0) {
                iv.array.items[0] = .{ .string = uri };
            }
        }
    }
    return try std.json.Stringify.valueAlloc(gpa, parsed.value, .{});
}

/// Posts a `/v1/images/{generations|edits}` JSON payload. On `vram_too_small`:
/// reads `fits` (`neutrino#189`) or `max_pixels_now_edit`/`max_pixels_now` and retries
/// **once automatically** at that size (keeping the exact same proportions, seed, and choices).
/// On a second refusal (or when nothing fits), returns `.err` with the exact numbers (`#101`).
pub fn postImageWithVramRetry(
    gpa: Allocator,
    backend: dc.Backend,
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    is_edit: bool,
    raw_body: []const u8,
    asked_w: u32,
    asked_h: u32,
    primary_src_bytes: ?[]const u8,
    is_region_edit: bool,
) Allocator.Error!ImageCallOutcome {
    const resp1 = backend.postImage(gpa, is_edit, raw_body) catch |err| {
        const tr = try ierr.translateImageError(gpa, @errorName(err));
        return .{ .err = .{ .cause_key = tr.cause_key, .message = tr.message } };
    };
    if (hasDataArray(gpa, resp1)) {
        return .{ .ok = .{
            .resp_json = resp1,
            .actual_w = asked_w,
            .actual_h = asked_h,
            .retried = false,
            .asked_w = asked_w,
            .asked_h = asked_h,
        } };
    }

    const ref1_opt = try parseVramRefusal(gpa, resp1);
    if (ref1_opt) |ref1| {
        gpa.free(resp1);
        const retry_dims_opt = resolveRetrySize(caps, model_id, is_edit, asked_w, asked_h, ref1);
        const can_retry = if (retry_dims_opt) |rd|
            (@as(u64, rd.width) * @as(u64, rd.height) < @as(u64, asked_w) * @as(u64, asked_h))
        else
            false;
        if (!can_retry) {
            const msg = try formatVramRefusalMessageAlloc(gpa, asked_w, asked_h, ref1, retry_dims_opt);
            return .{ .err = .{ .cause_key = "vram_oom", .message = msg } };
        }
        const rd = retry_dims_opt.?;
        const down_uri = if (is_edit)
            try maybeDownscalePrimaryPngDataUri(gpa, primary_src_bytes, rd.width, rd.height, is_region_edit)
        else
            null;
        defer if (down_uri) |u| gpa.free(u);

        const retry_body = (try rewriteBodyForRetryAlloc(gpa, raw_body, rd.width, rd.height, down_uri)) orelse {
            const msg = try formatVramRefusalMessageAlloc(gpa, asked_w, asked_h, ref1, rd);
            return .{ .err = .{ .cause_key = "vram_oom", .message = msg } };
        };
        defer gpa.free(retry_body);

        const resp2 = backend.postImage(gpa, is_edit, retry_body) catch |err| {
            const tr = try ierr.translateImageError(gpa, @errorName(err));
            return .{ .err = .{ .cause_key = tr.cause_key, .message = tr.message } };
        };
        if (hasDataArray(gpa, resp2)) {
            return .{ .ok = .{
                .resp_json = resp2,
                .actual_w = rd.width,
                .actual_h = rd.height,
                .retried = true,
                .asked_w = asked_w,
                .asked_h = asked_h,
            } };
        }
        const ref2_opt = try parseVramRefusal(gpa, resp2);
        if (ref2_opt) |ref2| {
            gpa.free(resp2);
            const best2 = resolveRetrySize(caps, model_id, is_edit, rd.width, rd.height, ref2);
            const msg = try formatVramRefusalMessageAlloc(gpa, rd.width, rd.height, ref2, best2);
            return .{ .err = .{ .cause_key = "vram_oom", .message = msg } };
        }
        defer gpa.free(resp2);
        return translateRawJsonError(gpa, resp2);
    }

    defer gpa.free(resp1);
    return translateRawJsonError(gpa, resp1);
}

fn hasDataArray(gpa: Allocator, raw_json: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const dv = parsed.value.object.get("data") orelse return false;
    return dv == .array and dv.array.items.len > 0;
}

fn translateRawJsonError(gpa: Allocator, resp_json: []const u8) Allocator.Error!ImageCallOutcome {
    var raw_msg: []const u8 = resp_json;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, resp_json, .{}) catch null;
    defer if (parsed) |*p| p.deinit();
    if (parsed) |p| {
        if (p.value == .object) {
            const ro = p.value.object;
            if (ro.get("error")) |ev| {
                if (ev == .string and ev.string.len > 0) {
                    raw_msg = ev.string;
                } else if (ev == .object) {
                    if (ev.object.get("message")) |mv| if (mv == .string and mv.string.len > 0) {
                        raw_msg = mv.string;
                    };
                }
            } else if (ro.get("message")) |mv| {
                if (mv == .string and mv.string.len > 0) raw_msg = mv.string;
            }
        }
    }
    const tr = try ierr.translateImageError(gpa, raw_msg);
    return .{ .err = .{ .cause_key = tr.cause_key, .message = tr.message } };
}
