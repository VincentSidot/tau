//! Pure-Zig linear-time Thompson NFA regular expression engine (`#21`).
//! Guaranteed `O(n * m)` worst-case matching (immune to catastrophic backtracking / ReDoS)
//! with zero heap allocations during match execution.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Maximum compiled NFA states per regex pattern.
pub const max_states: usize = 256;
/// Maximum character classes per regex pattern.
pub const max_classes: usize = 32;
/// Maximum nesting depth of parenthesized groups.
pub const max_paren_depth: usize = 16;

/// Errors returned when compiling a regular expression pattern.
pub const CompileError = error{
    InvalidPattern,
    PatternTooComplex,
};

/// A byte-offset match slice `[start..end]` inside the searched input.
pub const Match = struct {
    start: usize,
    end: usize,
};

const CharClass = struct {
    bits: [32]u8 = @splat(0),
    negated: bool = false,

    fn setByte(self: *CharClass, b: u8) void {
        self.bits[b >> 3] |= @as(u8, 1) << @as(u3, @truncate(b));
    }

    fn setRange(self: *CharClass, lo: u8, hi: u8) void {
        var c: u16 = lo;
        while (c <= hi) : (c += 1) {
            self.setByte(@intCast(c));
        }
    }

    fn matches(self: *const CharClass, b: u8, ignore_case: bool) bool {
        var hit = (self.bits[b >> 3] & (@as(u8, 1) << @as(u3, @truncate(b)))) != 0;
        if (!hit and ignore_case) {
            const alt: ?u8 = if (b >= 'a' and b <= 'z')
                b - ('a' - 'A')
            else if (b >= 'A' and b <= 'Z')
                b + ('a' - 'A')
            else
                null;
            if (alt) |ab| {
                hit = (self.bits[ab >> 3] & (@as(u8, 1) << @as(u3, @truncate(ab)))) != 0;
            }
        }
        return if (self.negated) !hit else hit;
    }
};

const Op = enum(u8) {
    literal,
    any,
    class_idx,
    digit,
    not_digit,
    word,
    not_word,
    space,
    not_space,
    anchor_start,
    anchor_end,
    split,
    accept,
};

const none_state: u16 = 0xFFFF;

const State = struct {
    op: Op = .accept,
    arg: u8 = 0,
    out1: u16 = none_state,
    out2: u16 = none_state,
};

/// Compilation options for `Regex.compileOpts` (`#64`).
pub const CompileOptions = struct {
    ignore_case: bool = false,
};

/// Compiled NFA ready for allocation-free linear-time matching.
pub const Regex = struct {
    states: [max_states]State = undefined,
    state_count: u16 = 0,
    classes: [max_classes]CharClass = undefined,
    class_count: u8 = 0,
    start_state: u16 = 0,
    ignore_case: bool = false,

    /// Compiles `pattern` into a bounded Thompson NFA (case-sensitive).
    pub fn compile(pattern: []const u8) CompileError!Regex {
        return compileOpts(pattern, .{});
    }

    /// Compiles `pattern` into a bounded Thompson NFA with options (`ignore_case` preserves `\D`/`\W`/`\S`).
    pub fn compileOpts(pattern: []const u8, opts: CompileOptions) CompileError!Regex {
        var b: Builder = .{ .src = pattern };
        b.re.ignore_case = opts.ignore_case;
        const frag = try b.parseAlt(0);
        if (b.pos != pattern.len) return error.InvalidPattern;
        const acc = try b.addState(.{ .op = .accept });
        b.patch(frag, acc);
        b.re.start_state = frag.start;
        return b.re;
    }

    /// Returns true if the entire `text` matches `self`.
    pub fn matches(self: *const Regex, text: []const u8) bool {
        if (self.matchAt(text, 0, true)) |end| {
            return end == text.len;
        }
        return false;
    }

    /// Searches for the leftmost-longest match starting at or after `from`.
    pub fn find(self: *const Regex, text: []const u8, from: usize) ?Match {
        if (from > text.len) return null;
        var pos = from;
        while (pos <= text.len) : (pos += 1) {
            if (self.matchAt(text, pos, false)) |end| {
                return .{ .start = pos, .end = end };
            }
        }
        return null;
    }

    /// Collects up to `max_matches` non-overlapping matches in `text`.
    pub fn findAll(
        self: *const Regex,
        gpa: Allocator,
        text: []const u8,
        max_matches: usize,
    ) Allocator.Error![]Match {
        var out: std.ArrayList(Match) = .empty;
        errdefer out.deinit(gpa);
        var pos: usize = 0;
        while (pos <= text.len and out.items.len < max_matches) {
            const m = self.find(text, pos) orelse break;
            try out.append(gpa, m);
            pos = if (m.end > m.start) m.end else m.end + 1;
        }
        return out.toOwnedSlice(gpa);
    }

    fn matchAt(self: *const Regex, text: []const u8, start: usize, full: bool) ?usize {
        var seen: [max_states]bool = @splat(false);
        var cur_list: [max_states]u16 = undefined;
        var cur_len: usize = 0;
        var nxt_list: [max_states]u16 = undefined;
        var nxt_len: usize = 0;

        self.addEpsilon(self.start_state, text, start, &seen, &cur_list, &cur_len);

        var best: ?usize = null;
        if (self.hasAccept(cur_list[0..cur_len])) {
            if (!full or start == text.len) best = start;
        }

        var i = start;
        while (i < text.len and cur_len > 0) : (i += 1) {
            const ch = text[i];
            @memset(seen[0..self.state_count], false);
            nxt_len = 0;
            for (cur_list[0..cur_len]) |sid| {
                const st = self.states[sid];
                if (self.byteMatches(st, ch) and st.out1 != none_state) {
                    self.addEpsilon(st.out1, text, i + 1, &seen, &nxt_list, &nxt_len);
                }
            }
            cur_len = nxt_len;
            @memcpy(cur_list[0..nxt_len], nxt_list[0..nxt_len]);
            if (self.hasAccept(cur_list[0..cur_len])) {
                if (!full or i + 1 == text.len) best = i + 1;
            }
        }
        return best;
    }

    fn hasAccept(self: *const Regex, list: []const u16) bool {
        for (list) |sid| {
            if (self.states[sid].op == .accept) return true;
        }
        return false;
    }

    fn addEpsilon(
        self: *const Regex,
        initial: u16,
        text: []const u8,
        pos: usize,
        seen: *[max_states]bool,
        list: *[max_states]u16,
        len: *usize,
    ) void {
        var stack: [max_states]u16 = undefined;
        var sp: usize = 0;
        stack[sp] = initial;
        sp += 1;
        while (sp > 0) {
            sp -= 1;
            const sid = stack[sp];
            if (sid == none_state or sid >= self.state_count or seen[sid]) continue;
            seen[sid] = true;
            const st = self.states[sid];
            switch (st.op) {
                .split => {
                    if (st.out2 != none_state and sp < max_states) {
                        stack[sp] = st.out2;
                        sp += 1;
                    }
                    if (st.out1 != none_state and sp < max_states) {
                        stack[sp] = st.out1;
                        sp += 1;
                    }
                },
                .anchor_start => {
                    if (pos == 0 and st.out1 != none_state and sp < max_states) {
                        stack[sp] = st.out1;
                        sp += 1;
                    }
                },
                .anchor_end => {
                    if (pos == text.len and st.out1 != none_state and sp < max_states) {
                        stack[sp] = st.out1;
                        sp += 1;
                    }
                },
                .literal,
                .any,
                .class_idx,
                .digit,
                .not_digit,
                .word,
                .not_word,
                .space,
                .not_space,
                .accept,
                => {
                    list[len.*] = sid;
                    len.* += 1;
                },
            }
        }
    }

    fn byteMatches(self: *const Regex, st: State, ch: u8) bool {
        return switch (st.op) {
            .literal => if (self.ignore_case)
                std.ascii.toLower(ch) == std.ascii.toLower(st.arg)
            else
                ch == st.arg,
            .any => ch != '\n',
            .class_idx => self.classes[st.arg].matches(ch, self.ignore_case),
            .digit => ch >= '0' and ch <= '9',
            .not_digit => !(ch >= '0' and ch <= '9'),
            .word => isWordByte(ch),
            .not_word => !isWordByte(ch),
            .space => isSpaceByte(ch),
            .not_space => !isSpaceByte(ch),
            .anchor_start, .anchor_end, .split, .accept => false,
        };
    }
};

fn isWordByte(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
}

fn isSpaceByte(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
}

const Frag = struct {
    start: u16,
    out_head: u16,
    out_slot: [max_states]u16 = @splat(none_state),
    out_is_two: [max_states]bool = @splat(false),
    out_count: u16 = 0,

    fn single(start: u16, sid: u16, is_two: bool) Frag {
        var f: Frag = .{ .start = start, .out_head = sid, .out_count = 1 };
        f.out_slot[0] = sid;
        f.out_is_two[0] = is_two;
        return f;
    }

    fn appendOuts(self: *Frag, other: Frag) CompileError!void {
        if (@as(usize, self.out_count) + @as(usize, other.out_count) > max_states) {
            return error.PatternTooComplex;
        }
        for (0..other.out_count) |i| {
            self.out_slot[self.out_count] = other.out_slot[i];
            self.out_is_two[self.out_count] = other.out_is_two[i];
            self.out_count += 1;
        }
    }
};

const Builder = struct {
    src: []const u8,
    pos: usize = 0,
    re: Regex = .{},

    fn addState(self: *Builder, st: State) CompileError!u16 {
        if (self.re.state_count >= max_states) return error.PatternTooComplex;
        const idx = self.re.state_count;
        self.re.states[idx] = st;
        self.re.state_count += 1;
        return idx;
    }

    fn addClass(self: *Builder, cls: CharClass) CompileError!u8 {
        if (self.re.class_count >= max_classes) return error.PatternTooComplex;
        const idx = self.re.class_count;
        self.re.classes[idx] = cls;
        self.re.class_count += 1;
        return idx;
    }

    fn patch(self: *Builder, frag: Frag, target: u16) void {
        for (0..frag.out_count) |i| {
            const sid = frag.out_slot[i];
            if (frag.out_is_two[i]) {
                self.re.states[sid].out2 = target;
            } else {
                self.re.states[sid].out1 = target;
            }
        }
    }

    fn emptyFrag(self: *Builder) CompileError!Frag {
        const s = try self.addState(.{ .op = .split });
        return Frag.single(s, s, false);
    }

    fn parseAlt(self: *Builder, depth: usize) CompileError!Frag {
        if (depth > max_paren_depth) return error.PatternTooComplex;
        var left = try self.parseConcat(depth);
        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            const right = try self.parseConcat(depth);
            const sp = try self.addState(.{ .op = .split, .out1 = left.start, .out2 = right.start });
            var combined = left;
            combined.start = sp;
            try combined.appendOuts(right);
            left = combined;
        }
        return left;
    }

    fn parseConcat(self: *Builder, depth: usize) CompileError!Frag {
        var acc: ?Frag = null;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == '|' or ch == ')') break;
            const piece = try self.parseQuant(depth);
            if (acc) |prev| {
                self.patch(prev, piece.start);
                var next = piece;
                next.start = prev.start;
                acc = next;
            } else {
                acc = piece;
            }
        }
        return acc orelse try self.emptyFrag();
    }

    fn parseQuant(self: *Builder, depth: usize) CompileError!Frag {
        var atom = try self.parseAtom(depth);
        while (self.pos < self.src.len) {
            const q = self.src[self.pos];
            if (q == '*') {
                self.pos += 1;
                const sp = try self.addState(.{ .op = .split, .out1 = atom.start });
                self.patch(atom, sp);
                atom = Frag.single(sp, sp, true);
            } else if (q == '+') {
                self.pos += 1;
                const sp = try self.addState(.{ .op = .split, .out1 = atom.start });
                self.patch(atom, sp);
                atom = Frag.single(atom.start, sp, true);
            } else if (q == '?') {
                self.pos += 1;
                const sp = try self.addState(.{ .op = .split, .out1 = atom.start });
                var combined = atom;
                combined.start = sp;
                try combined.appendOuts(Frag.single(sp, sp, true));
                atom = combined;
            } else {
                break;
            }
        }
        return atom;
    }

    fn parseAtom(self: *Builder, depth: usize) CompileError!Frag {
        if (self.pos >= self.src.len) return error.InvalidPattern;
        const ch = self.src[self.pos];
        switch (ch) {
            '(' => {
                self.pos += 1;
                // Support non-capturing `(?:...)` cleanly.
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '?' and self.src[self.pos + 1] == ':') {
                    self.pos += 2;
                }
                const inner = try self.parseAlt(depth + 1);
                if (self.pos >= self.src.len or self.src[self.pos] != ')') return error.InvalidPattern;
                self.pos += 1;
                return inner;
            },
            '[' => return try self.parseClass(),
            '.' => {
                self.pos += 1;
                const s = try self.addState(.{ .op = .any });
                return Frag.single(s, s, false);
            },
            '^' => {
                self.pos += 1;
                const s = try self.addState(.{ .op = .anchor_start });
                return Frag.single(s, s, false);
            },
            '$' => {
                self.pos += 1;
                const s = try self.addState(.{ .op = .anchor_end });
                return Frag.single(s, s, false);
            },
            '\\' => {
                self.pos += 1;
                if (self.pos >= self.src.len) return error.InvalidPattern;
                const esc = self.src[self.pos];
                self.pos += 1;
                const st: State = switch (esc) {
                    'd' => .{ .op = .digit },
                    'D' => .{ .op = .not_digit },
                    'w' => .{ .op = .word },
                    'W' => .{ .op = .not_word },
                    's' => .{ .op = .space },
                    'S' => .{ .op = .not_space },
                    'n' => .{ .op = .literal, .arg = '\n' },
                    't' => .{ .op = .literal, .arg = '\t' },
                    'r' => .{ .op = .literal, .arg = '\r' },
                    else => .{ .op = .literal, .arg = esc },
                };
                const s = try self.addState(st);
                return Frag.single(s, s, false);
            },
            '*', '+', '?', ')' => return error.InvalidPattern,
            else => {
                self.pos += 1;
                const s = try self.addState(.{ .op = .literal, .arg = ch });
                return Frag.single(s, s, false);
            },
        }
    }

    fn parseClass(self: *Builder) CompileError!Frag {
        self.pos += 1; // consume '['
        var cls: CharClass = .{};
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            cls.negated = true;
            self.pos += 1;
        }
        var first = true;
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == ']' and !first) {
                self.pos += 1;
                const cid = try self.addClass(cls);
                const s = try self.addState(.{ .op = .class_idx, .arg = cid });
                return Frag.single(s, s, false);
            }
            first = false;
            const lo = try self.readClassAtom(&cls) orelse continue;
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                self.pos += 1;
                const hi = try self.readClassChar();
                if (hi < lo) return error.InvalidPattern;
                cls.setRange(lo, hi);
            } else {
                cls.setByte(lo);
            }
        }
        return error.InvalidPattern;
    }

    fn readClassAtom(self: *Builder, cls: *CharClass) CompileError!?u8 {
        if (self.src[self.pos] == '\\') {
            self.pos += 1;
            if (self.pos >= self.src.len) return error.InvalidPattern;
            const esc = self.src[self.pos];
            self.pos += 1;
            switch (esc) {
                'd' => {
                    cls.setRange('0', '9');
                    return null;
                },
                'w' => {
                    cls.setRange('a', 'z');
                    cls.setRange('A', 'Z');
                    cls.setRange('0', '9');
                    cls.setByte('_');
                    return null;
                },
                's' => {
                    cls.setByte(' ');
                    cls.setByte('\t');
                    cls.setByte('\n');
                    cls.setByte('\r');
                    return null;
                },
                'n' => return '\n',
                't' => return '\t',
                'r' => return '\r',
                else => return esc,
            }
        }
        const ch = self.src[self.pos];
        self.pos += 1;
        return ch;
    }

    fn readClassChar(self: *Builder) CompileError!u8 {
        if (self.pos >= self.src.len) return error.InvalidPattern;
        if (self.src[self.pos] == '\\') {
            self.pos += 1;
            if (self.pos >= self.src.len) return error.InvalidPattern;
            const esc = self.src[self.pos];
            self.pos += 1;
            return switch (esc) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => esc,
            };
        }
        const ch = self.src[self.pos];
        self.pos += 1;
        return ch;
    }
};

test "Regex matches literals, classes, anchors, alternation, and escapes" {
    const r1 = try Regex.compile("^[a-z]+-[0-9]+$");
    try std.testing.expect(r1.matches("kv-42"));
    try std.testing.expect(!r1.matches("KV-42"));
    try std.testing.expect(!r1.matches("kv-42x"));

    const r2 = try Regex.compile("(foo|bar)_\\d+");
    const m = r2.find("xx bar_123 yy", 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bar_123", "xx bar_123 yy"[m.start..m.end]);

    const r3 = try Regex.compile("[^,]+");
    const all = try r3.findAll(std.testing.allocator, "a,bb,ccc", 16);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("bb", "a,bb,ccc"[all[1].start..all[1].end]);
}

test "Regex resists catastrophic backtracking (ReDoS)" {
    const evil = try Regex.compile("(a+)+b");
    const input: [64]u8 = @splat('a');
    try std.testing.expect(evil.find(&input, 0) == null);
    try std.testing.expect(!evil.matches(&input));
}

test "Regex rejects malformed patterns cleanly" {
    try std.testing.expectError(error.InvalidPattern, Regex.compile("(abc"));
    try std.testing.expectError(error.InvalidPattern, Regex.compile("[a-z"));
    try std.testing.expectError(error.InvalidPattern, Regex.compile("*abc"));
    try std.testing.expectError(error.InvalidPattern, Regex.compile("[z-a]"));
}
