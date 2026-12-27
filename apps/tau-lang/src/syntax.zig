//! Syntax highlighter (rainbow parens, matching-bracket glow, raw strings,
//! JSON literals, `$blob` sigils, macros) and Tab autocompleter for the
//! standalone `tau-lang` REPL (reuses `lisp.builtins.allNames()` directly).

const std = @import("std");
const lisp = @import("lisp");

const Allocator = std.mem.Allocator;

/// Special forms recognized by `src/lisp/eval.zig` & `src/lisp/macro.zig`.
pub const special_forms = [_][]const u8{
    "and",
    "blob",
    "catch",
    "cond",
    "def",
    "defmacro",
    "defmacro!",
    "defn",
    "defn!",
    "do",
    "fn",
    "if",
    "let",
    "load",
    "macroexpand",
    "macroexpand-1",
    "or",
    "quasiquote",
    "quote",
    "try",
    "undef",
    "unquote",
    "unquote-splicing",
    "when",
    "->",
    "->>",
};

/// Standalone `VoidFS` / runtime host functions available in `tau-lang`.
pub const host_forms = [_][]const u8{
    "env",
    "fresh?",
    "help",
    "meta",
    "void/append",
    "void/grep",
    "void/ls",
    "void/patch",
    "void/read",
    "void/rm",
    "void/tree",
    "void/write",
};

/// REPL meta-commands recognized when typed at the start of an empty prompt.
pub const repl_commands = [_][]const u8{
    ":clear",
    ":env",
    ":expand",
    ":help",
    ":json",
    ":quit",
    ":shape",
    ":stats",
};

const sgr_reset = "\x1b[0m";
const sgr_comment = "\x1b[2;37m";
const sgr_string = "\x1b[38;5;114m";
const sgr_escape = "\x1b[1;38;5;81m";
const sgr_raw_delim = "\x1b[1;38;5;78m";
const sgr_number = "\x1b[38;5;117m";
const sgr_literal = "\x1b[1;38;5;210m";
const sgr_keyword = "\x1b[38;5;221m";
const sgr_blob = "\x1b[1;38;5;214m";
const sgr_special = "\x1b[1;38;5;177m";
const sgr_builtin = "\x1b[38;5;81m";
const sgr_macro_sigil = "\x1b[1;38;5;213m";
const sgr_repl_cmd = "\x1b[1;38;5;51m";
const sgr_match_paren = "\x1b[1;30;48;5;81m";
const sgr_bad_paren = "\x1b[1;97;48;5;196m";

const rainbow_parens = [_][]const u8{
    "\x1b[38;5;81m", // cyan
    "\x1b[38;5;183m", // lavender
    "\x1b[38;5;222m", // gold
    "\x1b[38;5;114m", // mint
    "\x1b[38;5;216m", // peach
};

/// Pair of matching delimiter byte offsets for cursor-aware bracket highlight.
pub const MatchPair = struct {
    open: usize,
    close: usize,
};

/// Highlights `src` with ANSI SGR sequences into `out`.
/// When `cursor` is non-null, highlights matching delimiter pair at `cursor` (or `cursor - 1`).
pub fn highlight(aa: Allocator, src: []const u8, cursor: ?usize, out: *std.ArrayList(u8)) Allocator.Error!void {
    const trimmed = std.mem.trimStart(u8, src, " \t");
    if (trimmed.len > 0 and trimmed[0] == ':' and isReplCommandLine(trimmed)) {
        const lead_len = src.len - trimmed.len;
        try out.appendSlice(aa, src[0..lead_len]);
        const sp = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        try out.appendSlice(aa, sgr_repl_cmd);
        try out.appendSlice(aa, trimmed[0..sp]);
        try out.appendSlice(aa, sgr_reset);
        if (sp < trimmed.len) {
            const sub_cursor: ?usize = if (cursor) |c| (if (c >= lead_len + sp) c - (lead_len + sp) else null) else null;
            try highlightCode(aa, trimmed[sp..], sub_cursor, out);
        }
        return;
    }
    try highlightCode(aa, src, cursor, out);
}

fn highlightCode(aa: Allocator, src: []const u8, cursor: ?usize, out: *std.ArrayList(u8)) Allocator.Error!void {
    const match_pair = if (cursor) |c| findMatchingPair(src, c) else null;

    var depth: i32 = 0;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        // Line comment `; ...`
        if (ch == ';') {
            const start = i;
            while (i < src.len and src[i] != '\n') i += 1;
            try out.appendSlice(aa, sgr_comment);
            try out.appendSlice(aa, src[start..i]);
            try out.appendSlice(aa, sgr_reset);
            continue;
        }
        // Standard string `"..."` with escape highlighting
        if (ch == '"') {
            try out.appendSlice(aa, sgr_string);
            try out.append(aa, '"');
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    const esc_end = if (src[i + 1] == 'u' and i + 6 <= src.len) i + 6 else i + 2;
                    try out.appendSlice(aa, sgr_escape);
                    try out.appendSlice(aa, src[i..esc_end]);
                    try out.appendSlice(aa, sgr_string);
                    i = esc_end;
                    continue;
                }
                const c = src[i];
                try out.append(aa, c);
                i += 1;
                if (c == '"') break;
            }
            try out.appendSlice(aa, sgr_reset);
            continue;
        }
        // Reader dispatch: raw string `#[...]#`, `#=[...]=#`, `#(`, `#_`
        if (ch == '#' and i + 1 < src.len) {
            if (src[i + 1] == '[' or src[i + 1] == '=') {
                if (try highlightRawString(aa, src, &i, out)) continue;
            }
            if (src[i + 1] == '_' or src[i + 1] == '(') {
                try out.appendSlice(aa, sgr_macro_sigil);
                try out.append(aa, '#');
                if (src[i + 1] == '_') {
                    try out.append(aa, '_');
                    i += 2;
                } else {
                    i += 1;
                }
                try out.appendSlice(aa, sgr_reset);
                continue;
            }
        }
        // Quasiquote / quote / unquote / splice sigils
        if (ch == '`' or ch == '\'' or ch == '~') {
            try out.appendSlice(aa, sgr_macro_sigil);
            try out.append(aa, ch);
            i += 1;
            if (ch == '~' and i < src.len and src[i] == '@') {
                try out.append(aa, '@');
                i += 1;
            }
            try out.appendSlice(aa, sgr_reset);
            continue;
        }
        // Delimiters with rainbow depth & cursor-match highlight
        if (ch == '(' or ch == '[' or ch == '{') {
            const is_match = if (match_pair) |mp| (i == mp.open or i == mp.close) else false;
            const col = if (is_match) sgr_match_paren else rainbow_parens[@intCast(@mod(@max(depth, 0), @as(i32, @intCast(rainbow_parens.len))))];
            try out.appendSlice(aa, col);
            try out.append(aa, ch);
            try out.appendSlice(aa, sgr_reset);
            depth += 1;
            i += 1;
            continue;
        }
        if (ch == ')' or ch == ']' or ch == '}') {
            depth -= 1;
            const is_match = if (match_pair) |mp| (i == mp.open or i == mp.close) else false;
            const col = if (depth < 0)
                sgr_bad_paren
            else if (is_match)
                sgr_match_paren
            else
                rainbow_parens[@intCast(@mod(depth, @as(i32, @intCast(rainbow_parens.len))))];
            try out.appendSlice(aa, col);
            try out.append(aa, ch);
            try out.appendSlice(aa, sgr_reset);
            i += 1;
            continue;
        }
        // Whitespace / comma
        if (isTokenBreak(ch)) {
            try out.append(aa, ch);
            i += 1;
            continue;
        }
        // Atom / symbol / keyword / blob / number
        const start = i;
        while (i < src.len and !isTokenBreak(src[i])) i += 1;
        const tok = src[start..i];
        const color = classifyToken(tok);
        if (color) |c| {
            try out.appendSlice(aa, c);
            try out.appendSlice(aa, tok);
            try out.appendSlice(aa, sgr_reset);
        } else {
            try out.appendSlice(aa, tok);
        }
    }
}

fn highlightRawString(aa: Allocator, src: []const u8, idx: *usize, out: *std.ArrayList(u8)) Allocator.Error!bool {
    var j = idx.* + 1;
    var eqs: usize = 0;
    while (j < src.len and src[j] == '=') {
        eqs += 1;
        j += 1;
    }
    if (j >= src.len or src[j] != '[') return false;
    const open_end = j + 1;
    try out.appendSlice(aa, sgr_raw_delim);
    try out.appendSlice(aa, src[idx.*..open_end]);
    try out.appendSlice(aa, sgr_string);
    var k = open_end;
    while (k < src.len) : (k += 1) {
        if (src[k] == ']' and k + 1 + eqs + 1 <= src.len and src[k + 1 + eqs] == '#') {
            var ok = true;
            for (0..eqs) |m| {
                if (src[k + 1 + m] != '=') {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                try out.appendSlice(aa, src[open_end..k]);
                try out.appendSlice(aa, sgr_raw_delim);
                try out.appendSlice(aa, src[k .. k + 1 + eqs + 1]);
                try out.appendSlice(aa, sgr_reset);
                idx.* = k + 1 + eqs + 1;
                return true;
            }
        }
    }
    try out.appendSlice(aa, src[open_end..]);
    try out.appendSlice(aa, sgr_reset);
    idx.* = src.len;
    return true;
}

fn classifyToken(tok: []const u8) ?[]const u8 {
    if (tok.len == 0) return null;
    if (tok[0] == '$' and tok.len >= 2) return sgr_blob;
    if (tok[0] == ':') return if (tok.len >= 2) sgr_keyword else null;
    if (std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "false") or
        std.mem.eql(u8, tok, "nil") or std.mem.eql(u8, tok, "null")) return sgr_literal;
    if (looksLikeNumber(tok)) return sgr_number;
    for (special_forms) |sf| if (std.mem.eql(u8, tok, sf)) return sgr_special;
    if (lisp.builtins.resolve(tok) != null) return sgr_builtin;
    for (host_forms) |hf| if (std.mem.eql(u8, tok, hf)) return sgr_builtin;
    return null;
}

fn looksLikeNumber(tok: []const u8) bool {
    if (tok.len == 0) return false;
    const start: usize = if ((tok[0] == '-' or tok[0] == '+') and tok.len >= 2) 1 else 0;
    if (tok[start] < '0' or tok[start] > '9') return false;
    for (tok[start..]) |c| {
        if ((c >= '0' and c <= '9') or c == '.' or c == 'e' or c == 'E' or c == '-' or c == '+') continue;
        return false;
    }
    return true;
}

fn isReplCommandLine(trimmed: []const u8) bool {
    const sp = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const head = trimmed[0..sp];
    for (repl_commands) |cmd| if (std.mem.eql(u8, head, cmd)) return true;
    return std.mem.eql(u8, head, ":q") or std.mem.eql(u8, head, ":exit");
}

/// Finds the matching delimiter pair (`()`/`[]`/`{}`) at `cursor` or `cursor - 1`.
pub fn findMatchingPair(src: []const u8, cursor: usize) ?MatchPair {
    const probe: usize = blk: {
        if (cursor < src.len and isBracket(src[cursor])) break :blk cursor;
        if (cursor > 0 and cursor <= src.len and isBracket(src[cursor - 1])) break :blk cursor - 1;
        return null;
    };
    const ch = src[probe];
    if (ch == '(' or ch == '[' or ch == '{') {
        const want: u8 = matchingClose(ch);
        var depth: i32 = 0;
        var i = probe;
        while (i < src.len) : (i += 1) {
            if (src[i] == '"') {
                i = skipStringForward(src, i);
                if (i >= src.len) return null;
                continue;
            }
            if (src[i] == ch) depth += 1 else if (src[i] == want) {
                depth -= 1;
                if (depth == 0) return .{ .open = probe, .close = i };
            }
        }
        return null;
    }
    const want: u8 = matchingOpen(ch);
    var depth: i32 = 0;
    var i: isize = @intCast(probe);
    while (i >= 0) : (i -= 1) {
        const u: usize = @intCast(i);
        if (src[u] == ch) depth += 1 else if (src[u] == want) {
            depth -= 1;
            if (depth == 0) return .{ .open = u, .close = probe };
        }
    }
    return null;
}

fn skipStringForward(src: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < src.len) : (i += 1) {
        if (src[i] == '\\') {
            i += 1;
            continue;
        }
        if (src[i] == '"') return i;
    }
    return src.len;
}

fn isBracket(ch: u8) bool {
    return ch == '(' or ch == ')' or ch == '[' or ch == ']' or ch == '{' or ch == '}';
}

fn matchingClose(ch: u8) u8 {
    return switch (ch) {
        '(' => ')',
        '[' => ']',
        else => '}',
    };
}

fn matchingOpen(ch: u8) u8 {
    return switch (ch) {
        ')' => '(',
        ']' => '[',
        else => '{',
    };
}

/// Token slice extracted immediately before `cursor` for Tab autocompletion.
pub const TokenSlice = struct {
    start: usize,
    end: usize,
    prefix: []const u8,
};

/// Result of computing completions for the token at `cursor`.
pub const CompletionResult = struct {
    token: TokenSlice,
    candidates: [][]const u8,
    common_prefix: []const u8,
};

/// Extracts the active identifier / `$blob` / `:cmd` prefix ending at `cursor`.
pub fn tokenAtCursor(buf: []const u8, cursor: usize) TokenSlice {
    const end = @min(cursor, buf.len);
    var start = end;
    while (start > 0 and !isTokenBreak(buf[start - 1])) start -= 1;
    return .{ .start = start, .end = end, .prefix = buf[start..end] };
}

/// Collects sorted, deduplicated completion candidates in `aa` from all `tau-lang`
/// special forms, `lisp.builtins.allNames()`, `VoidFS` host forms, user bindings, and blobs.
pub fn complete(
    aa: Allocator,
    buf: []const u8,
    cursor: usize,
    user_bindings: []const []const u8,
    blobs: []const lisp.BlobEntry,
) Allocator.Error!CompletionResult {
    const tok = tokenAtCursor(buf, cursor);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(aa);

    if (tok.prefix.len == 0) {
        return .{ .token = tok, .candidates = &.{}, .common_prefix = "" };
    }

    if (tok.prefix[0] == '$') {
        const sub = tok.prefix[1..];
        for (blobs) |b| {
            if (std.mem.startsWith(u8, b.name, sub)) {
                try appendUnique(aa, &list, try aa.print("${s}", .{b.name}));
            }
        }
    } else if (tok.prefix[0] == ':' and std.mem.trimStart(u8, buf[0..tok.start], " \t").len == 0) {
        for (repl_commands) |cmd| {
            if (std.mem.startsWith(u8, cmd, tok.prefix)) try appendUnique(aa, &list, cmd);
        }
    } else {
        for (special_forms) |sf| {
            if (std.mem.startsWith(u8, sf, tok.prefix)) try appendUnique(aa, &list, sf);
        }
        for (lisp.builtins.allNames()) |bn| {
            if (std.mem.startsWith(u8, bn, tok.prefix)) try appendUnique(aa, &list, bn);
        }
        for (host_forms) |hf| {
            if (std.mem.startsWith(u8, hf, tok.prefix)) try appendUnique(aa, &list, hf);
        }
        for (user_bindings) |ub| {
            if (std.mem.startsWith(u8, ub, tok.prefix)) try appendUnique(aa, &list, ub);
        }
    }

    std.mem.sort([]const u8, list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    const common = longestCommonPrefix(list.items);
    return .{
        .token = tok,
        .candidates = try list.toOwnedSlice(aa),
        .common_prefix = common,
    };
}

fn appendUnique(aa: Allocator, list: *std.ArrayList([]const u8), item: []const u8) Allocator.Error!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    try list.append(aa, item);
}

fn longestCommonPrefix(items: []const []const u8) []const u8 {
    if (items.len == 0) return "";
    var lcp = items[0];
    for (items[1..]) |it| {
        var n: usize = 0;
        const lim = @min(lcp.len, it.len);
        while (n < lim and lcp[n] == it[n]) n += 1;
        lcp = lcp[0..n];
        if (lcp.len == 0) break;
    }
    return lcp;
}

fn isTokenBreak(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == ',' or
        ch == ';' or ch == '(' or ch == ')' or ch == '[' or ch == ']' or
        ch == '{' or ch == '}' or ch == '"' or ch == '\'' or ch == '`' or ch == '~';
}

test "syntax highlighter colors special forms, raw strings, blobs, keywords, and matching parens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const code = "(defmacro! m [x] `{\"k\": #[raw]# \"b\": $old})";
    var out: std.ArrayList(u8) = .empty;
    try highlight(aa, code, code.len, &out);
    try std.testing.expect(std.mem.find(u8, out.items, sgr_special) != null);
    try std.testing.expect(std.mem.find(u8, out.items, sgr_raw_delim) != null);
    try std.testing.expect(std.mem.find(u8, out.items, sgr_blob) != null);
    try std.testing.expect(std.mem.find(u8, out.items, sgr_match_paren) != null);

    const mp = findMatchingPair("(a [b c])", 8) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), mp.open);
    try std.testing.expectEqual(@as(usize, 8), mp.close);
}

test "completer finds builtins, special forms, user bindings, blobs, and REPL commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const user = [_][]const u8{"my-macro"};
    const blobs = [_]lisp.BlobEntry{
        .{ .name = "old_src", .content = "a" },
        .{ .name = "other", .content = "b" },
    };

    const r1 = try complete(aa, "(defm", 5, &user, &blobs);
    try std.testing.expectEqual(@as(usize, 2), r1.candidates.len);
    try std.testing.expectEqualStrings("defmacro", r1.common_prefix);

    const r2 = try complete(aa, "(my-", 4, &user, &blobs);
    try std.testing.expectEqual(@as(usize, 1), r2.candidates.len);
    try std.testing.expectEqualStrings("my-macro", r2.candidates[0]);

    const r3 = try complete(aa, "(str $o", 7, &user, &blobs);
    try std.testing.expectEqual(@as(usize, 2), r3.candidates.len);
    try std.testing.expectEqualStrings("$o", r3.common_prefix);

    const r4 = try complete(aa, ":ex", 3, &user, &blobs);
    try std.testing.expectEqual(@as(usize, 1), r4.candidates.len);
    try std.testing.expectEqualStrings(":expand", r4.candidates[0]);

    const r5 = try complete(aa, "(macroex", 8, &user, &blobs);
    try std.testing.expectEqual(@as(usize, 2), r5.candidates.len);
}
