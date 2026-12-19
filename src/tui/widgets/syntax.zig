//! Zero-allocation streaming syntax highlighter for `ScrollView` (`src/tui/`).
//! Supports rich Clojure-EDN / `tau` Lisp highlighting (rainbow parens, special forms,
//! `:keywords`, host namespaces `tool/*`/`mcp/*`/`void/*`/`agent/*`/`img/*`/`history/*`,
//! pure builtins, literals, comments) alongside Zig, Python, Rust, JS/TS, JSON, Shell,
//! Diff, and C-like languages.

const std = @import("std");
const style = @import("../style.zig");
const scroll_view = @import("scroll_view.zig");

const Allocator = std.mem.Allocator;

/// Supported syntax highlighting languages.
pub const Lang = enum {
    plain,
    diff,
    lisp,
    zig,
    python,
    rust,
    js,
    json,
    sh,
    c_like,
};

/// Resolves a Markdown fence tag (e.g. `clojure`, `edn`, `lisp`, `zig`, `py`, `json`, `sh`) to a `Lang`.
pub fn detectLang(raw_tag: []const u8) Lang {
    const tag = std.mem.trim(u8, raw_tag, " \t\r");
    if (tag.len == 0) return .plain;
    if (eqlIgnoreCase(tag, "diff") or eqlIgnoreCase(tag, "patch")) return .diff;
    if (eqlIgnoreCase(tag, "lisp") or eqlIgnoreCase(tag, "clojure") or eqlIgnoreCase(tag, "clj") or
        eqlIgnoreCase(tag, "edn") or eqlIgnoreCase(tag, "scheme") or eqlIgnoreCase(tag, "tau-lisp")) return .lisp;
    if (eqlIgnoreCase(tag, "zig") or eqlIgnoreCase(tag, "zon")) return .zig;
    if (eqlIgnoreCase(tag, "py") or eqlIgnoreCase(tag, "python")) return .python;
    if (eqlIgnoreCase(tag, "rs") or eqlIgnoreCase(tag, "rust")) return .rust;
    if (eqlIgnoreCase(tag, "js") or eqlIgnoreCase(tag, "ts") or eqlIgnoreCase(tag, "javascript") or
        eqlIgnoreCase(tag, "typescript") or eqlIgnoreCase(tag, "jsx") or eqlIgnoreCase(tag, "tsx")) return .js;
    if (eqlIgnoreCase(tag, "json") or eqlIgnoreCase(tag, "jsonl")) return .json;
    if (eqlIgnoreCase(tag, "sh") or eqlIgnoreCase(tag, "bash") or eqlIgnoreCase(tag, "zsh") or
        eqlIgnoreCase(tag, "shell")) return .sh;
    if (eqlIgnoreCase(tag, "c") or eqlIgnoreCase(tag, "cpp") or eqlIgnoreCase(tag, "c++") or
        eqlIgnoreCase(tag, "go") or eqlIgnoreCase(tag, "java")) return .c_like;
    return .plain;
}

/// Emits syntax-highlighted styled runs for `line` onto the current `ScrollView` line.
/// `paren_depth` tracks cross-line rainbow parenthesis nesting for `.lisp` blocks.
pub fn emitHighlightedLine(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    line: []const u8,
    lang: Lang,
    bg: style.Color,
    theme: style.Theme,
    paren_depth: *u8,
) Allocator.Error!void {
    switch (lang) {
        .diff => try emitDiffLine(gpa, sv, line, bg, theme),
        .lisp => try emitLispLine(gpa, sv, line, bg, theme, paren_depth),
        .json => try emitJsonLine(gpa, sv, line, bg, theme),
        .plain, .zig, .python, .rust, .js, .sh, .c_like => try emitGenericCodeLine(gpa, sv, line, lang, bg, theme),
    }
}

fn emitDiffLine(gpa: Allocator, sv: *scroll_view.ScrollView, line: []const u8, bg: style.Color, theme: style.Theme) Allocator.Error!void {
    const st = if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++"))
        theme.diff_add.withBg(bg)
    else if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "---"))
        theme.diff_del.withBg(bg)
    else if (std.mem.startsWith(u8, line, "@@"))
        theme.accent_soft.withBg(bg)
    else
        theme.code_block.withBg(bg);
    try sv.pushRun(gpa, line, st);
}

fn emitLispLine(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    line: []const u8,
    bg: style.Color,
    theme: style.Theme,
    paren_depth: *u8,
) Allocator.Error!void {
    const base_st = theme.code_block.withBg(bg);
    const comment_st = theme.muted.merge(.{ .attrs = .{ .italic = true } }).withBg(bg);
    const str_st = theme.success.withBg(bg);
    const kw_st = theme.accent_soft.withBg(bg);
    const special_st = theme.accent.merge(.{ .attrs = .{ .bold = true } }).withBg(bg);
    const host_st = theme.warning.merge(.{ .attrs = .{ .bold = true } }).withBg(bg);
    const builtin_st = theme.info.withBg(bg);
    const num_st = theme.info.merge(.{ .attrs = .{ .bold = true } }).withBg(bg);
    const rainbow = [_]style.Style{
        theme.accent.withBg(bg),
        theme.info.withBg(bg),
        theme.warning.withBg(bg),
        theme.accent_soft.withBg(bg),
    };

    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        // Semicolon line comment.
        if (ch == ';') {
            try sv.pushRun(gpa, line[i..], comment_st);
            break;
        }
        // String literal `"..."`.
        if (ch == '"') {
            const end = scanQuoted(line, i, '"');
            try sv.pushRun(gpa, line[i..end], str_st);
            i = end;
            continue;
        }
        // Reader dispatch `#(` or `#img{` or `#_`.
        if (ch == '#' and i + 1 < line.len and (line[i + 1] == '(' or line[i + 1] == '_' or std.ascii.isAlphabetic(line[i + 1]))) {
            if (line[i + 1] == '(') {
                const st = rainbow[paren_depth.* % rainbow.len];
                paren_depth.* +%= 1;
                try sv.pushRun(gpa, line[i .. i + 2], st);
                i += 2;
                continue;
            }
            const start = i;
            i += 2;
            while (i < line.len and !isLispDelim(line[i])) : (i += 1) {}
            try sv.pushRun(gpa, line[start..i], host_st);
            continue;
        }
        // Opening delimiters.
        if (ch == '(' or ch == '[' or ch == '{') {
            const st = rainbow[paren_depth.* % rainbow.len];
            paren_depth.* +%= 1;
            try sv.pushRun(gpa, line[i .. i + 1], st);
            i += 1;
            continue;
        }
        // Closing delimiters.
        if (ch == ')' or ch == ']' or ch == '}') {
            paren_depth.* -|= 1;
            const st = rainbow[paren_depth.* % rainbow.len];
            try sv.pushRun(gpa, line[i .. i + 1], st);
            i += 1;
            continue;
        }
        // Quote prefix `'sym`.
        if (ch == '\'') {
            try sv.pushRun(gpa, line[i .. i + 1], kw_st);
            i += 1;
            continue;
        }
        // Whitespace / comma.
        if (ch == ' ' or ch == '\t' or ch == ',') {
            const start = i;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == ',')) : (i += 1) {}
            try sv.pushRun(gpa, line[start..i], base_st);
            continue;
        }
        // Atom: keyword, number, special form, host call, builtin, or symbol.
        const start = i;
        while (i < line.len and !isLispDelim(line[i])) : (i += 1) {}
        const tok = line[start..i];
        const tok_st = classifyLispToken(tok, base_st, kw_st, special_st, host_st, builtin_st, num_st);
        try sv.pushRun(gpa, tok, tok_st);
    }
}

fn classifyLispToken(
    tok: []const u8,
    base_st: style.Style,
    kw_st: style.Style,
    special_st: style.Style,
    host_st: style.Style,
    builtin_st: style.Style,
    num_st: style.Style,
) style.Style {
    if (tok.len == 0) return base_st;
    if (tok[0] == ':') return kw_st;
    if (looksNumeric(tok) or std.mem.eql(u8, tok, "nil") or std.mem.eql(u8, tok, "true") or
        std.mem.eql(u8, tok, "false") or std.mem.eql(u8, tok, "*1") or
        std.mem.eql(u8, tok, "*2") or std.mem.eql(u8, tok, "*3") or tok[0] == '%')
    {
        return num_st;
    }
    if (isLispHostSym(tok)) return host_st;
    if (isLispSpecial(tok)) return special_st;
    if (isLispBuiltin(tok)) return builtin_st;
    return base_st;
}

fn emitJsonLine(gpa: Allocator, sv: *scroll_view.ScrollView, line: []const u8, bg: style.Color, theme: style.Theme) Allocator.Error!void {
    const base_st = theme.code_block.withBg(bg);
    const key_st = theme.accent_soft.withBg(bg);
    const str_st = theme.success.withBg(bg);
    const num_st = theme.info.withBg(bg);
    const punct_st = theme.border.withBg(bg);

    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (ch == '"') {
            const end = scanQuoted(line, i, '"');
            var look = end;
            while (look < line.len and (line[look] == ' ' or line[look] == '\t')) : (look += 1) {}
            const is_key = look < line.len and line[look] == ':';
            try sv.pushRun(gpa, line[i..end], if (is_key) key_st else str_st);
            i = end;
            continue;
        }
        if (ch == '{' or ch == '}' or ch == '[' or ch == ']' or ch == ':' or ch == ',') {
            try sv.pushRun(gpa, line[i .. i + 1], punct_st);
            i += 1;
            continue;
        }
        if (std.ascii.isDigit(ch) or (ch == '-' and i + 1 < line.len and std.ascii.isDigit(line[i + 1]))) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '.' or line[i] == '+' or line[i] == '-')) : (i += 1) {}
            try sv.pushRun(gpa, line[start..i], num_st);
            continue;
        }
        if (std.ascii.isAlphabetic(ch)) {
            const start = i;
            while (i < line.len and std.ascii.isAlphabetic(line[i])) : (i += 1) {}
            const w = line[start..i];
            const is_lit = std.mem.eql(u8, w, "true") or std.mem.eql(u8, w, "false") or std.mem.eql(u8, w, "null");
            try sv.pushRun(gpa, w, if (is_lit) num_st else base_st);
            continue;
        }
        const start = i;
        i += 1;
        while (i < line.len and line[i] != '"' and line[i] != '{' and line[i] != '}' and
            line[i] != '[' and line[i] != ']' and line[i] != ':' and line[i] != ',' and
            !std.ascii.isAlphanumeric(line[i]) and line[i] != '-') : (i += 1)
        {}
        try sv.pushRun(gpa, line[start..i], base_st);
    }
}

fn emitGenericCodeLine(
    gpa: Allocator,
    sv: *scroll_view.ScrollView,
    line: []const u8,
    lang: Lang,
    bg: style.Color,
    theme: style.Theme,
) Allocator.Error!void {
    const base_st = theme.code_block.withBg(bg);
    const comment_st = theme.muted.merge(.{ .attrs = .{ .italic = true } }).withBg(bg);
    const str_st = theme.success.withBg(bg);
    const kw_st = theme.accent.merge(.{ .attrs = .{ .bold = true } }).withBg(bg);
    const type_st = theme.info.withBg(bg);
    const builtin_st = theme.accent_soft.withBg(bg);
    const num_st = theme.warning.withBg(bg);
    const hash_comment = lang == .python or lang == .sh or lang == .plain;
    const slash_comment = lang != .python and lang != .sh;

    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (slash_comment and i + 1 < line.len and ch == '/' and line[i + 1] == '/') {
            try sv.pushRun(gpa, line[i..], comment_st);
            break;
        }
        if (hash_comment and ch == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t')) {
            try sv.pushRun(gpa, line[i..], comment_st);
            break;
        }
        if (ch == '"' or ch == '\'' or (lang == .js and ch == '`')) {
            const end = scanQuoted(line, i, ch);
            try sv.pushRun(gpa, line[i..end], str_st);
            i = end;
            continue;
        }
        if (lang == .sh and ch == '$' and i + 1 < line.len) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or line[i] == '{' or line[i] == '}')) : (i += 1) {}
            try sv.pushRun(gpa, line[start..i], builtin_st);
            continue;
        }
        if (std.ascii.isDigit(ch)) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or line[i] == '.')) : (i += 1) {}
            try sv.pushRun(gpa, line[start..i], num_st);
            continue;
        }
        if (std.ascii.isAlphabetic(ch) or ch == '_' or (lang == .zig and ch == '@')) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) : (i += 1) {}
            const word = line[start..i];
            const st = if (word[0] == '@')
                builtin_st
            else if (isKeywordForLang(word, lang))
                kw_st
            else if (isTypeWord(word))
                type_st
            else
                base_st;
            try sv.pushRun(gpa, word, st);
            continue;
        }
        const start = i;
        i += 1;
        while (i < line.len and line[i] != '"' and line[i] != '\'' and line[i] != '/' and
            line[i] != '#' and line[i] != '$' and line[i] != '@' and
            !std.ascii.isAlphanumeric(line[i]) and line[i] != '_') : (i += 1)
        {}
        try sv.pushRun(gpa, line[start..i], base_st);
    }
}

fn scanQuoted(line: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i + 1;
    }
    return line.len;
}

fn isLispDelim(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == ',' or ch == ';' or
        ch == '(' or ch == ')' or ch == '[' or ch == ']' or
        ch == '{' or ch == '}' or ch == '"';
}

fn looksNumeric(tok: []const u8) bool {
    if (tok.len == 0) return false;
    if (std.ascii.isDigit(tok[0])) return true;
    return (tok[0] == '-' or tok[0] == '+') and tok.len >= 2 and std.ascii.isDigit(tok[1]);
}

fn isLispHostSym(tok: []const u8) bool {
    const prefixes = [_][]const u8{ "tool/", "mcp/", "void/", "agent/", "img/", "history/", "sys/", "json/" };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, tok, p)) return true;
    }
    return std.mem.eql(u8, tok, "help") or std.mem.eql(u8, tok, "env") or
        std.mem.eql(u8, tok, "meta") or std.mem.eql(u8, tok, "fresh?");
}

fn isLispSpecial(tok: []const u8) bool {
    const forms = [_][]const u8{
        "def",   "defn", "defn!", "undef", "let", "fn",  "if",  "when",
        "cond",  "do",   "and",   "or",    "->",  "->>", "try", "catch",
        "quote", "load",
    };
    for (forms) |f| if (std.mem.eql(u8, tok, f)) return true;
    return false;
}

fn isLispBuiltin(tok: []const u8) bool {
    const bis = [_][]const u8{
        "get",        "get!",       "get-in",      "get-in!",      "assoc",      "assoc-in",
        "dissoc",     "merge",      "select-keys", "keys",         "vals",       "contains?",
        "update",     "map",        "filter",      "remove",       "reduce",     "keep",
        "mapcat",     "flatten",    "distinct",    "take",         "drop",       "first",
        "rest",       "last",       "nth",         "count",        "empty?",     "conj",
        "concat",     "sort-by",    "group-by",    "frequencies",  "partition",  "zipmap",
        "some",       "every?",     "into",        "range",        "reverse",    "vec",
        "hash-map",   "str",        "subs",        "join",         "split",      "trim",
        "lower-case", "upper-case", "includes?",   "starts-with?", "ends-with?", "replace",
        "re-find",    "re-seq",     "re-matches",  "not",          "nil?",       "some?",
        "type",       "shape",      "bytes",       "assert-shape", "=",          "not=",
    };
    for (bis) |b| if (std.mem.eql(u8, tok, b)) return true;
    return false;
}

fn isKeywordForLang(w: []const u8, lang: Lang) bool {
    const common = [_][]const u8{
        "if",     "else",   "for",       "while",    "return",   "true",   "false", "null",
        "try",    "catch",  "break",     "continue", "in",       "and",    "or",    "not",
        "const",  "let",    "var",       "fn",       "pub",      "struct", "enum",  "union",
        "switch", "defer",  "errdefer",  "orelse",   "comptime", "error",  "try",   "def",
        "class",  "import", "from",      "as",       "with",     "yield",  "None",  "True",
        "False",  "async",  "await",     "match",    "impl",     "trait",  "mut",   "function",
        "export", "type",   "interface", "then",     "fi",       "do",     "done",  "elif",
        "case",   "esac",   "local",     "export",
    };
    _ = lang;
    for (common) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

fn isTypeWord(w: []const u8) bool {
    const types = [_][]const u8{
        "u8",        "u16",    "u32", "u64",    "usize",  "i8",   "i16",       "i32",
        "i64",       "isize",  "f32", "f64",    "bool",   "void", "anyopaque", "Allocator",
        "ArrayList", "String", "Vec", "Option", "Result", "str",  "int",       "float",
    };
    for (types) |t| if (std.mem.eql(u8, w, t)) return true;
    return false;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "syntax detects Clojure/EDN/Lisp and emits distinct token styles" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Lang.lisp, detectLang("clojure"));
    try std.testing.expectEqual(Lang.lisp, detectLang("edn"));
    try std.testing.expectEqual(Lang.lisp, detectLang("lisp"));
    try std.testing.expectEqual(Lang.zig, detectLang("zig"));
    try std.testing.expectEqual(Lang.json, detectLang("json"));

    var sv: scroll_view.ScrollView = .{};
    defer sv.deinit(gpa);
    const theme = style.Theme.dark;
    var depth: u8 = 0;
    _ = try sv.beginLine(gpa, theme.code_block.bg);
    try emitHighlightedLine(
        gpa,
        &sv,
        "(->> (mcp/call \"gh\" \"list\" {:state \"open\"}) (map :id)) ; ok",
        .lisp,
        theme.code_block.bg,
        theme,
        &depth,
    );
    try std.testing.expectEqual(@as(u8, 0), depth);
    try std.testing.expect(sv.runs.items.len >= 12);
}
