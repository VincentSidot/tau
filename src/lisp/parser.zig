//! Lexer and parser for the `tau` Clojure-EDN data-oriented subset (`#21`).
//! Tracks source `Span` (1-based line/column) on every node for actionable LLM diagnostics,
//! treats commas as whitespace (standard EDN), and desugars `'x` and `#(...)` at parse time.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Maximum AST nesting depth accepted by the parser.
pub const max_parse_depth: usize = 64;

/// 1-based source position for parse and runtime diagnostics.
pub const Span = struct {
    line: u32 = 1,
    col: u32 = 1,
};

/// Errors returned by the EDN/Clojure parser.
pub const ParseError = error{
    OutOfMemory,
    UnexpectedEof,
    UnexpectedToken,
    UnterminatedString,
    InvalidEscape,
    InvalidNumber,
    OddMapEntries,
    NestedAnonFn,
    MaxDepthExceeded,
};

/// Diagnostic populated when `parseProgram` fails with a syntax error.
pub const ParseDiag = struct {
    line: u32 = 1,
    col: u32 = 1,
    msg_buf: [160]u8 = undefined,
    msg_len: usize = 0,

    /// Returns the human-readable diagnostic message slice.
    pub fn message(self: *const ParseDiag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    /// Formats `fmt` with `args` into the inline diagnostic buffer.
    pub fn set(self: *ParseDiag, span: Span, comptime fmt: []const u8, args: anytype) void {
        self.line = span.line;
        self.col = span.col;
        const written = std.mem.print(&self.msg_buf, fmt, args) catch self.msg_buf[0..0];
        self.msg_len = written.len;
    }
};

/// One parsed AST expression allocated in an evaluation or persistent arena.
pub const Expr = struct {
    span: Span,
    kind: Kind,

    /// Expression variants of the Clojure-EDN subset.
    pub const Kind = union(enum) {
        nil,
        bool: bool,
        int: i64,
        float: f64,
        string: []const u8,
        keyword: []const u8,
        symbol: []const u8,
        list: []const Expr,
        vec: []const Expr,
        map: []const Expr, // guaranteed even length: k0, v0, k1, v1, ...
    };
};

/// Parses a sequence of top-level EDN/Clojure forms using arena `aa`.
pub fn parseProgram(aa: Allocator, src: []const u8, diag: *ParseDiag) ParseError![]const Expr {
    var p: Parser = .{ .aa = aa, .src = src, .diag = diag };
    var out: std.ArrayList(Expr) = .empty;
    errdefer out.deinit(aa);
    while (true) {
        p.skipWs();
        if (p.pos >= p.src.len) break;
        const form = try p.parseExpr(0);
        try out.append(aa, form);
    }
    return out.toOwnedSlice(aa);
}

/// Deep-clones an `Expr` slice into `dst_aa` (used for persisting `defn!` ASTs).
pub fn cloneExprs(dst_aa: Allocator, exprs: []const Expr) Allocator.Error![]const Expr {
    const out = try dst_aa.alloc(Expr, exprs.len);
    for (exprs, 0..) |e, i| {
        out[i] = try cloneExpr(dst_aa, e);
    }
    return out;
}

/// Deep-clones a single `Expr` into `dst_aa`.
pub fn cloneExpr(dst_aa: Allocator, e: Expr) Allocator.Error!Expr {
    return .{
        .span = e.span,
        .kind = switch (e.kind) {
            .nil => .nil,
            .bool => |b| .{ .bool = b },
            .int => |n| .{ .int = n },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = try dst_aa.dupe(u8, s) },
            .keyword => |k| .{ .keyword = try dst_aa.dupe(u8, k) },
            .symbol => |s| .{ .symbol = try dst_aa.dupe(u8, s) },
            .list => |xs| .{ .list = try cloneExprs(dst_aa, xs) },
            .vec => |xs| .{ .vec = try cloneExprs(dst_aa, xs) },
            .map => |xs| .{ .map = try cloneExprs(dst_aa, xs) },
        },
    };
}

const Parser = struct {
    aa: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,
    in_anon_fn: bool = false,
    diag: *ParseDiag,

    fn curSpan(self: *const Parser) Span {
        return .{ .line = self.line, .col = self.col };
    }

    fn advance(self: *Parser) u8 {
        const ch = self.src[self.pos];
        self.pos += 1;
        if (ch == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return ch;
    }

    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == ',') {
                _ = self.advance();
            } else if (ch == ';') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') {
                    _ = self.advance();
                }
            } else {
                break;
            }
        }
    }

    fn parseExpr(self: *Parser, depth: usize) ParseError!Expr {
        if (depth >= max_parse_depth) {
            self.diag.set(self.curSpan(), "maximum nesting depth ({d}) exceeded", .{max_parse_depth});
            return error.MaxDepthExceeded;
        }
        self.skipWs();
        if (self.pos >= self.src.len) {
            self.diag.set(self.curSpan(), "unexpected end of input", .{});
            return error.UnexpectedEof;
        }
        const sp = self.curSpan();
        const ch = self.src[self.pos];
        switch (ch) {
            '(' => return try self.parseDelim(')', .list, sp, depth),
            '[' => return try self.parseDelim(']', .vec, sp, depth),
            '{' => return try self.parseMap(sp, depth),
            ')', ']', '}' => {
                self.diag.set(sp, "unexpected closing '{c}' at line {d} col {d}", .{ ch, sp.line, sp.col });
                return error.UnexpectedToken;
            },
            '"' => return try self.parseString(sp),
            '\'' => return try self.parsePrefixForm("quote", sp, depth),
            '`' => return try self.parsePrefixForm("quasiquote", sp, depth),
            '~' => return try self.parseUnquote(sp, depth),
            '$' => if (self.pos + 1 < self.src.len and !isDelim(self.src[self.pos + 1]))
                return try self.parseBlobRef(sp)
            else
                return try self.parseAtom(sp),
            '#' => return try self.parseDispatch(sp, depth),
            else => return try self.parseAtom(sp),
        }
    }

    fn parseDelim(
        self: *Parser,
        close_ch: u8,
        comptime tag: enum { list, vec },
        open_sp: Span,
        depth: usize,
    ) ParseError!Expr {
        const open_ch = self.advance();
        var items: std.ArrayList(Expr) = .empty;
        errdefer items.deinit(self.aa);
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) {
                self.diag.set(open_sp, "unclosed '{c}' opened at line {d} col {d}", .{ open_ch, open_sp.line, open_sp.col });
                return error.UnexpectedEof;
            }
            if (self.src[self.pos] == close_ch) {
                _ = self.advance();
                const slice = try items.toOwnedSlice(self.aa);
                return .{
                    .span = open_sp,
                    .kind = switch (tag) {
                        .list => .{ .list = slice },
                        .vec => .{ .vec = slice },
                    },
                };
            }
            const child = try self.parseExpr(depth + 1);
            try items.append(self.aa, child);
        }
    }

    fn parseMap(self: *Parser, open_sp: Span, depth: usize) ParseError!Expr {
        _ = self.advance(); // '{'
        var items: std.ArrayList(Expr) = .empty;
        errdefer items.deinit(self.aa);
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) {
                self.diag.set(open_sp, "unclosed '{{' opened at line {d} col {d}", .{ open_sp.line, open_sp.col });
                return error.UnexpectedEof;
            }
            if (self.src[self.pos] == '}') {
                _ = self.advance();
                if ((items.items.len & 1) != 0) {
                    self.diag.set(open_sp, "map literal at line {d} col {d} has odd number of forms ({d})", .{ open_sp.line, open_sp.col, items.items.len });
                    return error.OddMapEntries;
                }
                return .{ .span = open_sp, .kind = .{ .map = try items.toOwnedSlice(self.aa) } };
            }
            const child = try self.parseExpr(depth + 1);
            try items.append(self.aa, child);
            // First-class JSON map syntax: allow optional `:` separator after a key
            // without interfering with EDN keyword values like `{:a :b}`.
            if ((items.items.len & 1) == 1) {
                if (child.kind == .string and self.pos < self.src.len and self.src[self.pos] == ':') {
                    _ = self.advance();
                } else {
                    self.skipWs();
                    if (self.pos < self.src.len and self.src[self.pos] == ':' and
                        (self.pos + 1 >= self.src.len or isWsChar(self.src[self.pos + 1])))
                    {
                        _ = self.advance();
                    }
                }
            }
        }
    }

    fn parsePrefixForm(self: *Parser, form_name: []const u8, sp: Span, depth: usize) ParseError!Expr {
        _ = self.advance(); // '\'' or '`'
        const target = try self.parseExpr(depth + 1);
        const pair = try self.aa.alloc(Expr, 2);
        pair[0] = .{ .span = sp, .kind = .{ .symbol = form_name } };
        pair[1] = target;
        return .{ .span = sp, .kind = .{ .list = pair } };
    }

    fn parseUnquote(self: *Parser, sp: Span, depth: usize) ParseError!Expr {
        _ = self.advance(); // '~'
        const is_splice = self.pos < self.src.len and self.src[self.pos] == '@';
        if (is_splice) _ = self.advance();
        const target = try self.parseExpr(depth + 1);
        const pair = try self.aa.alloc(Expr, 2);
        pair[0] = .{ .span = sp, .kind = .{ .symbol = if (is_splice) "unquote-splicing" else "unquote" } };
        pair[1] = target;
        return .{ .span = sp, .kind = .{ .list = pair } };
    }

    fn parseBlobRef(self: *Parser, sp: Span) ParseError!Expr {
        _ = self.advance(); // '$'
        const start = self.pos;
        while (self.pos < self.src.len and !isDelim(self.src[self.pos])) {
            _ = self.advance();
        }
        const name = self.src[start..self.pos];
        const pair = try self.aa.alloc(Expr, 2);
        pair[0] = .{ .span = sp, .kind = .{ .symbol = "blob" } };
        pair[1] = .{ .span = sp, .kind = .{ .string = try self.aa.dupe(u8, name) } };
        return .{ .span = sp, .kind = .{ .list = pair } };
    }

    fn parseDispatch(self: *Parser, sp: Span, depth: usize) ParseError!Expr {
        _ = self.advance(); // '#'
        if (self.pos >= self.src.len) {
            self.diag.set(sp, "unexpected '#' at end of input", .{});
            return error.UnexpectedEof;
        }
        if (self.src[self.pos] == '(') {
            if (self.in_anon_fn) {
                self.diag.set(sp, "nested #(...) anonymous functions are not allowed", .{});
                return error.NestedAnonFn;
            }
            self.in_anon_fn = true;
            defer self.in_anon_fn = false;
            const body = try self.parseDelim(')', .list, sp, depth + 1);
            var max_arg: u8 = 0;
            scanAnonArgs(body, &max_arg);
            const params = try self.aa.alloc(Expr, max_arg);
            for (0..max_arg) |i| {
                const name = try self.aa.print("%{d}", .{i + 1});
                params[i] = .{ .span = sp, .kind = .{ .symbol = name } };
            }
            const rewritten_body = try rewriteAnonPercent(self.aa, body);
            const fn_forms = try self.aa.alloc(Expr, 3);
            fn_forms[0] = .{ .span = sp, .kind = .{ .symbol = "fn" } };
            fn_forms[1] = .{ .span = sp, .kind = .{ .vec = params } };
            fn_forms[2] = rewritten_body;
            return .{ .span = sp, .kind = .{ .list = fn_forms } };
        }
        // Discard form `#_` ignores next expression (standard EDN).
        if (self.src[self.pos] == '_') {
            _ = self.advance();
            _ = try self.parseExpr(depth + 1);
            return try self.parseExpr(depth);
        }
        // Native raw strings: `#[...]#`, `#=[...]=#`, `#==[...]==#`, ...
        if (self.src[self.pos] == '[' or self.src[self.pos] == '=') {
            return try self.parseRawString(sp);
        }
        // Clojure-style regex literal `#"..."` (parsed as raw pattern string; only `\"` escapes quote).
        if (self.src[self.pos] == '"') {
            return try self.parseRegexLiteral(sp);
        }
        self.diag.set(sp, "unsupported reader dispatch '#{c}' at line {d} col {d}", .{ self.src[self.pos], sp.line, sp.col });
        return error.UnexpectedToken;
    }

    fn parseRegexLiteral(self: *Parser, open_sp: Span) ParseError!Expr {
        _ = self.advance(); // '"'
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.aa);
        while (self.pos < self.src.len) {
            const c = self.advance();
            if (c == '"') {
                const s = try out.toOwnedSlice(self.aa);
                return .{ .span = open_sp, .kind = .{ .string = s } };
            }
            if (c == '\\' and self.pos < self.src.len) {
                const next = self.advance();
                if (next == '"') {
                    try out.append(self.aa, '"');
                } else {
                    try out.append(self.aa, '\\');
                    try out.append(self.aa, next);
                }
                continue;
            }
            try out.append(self.aa, c);
        }
        self.diag.set(open_sp, "unterminated regex literal at line {d} col {d}", .{ open_sp.line, open_sp.col });
        return error.UnterminatedString;
    }

    fn parseRawString(self: *Parser, open_sp: Span) ParseError!Expr {
        var eq_count: usize = 0;
        while (self.pos < self.src.len and self.src[self.pos] == '=') {
            eq_count += 1;
            _ = self.advance();
        }
        if (self.pos >= self.src.len or self.src[self.pos] != '[') {
            self.diag.set(open_sp, "expected '[' to open raw string at line {d} col {d}", .{ open_sp.line, open_sp.col });
            return error.UnexpectedToken;
        }
        _ = self.advance(); // '['
        // Strip a single immediate newline after opening delimiter (Lua/Rust convention).
        if (self.pos < self.src.len and self.src[self.pos] == '\r' and
            self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\n')
        {
            _ = self.advance();
            _ = self.advance();
        } else if (self.pos < self.src.len and self.src[self.pos] == '\n') {
            _ = self.advance();
        }
        const content_start = self.pos;
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == ']') {
                const close_start = self.pos;
                if (close_start + 1 + eq_count + 1 <= self.src.len and
                    self.src[close_start + 1 + eq_count] == '#')
                {
                    var all_eq = true;
                    for (0..eq_count) |k| {
                        if (self.src[close_start + 1 + k] != '=') {
                            all_eq = false;
                            break;
                        }
                    }
                    if (all_eq) {
                        const raw = self.src[content_start..close_start];
                        for (0..(1 + eq_count + 1)) |_| _ = self.advance();
                        return .{ .span = open_sp, .kind = .{ .string = try self.aa.dupe(u8, raw) } };
                    }
                }
            }
            _ = self.advance();
        }
        self.diag.set(open_sp, "unterminated raw string opened at line {d} col {d}", .{ open_sp.line, open_sp.col });
        return error.UnterminatedString;
    }

    fn parseString(self: *Parser, open_sp: Span) ParseError!Expr {
        _ = self.advance(); // '"'
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.aa);
        while (self.pos < self.src.len) {
            const ch = self.advance();
            if (ch == '"') {
                return .{ .span = open_sp, .kind = .{ .string = try buf.toOwnedSlice(self.aa) } };
            }
            if (ch == '\\') {
                if (self.pos >= self.src.len) {
                    self.diag.set(open_sp, "unterminated string escape at line {d} col {d}", .{ open_sp.line, open_sp.col });
                    return error.UnterminatedString;
                }
                const esc = self.advance();
                switch (esc) {
                    'n' => try buf.append(self.aa, '\n'),
                    'r' => try buf.append(self.aa, '\r'),
                    't' => try buf.append(self.aa, '\t'),
                    'b' => try buf.append(self.aa, 0x08),
                    'f' => try buf.append(self.aa, 0x0c),
                    '"' => try buf.append(self.aa, '"'),
                    '\\' => try buf.append(self.aa, '\\'),
                    '/' => try buf.append(self.aa, '/'),
                    'u' => try self.parseUnicodeEscape(&buf),
                    else => {
                        self.diag.set(self.curSpan(), "invalid escape '\\{c}' in string", .{esc});
                        return error.InvalidEscape;
                    },
                }
            } else {
                try buf.append(self.aa, ch);
            }
        }
        self.diag.set(open_sp, "unterminated string opened at line {d} col {d}", .{ open_sp.line, open_sp.col });
        return error.UnterminatedString;
    }

    fn parseHex4(self: *Parser) ParseError!u16 {
        if (self.pos + 4 > self.src.len) {
            self.diag.set(self.curSpan(), "incomplete \\uXXXX escape in string", .{});
            return error.InvalidEscape;
        }
        var hex: [4]u8 = undefined;
        for (0..4) |i| hex[i] = self.advance();
        return std.fmt.parseInt(u16, &hex, 16) catch {
            self.diag.set(self.curSpan(), "invalid hex digits in \\uXXXX escape", .{});
            return error.InvalidEscape;
        };
    }

    fn parseUnicodeEscape(self: *Parser, buf: *std.ArrayList(u8)) ParseError!void {
        const hi = try self.parseHex4();
        var cp: u21 = hi;
        if (hi >= 0xD800 and hi <= 0xDBFF) {
            if (self.pos + 2 > self.src.len or self.src[self.pos] != '\\' or self.src[self.pos + 1] != 'u') {
                self.diag.set(self.curSpan(), "unpaired high surrogate in \\uXXXX escape", .{});
                return error.InvalidEscape;
            }
            _ = self.advance();
            _ = self.advance();
            const lo = try self.parseHex4();
            if (lo < 0xDC00 or lo > 0xDFFF) {
                self.diag.set(self.curSpan(), "invalid low surrogate in \\uXXXX escape", .{});
                return error.InvalidEscape;
            }
            cp = 0x10000 + ((@as(u21, hi - 0xD800) << 10) | @as(u21, lo - 0xDC00));
        } else if (hi >= 0xDC00 and hi <= 0xDFFF) {
            self.diag.set(self.curSpan(), "unexpected low surrogate in \\uXXXX escape", .{});
            return error.InvalidEscape;
        }
        var utf8_buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidEscape;
        try buf.appendSlice(self.aa, utf8_buf[0..n]);
    }

    fn parseAtom(self: *Parser, sp: Span) ParseError!Expr {
        const start = self.pos;
        while (self.pos < self.src.len and !isDelim(self.src[self.pos])) {
            _ = self.advance();
        }
        const tok = self.src[start..self.pos];
        if (tok.len == 0) {
            self.diag.set(sp, "unexpected character at line {d} col {d}", .{ sp.line, sp.col });
            return error.UnexpectedToken;
        }
        if (std.mem.eql(u8, tok, "nil") or std.mem.eql(u8, tok, "null")) return .{ .span = sp, .kind = .nil };
        if (std.mem.eql(u8, tok, "true")) return .{ .span = sp, .kind = .{ .bool = true } };
        if (std.mem.eql(u8, tok, "false")) return .{ .span = sp, .kind = .{ .bool = false } };
        if (tok[0] == ':') {
            if (tok.len < 2) {
                self.diag.set(sp, "empty keyword ':' at line {d} col {d}", .{ sp.line, sp.col });
                return error.UnexpectedToken;
            }
            return .{ .span = sp, .kind = .{ .keyword = try self.aa.dupe(u8, tok[1..]) } };
        }
        if (looksLikeNumber(tok)) {
            const is_float = std.mem.findAny(u8, tok, ".eE") != null;
            if (is_float) {
                const fv = std.fmt.parseFloat(f64, tok) catch {
                    self.diag.set(sp, "invalid float literal '{s}'", .{tok});
                    return error.InvalidNumber;
                };
                return .{ .span = sp, .kind = .{ .float = fv } };
            }
            const iv = std.fmt.parseInt(i64, tok, 10) catch {
                self.diag.set(sp, "invalid integer literal '{s}'", .{tok});
                return error.InvalidNumber;
            };
            return .{ .span = sp, .kind = .{ .int = iv } };
        }
        return .{ .span = sp, .kind = .{ .symbol = try self.aa.dupe(u8, tok) } };
    }
};

fn isWsChar(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn isDelim(ch: u8) bool {
    return isWsChar(ch) or ch == ',' or ch == ';' or
        ch == '(' or ch == ')' or ch == '[' or ch == ']' or
        ch == '{' or ch == '}' or ch == '"' or ch == '`' or ch == '~';
}

fn looksLikeNumber(tok: []const u8) bool {
    if (tok.len == 0) return false;
    if (tok[0] >= '0' and tok[0] <= '9') return true;
    if ((tok[0] == '-' or tok[0] == '+') and tok.len >= 2 and tok[1] >= '0' and tok[1] <= '9') return true;
    return false;
}

fn scanAnonArgs(e: Expr, max_arg: *u8) void {
    switch (e.kind) {
        .symbol => |s| {
            if (std.mem.eql(u8, s, "%")) {
                if (max_arg.* < 1) max_arg.* = 1;
            } else if (s.len == 2 and s[0] == '%' and s[1] >= '1' and s[1] <= '8') {
                const n: u8 = s[1] - '0';
                if (max_arg.* < n) max_arg.* = n;
            }
        },
        .list, .vec, .map => |xs| {
            for (xs) |child| scanAnonArgs(child, max_arg);
        },
        .nil, .bool, .int, .float, .string, .keyword => {},
    }
}

fn rewriteAnonPercent(aa: Allocator, e: Expr) Allocator.Error!Expr {
    return switch (e.kind) {
        .symbol => |s| if (std.mem.eql(u8, s, "%"))
            .{ .span = e.span, .kind = .{ .symbol = "%1" } }
        else
            e,
        .list => |xs| .{ .span = e.span, .kind = .{ .list = try rewriteAnonSlice(aa, xs) } },
        .vec => |xs| .{ .span = e.span, .kind = .{ .vec = try rewriteAnonSlice(aa, xs) } },
        .map => |xs| .{ .span = e.span, .kind = .{ .map = try rewriteAnonSlice(aa, xs) } },
        .nil, .bool, .int, .float, .string, .keyword => e,
    };
}

fn rewriteAnonSlice(aa: Allocator, xs: []const Expr) Allocator.Error![]const Expr {
    const out = try aa.alloc(Expr, xs.len);
    for (xs, 0..) |child, i| out[i] = try rewriteAnonPercent(aa, child);
    return out;
}

test "parseProgram parses EDN literals, maps, comments, quotes, and #() shorthand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: ParseDiag = .{};
    const src =
        \\; leading comment
        \\(->> [1, 2, 3] (map #(+ % 10)))
        \\{:ok true :name "tau" :neg -7 :pi 3.14 :ref 'issues}
    ;
    const forms = try parseProgram(arena.allocator(), src, &diag);
    try std.testing.expectEqual(@as(usize, 2), forms.len);
    try std.testing.expect(forms[0].kind == .list);
    try std.testing.expect(forms[1].kind == .map);
    try std.testing.expectEqual(@as(usize, 10), forms[1].kind.map.len);
}

test "parseProgram reports precise line/col diagnostics on syntax errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: ParseDiag = .{};
    try std.testing.expectError(error.UnexpectedEof, parseProgram(arena.allocator(), "\n(+ 1 2", &diag));
    try std.testing.expectEqual(@as(u32, 2), diag.line);
    try std.testing.expectEqual(@as(u32, 1), diag.col);

    try std.testing.expectError(error.OddMapEntries, parseProgram(arena.allocator(), "{:a 1 :b}", &diag));
    try std.testing.expectError(error.NestedAnonFn, parseProgram(arena.allocator(), "#(#(+ % 1))", &diag));
}
