//! Extended pre-GPU Ideogram 4 / 4.6 structured JSON linter & silent normalizer (`#61`).
//!
//! Validates required & allowed keys, schema structure, `#RRGGBB` hex colors
//! (<= 16 globally, <= 5 per element), and 0..1000 bboxes with text overlap guard.
//! Silently normalizes key order (`high_level_description`, `style_description`,
//! `compositional_deconstruction`; element keys `type`, `bbox`, `text`, `desc`,
//! `color_palette`) and uppercase `#RRGGBB` hex codes without altering meaning.

const std = @import("std");
const protocol = @import("protocol");
const art = @import("artifacts.zig");

const Allocator = std.mem.Allocator;

/// Result of Ideogram 4 / 4.6 JSON validation + optional silently normalized JSON.
pub const LintResult = struct {
    valid: bool,
    message: []u8,
    /// When `valid` and input was JSON, holds the canonical key-ordered + uppercase-hex JSON.
    normalized_json: ?[]u8 = null,

    /// Releases owned message and normalized JSON.
    pub fn deinit(self: *LintResult, gpa: Allocator) void {
        gpa.free(self.message);
        if (self.normalized_json) |nj| gpa.free(nj);
    }
};

/// Validates an Ideogram JSON prompt and produces a silently normalized canonical JSON string.
pub fn lintAndNormalize(gpa: Allocator, prompt: []const u8) Allocator.Error!LintResult {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') {
        return .{ .valid = true, .message = try gpa.dupe(u8, "plain-text prompt (non-JSON)") };
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch {
        return .{ .valid = false, .message = try gpa.dupe(u8, "invalid JSON syntax in Ideogram prompt") };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .valid = false, .message = try gpa.dupe(u8, "Ideogram JSON prompt must be a JSON object") };
    }

    const root = parsed.value.object;
    // Check top-level keys (reject unknown keys like `aspect_ratio`).
    var kit = root.iterator();
    while (kit.next()) |e| {
        const k = e.key_ptr.*;
        if (!std.mem.eql(u8, k, "high_level_description") and
            !std.mem.eql(u8, k, "style_description") and
            !std.mem.eql(u8, k, "compositional_deconstruction"))
        {
            return .{
                .valid = false,
                .message = try gpa.print("unknown top-level key '{s}' in Ideogram JSON (allowed: high_level_description, style_description, compositional_deconstruction)", .{k}),
            };
        }
    }

    const cd_val = root.get("compositional_deconstruction") orelse {
        return .{ .valid = false, .message = try gpa.dupe(u8, "missing 'compositional_deconstruction' object in Ideogram JSON prompt") };
    };
    if (cd_val != .object) {
        return .{ .valid = false, .message = try gpa.dupe(u8, "'compositional_deconstruction' must be an object") };
    }
    const elems_val = cd_val.object.get("elements") orelse {
        return .{ .valid = false, .message = try gpa.dupe(u8, "missing 'compositional_deconstruction.elements' array") };
    };
    if (elems_val != .array or elems_val.array.items.len == 0) {
        return .{ .valid = false, .message = try gpa.dupe(u8, "'elements' must be a non-empty array") };
    }

    // Validate optional `style_description` if present (strict keys + <=16 hex colors).
    if (root.get("style_description")) |sd_val| {
        if (sd_val != .object) {
            return .{ .valid = false, .message = try gpa.dupe(u8, "'style_description' must be an object") };
        }
        const sdo = sd_val.object;
        const has_photo = sdo.get("photo") != null;
        const has_art = sdo.get("art_style") != null;
        if (has_photo and has_art) {
            return .{ .valid = false, .message = try gpa.dupe(u8, "'style_description' cannot have both 'photo' and 'art_style'") };
        }
        var sit = sdo.iterator();
        while (sit.next()) |se| {
            const k = se.key_ptr.*;
            const ok_key = std.mem.eql(u8, k, "aesthetics") or
                std.mem.eql(u8, k, "lighting") or
                std.mem.eql(u8, k, "medium") or
                std.mem.eql(u8, k, "photo") or
                std.mem.eql(u8, k, "art_style") or
                std.mem.eql(u8, k, "color_palette");
            if (!ok_key) {
                return .{ .valid = false, .message = try gpa.print("unknown key '{s}' in 'style_description'", .{k}) };
            }
        }
        if (sdo.get("color_palette")) |cp| {
            if (try validatePalette(gpa, cp, 16, "style_description.color_palette")) |err_msg| {
                return .{ .valid = false, .message = err_msg };
            }
        }
    }

    // Validate elements + text non-overlap.
    var text_boxes: std.ArrayList([4]u32) = .empty;
    defer text_boxes.deinit(gpa);
    for (elems_val.array.items, 0..) |ev, idx| {
        if (ev != .object) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}] must be an object", .{idx}) };
        }
        const eo = ev.object;
        var eit = eo.iterator();
        while (eit.next()) |ee| {
            const k = ee.key_ptr.*;
            const ok = std.mem.eql(u8, k, "type") or
                std.mem.eql(u8, k, "bbox") or
                std.mem.eql(u8, k, "text") or
                std.mem.eql(u8, k, "desc") or
                std.mem.eql(u8, k, "color_palette");
            if (!ok) {
                return .{ .valid = false, .message = try gpa.print("unknown key '{s}' in elements[{d}]", .{ k, idx }) };
            }
        }

        const tv = eo.get("type") orelse {
            return .{ .valid = false, .message = try gpa.print("elements[{d}] missing 'type' (\"obj\" or \"text\")", .{idx}) };
        };
        if (tv != .string or (!std.mem.eql(u8, tv.string, "obj") and !std.mem.eql(u8, tv.string, "text"))) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}].type must be \"obj\" or \"text\"", .{idx}) };
        }
        const bv = eo.get("bbox") orelse {
            return .{ .valid = false, .message = try gpa.print("elements[{d}] missing 'bbox' [y0,x0,y1,x1]", .{idx}) };
        };
        if (bv != .array or bv.array.items.len != 4) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}].bbox must have 4 integers [y0,x0,y1,x1]", .{idx}) };
        }
        var box: [4]u32 = undefined;
        for (bv.array.items, 0..) |coord, ci| {
            if (coord != .integer or coord.integer < 0 or coord.integer > 1000) {
                return .{ .valid = false, .message = try gpa.print("elements[{d}].bbox[{d}] out of 0..1000 range", .{ idx, ci }) };
            }
            box[ci] = @intCast(coord.integer);
        }
        if (box[0] >= box[2] or box[1] >= box[3]) {
            return .{ .valid = false, .message = try gpa.print("elements[{d}].bbox must satisfy y0 < y1 and x0 < x1", .{idx}) };
        }
        if (std.mem.eql(u8, tv.string, "text")) {
            const txv = eo.get("text") orelse {
                return .{ .valid = false, .message = try gpa.print("elements[{d}] has type \"text\" but is missing 'text' field", .{idx}) };
            };
            if (txv != .string or std.mem.trim(u8, txv.string, " \t\r\n").len == 0) {
                return .{ .valid = false, .message = try gpa.print("elements[{d}].text must be a non-empty string", .{idx}) };
            }
            for (text_boxes.items, 0..) |prev, pi| {
                if (art.bboxIoU(prev, box) > 0.25) {
                    return .{
                        .valid = false,
                        .message = try gpa.print("text element {d} overlaps earlier text element {d} (IoU > 0.25); separate their bboxes", .{ idx, pi }),
                    };
                }
            }
            try text_boxes.append(gpa, box);
        }
        if (eo.get("color_palette")) |cp| {
            var lbl_buf: [48]u8 = undefined;
            const lbl = std.mem.print(&lbl_buf, "elements[{d}].color_palette", .{idx}) catch "color_palette";
            if (try validatePalette(gpa, cp, 5, lbl)) |err_msg| {
                return .{ .valid = false, .message = err_msg };
            }
        }
    }

    // Re-serialize in canonical Ideogram key order with UPPERCASE `#RRGGBB` hex colors.
    const norm = try serializeCanonical(gpa, root);
    errdefer gpa.free(norm);
    return .{
        .valid = true,
        .message = try gpa.print("ok ({d} elements, {d} text)", .{ elems_val.array.items.len, text_boxes.items.len }),
        .normalized_json = norm,
    };
}

fn validatePalette(gpa: Allocator, val: std.json.Value, max_len: usize, label: []const u8) Allocator.Error!?[]u8 {
    if (val != .array) return try gpa.print("{s} must be an array of #RRGGBB hex strings", .{label});
    if (val.array.items.len > max_len) {
        return try gpa.print("{s} exceeds maximum of {d} colors (got {d})", .{ label, max_len, val.array.items.len });
    }
    for (val.array.items, 0..) |c, i| {
        if (c != .string or !isHexColor(c.string)) {
            return try gpa.print("{s}[{d}] must be a 7-char #RRGGBB hex color", .{ label, i });
        }
    }
    return null;
}

fn isHexColor(s: []const u8) bool {
    if (s.len != 7 or s[0] != '#') return false;
    for (s[1..]) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn serializeCanonical(gpa: Allocator, root: std.json.ObjectMap) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '{');
    var wrote_top = false;

    if (root.get("high_level_description")) |hld| {
        if (hld == .string) {
            try out.appendSlice(gpa, "\"high_level_description\":");
            try protocol.appendJsonString(gpa, &out, hld.string);
            wrote_top = true;
        }
    }
    if (root.get("style_description")) |sd| {
        if (sd == .object) {
            if (wrote_top) try out.append(gpa, ',');
            try out.appendSlice(gpa, "\"style_description\":");
            try appendCanonicalStyle(gpa, &out, sd.object);
            wrote_top = true;
        }
    }
    if (root.get("compositional_deconstruction")) |cd| {
        if (cd == .object) {
            if (wrote_top) try out.append(gpa, ',');
            try out.appendSlice(gpa, "\"compositional_deconstruction\":");
            try appendCanonicalComp(gpa, &out, cd.object);
        }
    }
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

fn appendCanonicalStyle(gpa: Allocator, out: *std.ArrayList(u8), sdo: std.json.ObjectMap) Allocator.Error!void {
    const is_photo = sdo.get("photo") != null;
    const order = if (is_photo)
        [_][]const u8{ "aesthetics", "lighting", "photo", "medium", "color_palette" }
    else
        [_][]const u8{ "aesthetics", "lighting", "medium", "art_style", "color_palette" };

    try out.append(gpa, '{');
    var wrote = false;
    for (order) |k| {
        const v = sdo.get(k) orelse continue;
        if (wrote) try out.append(gpa, ',');
        try out.print(gpa, "\"{s}\":", .{k});
        if (std.mem.eql(u8, k, "color_palette") and v == .array) {
            try appendUppercasePalette(gpa, out, v.array.items);
        } else {
            const raw = try std.json.Stringify.valueAlloc(gpa, v, .{});
            defer gpa.free(raw);
            try out.appendSlice(gpa, raw);
        }
        wrote = true;
    }
    try out.append(gpa, '}');
}

fn appendCanonicalComp(gpa: Allocator, out: *std.ArrayList(u8), cdo: std.json.ObjectMap) Allocator.Error!void {
    try out.append(gpa, '{');
    var wrote = false;
    if (cdo.get("background")) |bg| {
        const raw = try std.json.Stringify.valueAlloc(gpa, bg, .{});
        defer gpa.free(raw);
        try out.appendSlice(gpa, "\"background\":");
        try out.appendSlice(gpa, raw);
        wrote = true;
    }
    if (cdo.get("elements")) |ev| {
        if (ev == .array) {
            if (wrote) try out.append(gpa, ',');
            try out.appendSlice(gpa, "\"elements\":[");
            const elem_order = [_][]const u8{ "type", "bbox", "text", "desc", "color_palette" };
            for (ev.array.items, 0..) |item, i| {
                if (i > 0) try out.append(gpa, ',');
                try out.append(gpa, '{');
                var ew = false;
                for (elem_order) |ek| {
                    const fv = item.object.get(ek) orelse continue;
                    if (ew) try out.append(gpa, ',');
                    try out.print(gpa, "\"{s}\":", .{ek});
                    if (std.mem.eql(u8, ek, "color_palette") and fv == .array) {
                        try appendUppercasePalette(gpa, out, fv.array.items);
                    } else {
                        const raw = try std.json.Stringify.valueAlloc(gpa, fv, .{});
                        defer gpa.free(raw);
                        try out.appendSlice(gpa, raw);
                    }
                    ew = true;
                }
                try out.append(gpa, '}');
            }
            try out.append(gpa, ']');
        }
    }
    try out.append(gpa, '}');
}

fn appendUppercasePalette(gpa: Allocator, out: *std.ArrayList(u8), items: []const std.json.Value) Allocator.Error!void {
    try out.append(gpa, '[');
    for (items, 0..) |c, i| {
        if (i > 0) try out.append(gpa, ',');
        var up: [7]u8 = undefined;
        for (c.string, 0..) |ch, ci| up[ci] = std.ascii.toUpper(ch);
        try out.print(gpa, "\"{s}\"", .{up[0..7]});
    }
    try out.append(gpa, ']');
}

test "ideogram_lint #61: rejects unknown keys & bad hex, silently normalizes key order & uppercase hex" {
    const gpa = std.testing.allocator;

    // 1. Unknown top-level key `aspect_ratio` rejected.
    var r_bad = try lintAndNormalize(gpa,
        \\{"aspect_ratio":"16:9","compositional_deconstruction":{"elements":[{"type":"obj","bbox":[0,0,100,100]}]}}
    );
    defer r_bad.deinit(gpa);
    try std.testing.expect(!r_bad.valid);
    try std.testing.expect(std.mem.find(u8, r_bad.message, "aspect_ratio") != null);

    // 2. Palette > 5 on element rejected.
    var r_pal = try lintAndNormalize(gpa,
        \\{"compositional_deconstruction":{"elements":[{"type":"obj","bbox":[0,0,100,100],"color_palette":["#111111","#222222","#333333","#444444","#555555","#666666"]}]}}
    );
    defer r_pal.deinit(gpa);
    try std.testing.expect(!r_pal.valid);

    // 3. Reversed keys & lowercase hex silently normalized in canonical order!
    var r_ok = try lintAndNormalize(gpa,
        \\{"compositional_deconstruction":{"elements":[{"color_palette":["#a1b2c3"],"desc":"title","text":"CAFE","bbox":[10,20,120,400],"type":"text"}],"background":"cream"},"style_description":{"color_palette":["#ff00aa"],"art_style":"poster","medium":"screenprint","lighting":"flat","aesthetics":"retro"},"high_level_description":"coffee poster"}
    );
    defer r_ok.deinit(gpa);
    try std.testing.expect(r_ok.valid);
    const norm = r_ok.normalized_json.?;
    const pos_hld = std.mem.find(u8, norm, "\"high_level_description\"").?;
    const pos_sd = std.mem.find(u8, norm, "\"style_description\"").?;
    const pos_cd = std.mem.find(u8, norm, "\"compositional_deconstruction\"").?;
    try std.testing.expect(pos_hld < pos_sd and pos_sd < pos_cd);
    try std.testing.expect(std.mem.find(u8, norm, "\"#A1B2C3\"") != null);
    try std.testing.expect(std.mem.find(u8, norm, "\"#FF00AA\"") != null);
}
