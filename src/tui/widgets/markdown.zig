//! Streaming-friendly rich Markdown renderer emitting styled runs directly
//! into a `ScrollView` with zero per-line heap allocations:
//! - Headings (`#`, `##`, `###`)
//! - Box-drawn Unicode Markdown tables (`| col | col |`)
//! - Fenced code blocks (` ```lang `) with diff coloring & lightweight syntax tinting
//! - Task checkboxes (`- [x]`, `- [ ]`), bullet & ordered lists, blockquotes, rules
//! - Inline `` `code` ``, `**bold**`, `*italic*`, `~~strikethrough~~`, `[label](url)`

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const graphics = @import("../graphics.zig");
const scroll_view = @import("scroll_view.zig");
const syntax = @import("syntax.zig");
const math = @import("math.zig");
const math_png = @import("math_png.zig");

const Allocator = std.mem.Allocator;

/// Optional math PNG & interactivity configuration for `appendMarkdownWithOptions`.
pub const MarkdownOptions = struct {
    /// Active display mode for `$$...$$` / `\[...\]` math blocks.
    math_mode: math_png.MathRenderMode = .unicode_2d,
    /// Optional hybrid PNG cache (enables PNG HD rendering & interactive hover toolbar).
    math_cache: ?*math_png.MathPngCache = null,
    /// `std.Io` handle used if `math_cache` invokes optional external tools (`typst`/`latex`).
    io: ?std.Io = null,
    /// Whether the active terminal supports Kitty Graphics (`APC G`).
    kitty_graphics: bool = false,
    /// Terminal cell pixel metrics for aspect-preserving PNG sizing.
    cell_metrics: graphics.CellMetrics = .{},
    /// Shared placement ID sequence for Kitty placements in the same `ScrollView`.
    placement_seq: ?*u32 = null,
    /// Sets the first paragraph in bold when more follows it: the answer before its reasons.
    lead: bool = false,
};

/// Appends rich Markdown-formatted `text` into `sv`, wrapping cleanly to `max_w`
/// columns with `indent` prepended on every visual line.
pub fn appendMarkdown(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    text: []const u8,
    max_w: u16,
    indent: []const u8,
    theme: style.Theme,
) Allocator.Error!void {
    return appendMarkdownWithOptions(gpa, sv, text, max_w, indent, theme, .{});
}

/// Appends rich Markdown with optional Kitty Graphics 2D math PNG overlays (`z=1`
/// over hidden copyable LaTeX cells) and interactive hover copy toolbars.
pub fn appendMarkdownWithOptions(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    text: []const u8,
    max_w: u16,
    indent: []const u8,
    theme: style.Theme,
    opts: MarkdownOptions,
) Allocator.Error!void {
    const indent_w: u16 = @intCast(@min(unicode.displayWidth(indent), max_w));
    const inner_w: u16 = @max(@as(u16, 12), max_w -| indent_w);

    var in_code = false;
    var code_lang: syntax.Lang = .plain;
    var code_paren_depth: u8 = 0;
    var code_header_row: usize = 0;
    var code_buf: std.ArrayList(u8) = .empty;
    defer code_buf.deinit(gpa);

    var raw_lines: std.ArrayList([]const u8) = .empty;
    defer raw_lines.deinit(gpa);
    var split_it = std.mem.splitScalar(u8, text, '\n');
    while (split_it.next()) |ln| {
        try raw_lines.append(gpa, std.mem.trimEnd(u8, ln, "\r"));
    }

    var idx: usize = 0;
    while (idx < raw_lines.items.len) {
        const line = raw_lines.items[idx];
        const trimmed = std.mem.trimStart(u8, line, " \t");

        // Fenced code block toggle (```lang).
        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!in_code) {
                in_code = true;
                const raw_lang = std.mem.trim(u8, trimmed[3..], " \t");
                code_lang = syntax.detectLang(raw_lang);
                code_paren_depth = 0;
                code_buf.clearRetainingCapacity();
                code_header_row = try sv.beginLine(gpa, .default);
                if (indent.len > 0) try sv.pushDecor(gpa, indent, theme.muted);
                try sv.pushDecor(gpa, if (raw_lang.len > 0) raw_lang else "code", theme.muted);
            } else {
                in_code = false;
                code_lang = .plain;
                code_paren_depth = 0;
                const span_rows: u16 = @intCast(@min(sv.lines.items.len -| code_header_row, std.math.maxInt(u16)));
                if (code_buf.items.len > 0) {
                    try sv.pushCodeRegion(gpa, code_header_row, span_rows, indent_w, code_buf.items);
                }
                code_buf.clearRetainingCapacity();
            }
            idx += 1;
            continue;
        }

        if (in_code) {
            if (code_buf.items.len > 0) try code_buf.append(gpa, '\n');
            try code_buf.appendSlice(gpa, line);
            try emitCodeLine(gpa, sv, line, inner_w, indent, indent_w, code_lang, &code_paren_depth, theme);
            idx += 1;
            continue;
        }

        // Display math block: single-line `$$...$$` / `\[...\]` or multi-line `$$` / `\[`.
        if (std.mem.startsWith(u8, trimmed, "$$") or std.mem.startsWith(u8, trimmed, "\\[")) {
            const is_dollar = trimmed[0] == '$';
            const close_tok: []const u8 = if (is_dollar) "$$" else "\\]";
            const after_open = trimmed[2..];
            if (after_open.len > 0 and std.mem.endsWith(u8, after_open, close_tok)) {
                const expr = after_open[0 .. after_open.len - close_tok.len];
                try emitDisplayMath(gpa, sv, expr, inner_w, indent_w, indent, theme, opts);
                idx += 1;
                continue;
            }
            // Multi-line block until matching `$$` or `\]` (or EOF while streaming).
            var expr_buf: std.ArrayList(u8) = .empty;
            defer expr_buf.deinit(gpa);
            if (after_open.len > 0) {
                try expr_buf.appendSlice(gpa, after_open);
                try expr_buf.append(gpa, '\n');
            }
            idx += 1;
            while (idx < raw_lines.items.len) : (idx += 1) {
                const ml = std.mem.trim(u8, raw_lines.items[idx], " \t");
                if (std.mem.eql(u8, ml, close_tok)) {
                    idx += 1;
                    break;
                }
                if (std.mem.endsWith(u8, ml, close_tok)) {
                    try expr_buf.appendSlice(gpa, ml[0 .. ml.len - close_tok.len]);
                    idx += 1;
                    break;
                }
                try expr_buf.appendSlice(gpa, raw_lines.items[idx]);
                try expr_buf.append(gpa, '\n');
            }
            try emitDisplayMath(gpa, sv, expr_buf.items, inner_w, indent_w, indent, theme, opts);
            continue;
        }

        // Markdown table detection (`| a | b |` followed by `|---|---|`).
        if (idx + 1 < raw_lines.items.len and
            isTableRow(trimmed) and
            isTableSeparator(std.mem.trimStart(u8, raw_lines.items[idx + 1], " \t")))
        {
            var end_idx = idx + 2;
            while (end_idx < raw_lines.items.len and
                isTableRow(std.mem.trimStart(u8, raw_lines.items[end_idx], " \t"))) : (end_idx += 1)
            {}
            try emitTable(gpa, sv, raw_lines.items[idx..end_idx], inner_w, indent, theme);
            idx = end_idx;
            continue;
        }

        if (trimmed.len == 0) {
            try sv.pushBlank(gpa);
            idx += 1;
            continue;
        }

        // Headings (`#`, `##`, `###`).
        if (std.mem.startsWith(u8, trimmed, "### ")) {
            try appendInlineWrapped(gpa, sv, trimmed[4..], inner_w, indent, "", theme.accent_soft.merge(.{ .attrs = .{ .bold = true } }), theme);
            idx += 1;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "## ")) {
            try appendInlineWrapped(gpa, sv, trimmed[3..], inner_w, indent, "", theme.accent, theme);
            idx += 1;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "# ")) {
            try appendInlineWrapped(gpa, sv, trimmed[2..], inner_w, indent, "", theme.accent.merge(.{ .attrs = .{ .underline = true } }), theme);
            idx += 1;
            continue;
        }

        // Horizontal rule.
        if (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "***") or std.mem.eql(u8, trimmed, "___")) {
            _ = try sv.beginLine(gpa, .default);
            if (indent.len > 0) try sv.pushDecor(gpa, indent, theme.border);
            const rule_w = @min(@as(usize, inner_w), 40);
            for (0..rule_w) |_| try sv.pushRun(gpa, "─", theme.border);
            idx += 1;
            continue;
        }

        // Blockquote.
        if (std.mem.startsWith(u8, trimmed, "> ")) {
            try appendInlineWrapped(gpa, sv, trimmed[2..], inner_w -| 2, indent, "▏ ", theme.accent_soft.merge(.{ .attrs = .{ .italic = true } }), theme);
            idx += 1;
            continue;
        }

        // Task checkboxes (`- [x] ` / `- [ ] `).
        if (std.mem.startsWith(u8, trimmed, "- [x] ") or std.mem.startsWith(u8, trimmed, "- [X] ")) {
            try appendInlineWrapped(gpa, sv, trimmed[6..], inner_w -| 2, indent, "■ ", theme.text, theme);
            idx += 1;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "- [ ] ")) {
            try appendInlineWrapped(gpa, sv, trimmed[6..], inner_w -| 2, indent, "□ ", theme.text, theme);
            idx += 1;
            continue;
        }

        // Bullet list.
        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            try appendInlineWrapped(gpa, sv, trimmed[2..], inner_w -| 2, indent, "– ", theme.text, theme);
            idx += 1;
            continue;
        }

        // Ordered list (`1. `, `2. `, ...).
        if (parseOrderedPrefix(trimmed)) |ord| {
            try appendInlineWrapped(gpa, sv, trimmed[ord.len..], inner_w -| @as(u16, @intCast(ord.len)), indent, ord, theme.text, theme);
            idx += 1;
            continue;
        }

        const strong = opts.lead and idx == 0 and isLead(raw_lines.items);
        try appendInlineWrapped(gpa, sv, trimmed, inner_w, indent, "", if (strong) theme.accent else theme.text, theme);
        idx += 1;
    }

    // Also register unclosed/streaming fenced code block so `[Copy]` works immediately.
    if (in_code and code_buf.items.len > 0) {
        const span_rows: u16 = @intCast(@min(sv.lines.items.len -| code_header_row, std.math.maxInt(u16)));
        try sv.pushCodeRegion(gpa, code_header_row, span_rows, indent_w, code_buf.items);
    }
}

/// A short first paragraph with something after it.
fn isLead(lines: []const []const u8) bool {
    return lines.len > 2 and lines[0].len <= 240 and lines[1].len == 0 and
        std.mem.trim(u8, lines[2], " \t").len > 0;
}

fn emitDisplayMath(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    expr_raw: []const u8,
    inner_w: u16,
    indent_w: u16,
    indent: []const u8,
    theme: style.Theme,
    opts: MarkdownOptions,
) Allocator.Error!void {
    const expr = std.mem.trim(u8, expr_raw, " \t\r\n");
    const bg = theme.code_block.bg;
    const block_hash = std.hash.Wyhash.hash(0, expr);
    const eff_mode: math_png.MathRenderMode = if (opts.math_cache) |mc|
        mc.overrides.resolve(block_hash, opts.math_mode)
    else
        opts.math_mode;

    // 1. Kitty PNG HD mode: opaque `z=1` PNG overlay over hidden copyable LaTeX cells.
    if (eff_mode == .png_hd and opts.kitty_graphics and opts.math_cache != null and opts.io != null) {
        const mc = opts.math_cache.?;
        if (mc.acquire(gpa, opts.io.?, expr, .{})) |acq| {
            const avail_cols: u16 = @max(@as(u16, 8), inner_w -| 2);
            const fitted = graphics.computeAspectCells(
                acq.entry.px_w,
                acq.entry.px_h,
                avail_cols,
                10,
                opts.cell_metrics,
                .scale_down,
            );
            if (fitted.cols > 0 and fitted.rows > 0) {
                const start_row = sv.lines.items.len;
                const hidden_st = theme.muted.withBg(bg);
                // Write copyable LaTeX source into the underlying rows covered by the z=1 PNG.
                var off: usize = 0;
                const chunk_w: usize = @max(@as(usize, 8), fitted.cols);
                for (0..fitted.rows) |_| {
                    _ = try sv.beginLine(gpa, bg);
                    if (indent.len > 0) try sv.pushDecor(gpa, indent, .{});
                    if (off < expr.len) {
                        const cut = unicode.truncateToWidth(expr[off..], @intCast(chunk_w));
                        try sv.pushRun(gpa, cut.slice, hidden_st);
                        off += @max(@as(usize, 1), cut.slice.len);
                    }
                }
                const pid: u32 = if (opts.placement_seq) |seq| blk: {
                    const id = seq.*;
                    seq.* += 1;
                    break :blk id;
                } else 5000 + @as(u32, @intCast(sv.images.items.len));

                try sv.attachImageAt(gpa, .{
                    .start_row = start_row,
                    .indent_cols = indent_w,
                    .image_id = acq.entry.image_id,
                    .placement_id = pid,
                    .full_cols = fitted.cols,
                    .full_rows = fitted.rows,
                    .px_w = acq.entry.px_w,
                    .px_h = acq.entry.px_h,
                    .label = "math",
                    .kitty_graphics = true,
                    .z_index = 1,
                });

                // Slim footer row right below PNG (hosts interactive hover `[LaTeX] [PNG] [Unicode]`).
                try sv.pushBlank(gpa);
                try sv.pushMathRegion(gpa, start_row, fitted.rows + 1, indent_w, expr, block_hash, .png_hd, acq.entry.backend);
                return;
            }
        } else |err| {
            std.log.scoped(.tui).debug("math png render fallback to unicode 2d: {t}", .{err});
        }
    }

    // 2. Raw LaTeX source mode (directly selectable character-by-character).
    if (eff_mode == .latex_raw) {
        const start_row = sv.lines.items.len;
        const raw_st = theme.info.withBg(bg);
        var line_it = std.mem.splitScalar(u8, expr, '\n');
        var row_cnt: u16 = 0;
        while (line_it.next()) |raw_ln| {
            _ = try sv.beginLine(gpa, bg);
            if (indent.len > 0) try sv.pushDecor(gpa, indent, .{});
            try sv.pushRun(gpa, unicode.truncateToWidth(raw_ln, inner_w -| 2).slice, raw_st);
            row_cnt +|= 1;
        }
        if (opts.math_cache != null) {
            try sv.pushBlank(gpa);
            row_cnt +|= 1;
            try sv.pushMathRegion(gpa, start_row, row_cnt, indent_w, expr, block_hash, .latex_raw, .pure_zig);
        }
        return;
    }

    // 3. Default / fallback: pure-Zig 2D Unicode TeX box rendering.
    const start_row = sv.lines.items.len;
    var block = try math.renderDisplayAlloc(gpa, expr);
    defer block.deinit(gpa);
    const math_st = theme.text.merge(.{ .attrs = .{ .bold = true } }).withBg(bg);

    var row_cnt: u16 = 0;
    for (block.lines) |ln| {
        _ = try sv.beginLine(gpa, bg);
        if (indent.len > 0) try sv.pushDecor(gpa, indent, .{});
        const cut = unicode.truncateToWidth(ln, inner_w -| 2);
        try sv.pushRun(gpa, cut.slice, math_st);
        row_cnt +|= 1;
    }
    if (opts.math_cache != null) {
        try sv.pushBlank(gpa);
        row_cnt +|= 1;
        try sv.pushMathRegion(gpa, start_row, row_cnt, indent_w, expr, block_hash, .unicode_2d, .pure_zig);
    }
}

fn emitCodeLine(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    line: []const u8,
    inner_w: u16,
    indent: []const u8,
    indent_w: u16,
    lang: syntax.Lang,
    paren_depth: *u8,
    theme: style.Theme,
) Allocator.Error!void {
    // A changed line takes the ground of its side.
    const bg = if (lang == .diff and std.mem.startsWith(u8, line, "+"))
        theme.diff_add.bg
    else if (lang == .diff and std.mem.startsWith(u8, line, "-"))
        theme.diff_del.bg
    else
        theme.code_block.bg;
    // One cell of ground before the text and up to the edge of the block.
    var rest = line;
    var first = true;
    while (first or rest.len > 0) {
        const n = try sv.beginLine(gpa, bg);
        sv.lines.items[n].bg_x0 = indent_w -| 1;
        sv.lines.items[n].bg_x1 = indent_w + inner_w;
        if (indent.len > 0) {
            try sv.pushDecor(gpa, indent[0 .. indent.len - 1], .{});
            try sv.pushDecor(gpa, indent[indent.len - 1 ..], .{ .bg = bg });
        }
        const room = if (first) inner_w else inner_w -| 2;
        if (!first) try sv.pushDecor(gpa, "› ", theme.muted.withBg(bg));
        const cut = unicode.truncateToWidth(rest, room).slice;
        try syntax.emitHighlightedLine(gpa, sv, cut, lang, bg, theme, paren_depth);
        if (cut.len == 0) break;
        rest = rest[cut.len..];
        first = false;
    }
}

fn isTableRow(trimmed: []const u8) bool {
    return trimmed.len >= 3 and trimmed[0] == '|' and std.mem.findScalarPos(u8, trimmed, 1, '|') != null;
}

fn isTableSeparator(trimmed: []const u8) bool {
    if (!isTableRow(trimmed)) return false;
    var has_dash = false;
    for (trimmed) |c| {
        if (c == '-') {
            has_dash = true;
        } else if (c != '|' and c != ':' and c != ' ' and c != '\t') {
            return false;
        }
    }
    return has_dash;
}

fn parseTableCells(row: []const u8, out: *[12][]const u8) usize {
    var trimmed = std.mem.trim(u8, row, " \t");
    if (trimmed.len > 0 and trimmed[0] == '|') trimmed = trimmed[1..];
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '|') trimmed = trimmed[0 .. trimmed.len - 1];
    var it = std.mem.splitScalar(u8, trimmed, '|');
    var n: usize = 0;
    while (it.next()) |cell| {
        if (n >= out.len) break;
        out[n] = std.mem.trim(u8, cell, " \t");
        n += 1;
    }
    return n;
}

fn emitTable(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    rows: []const []const u8,
    inner_w: u16,
    indent: []const u8,
    theme: style.Theme,
) Allocator.Error!void {
    var col_w: [12]u16 = @splat(1);
    var num_cols: usize = 0;
    var cells_tmp: [12][]const u8 = undefined;

    for (rows, 0..) |r, ri| {
        if (ri == 1) continue; // separator row
        const n = parseTableCells(r, &cells_tmp);
        num_cols = @max(num_cols, n);
        for (0..n) |c| {
            const w: u16 = @intCast(@min(unicode.displayWidth(cells_tmp[c]), 40));
            col_w[c] = @max(col_w[c], @max(@as(u16, 1), w));
        }
    }
    if (num_cols == 0) return;

    // Fit column widths proportionally inside `inner_w`.
    const chrome: u16 = @intCast(num_cols * 3 + 1);
    const budget: u16 = @max(@as(u16, @intCast(num_cols)), inner_w -| chrome);
    var total_w: u32 = 0;
    for (0..num_cols) |c| total_w += col_w[c];
    while (total_w > budget) {
        var widest: usize = 0;
        for (1..num_cols) |c| {
            if (col_w[c] > col_w[widest]) widest = c;
        }
        if (col_w[widest] <= 3) break;
        col_w[widest] -= 1;
        total_w -= 1;
    }

    var numeric: [12]bool = @splat(true);
    for (rows, 0..) |r, ri| {
        if (ri < 2) continue;
        const n = parseTableCells(r, &cells_tmp);
        for (0..n) |c| numeric[c] = numeric[c] and looksLikeNumber(cells_tmp[c]);
    }
    numeric[0] = false;

    for (rows, 0..) |r, ri| {
        _ = try sv.beginLine(gpa, .default);
        if (indent.len > 0) try sv.pushDecor(gpa, indent, .{});
        if (ri == 1) {
            var rule_w: usize = (num_cols - 1) * 3;
            for (col_w[0..num_cols]) |w| rule_w += w;
            for (0..rule_w) |_| try sv.pushDecor(gpa, "─", theme.border);
            continue;
        }
        const n = parseTableCells(r, &cells_tmp);
        const cell_st = if (ri == 0) theme.muted else theme.text;
        for (0..num_cols) |c| {
            const cut = unicode.truncateToWidth(if (c < n) cells_tmp[c] else "", col_w[c]);
            const pad = col_w[c] -| @as(u16, @intCast(cut.cols));
            if (c > 0) try sv.pushRun(gpa, "   ", cell_st);
            if (numeric[c]) for (0..pad) |_| try sv.pushRun(gpa, " ", cell_st);
            try sv.pushRun(gpa, cut.slice, cell_st);
            if (!numeric[c] and c + 1 < num_cols) for (0..pad) |_| try sv.pushRun(gpa, " ", cell_st);
        }
    }
}

/// A cell that is only a quantity (`1 480 rpm`, `12 %`, `0.4`) reads better set to the right.
fn looksLikeNumber(cell: []const u8) bool {
    if (cell.len == 0) return true;
    var i: usize = 0;
    if (cell[0] == '-' or cell[0] == '+') i = 1;
    if (i >= cell.len or !std.ascii.isDigit(cell[i])) return false;
    while (i < cell.len and (std.ascii.isDigit(cell[i]) or cell[i] == '.' or cell[i] == ',' or cell[i] == ' ')) : (i += 1) {}
    return cell.len - i <= 4;
}

fn parseOrderedPrefix(trimmed: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < trimmed.len and i < 4 and std.ascii.isDigit(trimmed[i])) : (i += 1) {}
    if (i > 0 and i + 1 < trimmed.len and trimmed[i] == '.' and trimmed[i + 1] == ' ') {
        return trimmed[0 .. i + 2];
    }
    return null;
}

/// Renders one paragraph with inline `` `code` ``, `**bold**`, `*italic*`,
/// `~~strike~~`, and `[label](url)` spans wrapped cleanly to `max_w` columns.
fn appendInlineWrapped(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    text: []const u8,
    max_w: u16,
    indent: []const u8,
    bullet: []const u8,
    base_style: style.Style,
    theme: style.Theme,
) Allocator.Error!void {
    const avail_w: u16 = @max(@as(u16, 8), max_w);
    _ = try sv.beginLine(gpa, .default);
    if (indent.len > 0) try sv.pushDecor(gpa, indent, base_style);
    if (bullet.len > 0) try sv.pushRun(gpa, bullet, theme.accent_soft);
    var cur_w: usize = 0;

    var i: usize = 0;
    while (i < text.len) {
        // Inline LaTeX math `$...$` (skip `$$` and currency like `$ 5`).
        if (text[i] == '$' and (i + 1 < text.len and text[i + 1] != '$' and text[i + 1] != ' ')) {
            if (findClosingDollar(text, i + 1)) |end| {
                const rendered = try math.renderInlineAlloc(gpa, text[i + 1 .. end]);
                defer gpa.free(rendered);
                try emitWrappedToken(gpa, sv, rendered, avail_w, indent, bullet.len > 0, theme.accent_soft, &cur_w);
                i = end + 1;
                continue;
            }
        }
        // Inline LaTeX math `\(...\)`.
        if (i + 1 < text.len and text[i] == '\\' and text[i + 1] == '(') {
            if (std.mem.findPos(u8, text, i + 2, "\\)")) |end| {
                const rendered = try math.renderInlineAlloc(gpa, text[i + 2 .. end]);
                defer gpa.free(rendered);
                try emitWrappedToken(gpa, sv, rendered, avail_w, indent, bullet.len > 0, theme.accent_soft, &cur_w);
                i = end + 2;
                continue;
            }
        }
        // Inline code span `` `...` ``
        if (text[i] == '`') {
            if (std.mem.findScalarPos(u8, text, i + 1, '`')) |end| {
                try emitWrappedToken(gpa, sv, text[i + 1 .. end], avail_w, indent, bullet.len > 0, theme.code_inline, &cur_w);
                i = end + 1;
                continue;
            }
        }
        // Strikethrough `~~...~~`
        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (std.mem.findPos(u8, text, i + 2, "~~")) |end| {
                try emitWrappedWords(gpa, sv, text[i + 2 .. end], avail_w, indent, bullet.len > 0, base_style.merge(.{ .attrs = .{ .strike = true, .dim = true } }), &cur_w);
                i = end + 2;
                continue;
            }
        }
        // Link `[label](url)`
        if (text[i] == '[') {
            if (std.mem.findPos(u8, text, i + 1, "](")) |mid| {
                if (std.mem.findScalarPos(u8, text, mid + 2, ')')) |end| {
                    const lbl = text[i + 1 .. mid];
                    try emitWrappedWords(gpa, sv, lbl, avail_w, indent, bullet.len > 0, theme.info.merge(.{ .attrs = .{ .underline = true } }), &cur_w);
                    i = end + 1;
                    continue;
                }
            }
        }
        // Bold `**...**`
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.findPos(u8, text, i + 2, "**")) |end| {
                try emitWrappedWords(gpa, sv, text[i + 2 .. end], avail_w, indent, bullet.len > 0, base_style.merge(.{ .attrs = .{ .bold = true } }), &cur_w);
                i = end + 2;
                continue;
            }
        }
        // Italic `*...*`
        if (text[i] == '*') {
            if (std.mem.findScalarPos(u8, text, i + 1, '*')) |end| {
                const it_txt = text[i + 1 .. end];
                if (it_txt.len > 0 and it_txt[0] != ' ') {
                    try emitWrappedWords(gpa, sv, it_txt, avail_w, indent, bullet.len > 0, base_style.merge(.{ .attrs = .{ .italic = true } }), &cur_w);
                    i = end + 1;
                    continue;
                }
            }
        }

        // Plain segment up to next inline marker.
        const start = i;
        i += 1;
        while (i < text.len and text[i] != '`' and text[i] != '*' and text[i] != '~' and text[i] != '[' and text[i] != '$' and text[i] != '\\') : (i += 1) {}
        try emitWrappedWords(gpa, sv, text[start..i], avail_w, indent, bullet.len > 0, base_style, &cur_w);
    }
}

fn findClosingDollar(text: []const u8, start: usize) ?usize {
    var j = start;
    while (j < text.len) : (j += 1) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 1;
            continue;
        }
        if (text[j] == '$') {
            if (j == start) return null;
            if (text[j - 1] == ' ') return null;
            return j;
        }
    }
    return null;
}

fn emitWrappedWords(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    segment: []const u8,
    avail_w: u16,
    indent: []const u8,
    hanging: bool,
    st: style.Style,
    cur_w: *usize,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < segment.len) {
        if (segment[i] == ' ') {
            if (cur_w.* > 0 and cur_w.* < avail_w) {
                try sv.pushRun(gpa, " ", st);
                cur_w.* += 1;
            }
            while (i < segment.len and segment[i] == ' ') : (i += 1) {}
            continue;
        }
        const start = i;
        while (i < segment.len and segment[i] != ' ') : (i += 1) {}
        try emitWrappedToken(gpa, sv, segment[start..i], avail_w, indent, hanging, st, cur_w);
    }
}

fn emitWrappedToken(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    tok: []const u8,
    avail_w: u16,
    indent: []const u8,
    hanging: bool,
    st: style.Style,
    cur_w: *usize,
) Allocator.Error!void {
    const w = unicode.displayWidth(tok);
    if (cur_w.* > 0 and cur_w.* + w > avail_w) {
        _ = try sv.beginLine(gpa, .default);
        if (indent.len > 0) try sv.pushDecor(gpa, indent, st);
        if (hanging) try sv.pushRun(gpa, "  ", st);
        cur_w.* = 0;
    }
    if (w <= avail_w) {
        try sv.pushRun(gpa, tok, st);
        cur_w.* += w;
    } else {
        var rest = tok;
        while (rest.len > 0) {
            const room = avail_w -| @as(u16, @intCast(@min(cur_w.*, avail_w)));
            if (room == 0) {
                _ = try sv.beginLine(gpa, .default);
                if (indent.len > 0) try sv.pushDecor(gpa, indent, st);
                if (hanging) try sv.pushRun(gpa, "  ", st);
                cur_w.* = 0;
                continue;
            }
            const cut = unicode.truncateToWidth(rest, room);
            if (cut.slice.len == 0) break;
            try sv.pushRun(gpa, cut.slice, st);
            cur_w.* += cut.cols;
            rest = rest[cut.slice.len..];
        }
    }
}

// ---- Unit tests ------------------------------------------------------------

test "appendMarkdown renders headings, tables, checkboxes, links, strike, and syntax-tinted code" {
    const gpa = std.testing.allocator;
    var sv: scroll_view.ScrollView = .{};
    defer sv.deinit(gpa);

    const md =
        \\# Title
        \\- [x] Done with ~~old~~ [tau](https://tau.local) and $E = mc^2$
        \\$$
        \\\frac{a + b}{c^2 + 1}
        \\$$
        \\| Col A | Col B |
        \\|-------|-------|
        \\| Zig   | 0.17  |
        \\```zig
        \\pub fn main() void { // comment
        \\    const s = "hello";
        \\}
        \\```
    ;
    try appendMarkdown(gpa, &sv, md, 60, "  ", style.Theme.dark);
    try std.testing.expect(sv.lineCount() >= 10);
    try std.testing.expect(std.mem.find(u8, sv.text_pool.items, "■ ") != null);
    try std.testing.expect(std.mem.find(u8, sv.text_pool.items, "mc²") != null);
    try std.testing.expect(std.mem.find(u8, sv.text_pool.items, "─") != null);
    try std.testing.expect(std.mem.find(u8, sv.text_pool.items, "Zig") != null);
    try std.testing.expect(std.mem.find(u8, sv.text_pool.items, "tau") != null);
    try std.testing.expect(std.mem.find(u8, sv.text_pool.items, "pub") != null);
}

test "fenced code blocks render a clickable copy button and return raw un-wrapped multi-line code (#37)" {
    const gpa = std.testing.allocator;
    var sv: scroll_view.ScrollView = .{};
    defer sv.deinit(gpa);

    const long_line = "const very_long_identifier_name = \"alpha beta gamma delta epsilon\";";
    const md =
        \\Here is code:
        \\```zig
        \\const very_long_identifier_name = "alpha beta gamma delta epsilon";
        \\const second = 42;
        \\```
    ;
    // Narrow 42-col viewport forces soft wrapping on line 1, while raw copy stays un-wrapped.
    try appendMarkdown(gpa, &sv, md, 40, "  ", style.Theme.dark);
    try std.testing.expectEqual(@as(usize, 1), sv.code_regions.items.len);
    const expected_raw = long_line ++ "\nconst second = 42;";
    try std.testing.expectEqualStrings(expected_raw, sv.latestCodeBlock().?);

    const buffer_mod = @import("../buffer.zig");
    var screen = buffer_mod.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(44, 10);
    sv.last_viewport_rows = 10;
    screen.beginFrame();
    sv.render(screen.surface(), style.Theme.dark);
    _ = try screen.diffToSlice();

    try std.testing.expectEqual(@as(u8, 1), sv.code_hit_count);
    const btn = sv.code_hits[0].btn_copy;
    try std.testing.expect(btn.w >= 4);

    const hdr_row = try screen.frontRowTextAlloc(gpa, btn.y);
    defer gpa.free(hdr_row);
    try std.testing.expect(std.mem.find(u8, hdr_row, "copy") != null);

    // Click inside `copy` returns the exact un-wrapped multi-line raw code and flashes `copied`.
    const ev = sv.handleMouse(.{ .kind = .press, .button = .left, .col = btn.x + 1, .row = btn.y }, 10);
    switch (ev) {
        .copy_code => |copied| try std.testing.expectEqualStrings(expected_raw, copied),
        else => return error.TestUnexpectedResult,
    }
    screen.beginFrame();
    sv.render(screen.surface(), style.Theme.dark);
    _ = try screen.diffToSlice();
    const flashed_row = try screen.frontRowTextAlloc(gpa, btn.y);
    defer gpa.free(flashed_row);
    try std.testing.expect(std.mem.find(u8, flashed_row, "copied") != null);
}
