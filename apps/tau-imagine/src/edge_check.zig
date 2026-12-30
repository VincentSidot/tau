//! Pure-pixel 4-edge loss detector for edit-mode `audit_image` (`#128`).
//!
//! Compares the 4 outer 8% edge bands of the source and edited images without any model call:
//! if a band that was genuinely detailed in the source collapses to nearly uniform pixels
//! (e.g. a black bar from an Ideogram bbox ending short of an edge), it is flagged as a
//! defect regardless of what the VLM auditor said — unless the user explicitly asked for a
//! border/frame or the source edge was already smooth/dark.

const std = @import("std");
const png = @import("png.zig");
const dstore = @import("director_store.zig");

const Allocator = std.mem.Allocator;

/// Fraction of image side inspected on each of the four edges (8%, `#128`).
pub const edge_band_percent: u32 = 8;

/// Checklist / verdict ID emitted when an edit collapses one or more detailed edge bands.
pub const edge_loss_verdict_id: []const u8 = "edge_loss";

/// One of the four picture borders.
pub const Edge = enum {
    top,
    bottom,
    left,
    right,

    /// Human-readable edge name.
    pub fn name(self: Edge) []const u8 {
        return switch (self) {
            .top => "top",
            .bottom => "bottom",
            .left => "left",
            .right => "right",
        };
    }

    /// 0..1000 `[y0, x0, y1, x1]` bounding box of this 8% edge band.
    pub fn bbox(self: Edge) [4]u32 {
        return switch (self) {
            .top => .{ 0, 0, 80, 1000 },
            .bottom => .{ 920, 0, 1000, 1000 },
            .left => .{ 0, 0, 1000, 80 },
            .right => .{ 0, 920, 1000, 1000 },
        };
    }
};

/// Pixel detail summary of one 8% edge band.
pub const BandStats = struct {
    mean_luma: f64 = 0,
    /// Maximum per-channel standard deviation across R, G, B (catches both luma and color detail).
    detail_std: f64 = 0,
    /// Mean adjacent pixel RGB absolute difference (distinguishes real texture from smooth sky gradients).
    mean_grad: f64 = 0,
};

/// One detected edge-collapse defect.
pub const EdgeDefect = struct {
    edge: Edge,
    src: BandStats,
    res: BandStats,
};

/// Result of comparing all four 8% edge bands between source and edited images.
pub const EdgeReport = struct {
    defects: [4]EdgeDefect = undefined,
    count: usize = 0,
    border_requested: bool = false,

    /// Active slice of detected edge defects (0..4).
    pub fn slice(self: *const EdgeReport) []const EdgeDefect {
        return self.defects[0..self.count];
    }
};

/// Returns `true` when the user request or any active checklist item explicitly asks for
/// a border, frame, letterbox, margin, or black bars around the image (`#128`).
pub fn requestAsksForBorder(request: []const u8, items: []const dstore.ChecklistItem) bool {
    if (textMentionsBorder(request)) return true;
    for (items) |item| {
        if (textMentionsBorder(item.text)) return true;
    }
    return false;
}

fn textMentionsBorder(text: []const u8) bool {
    const cues = [_][]const u8{
        "border",
        "frame",
        "framed",
        "letterbox",
        "pillarbox",
        "cinemascope",
        "polaroid",
        "matting",
        "black bar",
        "white bar",
        "margin",
        "cadre",
        "encadr",
        "bordure",
        "marge",
        "bande noire",
        "bandes noires",
        "bande blanche",
        "bandes blanches",
    };
    for (cues) |cue| {
        if (containsAsciiIgnoreCase(text, cue)) return true;
    }
    return false;
}

/// Computes `BandStats` over the 8% band along `edge` of `img`.
pub fn measureEdgeBand(img: png.RgbImage, edge: Edge) BandStats {
    if (img.width < 4 or img.height < 4) return .{};
    const band_h: u32 = @max(@as(u32, 2), (img.height * edge_band_percent + 50) / 100);
    const band_w: u32 = @max(@as(u32, 2), (img.width * edge_band_percent + 50) / 100);

    const y0: u32 = if (edge == .bottom) img.height - @min(band_h, img.height) else 0;
    const y1: u32 = if (edge == .top) @min(band_h, img.height) else img.height;
    const x0: u32 = if (edge == .right) img.width - @min(band_w, img.width) else 0;
    const x1: u32 = if (edge == .left) @min(band_w, img.width) else img.width;

    var n: f64 = 0;
    var sum_r: f64 = 0;
    var sum_g: f64 = 0;
    var sum_b: f64 = 0;
    var sum_r2: f64 = 0;
    var sum_g2: f64 = 0;
    var sum_b2: f64 = 0;
    var sum_y: f64 = 0;
    var grad_sum: f64 = 0;
    var grad_n: f64 = 0;

    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const p = (@as(usize, y) * img.width + x) * 3;
            const r: f64 = @floatFromInt(img.pixels[p + 0]);
            const g: f64 = @floatFromInt(img.pixels[p + 1]);
            const b: f64 = @floatFromInt(img.pixels[p + 2]);
            sum_r += r;
            sum_g += g;
            sum_b += b;
            sum_r2 += r * r;
            sum_g2 += g * g;
            sum_b2 += b * b;
            sum_y += 0.299 * r + 0.587 * g + 0.114 * b;
            n += 1;

            if (x + 1 < x1) {
                const pr = p + 3;
                const dr = @abs(@as(i32, img.pixels[p + 0]) - @as(i32, img.pixels[pr + 0]));
                const dg = @abs(@as(i32, img.pixels[p + 1]) - @as(i32, img.pixels[pr + 1]));
                const db = @abs(@as(i32, img.pixels[p + 2]) - @as(i32, img.pixels[pr + 2]));
                grad_sum += @as(f64, @floatFromInt(dr + dg + db)) / 3.0;
                grad_n += 1;
            }
            if (y + 1 < y1) {
                const pd = p + @as(usize, img.width) * 3;
                const dr = @abs(@as(i32, img.pixels[p + 0]) - @as(i32, img.pixels[pd + 0]));
                const dg = @abs(@as(i32, img.pixels[p + 1]) - @as(i32, img.pixels[pd + 1]));
                const db = @abs(@as(i32, img.pixels[p + 2]) - @as(i32, img.pixels[pd + 2]));
                grad_sum += @as(f64, @floatFromInt(dr + dg + db)) / 3.0;
                grad_n += 1;
            }
        }
    }
    if (n == 0) return .{};

    const var_r = @max(0.0, (sum_r2 / n) - (sum_r / n) * (sum_r / n));
    const var_g = @max(0.0, (sum_g2 / n) - (sum_g / n) * (sum_g / n));
    const var_b = @max(0.0, (sum_b2 / n) - (sum_b / n) * (sum_b / n));
    const std_max = @sqrt(@max(var_r, @max(var_g, var_b)));

    return .{
        .mean_luma = sum_y / n,
        .detail_std = std_max,
        .mean_grad = if (grad_n > 0) grad_sum / grad_n else 0,
    };
}

/// Compares all four 8% edge bands of decoded RGB `src` and `res` (`#128`).
pub fn compareEditEdges(
    src: png.RgbImage,
    res: png.RgbImage,
    request: []const u8,
    items: []const dstore.ChecklistItem,
) EdgeReport {
    var report: EdgeReport = .{};
    if (requestAsksForBorder(request, items)) {
        report.border_requested = true;
        return report;
    }
    if (src.width < 16 or src.height < 16 or res.width < 16 or res.height < 16) return report;

    const all_edges = [_]Edge{ .top, .bottom, .left, .right };
    for (all_edges) |edge| {
        const ss = measureEdgeBand(src, edge);
        const rs = measureEdgeBand(res, edge);

        // Source edge must have real visual detail (not an already-smooth dark night sky).
        const src_detailed = ss.detail_std >= 10.0 and ss.mean_grad >= 3.0;
        if (!src_detailed) continue;

        // Result edge became nearly uniform AND lost >= 60% of both variance and local gradient.
        const res_nearly_uniform = rs.detail_std <= 6.5 and rs.mean_grad <= 3.0;
        const steep_drop = (rs.detail_std * 2.5 <= ss.detail_std) and (rs.mean_grad * 2.5 <= ss.mean_grad);
        if (res_nearly_uniform and steep_drop) {
            report.defects[report.count] = .{ .edge = edge, .src = ss, .res = rs };
            report.count += 1;
        }
    }
    return report;
}

/// Decodes raw PNG bytes for source and candidate and runs `compareEditEdges` (`#128`).
/// Returns an empty report if either PNG fails to decode or is too small.
pub fn checkEditEdgesPng(
    gpa: Allocator,
    src_png: []const u8,
    res_png: []const u8,
    request: []const u8,
    items: []const dstore.ChecklistItem,
) Allocator.Error!EdgeReport {
    if (requestAsksForBorder(request, items)) {
        return .{ .border_requested = true };
    }
    var src = png.decodePngRgb(gpa, src_png) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    defer src.deinit(gpa);
    var res = png.decodePngRgb(gpa, res_png) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    defer res.deinit(gpa);
    return compareEditEdges(src, res, request, items);
}

/// Injects any detected `edge_loss` pixel defects into `rec` (allocating inside `a`, the
/// audit record's arena), overriding `accepted = false` regardless of the VLM's opinion
/// unless `"edge_loss"` was explicitly left via `leave_defect`. Returns `true` when mutated.
pub fn applyToAuditRecord(
    a: Allocator,
    rec: *dstore.AuditRecord,
    report: EdgeReport,
    left_ids: []const []const u8,
) Allocator.Error!bool {
    const defs = report.slice();
    if (defs.len == 0) return false;
    for (left_ids) |lid| {
        if (std.ascii.eqlIgnoreCase(lid, edge_loss_verdict_id)) return false;
    }

    var note_buf: std.ArrayList(u8) = .empty;
    errdefer note_buf.deinit(a);
    try note_buf.appendSlice(a, "pixel edge check: ");
    for (defs, 0..) |d, i| {
        if (i > 0) try note_buf.appendSlice(a, "; ");
        try note_buf.print(
            a,
            "{s} edge band ({d}%) became nearly uniform (std {d:.1} vs {d:.1} in source, mean luma {d:.0} vs {d:.0})",
            .{ d.edge.name(), edge_band_percent, d.res.detail_std, d.src.detail_std, d.res.mean_luma, d.src.mean_luma },
        );
    }
    const note = try note_buf.toOwnedSlice(a);

    var verdicts = try a.alloc(dstore.AuditVerdict, rec.verdicts.len + 1);
    @memcpy(verdicts[0..rec.verdicts.len], rec.verdicts);
    verdicts[rec.verdicts.len] = .{
        .id = edge_loss_verdict_id,
        .pass = false,
        .note = note,
        .bbox = defs[0].edge.bbox(),
    };
    rec.verdicts = verdicts;

    var has_id = false;
    for (rec.failed_ids) |fid| {
        if (std.ascii.eqlIgnoreCase(fid, edge_loss_verdict_id)) {
            has_id = true;
            break;
        }
    }
    if (!has_id) {
        var fids = try a.alloc([]const u8, rec.failed_ids.len + 1);
        @memcpy(fids[0..rec.failed_ids.len], rec.failed_ids);
        fids[rec.failed_ids.len] = edge_loss_verdict_id;
        rec.failed_ids = fids;
    }

    rec.accepted = false;
    if (std.mem.eql(u8, rec.recommended_op, "accept")) {
        rec.recommended_op = "edit";
    }
    if (rec.summary.len == 0) {
        rec.summary = note;
    } else {
        rec.summary = try a.print("{s}; {s}", .{ rec.summary, note });
    }
    return true;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
