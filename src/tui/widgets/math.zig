//! Zero-dependency pure-Zig LaTeX math renderer for `src/tui/`:
//! - Inline math (`$...$` / `\(...\)`) using `comptime`-verified symbol,
//!   superscript/subscript, blackboard-bold, calligraphic, and accent tables.
//! - Display math (`$$...$$` / `\[...\]`) using a 2D TeX-style box composer
//!   over the shared `math_ast.zig` AST (`width`, `height`, `baseline`),
//!   supporting stacked fractions, big operators with stacked limits (`\sum`,
//!   `\prod`, `\int`, `\lim`), multi-line radicals (`\sqrt`), stretchable
//!   delimiters (`\left...\right`), matrices (`pmatrix`, `bmatrix`, `vmatrix`,
//!   `cases`), and `aligned` blocks.

const std = @import("std");
const unicode = @import("../unicode.zig");
const sym = @import("math_symbols.zig");
const ast = @import("math_ast.zig");

const Allocator = std.mem.Allocator;

/// Re-exported LaTeX symbol lookup function.
pub const lookupSymbol = sym.lookupSymbol;

/// Maximum recursion depth to guard against malformed/partial streaming LaTeX.
const max_depth: u8 = 16;

/// Rendered 2D math block (owned UTF-8 lines + geometry).
pub const MathBlock = struct {
    lines: [][]u8,
    width: u16,
    height: u16,
    baseline: u16,

    /// Releases all owned line slices.
    pub fn deinit(self: *MathBlock, gpa: Allocator) void {
        for (self.lines) |ln| gpa.free(ln);
        gpa.free(self.lines);
        self.* = .{ .lines = &.{}, .width = 0, .height = 0, .baseline = 0 };
    }
};

/// Renders an inline LaTeX expression (`$...$`) into a crisp single-line Unicode string.
pub fn renderInlineAlloc(gpa: Allocator, latex: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var p: InlineParser = .{ .src = std.mem.trim(u8, latex, " \t\r\n"), .gpa = gpa, .out = &out };
    try p.parseUntil(null, 0);
    return out.toOwnedSlice(gpa);
}

/// Renders a display LaTeX expression (`$$...$$` / `\[...\]`) into a 2D aligned `MathBlock`.
pub fn renderDisplayAlloc(gpa: Allocator, latex: []const u8) Allocator.Error!MathBlock {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const root_node = try ast.parse(aa, latex, .{ .max_depth = max_depth, .space_after_comma = true });
    const box = try renderNodeToBox(aa, root_node);

    const out_lines = try gpa.alloc([]u8, box.rows.len);
    var built: usize = 0;
    errdefer {
        for (out_lines[0..built]) |ln| gpa.free(ln);
        gpa.free(out_lines);
    }
    for (box.rows, 0..) |r, i| {
        out_lines[i] = try gpa.dupe(u8, std.mem.trimEnd(u8, r, " "));
        built = i + 1;
    }
    return .{
        .lines = out_lines,
        .width = box.width,
        .height = @intCast(box.rows.len),
        .baseline = box.baseline,
    };
}

// ============================================================================
// Inline LaTeX -> Unicode renderer
// ============================================================================

const InlineParser = struct {
    src: []const u8,
    pos: usize = 0,
    gpa: Allocator,
    out: *std.ArrayList(u8),

    fn parseUntil(self: *InlineParser, stop_char: ?u8, depth: u8) Allocator.Error!void {
        if (depth >= max_depth) return;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (stop_char != null and c == stop_char.?) {
                self.pos += 1;
                return;
            }
            if (ast.isSpace(c)) {
                self.skipSpaces();
                if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] != ' ' and
                    self.pos < self.src.len and self.src[self.pos] != '^' and self.src[self.pos] != '_' and
                    (stop_char == null or self.src[self.pos] != stop_char.?))
                {
                    try self.out.append(self.gpa, ' ');
                }
                continue;
            }
            if (c == '{') {
                self.pos += 1;
                try self.parseUntil('}', depth + 1);
                continue;
            }
            if (c == '^' or c == '_') {
                const is_sup = (c == '^');
                self.pos += 1;
                const arg = ast.readLatexArg(self.src, &self.pos);
                const rendered = try renderInlineAlloc(self.gpa, arg);
                defer self.gpa.free(rendered);
                try appendScript(self.gpa, self.out, rendered, is_sup);
                continue;
            }
            if (c == '\\') {
                try self.parseCommand(depth);
                continue;
            }
            if (c == '~') {
                self.pos += 1;
                try self.out.append(self.gpa, ' ');
                continue;
            }
            self.pos += 1;
            try self.out.append(self.gpa, c);
        }
    }

    fn parseCommand(self: *InlineParser, depth: u8) Allocator.Error!void {
        self.pos += 1;
        if (self.pos >= self.src.len) return;
        const first = self.src[self.pos];
        if (!std.ascii.isAlphabetic(first)) {
            self.pos += 1;
            switch (first) {
                ',', ';', ':' => try self.out.append(self.gpa, ' '),
                '!' => {},
                '{' => try self.out.append(self.gpa, '{'),
                '}' => try self.out.append(self.gpa, '}'),
                '\\' => try self.out.appendSlice(self.gpa, " ; "),
                else => try self.out.append(self.gpa, first),
            }
            return;
        }
        const start = self.pos;
        while (self.pos < self.src.len and std.ascii.isAlphabetic(self.src[self.pos])) : (self.pos += 1) {}
        const cmd = self.src[start..self.pos];

        if (std.mem.eql(u8, cmd, "left") or std.mem.eql(u8, cmd, "right")) {
            self.skipSpaces();
            if (self.pos < self.src.len and self.src[self.pos] == '.') self.pos += 1;
            return;
        }
        if (std.mem.eql(u8, cmd, "frac") or std.mem.eql(u8, cmd, "dfrac") or std.mem.eql(u8, cmd, "tfrac")) {
            const num = try renderInlineAlloc(self.gpa, ast.readLatexArg(self.src, &self.pos));
            defer self.gpa.free(num);
            const den = try renderInlineAlloc(self.gpa, ast.readLatexArg(self.src, &self.pos));
            defer self.gpa.free(den);
            if (sym.commonUnicodeFraction(num, den)) |f| {
                try self.out.appendSlice(self.gpa, f);
            } else {
                const wrap_n = std.mem.findAny(u8, num, "+- ") != null;
                const wrap_d = std.mem.findAny(u8, den, "+- ") != null;
                if (wrap_n) try self.out.append(self.gpa, '(');
                try self.out.appendSlice(self.gpa, num);
                if (wrap_n) try self.out.append(self.gpa, ')');
                try self.out.append(self.gpa, '/');
                if (wrap_d) try self.out.append(self.gpa, '(');
                try self.out.appendSlice(self.gpa, den);
                if (wrap_d) try self.out.append(self.gpa, ')');
            }
            return;
        }
        if (std.mem.eql(u8, cmd, "sqrt")) {
            self.skipSpaces();
            if (self.pos < self.src.len and self.src[self.pos] == '[') {
                self.pos += 1;
                const deg_start = self.pos;
                while (self.pos < self.src.len and self.src[self.pos] != ']') : (self.pos += 1) {}
                const deg = self.src[deg_start..self.pos];
                if (self.pos < self.src.len) self.pos += 1;
                try appendScript(self.gpa, self.out, deg, true);
            }
            const inner = try renderInlineAlloc(self.gpa, ast.readLatexArg(self.src, &self.pos));
            defer self.gpa.free(inner);
            try self.out.appendSlice(self.gpa, "√");
            if (unicode.displayWidth(inner) > 1) {
                try self.out.append(self.gpa, '(');
                try self.out.appendSlice(self.gpa, inner);
                try self.out.append(self.gpa, ')');
            } else {
                try self.out.appendSlice(self.gpa, inner);
            }
            return;
        }
        if (std.mem.eql(u8, cmd, "mathbb")) {
            for (ast.readLatexArg(self.src, &self.pos)) |ch| {
                if (sym.blackboardBold(ch)) |cp| try appendCodepoint(self.gpa, self.out, cp) else try self.out.append(self.gpa, ch);
            }
            return;
        }
        if (std.mem.eql(u8, cmd, "mathcal")) {
            for (ast.readLatexArg(self.src, &self.pos)) |ch| {
                if (sym.calligraphic(ch)) |cp| try appendCodepoint(self.gpa, self.out, cp) else try self.out.append(self.gpa, ch);
            }
            return;
        }
        if (std.mem.eql(u8, cmd, "text") or std.mem.eql(u8, cmd, "mathrm") or
            std.mem.eql(u8, cmd, "mathbf") or std.mem.eql(u8, cmd, "boldsymbol") or
            std.mem.eql(u8, cmd, "operatorname"))
        {
            try self.out.appendSlice(self.gpa, ast.readLatexArg(self.src, &self.pos));
            return;
        }
        if (sym.combiningAccent(cmd)) |comb| {
            const arg = try renderInlineAlloc(self.gpa, ast.readLatexArg(self.src, &self.pos));
            defer self.gpa.free(arg);
            try self.out.appendSlice(self.gpa, arg);
            try appendCodepoint(self.gpa, self.out, comb);
            return;
        }
        if (sym.lookupSymbol(cmd)) |glyph| {
            try self.out.appendSlice(self.gpa, glyph);
            return;
        }
        if (sym.isNamedFunction(cmd)) {
            try self.out.appendSlice(self.gpa, cmd);
            return;
        }
        _ = depth;
        try self.out.appendSlice(self.gpa, cmd);
    }

    fn skipSpaces(self: *InlineParser) void {
        while (self.pos < self.src.len and ast.isSpace(self.src[self.pos])) : (self.pos += 1) {}
    }
};

// ============================================================================
// 2D TeX Box Composer over shared `math_ast.Node`
// ============================================================================

const Box = struct {
    rows: [][]const u8,
    width: u16,
    baseline: u16,

    fn fromText(aa: Allocator, text: []const u8) Allocator.Error!Box {
        const dup = try aa.dupe(u8, text);
        const rows = try aa.alloc([]const u8, 1);
        rows[0] = dup;
        return .{
            .rows = rows,
            .width = @intCast(@min(unicode.displayWidth(dup), std.math.maxInt(u16))),
            .baseline = 0,
        };
    }

    fn empty(aa: Allocator) Allocator.Error!Box {
        return fromText(aa, "");
    }
};

fn renderNodeToBox(aa: Allocator, node: ast.Node) Allocator.Error!Box {
    switch (node) {
        .text => |t| return Box.fromText(aa, t.bytes),
        .seq => |items| {
            var parts: std.ArrayList(Box) = .empty;
            errdefer parts.deinit(aa);
            for (items) |it| {
                const b = try renderNodeToBox(aa, it);
                if (b.width > 0 or b.rows.len > 1) try parts.append(aa, b);
            }
            return hcat(aa, parts.items);
        },
        .frac => |f| {
            const num = try renderNodeToBox(aa, f.num.*);
            const den = try renderNodeToBox(aa, f.den.*);
            return buildFraction(aa, num, den);
        },
        .sqrt => |sq| return buildSqrt(aa, try renderNodeToBox(aa, sq.inner.*)),
        .script => |sc| {
            const base = try renderNodeToBox(aa, sc.base.*);
            if (base.rows.len == 1) {
                var line: std.ArrayList(u8) = .empty;
                errdefer line.deinit(aa);
                try line.appendSlice(aa, base.rows[0]);
                var all_inline = true;
                const s_in: ?[]u8 = if (sc.sub_raw) |sr| try renderInlineAlloc(aa, sr) else null;
                const u_in: ?[]u8 = if (sc.sup_raw) |ur| try renderInlineAlloc(aa, ur) else null;
                if (s_in) |si| {
                    if (!canRenderInlineScript(si, false)) all_inline = false;
                }
                if (u_in) |ui| {
                    if (!canRenderInlineScript(ui, true)) all_inline = false;
                }
                if (all_inline) {
                    if (s_in) |si| try appendScript(aa, &line, si, false);
                    if (u_in) |ui| try appendScript(aa, &line, ui, true);
                    return Box.fromText(aa, line.items);
                }
            }
            const sup_box: ?Box = if (sc.sup) |u| try renderNodeToBox(aa, u.*) else null;
            const sub_box: ?Box = if (sc.sub) |d| try renderNodeToBox(aa, d.*) else null;
            return attachScripts2D(aa, base, sup_box, sub_box);
        },
        .big_op => |op| {
            const op_box = switch (op.kind) {
                .integral => try buildTallIntegral(aa),
                .sum => try Box.fromText(aa, " ∑ "),
                .prod => try Box.fromText(aa, " ∏ "),
                .named => try Box.fromText(aa, op.label),
            };
            if (op.sub_raw == null and op.sup_raw == null) return op_box;
            return buildBigOpLimits(aa, op_box, op.sub_raw, op.sup_raw);
        },
        .delim => |d| return wrapDelimiters(aa, try renderNodeToBox(aa, d.inner.*), d.open, d.close),
        .matrix => |mat| return buildMatrixBox(aa, mat.rows, mat.open, mat.close),
    }
}

fn hcat(aa: Allocator, boxes: []const Box) Allocator.Error!Box {
    if (boxes.len == 0) return Box.empty(aa);
    if (boxes.len == 1) return boxes[0];

    var max_above: u16 = 0;
    var max_below: u16 = 0;
    var total_w: u16 = 0;
    for (boxes) |b| {
        max_above = @max(max_above, b.baseline);
        const below: u16 = @intCast(b.rows.len -| (b.baseline + 1));
        max_below = @max(max_below, below);
        total_w +|= b.width;
    }
    const total_h: usize = @as(usize, max_above) + 1 + @as(usize, max_below);
    const rows = try aa.alloc([]const u8, total_h);

    for (0..total_h) |r| {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(aa);
        for (boxes) |b| {
            const top = max_above - b.baseline;
            if (r >= top and r < top + b.rows.len) {
                const txt = b.rows[r - top];
                try line.appendSlice(aa, txt);
                const pad = b.width -| @as(u16, @intCast(unicode.displayWidth(txt)));
                try appendSpaces(aa, &line, pad);
            } else {
                try appendSpaces(aa, &line, b.width);
            }
        }
        rows[r] = line.items;
    }
    return .{ .rows = rows, .width = total_w, .baseline = max_above };
}

fn buildFraction(aa: Allocator, num: Box, den: Box) Allocator.Error!Box {
    const w: u16 = @max(@as(u16, 1), @max(num.width, den.width)) + 2;
    const total_h = num.rows.len + 1 + den.rows.len;
    const rows = try aa.alloc([]const u8, total_h);

    for (num.rows, 0..) |nr, i| rows[i] = try centerLine(aa, nr, w);
    var bar: std.ArrayList(u8) = .empty;
    errdefer bar.deinit(aa);
    for (0..w) |_| try bar.appendSlice(aa, "─");
    rows[num.rows.len] = bar.items;
    for (den.rows, 0..) |dr, i| rows[num.rows.len + 1 + i] = try centerLine(aa, dr, w);
    return .{ .rows = rows, .width = w, .baseline = @intCast(num.rows.len) };
}

fn buildSqrt(aa: Allocator, inner: Box) Allocator.Error!Box {
    if (inner.rows.len == 1) {
        var top: std.ArrayList(u8) = .empty;
        errdefer top.deinit(aa);
        try top.appendSlice(aa, "  ");
        for (0..inner.width) |_| try top.appendSlice(aa, "─");
        var bot: std.ArrayList(u8) = .empty;
        errdefer bot.deinit(aa);
        try bot.appendSlice(aa, "╲╱");
        try bot.appendSlice(aa, inner.rows[0]);
        const rows = try aa.alloc([]const u8, 2);
        rows[0] = top.items;
        rows[1] = bot.items;
        return .{ .rows = rows, .width = inner.width +| 2, .baseline = 1 };
    }

    const rows = try aa.alloc([]const u8, inner.rows.len + 1);
    var top: std.ArrayList(u8) = .empty;
    errdefer top.deinit(aa);
    try top.appendSlice(aa, "  ┌");
    for (0..inner.width) |_| try top.appendSlice(aa, "─");
    rows[0] = top.items;

    for (inner.rows, 0..) |ir, i| {
        var ln: std.ArrayList(u8) = .empty;
        errdefer ln.deinit(aa);
        try ln.appendSlice(aa, if (i + 1 == inner.rows.len) "╲╱ " else "  │");
        try ln.appendSlice(aa, ir);
        rows[i + 1] = ln.items;
    }
    return .{ .rows = rows, .width = inner.width +| 3, .baseline = inner.baseline + 1 };
}

fn buildTallIntegral(aa: Allocator) Allocator.Error!Box {
    const rows = try aa.alloc([]const u8, 3);
    rows[0] = " ⌠ ";
    rows[1] = " │ ";
    rows[2] = " ⌡ ";
    return .{ .rows = rows, .width = 3, .baseline = 1 };
}

fn buildBigOpLimits(aa: Allocator, op_box: Box, sub_raw: ?[]const u8, sup_raw: ?[]const u8) Allocator.Error!Box {
    const hi_box: ?Box = if (sup_raw) |ur| try Box.fromText(aa, try renderInlineAlloc(aa, ur)) else null;
    const lo_box: ?Box = if (sub_raw) |sr| try Box.fromText(aa, try renderInlineAlloc(aa, sr)) else null;

    var w = op_box.width;
    if (hi_box) |hb| w = @max(w, hb.width);
    if (lo_box) |lb| w = @max(w, lb.width);
    w +|= 1;

    const hi_h: usize = if (hi_box) |hb| hb.rows.len else 0;
    const lo_h: usize = if (lo_box) |lb| lb.rows.len else 0;
    const rows = try aa.alloc([]const u8, hi_h + op_box.rows.len + lo_h);

    var r: usize = 0;
    if (hi_box) |hb| {
        for (hb.rows) |hr| {
            rows[r] = try centerLine(aa, hr, w);
            r += 1;
        }
    }
    for (op_box.rows) |orow| {
        rows[r] = try centerLine(aa, orow, w);
        r += 1;
    }
    if (lo_box) |lb| {
        for (lb.rows) |lr| {
            rows[r] = try centerLine(aa, lr, w);
            r += 1;
        }
    }
    return .{ .rows = rows, .width = w, .baseline = @intCast(hi_h + op_box.baseline) };
}

fn attachScripts2D(aa: Allocator, base: Box, sup: ?Box, sub: ?Box) Allocator.Error!Box {
    const sup_h: usize = if (sup) |u| u.rows.len else 0;
    const sub_h: usize = if (sub) |d| d.rows.len else 0;
    const script_w: u16 = @max(if (sup) |u| u.width else 0, if (sub) |d| d.width else 0);
    const total_h = sup_h + base.rows.len + sub_h;
    const rows = try aa.alloc([]const u8, total_h);

    for (0..total_h) |r| {
        var ln: std.ArrayList(u8) = .empty;
        errdefer ln.deinit(aa);
        if (r < sup_h) {
            try appendSpaces(aa, &ln, base.width);
            try ln.appendSlice(aa, sup.?.rows[r]);
            try appendSpaces(aa, &ln, script_w -| @as(u16, @intCast(unicode.displayWidth(sup.?.rows[r]))));
        } else if (r < sup_h + base.rows.len) {
            const br = base.rows[r - sup_h];
            try ln.appendSlice(aa, br);
            try appendSpaces(aa, &ln, (base.width -| @as(u16, @intCast(unicode.displayWidth(br)))) + script_w);
        } else {
            try appendSpaces(aa, &ln, base.width);
            const dr = sub.?.rows[r - sup_h - base.rows.len];
            try ln.appendSlice(aa, dr);
            try appendSpaces(aa, &ln, script_w -| @as(u16, @intCast(unicode.displayWidth(dr))));
        }
        rows[r] = ln.items;
    }
    return .{ .rows = rows, .width = base.width +| script_w, .baseline = @intCast(sup_h + base.baseline) };
}

fn wrapDelimiters(aa: Allocator, inner: Box, open_d: u8, close_d: u8) Allocator.Error!Box {
    const h = inner.rows.len;
    const has_l = open_d != '.';
    const has_r = close_d != '.';
    if (!has_l and !has_r) return inner;

    const rows = try aa.alloc([]const u8, h);
    const extra_w: u16 = (if (has_l) @as(u16, 2) else 0) + (if (has_r) @as(u16, 2) else 0);

    for (inner.rows, 0..) |ir, r| {
        var ln: std.ArrayList(u8) = .empty;
        errdefer ln.deinit(aa);
        if (has_l) {
            try ln.appendSlice(aa, stretchPiece(open_d, r, h, true));
            try ln.append(aa, ' ');
        }
        try ln.appendSlice(aa, ir);
        try appendSpaces(aa, &ln, inner.width -| @as(u16, @intCast(unicode.displayWidth(ir))));
        if (has_r) {
            try ln.append(aa, ' ');
            try ln.appendSlice(aa, stretchPiece(close_d, r, h, false));
        }
        rows[r] = ln.items;
    }
    return .{ .rows = rows, .width = inner.width +| extra_w, .baseline = inner.baseline };
}

fn stretchPiece(delim: u8, r: usize, h: usize, is_left: bool) []const u8 {
    if (h <= 1) {
        return switch (delim) {
            '(' => "(",
            ')' => ")",
            '[' => "[",
            ']' => "]",
            '{' => "{",
            '}' => "}",
            '|' => "│",
            else => "",
        };
    }
    const is_top = (r == 0);
    const is_bot = (r + 1 == h);
    const is_mid = (r == h / 2);
    return switch (delim) {
        '(' => if (is_top) "⎛" else if (is_bot) "⎝" else "⎜",
        ')' => if (is_top) "⎞" else if (is_bot) "⎠" else "⎟",
        '[' => if (is_top) "⎡" else if (is_bot) "⎣" else "⎢",
        ']' => if (is_top) "⎤" else if (is_bot) "⎦" else "⎥",
        '{' => if (is_top) "⎧" else if (is_bot) "⎩" else if (is_mid) "⎨" else "⎪",
        '}' => if (is_top) "⎫" else if (is_bot) "⎭" else if (is_mid) "⎬" else "⎪",
        '|' => "│",
        else => if (is_left) "(" else ")",
    };
}

fn buildMatrixBox(aa: Allocator, mat_rows: []const []const ast.Node, open_d: u8, close_d: u8) Allocator.Error!Box {
    if (mat_rows.len == 0) return Box.empty(aa);

    var grid: std.ArrayList([]Box) = .empty;
    errdefer grid.deinit(aa);
    var col_w: [16]u16 = @splat(0);
    var num_cols: usize = 0;

    for (mat_rows) |row| {
        var row_cells: std.ArrayList(Box) = .empty;
        errdefer row_cells.deinit(aa);
        for (row, 0..) |cell, ci| {
            const cell_box = try renderNodeToBox(aa, cell);
            if (ci < col_w.len) col_w[ci] = @max(col_w[ci], cell_box.width);
            try row_cells.append(aa, cell_box);
        }
        num_cols = @max(num_cols, row.len);
        try grid.append(aa, row_cells.items);
    }

    var out_rows: std.ArrayList([]const u8) = .empty;
    errdefer out_rows.deinit(aa);
    var total_w: u16 = 0;
    for (0..@min(num_cols, col_w.len)) |c| {
        if (c > 0) total_w +|= 2;
        total_w +|= col_w[c];
    }

    for (grid.items) |row_cells| {
        var max_h: usize = 1;
        for (row_cells) |cb| max_h = @max(max_h, cb.rows.len);
        for (0..max_h) |sub_r| {
            var ln: std.ArrayList(u8) = .empty;
            errdefer ln.deinit(aa);
            for (0..@min(num_cols, col_w.len)) |c| {
                if (c > 0) try ln.appendSlice(aa, "  ");
                const cw = col_w[c];
                if (c < row_cells.len and sub_r < row_cells[c].rows.len) {
                    try ln.appendSlice(aa, try centerLine(aa, row_cells[c].rows[sub_r], cw));
                } else {
                    try appendSpaces(aa, &ln, cw);
                }
            }
            try out_rows.append(aa, ln.items);
        }
    }

    const mat_box: Box = .{
        .rows = out_rows.items,
        .width = total_w,
        .baseline = @intCast(out_rows.items.len / 2),
    };
    return wrapDelimiters(aa, mat_box, open_d, close_d);
}

// ---- String helpers --------------------------------------------------------

fn centerLine(aa: Allocator, text: []const u8, target_w: u16) Allocator.Error![]const u8 {
    const w: u16 = @intCast(@min(unicode.displayWidth(text), target_w));
    const pad_tot = target_w -| w;
    const pad_l = pad_tot / 2;
    const pad_r = pad_tot - pad_l;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(aa);
    try appendSpaces(aa, &out, pad_l);
    try out.appendSlice(aa, text);
    try appendSpaces(aa, &out, pad_r);
    return out.items;
}

fn appendSpaces(gpa: Allocator, out: *std.ArrayList(u8), count: u16) Allocator.Error!void {
    for (0..count) |_| try out.append(gpa, ' ');
}

fn appendCodepoint(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(gpa, buf[0..len]);
}

fn canRenderInlineScript(text: []const u8, is_sup: bool) bool {
    var pos: usize = 0;
    while (pos < text.len) {
        const dec = unicode.decodeUtf8Next(text[pos..]);
        pos += @max(@as(usize, 1), dec.len);
        if (dec.cp == ' ') continue;
        if ((if (is_sup) sym.superscriptChar(dec.cp) else sym.subscriptChar(dec.cp)) == null) return false;
    }
    return true;
}

fn appendScript(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8, is_sup: bool) Allocator.Error!void {
    if (text.len == 0) return;
    if (canRenderInlineScript(text, is_sup)) {
        var pos: usize = 0;
        while (pos < text.len) {
            const dec = unicode.decodeUtf8Next(text[pos..]);
            pos += @max(@as(usize, 1), dec.len);
            if (dec.cp == ' ') continue;
            if (if (is_sup) sym.superscriptChar(dec.cp) else sym.subscriptChar(dec.cp)) |m| {
                try appendCodepoint(gpa, out, m);
            }
        }
        return;
    }
    try out.append(gpa, if (is_sup) '^' else '_');
    if (unicode.displayWidth(text) > 1) {
        try out.append(gpa, '(');
        try out.appendSlice(gpa, text);
        try out.append(gpa, ')');
    } else {
        try out.appendSlice(gpa, text);
    }
}

// ---- Unit tests ------------------------------------------------------------

test "renderInlineAlloc formats Greek, scripts, blackboard bold, accents, and fractions" {
    const gpa = std.testing.allocator;

    const e = try renderInlineAlloc(gpa, "E = mc^2 + \\hat{x}_0 \\in \\mathbb{R}^n");
    defer gpa.free(e);
    try std.testing.expectEqualStrings("E = mc² + x\u{0302}₀ ∈ ℝⁿ", e);

    const f = try renderInlineAlloc(gpa, "\\frac{1}{2} \\sqrt{x} \\approx \\alpha \\Longrightarrow \\beta");
    defer gpa.free(f);
    try std.testing.expectEqualStrings("½ √x ≈ α ⟹ β", f);
}

test "renderDisplayAlloc composes 2D stacked fractions, integrals, matrices, and attention formula" {
    const gpa = std.testing.allocator;

    var attn = try renderDisplayAlloc(gpa, "\\text{Attention}(Q,K,V) = \\text{softmax}\\left(\\frac{QK^T}{\\sqrt{d_k}}\\right)V");
    defer attn.deinit(gpa);
    try std.testing.expect(attn.height >= 4);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    for (attn.lines) |ln| {
        try joined.appendSlice(gpa, ln);
        try joined.append(gpa, '\n');
    }
    try std.testing.expect(std.mem.find(u8, joined.items, "─────") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "╲╱") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "⎛") != null);

    var integ = try renderDisplayAlloc(gpa, "\\int_{0}^{\\infty} e^{-x} dx = 1");
    defer integ.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 5), integ.height);
    try std.testing.expect(std.mem.find(u8, integ.lines[0], "∞") != null);
    try std.testing.expect(std.mem.find(u8, integ.lines[4], "0") != null);

    var mat = try renderDisplayAlloc(gpa, "\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}");
    defer mat.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 2), mat.height);
    try std.testing.expect(std.mem.find(u8, mat.lines[0], "⎛") != null);
    try std.testing.expect(std.mem.find(u8, mat.lines[1], "⎝") != null);
}

test {
    _ = ast;
}
