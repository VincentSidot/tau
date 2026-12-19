//! Shared zero-dependency LaTeX math AST parser consumed by both the 2D
//! Unicode box renderer (`math.zig`) and the pure-Zig PNG pixel renderer
//! (`math_pixel.zig`).

const std = @import("std");
const unicode = @import("../unicode.zig");
const sym = @import("math_symbols.zig");

const Allocator = std.mem.Allocator;

/// Kind of display big operator supporting stacked limits (`\int`, `\sum`, `\prod`, `\lim`, ...).
pub const BigOpKind = enum {
    integral,
    sum,
    prod,
    named,
};

/// Arena-allocated LaTeX math AST node shared by Unicode and pixel renderers.
pub const Node = union(enum) {
    text: struct {
        bytes: []const u8,
        italic: bool = false,
        accent: bool = false,
    },
    seq: []const Node,
    frac: struct {
        num: *const Node,
        den: *const Node,
    },
    sqrt: struct {
        degree: ?[]const u8 = null,
        inner: *const Node,
    },
    script: struct {
        base: *const Node,
        sup: ?*const Node,
        sub: ?*const Node,
        sup_raw: ?[]const u8 = null,
        sub_raw: ?[]const u8 = null,
    },
    big_op: struct {
        kind: BigOpKind,
        label: []const u8 = "",
        sub: ?*const Node = null,
        sup: ?*const Node = null,
        sub_raw: ?[]const u8 = null,
        sup_raw: ?[]const u8 = null,
    },
    delim: struct {
        inner: *const Node,
        open: u8,
        close: u8,
    },
    matrix: struct {
        rows: []const []const Node,
        open: u8,
        close: u8,
    },
};

/// Parser configuration allowing minor renderer-specific preferences.
pub const ParseOptions = struct {
    max_depth: u8 = 16,
    space_after_comma: bool = false,
};

/// Parses a LaTeX math expression into an arena-allocated `Node` tree.
pub fn parse(aa: Allocator, latex: []const u8, opts: ParseOptions) Allocator.Error!Node {
    const trimmed = std.mem.trim(u8, latex, " \t\r\n");
    var p: Parser = .{
        .src = trimmed,
        .aa = aa,
        .opts = opts,
    };
    return p.parseSeq(null, 0);
}

/// Returns `true` for ASCII whitespace in LaTeX source.
pub fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

/// Reads one LaTeX argument (`{...}`, `\cmd`, or single UTF-8 codepoint), advancing `pos`.
pub fn readLatexArg(src: []const u8, pos: *usize) []const u8 {
    while (pos.* < src.len and isSpace(src[pos.*])) : (pos.* += 1) {}
    if (pos.* >= src.len) return "";
    if (src[pos.*] == '{') {
        pos.* += 1;
        const start = pos.*;
        var depth: usize = 1;
        while (pos.* < src.len and depth > 0) : (pos.* += 1) {
            if (src[pos.*] == '\\' and pos.* + 1 < src.len) {
                pos.* += 1;
                continue;
            }
            if (src[pos.*] == '{') depth += 1 else if (src[pos.*] == '}') depth -= 1;
        }
        return src[start..if (depth == 0) pos.* - 1 else pos.*];
    }
    if (src[pos.*] == '\\') {
        const start = pos.*;
        pos.* += 1;
        if (pos.* < src.len and std.ascii.isAlphabetic(src[pos.*])) {
            while (pos.* < src.len and std.ascii.isAlphabetic(src[pos.*])) : (pos.* += 1) {}
        } else if (pos.* < src.len) {
            pos.* += 1;
        }
        return src[start..pos.*];
    }
    const start = pos.*;
    const dec = unicode.decodeUtf8Next(src[start..]);
    pos.* += @max(@as(usize, 1), dec.len);
    return src[start..pos.*];
}

/// Reads one stretchable delimiter character following `\left` or `\right` (returns `'.'` for invisible).
pub fn readDelimChar(src: []const u8, pos: *usize) u8 {
    while (pos.* < src.len and isSpace(src[pos.*])) : (pos.* += 1) {}
    if (pos.* >= src.len) return '.';
    if (src[pos.*] == '\\') {
        pos.* += 1;
        if (pos.* < src.len) {
            const c = src[pos.*];
            pos.* += 1;
            return c;
        }
        return '.';
    }
    const c = src[pos.*];
    pos.* += 1;
    return c;
}

/// Maps a LaTeX matrix/cases environment name to its `(open, close)` stretch delimiters.
pub fn envDelimiters(env_name: []const u8) struct { open: u8, close: u8 } {
    if (std.mem.eql(u8, env_name, "pmatrix")) return .{ .open = '(', .close = ')' };
    if (std.mem.eql(u8, env_name, "bmatrix")) return .{ .open = '[', .close = ']' };
    if (std.mem.eql(u8, env_name, "Bmatrix")) return .{ .open = '{', .close = '}' };
    if (std.mem.eql(u8, env_name, "vmatrix")) return .{ .open = '|', .close = '|' };
    if (std.mem.eql(u8, env_name, "cases")) return .{ .open = '{', .close = '.' };
    return .{ .open = '.', .close = '.' };
}

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    aa: Allocator,
    opts: ParseOptions,

    fn allocNode(self: *Parser, n: Node) Allocator.Error!*const Node {
        const ptr = try self.aa.create(Node);
        ptr.* = n;
        return ptr;
    }

    fn skipSpaces(self: *Parser) void {
        while (self.pos < self.src.len and isSpace(self.src[self.pos])) : (self.pos += 1) {}
    }

    fn parseSub(self: *Parser, sub_src: []const u8, depth: u8) Allocator.Error!*const Node {
        var sub_p: Parser = .{ .src = sub_src, .aa = self.aa, .opts = self.opts };
        return self.allocNode(try sub_p.parseSeq(null, depth + 1));
    }

    fn parseSeq(self: *Parser, stop_delim: ?u8, depth: u8) Allocator.Error!Node {
        if (depth >= self.opts.max_depth) return .{ .text = .{ .bytes = "…" } };
        var items: std.ArrayList(Node) = .empty;
        errdefer items.deinit(self.aa);

        while (self.pos < self.src.len) {
            self.skipSpaces();
            if (self.pos >= self.src.len) break;
            const ch = self.src[self.pos];
            if (stop_delim) |sd| {
                if (ch == sd) {
                    self.pos += 1;
                    break;
                }
            }
            if (ch == '\\' and (std.mem.startsWith(u8, self.src[self.pos..], "\\right") or
                std.mem.startsWith(u8, self.src[self.pos..], "\\end{")))
            {
                break;
            }

            var atom = try self.parseAtom(depth);

            var sup: ?*const Node = null;
            var sub: ?*const Node = null;
            var sup_raw: ?[]const u8 = null;
            var sub_raw: ?[]const u8 = null;
            while (true) {
                self.skipSpaces();
                if (self.pos >= self.src.len) break;
                if (self.src[self.pos] == '^' and sup == null) {
                    self.pos += 1;
                    const arg = readLatexArg(self.src, &self.pos);
                    sup_raw = arg;
                    sup = try self.parseSub(arg, depth);
                } else if (self.src[self.pos] == '_' and sub == null) {
                    self.pos += 1;
                    const arg = readLatexArg(self.src, &self.pos);
                    sub_raw = arg;
                    sub = try self.parseSub(arg, depth);
                } else break;
            }

            if (sup != null or sub != null) {
                if (atom == .big_op) {
                    atom.big_op.sup = sup;
                    atom.big_op.sub = sub;
                    atom.big_op.sup_raw = sup_raw;
                    atom.big_op.sub_raw = sub_raw;
                } else {
                    const base_ptr = try self.allocNode(atom);
                    atom = .{ .script = .{
                        .base = base_ptr,
                        .sup = sup,
                        .sub = sub,
                        .sup_raw = sup_raw,
                        .sub_raw = sub_raw,
                    } };
                }
            }
            try items.append(self.aa, atom);
        }

        if (items.items.len == 0) return .{ .text = .{ .bytes = "" } };
        if (items.items.len == 1) return items.items[0];
        return .{ .seq = items.items };
    }

    fn parseAtom(self: *Parser, depth: u8) Allocator.Error!Node {
        const ch = self.src[self.pos];
        if (ch == '{') {
            self.pos += 1;
            return self.parseSeq('}', depth + 1);
        }
        if (ch == '\\') return self.parseCommand(depth);

        if (ch == '+' or ch == '-' or ch == '=' or ch == '<' or ch == '>') {
            self.pos += 1;
            const spaced: []const u8 = switch (ch) {
                '+' => " + ",
                '-' => " - ",
                '=' => " = ",
                '<' => " < ",
                '>' => " > ",
                else => "",
            };
            return .{ .text = .{ .bytes = spaced, .accent = (ch == '=' or ch == '<' or ch == '>') } };
        }
        if (ch == ',') {
            self.pos += 1;
            return .{ .text = .{ .bytes = if (self.opts.space_after_comma) ", " else "," } };
        }
        const start = self.pos;
        const dec = unicode.decodeUtf8Next(self.src[start..]);
        self.pos += @max(@as(usize, 1), dec.len);
        return .{ .text = .{
            .bytes = self.src[start..self.pos],
            .italic = (self.pos - start == 1 and std.ascii.isAlphabetic(ch)),
        } };
    }

    fn parseCommand(self: *Parser, depth: u8) Allocator.Error!Node {
        self.pos += 1;
        if (self.pos >= self.src.len) return .{ .text = .{ .bytes = "\\" } };
        const first = self.src[self.pos];
        if (!std.ascii.isAlphabetic(first)) {
            self.pos += 1;
            return switch (first) {
                ',', ';', ':', ' ' => .{ .text = .{ .bytes = " " } },
                '!' => .{ .text = .{ .bytes = "" } },
                '{' => .{ .text = .{ .bytes = "{" } },
                '}' => .{ .text = .{ .bytes = "}" } },
                '\\' => .{ .text = .{ .bytes = "  " } },
                else => .{ .text = .{ .bytes = self.src[self.pos - 1 .. self.pos] } },
            };
        }

        const start = self.pos;
        while (self.pos < self.src.len and std.ascii.isAlphabetic(self.src[self.pos])) : (self.pos += 1) {}
        const cmd = self.src[start..self.pos];

        if (std.mem.eql(u8, cmd, "frac") or std.mem.eql(u8, cmd, "dfrac") or std.mem.eql(u8, cmd, "tfrac")) {
            const num_s = readLatexArg(self.src, &self.pos);
            const den_s = readLatexArg(self.src, &self.pos);
            return .{ .frac = .{
                .num = try self.parseSub(num_s, depth),
                .den = try self.parseSub(den_s, depth),
            } };
        }
        if (std.mem.eql(u8, cmd, "sqrt")) {
            self.skipSpaces();
            var deg: ?[]const u8 = null;
            if (self.pos < self.src.len and self.src[self.pos] == '[') {
                self.pos += 1;
                const ds = self.pos;
                while (self.pos < self.src.len and self.src[self.pos] != ']') : (self.pos += 1) {}
                deg = self.src[ds..self.pos];
                if (self.pos < self.src.len) self.pos += 1;
            }
            const arg = readLatexArg(self.src, &self.pos);
            return .{ .sqrt = .{
                .degree = deg,
                .inner = try self.parseSub(arg, depth),
            } };
        }
        if (std.mem.eql(u8, cmd, "int") or std.mem.eql(u8, cmd, "iint") or std.mem.eql(u8, cmd, "oint")) {
            return .{ .big_op = .{ .kind = .integral } };
        }
        if (std.mem.eql(u8, cmd, "sum")) return .{ .big_op = .{ .kind = .sum } };
        if (std.mem.eql(u8, cmd, "prod")) return .{ .big_op = .{ .kind = .prod } };
        if (std.mem.eql(u8, cmd, "lim") or std.mem.eql(u8, cmd, "arg") or
            std.mem.eql(u8, cmd, "max") or std.mem.eql(u8, cmd, "min") or
            std.mem.eql(u8, cmd, "sup") or std.mem.eql(u8, cmd, "inf"))
        {
            return .{ .big_op = .{ .kind = .named, .label = cmd } };
        }
        if (std.mem.eql(u8, cmd, "left")) {
            const open_d = readDelimChar(self.src, &self.pos);
            const inner = try self.parseSeq(null, depth + 1);
            var close_d: u8 = '.';
            if (std.mem.startsWith(u8, self.src[self.pos..], "\\right")) {
                self.pos += 6;
                close_d = readDelimChar(self.src, &self.pos);
            }
            return .{ .delim = .{ .inner = try self.allocNode(inner), .open = open_d, .close = close_d } };
        }
        if (std.mem.eql(u8, cmd, "begin")) {
            const env_name = readLatexArg(self.src, &self.pos);
            const end_tag = try self.aa.print("\\end{{{s}}}", .{env_name});
            const body_start = self.pos;
            const body_end = if (std.mem.findPos(u8, self.src, body_start, end_tag)) |idx| blk: {
                self.pos = idx + end_tag.len;
                break :blk idx;
            } else blk: {
                self.pos = self.src.len;
                break :blk self.src.len;
            };
            return self.parseEnvironment(env_name, self.src[body_start..body_end], depth + 1);
        }
        if (std.mem.eql(u8, cmd, "text") or std.mem.eql(u8, cmd, "mathrm") or
            std.mem.eql(u8, cmd, "mathbf") or std.mem.eql(u8, cmd, "boldsymbol") or
            std.mem.eql(u8, cmd, "operatorname"))
        {
            return .{ .text = .{ .bytes = readLatexArg(self.src, &self.pos), .italic = false } };
        }
        if (std.mem.eql(u8, cmd, "mathbb") or std.mem.eql(u8, cmd, "mathcal")) {
            const is_bb = std.mem.eql(u8, cmd, "mathbb");
            const arg = readLatexArg(self.src, &self.pos);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.aa);
            var utf8_buf: [4]u8 = undefined;
            for (arg) |c| {
                const mapped = if (is_bb) sym.blackboardBold(c) else sym.calligraphic(c);
                if (mapped) |cp| {
                    const n = std.unicode.utf8Encode(cp, &utf8_buf) catch 0;
                    if (n > 0) try out.appendSlice(self.aa, utf8_buf[0..n]);
                } else {
                    try out.append(self.aa, c);
                }
            }
            return .{ .text = .{ .bytes = out.items, .accent = is_bb } };
        }
        if (sym.combiningAccent(cmd)) |comb| {
            const arg = readLatexArg(self.src, &self.pos);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.aa);
            try out.appendSlice(self.aa, arg);
            var utf8_buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(comb, &utf8_buf) catch 0;
            if (n > 0) try out.appendSlice(self.aa, utf8_buf[0..n]);
            return .{ .text = .{ .bytes = out.items } };
        }
        if (std.mem.eql(u8, cmd, "quad") or std.mem.eql(u8, cmd, "qquad")) {
            return .{ .text = .{ .bytes = "  " } };
        }
        if (sym.isNamedFunction(cmd)) {
            return .{ .text = .{ .bytes = cmd, .italic = false } };
        }
        if (sym.lookupSymbol(cmd)) |glyph_utf8| {
            if (sym.isSpacedRelation(cmd)) {
                return .{ .text = .{ .bytes = try self.aa.print(" {s} ", .{glyph_utf8}), .accent = true } };
            }
            return .{ .text = .{ .bytes = glyph_utf8, .accent = true } };
        }
        return .{ .text = .{ .bytes = cmd, .italic = false } };
    }

    fn parseEnvironment(self: *Parser, env_name: []const u8, body: []const u8, depth: u8) Allocator.Error!Node {
        var rows: std.ArrayList([]const Node) = .empty;
        errdefer rows.deinit(self.aa);
        var start: usize = 0;
        while (start <= body.len) {
            const next_br = std.mem.findPos(u8, body, start, "\\\\");
            const slice = std.mem.trim(u8, body[start .. next_br orelse body.len], " \t\r\n");
            if (slice.len > 0) {
                var cols: std.ArrayList(Node) = .empty;
                errdefer cols.deinit(self.aa);
                var col_it = std.mem.splitScalar(u8, slice, '&');
                while (col_it.next()) |cell_raw| {
                    var cp: Parser = .{
                        .src = std.mem.trim(u8, cell_raw, " \t"),
                        .aa = self.aa,
                        .opts = self.opts,
                    };
                    try cols.append(self.aa, try cp.parseSeq(null, depth + 1));
                }
                try rows.append(self.aa, cols.items);
            }
            if (next_br) |idx| start = idx + 2 else break;
        }
        const delims = envDelimiters(env_name);
        return .{ .matrix = .{ .rows = rows.items, .open = delims.open, .close = delims.close } };
    }
};

// ---- Unit tests ------------------------------------------------------------

test "math_ast parses fractions, big_op limits, matrices, delimiters, and arrows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const n1 = try parse(aa, "\\int_{0}^{\\infty} \\frac{1}{x^2} \\Longrightarrow 0", .{});
    try std.testing.expect(n1 == .seq);
    try std.testing.expect(n1.seq[0] == .big_op);
    try std.testing.expectEqual(BigOpKind.integral, n1.seq[0].big_op.kind);
    try std.testing.expect(n1.seq[0].big_op.sub != null);
    try std.testing.expect(n1.seq[0].big_op.sup != null);
    try std.testing.expect(n1.seq[1] == .frac);
    try std.testing.expectEqualStrings(" ⟹ ", n1.seq[2].text.bytes);

    const n2 = try parse(aa, "\\begin{cases} a & x > 0 \\\\ b & x \\le 0 \\end{cases}", .{});
    try std.testing.expect(n2 == .matrix);
    try std.testing.expectEqual(@as(u8, '{'), n2.matrix.open);
    try std.testing.expectEqual(@as(u8, '.'), n2.matrix.close);
    try std.testing.expectEqual(@as(usize, 2), n2.matrix.rows.len);
}
