//! `comptime`-verified LaTeX symbol, script, math-font, and combining-accent
//! lookup tables shared by inline and 2D display math renderers (`math.zig`).

const std = @import("std");

/// One LaTeX command -> Unicode glyph mapping.
pub const SymEntry = struct {
    name: []const u8,
    glyph: []const u8,
};

/// Alphabetically sorted LaTeX command table verified at `comptime`.
const latex_symbols = validateSortedSymbols(&.{
    .{ .name = "Delta", .glyph = "Δ" },
    .{ .name = "Gamma", .glyph = "Γ" },
    .{ .name = "Im", .glyph = "ℑ" },
    .{ .name = "Lambda", .glyph = "Λ" },
    .{ .name = "Leftarrow", .glyph = "⇐" },
    .{ .name = "Leftrightarrow", .glyph = "⇔" },
    .{ .name = "Longleftarrow", .glyph = "⟸" },
    .{ .name = "Longleftrightarrow", .glyph = "⟺" },
    .{ .name = "Longrightarrow", .glyph = "⟹" },
    .{ .name = "Omega", .glyph = "Ω" },
    .{ .name = "Phi", .glyph = "Φ" },
    .{ .name = "Pi", .glyph = "Π" },
    .{ .name = "Psi", .glyph = "Ψ" },
    .{ .name = "Re", .glyph = "ℜ" },
    .{ .name = "Rightarrow", .glyph = "⇒" },
    .{ .name = "Sigma", .glyph = "Σ" },
    .{ .name = "Theta", .glyph = "Θ" },
    .{ .name = "Upsilon", .glyph = "Υ" },
    .{ .name = "Xi", .glyph = "Ξ" },
    .{ .name = "aleph", .glyph = "ℵ" },
    .{ .name = "alpha", .glyph = "α" },
    .{ .name = "angle", .glyph = "∠" },
    .{ .name = "approx", .glyph = "≈" },
    .{ .name = "ast", .glyph = "∗" },
    .{ .name = "because", .glyph = "∵" },
    .{ .name = "beta", .glyph = "β" },
    .{ .name = "bot", .glyph = "⊥" },
    .{ .name = "bullet", .glyph = "•" },
    .{ .name = "cap", .glyph = "∩" },
    .{ .name = "cdot", .glyph = "·" },
    .{ .name = "cdots", .glyph = "⋯" },
    .{ .name = "chi", .glyph = "χ" },
    .{ .name = "circ", .glyph = "∘" },
    .{ .name = "cong", .glyph = "≅" },
    .{ .name = "coprod", .glyph = "∐" },
    .{ .name = "cup", .glyph = "∪" },
    .{ .name = "dagger", .glyph = "†" },
    .{ .name = "delta", .glyph = "δ" },
    .{ .name = "div", .glyph = "÷" },
    .{ .name = "dots", .glyph = "…" },
    .{ .name = "downarrow", .glyph = "↓" },
    .{ .name = "ell", .glyph = "ℓ" },
    .{ .name = "emptyset", .glyph = "∅" },
    .{ .name = "epsilon", .glyph = "ϵ" },
    .{ .name = "equiv", .glyph = "≡" },
    .{ .name = "eta", .glyph = "η" },
    .{ .name = "exists", .glyph = "∃" },
    .{ .name = "forall", .glyph = "∀" },
    .{ .name = "gamma", .glyph = "γ" },
    .{ .name = "ge", .glyph = "≥" },
    .{ .name = "geq", .glyph = "≥" },
    .{ .name = "gg", .glyph = "≫" },
    .{ .name = "hbar", .glyph = "ℏ" },
    .{ .name = "iff", .glyph = "⟺" },
    .{ .name = "iiint", .glyph = "∭" },
    .{ .name = "iint", .glyph = "∬" },
    .{ .name = "impliedby", .glyph = "⟸" },
    .{ .name = "implies", .glyph = "⟹" },
    .{ .name = "in", .glyph = "∈" },
    .{ .name = "infty", .glyph = "∞" },
    .{ .name = "int", .glyph = "∫" },
    .{ .name = "iota", .glyph = "ι" },
    .{ .name = "kappa", .glyph = "κ" },
    .{ .name = "lambda", .glyph = "λ" },
    .{ .name = "land", .glyph = "∧" },
    .{ .name = "langle", .glyph = "⟨" },
    .{ .name = "lceil", .glyph = "⌈" },
    .{ .name = "ldots", .glyph = "…" },
    .{ .name = "le", .glyph = "≤" },
    .{ .name = "leftarrow", .glyph = "←" },
    .{ .name = "leftrightarrow", .glyph = "↔" },
    .{ .name = "leq", .glyph = "≤" },
    .{ .name = "lfloor", .glyph = "⌊" },
    .{ .name = "ll", .glyph = "≪" },
    .{ .name = "lnot", .glyph = "¬" },
    .{ .name = "longleftarrow", .glyph = "⟵" },
    .{ .name = "longleftrightarrow", .glyph = "⟷" },
    .{ .name = "longmapsto", .glyph = "⟼" },
    .{ .name = "longrightarrow", .glyph = "⟶" },
    .{ .name = "lor", .glyph = "∨" },
    .{ .name = "mapsto", .glyph = "↦" },
    .{ .name = "mid", .glyph = "∣" },
    .{ .name = "models", .glyph = "⊨" },
    .{ .name = "mp", .glyph = "∓" },
    .{ .name = "mu", .glyph = "μ" },
    .{ .name = "nabla", .glyph = "∇" },
    .{ .name = "ne", .glyph = "≠" },
    .{ .name = "neg", .glyph = "¬" },
    .{ .name = "neq", .glyph = "≠" },
    .{ .name = "nexists", .glyph = "∄" },
    .{ .name = "ni", .glyph = "∋" },
    .{ .name = "notin", .glyph = "∉" },
    .{ .name = "nu", .glyph = "ν" },
    .{ .name = "odot", .glyph = "⊙" },
    .{ .name = "oint", .glyph = "∮" },
    .{ .name = "omega", .glyph = "ω" },
    .{ .name = "oplus", .glyph = "⊕" },
    .{ .name = "otimes", .glyph = "⊗" },
    .{ .name = "parallel", .glyph = "∥" },
    .{ .name = "partial", .glyph = "∂" },
    .{ .name = "perp", .glyph = "⊥" },
    .{ .name = "phi", .glyph = "ϕ" },
    .{ .name = "pi", .glyph = "π" },
    .{ .name = "pm", .glyph = "±" },
    .{ .name = "prime", .glyph = "′" },
    .{ .name = "prod", .glyph = "∏" },
    .{ .name = "propto", .glyph = "∝" },
    .{ .name = "psi", .glyph = "ψ" },
    .{ .name = "qquad", .glyph = "    " },
    .{ .name = "quad", .glyph = "  " },
    .{ .name = "rangle", .glyph = "⟩" },
    .{ .name = "rceil", .glyph = "⌉" },
    .{ .name = "rfloor", .glyph = "⌋" },
    .{ .name = "rho", .glyph = "ρ" },
    .{ .name = "rightarrow", .glyph = "→" },
    .{ .name = "setminus", .glyph = "∖" },
    .{ .name = "sigma", .glyph = "σ" },
    .{ .name = "sim", .glyph = "∼" },
    .{ .name = "simeq", .glyph = "≃" },
    .{ .name = "star", .glyph = "⋆" },
    .{ .name = "subset", .glyph = "⊂" },
    .{ .name = "subseteq", .glyph = "⊆" },
    .{ .name = "sum", .glyph = "∑" },
    .{ .name = "supset", .glyph = "⊃" },
    .{ .name = "supseteq", .glyph = "⊇" },
    .{ .name = "tau", .glyph = "τ" },
    .{ .name = "therefore", .glyph = "∴" },
    .{ .name = "theta", .glyph = "θ" },
    .{ .name = "times", .glyph = "×" },
    .{ .name = "to", .glyph = "→" },
    .{ .name = "top", .glyph = "⊤" },
    .{ .name = "triangle", .glyph = "△" },
    .{ .name = "uparrow", .glyph = "↑" },
    .{ .name = "upsilon", .glyph = "υ" },
    .{ .name = "varepsilon", .glyph = "ε" },
    .{ .name = "varnothing", .glyph = "∅" },
    .{ .name = "varphi", .glyph = "φ" },
    .{ .name = "varrho", .glyph = "ϱ" },
    .{ .name = "varsigma", .glyph = "ς" },
    .{ .name = "vartheta", .glyph = "ϑ" },
    .{ .name = "vdash", .glyph = "⊢" },
    .{ .name = "vee", .glyph = "∨" },
    .{ .name = "wedge", .glyph = "∧" },
    .{ .name = "xi", .glyph = "ξ" },
    .{ .name = "zeta", .glyph = "ζ" },
});

fn validateSortedSymbols(comptime tbl: []const SymEntry) []const SymEntry {
    @setEvalBranchQuota(50_000);
    for (tbl, 0..) |e, i| {
        if (i > 0 and std.mem.order(u8, tbl[i - 1].name, e.name) != .lt) {
            @compileError("tui.widgets.math_symbols: unsorted symbol table around '" ++ e.name ++ "'");
        }
    }
    return tbl;
}

/// Binary-searches the `comptime`-sorted LaTeX symbol table.
pub fn lookupSymbol(name: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = latex_symbols.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, name, latex_symbols[mid].name)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return latex_symbols[mid].glyph,
        }
    }
    return null;
}

/// Maps a codepoint to its native Unicode superscript counterpart if one exists.
pub fn superscriptChar(cp: u21) ?u21 {
    return switch (cp) {
        '0' => 0x2070,
        '1' => 0x00B9,
        '2' => 0x00B2,
        '3' => 0x00B3,
        '4' => 0x2074,
        '5' => 0x2075,
        '6' => 0x2076,
        '7' => 0x2077,
        '8' => 0x2078,
        '9' => 0x2079,
        '+' => 0x207A,
        '-' => 0x207B,
        '=' => 0x207C,
        '(' => 0x207D,
        ')' => 0x207E,
        'n' => 0x207F,
        'i' => 0x2071,
        'a' => 0x1D43,
        'b' => 0x1D47,
        'c' => 0x1D9C,
        'd' => 0x1D48,
        'e' => 0x1D49,
        'f' => 0x1DA0,
        'g' => 0x1D4D,
        'h' => 0x02B0,
        'j' => 0x02B2,
        'k' => 0x1D4F,
        'l' => 0x02E1,
        'm' => 0x1D50,
        'o' => 0x1D52,
        'p' => 0x1D56,
        'r' => 0x02B3,
        's' => 0x02E2,
        't' => 0x1D57,
        'u' => 0x1D58,
        'v' => 0x1D5B,
        'w' => 0x02B7,
        'x' => 0x02E3,
        'y' => 0x02B8,
        'z' => 0x1DBB,
        else => null,
    };
}

/// Maps a codepoint to its native Unicode subscript counterpart if one exists.
pub fn subscriptChar(cp: u21) ?u21 {
    return switch (cp) {
        '0' => 0x2080,
        '1' => 0x2081,
        '2' => 0x2082,
        '3' => 0x2083,
        '4' => 0x2084,
        '5' => 0x2085,
        '6' => 0x2086,
        '7' => 0x2087,
        '8' => 0x2088,
        '9' => 0x2089,
        '+' => 0x208A,
        '-' => 0x208B,
        '=' => 0x208C,
        '(' => 0x208D,
        ')' => 0x208E,
        'a' => 0x2090,
        'e' => 0x2091,
        'h' => 0x2095,
        'i' => 0x1D62,
        'j' => 0x2C7C,
        'k' => 0x2096,
        'l' => 0x2097,
        'm' => 0x2098,
        'n' => 0x2099,
        'o' => 0x2092,
        'p' => 0x209A,
        'r' => 0x1D63,
        's' => 0x209B,
        't' => 0x209C,
        'u' => 0x1D64,
        'v' => 0x1D65,
        'x' => 0x2093,
        else => null,
    };
}

/// Maps ASCII uppercase letters to Unicode Blackboard Bold (`ℝ`, `ℕ`, `ℤ`, `ℂ`, `𝔼`, …).
pub fn blackboardBold(ch: u8) ?u21 {
    return switch (ch) {
        'C' => 0x2102,
        'H' => 0x210D,
        'N' => 0x2115,
        'P' => 0x2119,
        'Q' => 0x211A,
        'R' => 0x211D,
        'Z' => 0x2124,
        'A'...'B', 'D'...'G', 'I'...'M', 'O', 'S'...'Y' => 0x1D538 + @as(u21, ch - 'A'),
        else => null,
    };
}

/// Maps ASCII uppercase letters to Unicode Mathematical Script / Calligraphic (`ℒ`, `ℱ`, `𝒪`, …).
pub fn calligraphic(ch: u8) ?u21 {
    return switch (ch) {
        'B' => 0x212C,
        'E' => 0x2130,
        'F' => 0x2131,
        'H' => 0x210B,
        'I' => 0x2110,
        'L' => 0x2112,
        'M' => 0x2133,
        'R' => 0x211B,
        'A', 'C'...'D', 'G', 'J'...'K', 'N'...'Q', 'S'...'Z' => 0x1D49C + @as(u21, ch - 'A'),
        else => null,
    };
}

/// Maps LaTeX accent commands (`\hat`, `\bar`, `\tilde`, `\vec`, `\dot`, …) to combining marks.
pub fn combiningAccent(cmd: []const u8) ?u21 {
    if (std.mem.eql(u8, cmd, "hat") or std.mem.eql(u8, cmd, "widehat")) return 0x0302;
    if (std.mem.eql(u8, cmd, "bar") or std.mem.eql(u8, cmd, "overline")) return 0x0304;
    if (std.mem.eql(u8, cmd, "tilde") or std.mem.eql(u8, cmd, "widetilde")) return 0x0303;
    if (std.mem.eql(u8, cmd, "vec")) return 0x20D7;
    if (std.mem.eql(u8, cmd, "dot")) return 0x0307;
    if (std.mem.eql(u8, cmd, "ddot")) return 0x0308;
    if (std.mem.eql(u8, cmd, "check")) return 0x030C;
    return null;
}

/// Returns compact Unicode fraction glyphs for common numeric fractions (`½`, `⅓`, `¼`, `¾`).
pub fn commonUnicodeFraction(num: []const u8, den: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, num, "1") and std.mem.eql(u8, den, "2")) return "½";
    if (std.mem.eql(u8, num, "1") and std.mem.eql(u8, den, "3")) return "⅓";
    if (std.mem.eql(u8, num, "2") and std.mem.eql(u8, den, "3")) return "⅔";
    if (std.mem.eql(u8, num, "1") and std.mem.eql(u8, den, "4")) return "¼";
    if (std.mem.eql(u8, num, "3") and std.mem.eql(u8, den, "4")) return "¾";
    return null;
}

/// Returns `true` for standard named math functions rendered upright.
pub fn isNamedFunction(cmd: []const u8) bool {
    const fns = [_][]const u8{
        "sin", "cos", "tan", "exp", "log", "ln", "softmax", "arg", "max", "min", "lim", "det", "tr", "diag",
    };
    for (fns) |f| {
        if (std.mem.eql(u8, cmd, f)) return true;
    }
    return false;
}

/// Returns `true` for binary relations/arrows that receive surrounding spaces in 2D display math.
pub fn isSpacedRelation(cmd: []const u8) bool {
    const rels = [_][]const u8{
        "approx",         "neq",                "ne",             "le",                 "leq",
        "ge",             "geq",                "equiv",          "in",                 "notin",
        "subset",         "subseteq",           "supset",         "supseteq",           "to",
        "rightarrow",     "leftarrow",          "leftrightarrow", "Rightarrow",         "Leftarrow",
        "Leftrightarrow", "longrightarrow",     "longleftarrow",  "longleftrightarrow", "Longrightarrow",
        "Longleftarrow",  "Longleftrightarrow", "mapsto",         "longmapsto",         "implies",
        "impliedby",      "iff",                "pm",             "mp",                 "times",
        "div",
    };
    for (rels) |r| {
        if (std.mem.eql(u8, cmd, r)) return true;
    }
    return false;
}
