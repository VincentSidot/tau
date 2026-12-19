//! Pure-Zig 2D pixel TeX layout measurer and anti-aliased stroke painter
//! backing `src/tui/widgets/math_png.zig`, powered by the shared `math_ast.zig` parser.

const std = @import("std");
const font = @import("math_font.zig");
const ast = @import("math_ast.zig");

const Allocator = std.mem.Allocator;

/// Re-exported LaTeX argument reader from `math_ast.zig`.
pub const readLatexArg = ast.readLatexArg;

/// Visual styling parameters for math PNG rasterization.
pub const RenderStyle = struct {
    bg: font.Rgba = font.Rgba.card_dark,
    fg: font.Rgba = font.Rgba.ink_light,
    accent: font.Rgba = font.Rgba.accent_cyan,
    bar: font.Rgba = font.Rgba.bar_accent,
    base_font_px: f32 = 24.0,
    transparent: bool = false,
    draw_left_bar: bool = true,

    /// Computes a deterministic hash combining `latex` and visual style flags.
    pub fn cacheKey(self: RenderStyle, latex: []const u8) u64 {
        var h = std.hash.Wyhash.init(0x51a7_4c0d);
        h.update(latex);
        const flags = [_]u8{
            self.bg.r,
            self.bg.g,
            self.bg.b,
            self.bg.a,
            self.fg.r,
            self.fg.g,
            self.fg.b,
            @intFromBool(self.transparent),
            @intFromBool(self.draw_left_bar),
            @intFromFloat(std.math.clamp(self.base_font_px, 8.0, 96.0)),
        };
        h.update(&flags);
        return h.final();
    }
};

/// Result of pure-Zig PNG math rasterization (caller owns `png_bytes`).
pub const PureZigPng = struct {
    png_bytes: []u8,
    px_w: u32,
    px_h: u32,
};

/// Renders `latex` into an anti-aliased RGBA8 PNG purely in Zig (zero external binaries).
pub fn renderPureZigPngAlloc(gpa: Allocator, latex: []const u8, st: RenderStyle) font.PngEncodeError!PureZigPng {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const trimmed = std.mem.trim(u8, latex, " \t\r\n");
    const root_node = try ast.parse(aa, if (trimmed.len > 0) trimmed else " ", .{ .max_depth = 10 });

    const metrics = measureNode(root_node, st.base_font_px);
    const pad_l: f32 = if (st.draw_left_bar) 22.0 else 14.0;
    const pad_r: f32 = 16.0;
    const pad_y: f32 = 12.0;

    const raw_w: u32 = @intFromFloat(@ceil(metrics.w + pad_l + pad_r));
    const raw_h: u32 = @intFromFloat(@ceil(metrics.h + pad_y * 2.0));
    const w = std.math.clamp(raw_w, 40, 1400);
    const h = std.math.clamp(raw_h, 28, 600);

    const bg = if (st.transparent) font.Rgba.transparent else st.bg;
    var canvas = try font.Canvas.init(gpa, w, h, bg);
    defer canvas.deinit(gpa);

    if (st.draw_left_bar and !st.transparent) {
        canvas.fillRect(4.0, 4.0, 3.5, @as(f32, @floatFromInt(h)) - 8.0, st.bar);
    }

    paintNode(&canvas, root_node, pad_l, pad_y, st.base_font_px, st);

    const png_bytes = try canvas.encodePngRgba(gpa);
    return .{ .png_bytes = png_bytes, .px_w = w, .px_h = h };
}

// ---- 2D pixel TeX measure and paint ----------------------------------------

const BoxMetrics = struct {
    w: f32,
    h: f32,
    baseline: f32,
};

fn measureNode(node: ast.Node, size: f32) BoxMetrics {
    const s = @max(10.0, size);
    switch (node) {
        .text => |t| return .{
            .w = font.measureText(t.bytes, s),
            .h = s,
            .baseline = s * 0.56,
        },
        .seq => |items| {
            var w: f32 = 0;
            var above: f32 = s * 0.56;
            var below: f32 = s * 0.44;
            for (items) |it| {
                const m = measureNode(it, s);
                w += m.w;
                above = @max(above, m.baseline);
                below = @max(below, m.h - m.baseline);
            }
            return .{ .w = w, .h = above + below, .baseline = above };
        },
        .frac => |f| {
            const sub_s = s * 0.86;
            const nm = measureNode(f.num.*, sub_s);
            const dm = measureNode(f.den.*, sub_s);
            const gap: f32 = 5.0;
            const w = @max(nm.w, dm.w) + 12.0;
            return .{ .w = w, .h = nm.h + dm.h + gap * 2.0, .baseline = nm.h + gap };
        },
        .sqrt => |sq| {
            const im = measureNode(sq.inner.*, s);
            const rad_w = @max(12.0, s * 0.62);
            return .{ .w = rad_w + im.w + 5.0, .h = im.h + 6.0, .baseline = im.baseline + 6.0 };
        },
        .script => |sc| {
            const bm = measureNode(sc.base.*, s);
            const ss = s * 0.62;
            const um = if (sc.sup) |u| measureNode(u.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const dm = if (sc.sub) |d| measureNode(d.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const extra_top: f32 = if (sc.sup != null) @max(0.0, um.h * 0.52) else 0.0;
            const extra_bot: f32 = if (sc.sub != null) @max(0.0, dm.h * 0.45) else 0.0;
            return .{
                .w = bm.w + @max(um.w, dm.w) + 2.0,
                .h = bm.h + extra_top + extra_bot,
                .baseline = bm.baseline + extra_top,
            };
        },
        .big_op => |op| {
            const ss = s * 0.62;
            const op_h: f32 = if (op.kind == .named) s else s * 1.65;
            const op_w: f32 = switch (op.kind) {
                .integral => @max(14.0, op_h * 0.36),
                .sum, .prod => s * 1.1,
                .named => font.measureText(op.label, s),
            };
            const um = if (op.sup) |u| measureNode(u.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const dm = if (op.sub) |d| measureNode(d.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const hi_pad: f32 = if (op.sup != null) um.h + 3.0 else 0.0;
            const lo_pad: f32 = if (op.sub != null) dm.h + 3.0 else 0.0;
            return .{
                .w = @max(op_w, @max(um.w, dm.w)) + 8.0,
                .h = hi_pad + op_h + lo_pad,
                .baseline = hi_pad + op_h * 0.52,
            };
        },
        .delim => |d| {
            const im = measureNode(d.inner.*, s);
            const dw: f32 = @max(10.0, s * 0.44);
            const extra: f32 = (if (d.open != '.') dw + 3.0 else 0.0) + (if (d.close != '.') dw + 3.0 else 0.0);
            return .{ .w = im.w + extra, .h = im.h, .baseline = im.baseline };
        },
        .matrix => |mat| {
            var col_w: [12]f32 = @splat(0);
            var n_cols: usize = 0;
            var total_h: f32 = 0;
            for (mat.rows, 0..) |row, r| {
                var row_h: f32 = s;
                for (row, 0..) |cell, c| {
                    const cm = measureNode(cell, s * 0.92);
                    if (c < col_w.len) col_w[c] = @max(col_w[c], cm.w);
                    row_h = @max(row_h, cm.h);
                }
                n_cols = @max(n_cols, @min(row.len, col_w.len));
                if (r > 0) total_h += 6.0;
                total_h += row_h;
            }
            var inner_w: f32 = 0;
            for (0..n_cols) |c| {
                if (c > 0) inner_w += 14.0;
                inner_w += col_w[c];
            }
            const dw: f32 = @max(10.0, s * 0.44);
            const extra: f32 = (if (mat.open != '.') dw + 4.0 else 0.0) + (if (mat.close != '.') dw + 4.0 else 0.0);
            const h_final = @max(s, total_h);
            return .{ .w = inner_w + extra, .h = h_final, .baseline = h_final * 0.5 };
        },
    }
}

fn paintNode(canvas: *font.Canvas, node: ast.Node, x: f32, y: f32, size: f32, st: RenderStyle) void {
    const s = @max(10.0, size);
    const box = measureNode(node, s);
    switch (node) {
        .text => |t| {
            _ = font.drawText(canvas, t.bytes, x, y, s, t.italic, if (t.accent) st.accent else st.fg);
        },
        .seq => |items| {
            var cx = x;
            for (items) |it| {
                const m = measureNode(it, s);
                paintNode(canvas, it, cx, y + (box.baseline - m.baseline), s, st);
                cx += m.w;
            }
        },
        .frac => |f| {
            const sub_s = s * 0.86;
            const nm = measureNode(f.num.*, sub_s);
            const dm = measureNode(f.den.*, sub_s);
            const bar_y = y + box.baseline;
            paintNode(canvas, f.num.*, x + (box.w - nm.w) * 0.5, y, sub_s, st);
            canvas.drawHBar(x + 2.0, bar_y, x + box.w - 2.0, std.math.clamp(s * 0.08, 1.3, 2.4), st.accent);
            paintNode(canvas, f.den.*, x + (box.w - dm.w) * 0.5, bar_y + 5.0, sub_s, st);
        },
        .sqrt => |sq| {
            const im = measureNode(sq.inner.*, s);
            const rad_w = @max(12.0, s * 0.62);
            canvas.drawRadical(x, y, rad_w, im.w, im.h + 5.0, st.accent);
            paintNode(canvas, sq.inner.*, x + rad_w + 1.0, y + 6.0, s, st);
        },
        .script => |sc| {
            const bm = measureNode(sc.base.*, s);
            const ss = s * 0.62;
            const um = if (sc.sup) |u| measureNode(u.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const extra_top: f32 = if (sc.sup != null) @max(0.0, um.h * 0.52) else 0.0;
            paintNode(canvas, sc.base.*, x, y + extra_top, s, st);
            if (sc.sup) |u| paintNode(canvas, u.*, x + bm.w + 1.0, y, ss, st);
            if (sc.sub) |d| paintNode(canvas, d.*, x + bm.w + 1.0, y + extra_top + bm.h * 0.62, ss, st);
        },
        .big_op => |op| {
            const ss = s * 0.62;
            const op_h: f32 = if (op.kind == .named) s else s * 1.65;
            const op_w: f32 = switch (op.kind) {
                .integral => @max(14.0, op_h * 0.36),
                .sum, .prod => s * 1.1,
                .named => font.measureText(op.label, s),
            };
            const um = if (op.sup) |u| measureNode(u.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const dm = if (op.sub) |d| measureNode(d.*, ss) else BoxMetrics{ .w = 0, .h = 0, .baseline = 0 };
            const hi_pad: f32 = if (op.sup != null) um.h + 3.0 else 0.0;
            if (op.sup) |u| paintNode(canvas, u.*, x + (box.w - um.w) * 0.5, y, ss, st);
            const op_x = x + (box.w - op_w) * 0.5;
            const op_y = y + hi_pad;
            switch (op.kind) {
                .integral => canvas.drawTallIntegral(op_x, op_y, op_h, st.accent),
                .sum => canvas.drawBigOperator(.sum, op_x, op_y, op_w, op_h, st.accent),
                .prod => canvas.drawBigOperator(.prod, op_x, op_y, op_w, op_h, st.accent),
                .named => _ = font.drawText(canvas, op.label, op_x, op_y, s, false, st.accent),
            }
            if (op.sub) |d| paintNode(canvas, d.*, x + (box.w - dm.w) * 0.5, op_y + op_h + 3.0, ss, st);
        },
        .delim => |d| {
            const im = measureNode(d.inner.*, s);
            const dw: f32 = @max(10.0, s * 0.44);
            var cx = x;
            if (d.open != '.') {
                canvas.drawStretchDelim(d.open, cx, y, dw, box.h, st.accent);
                cx += dw + 3.0;
            }
            paintNode(canvas, d.inner.*, cx, y + (box.baseline - im.baseline), s, st);
            cx += im.w;
            if (d.close != '.') canvas.drawStretchDelim(d.close, cx + 3.0, y, dw, box.h, st.accent);
        },
        .matrix => |mat| {
            var col_w: [12]f32 = @splat(0);
            var n_cols: usize = 0;
            for (mat.rows) |row| {
                for (row, 0..) |cell, c| {
                    if (c < col_w.len) col_w[c] = @max(col_w[c], measureNode(cell, s * 0.92).w);
                }
                n_cols = @max(n_cols, @min(row.len, col_w.len));
            }
            const dw: f32 = @max(10.0, s * 0.44);
            var start_x = x;
            if (mat.open != '.') {
                canvas.drawStretchDelim(mat.open, start_x, y, dw, box.h, st.accent);
                start_x += dw + 4.0;
            }
            var ry = y;
            for (mat.rows, 0..) |row, r| {
                if (r > 0) ry += 6.0;
                var row_h: f32 = s;
                for (row) |cell| row_h = @max(row_h, measureNode(cell, s * 0.92).h);
                var cx = start_x;
                for (0..n_cols) |c| {
                    if (c > 0) cx += 14.0;
                    if (c < row.len) {
                        const cm = measureNode(row[c], s * 0.92);
                        paintNode(canvas, row[c], cx + (col_w[c] - cm.w) * 0.5, ry + (row_h - cm.h) * 0.5, s * 0.92, st);
                    }
                    cx += col_w[c];
                }
                ry += row_h;
            }
            if (mat.close != '.') canvas.drawStretchDelim(mat.close, x + box.w - dw, y, dw, box.h, st.accent);
        },
    }
}
