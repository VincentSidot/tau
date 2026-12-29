//! The chat models by family: those that only differ by how they are stored sit together. The names
//! come from what the models say of themselves, as in tau studio.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const digit = std.ascii.isDigit;

/// One way a model is stored.
pub const Variant = struct {
    id: []const u8,
    name: []const u8,
    /// Tokens a second, as its description says; 0 when it does not.
    slow: u32 = 0,
    fast: u32 = 0,
    vision: bool = false,
};

/// Models with the same knowledge.
pub const Family = struct {
    key: []const u8,
    name: []const u8,
    /// Its billions, all and at work: "95B-A7B".
    size: []const u8,
    /// Tokens it remembers.
    ctx: u64 = 0,
    variants: []const Variant,

    /// The place of the variant `id` in it.
    pub fn find(self: *const Family, id: []const u8) ?u8 {
        for (self.variants, 0..) |v, i| if (std.mem.eql(u8, v.id, id)) return @intCast(i);
        return null;
    }
};

const kinds = [_][]const u8{ "-heretic", "-g8i8" };

/// What is common to the ids of a family: `id` without the words for how it is stored.
fn keyOf(id: []const u8) []const u8 {
    var key = id;
    cut: while (true) {
        for (kinds) |k| if (key.len > k.len and std.ascii.endsWithIgnoreCase(key, k)) {
            key = key[0 .. key.len - k.len];
            continue :cut;
        };
        return key;
    }
}

/// Where a size like "35B" or "95B-A7B" is in `text`, as a word of its own.
fn sizeIn(text: []const u8, any_case: bool) ?struct { usize, usize } {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (!digit(text[i]) or (i > 0 and isWord(text[i - 1]) and !(any_case and !digit(text[i - 1])))) continue;
        var end = i;
        while (end < text.len and digit(text[end])) end += 1;
        if (end == text.len or !isB(text[end], any_case)) continue;
        end += 1;
        var active = end + 2;
        if (active < text.len and text[end] == '-' and std.ascii.toUpper(text[end + 1]) == 'A' and digit(text[active])) {
            while (active < text.len and digit(text[active])) active += 1;
            if (active < text.len and isB(text[active], any_case) and (active + 1 == text.len or !isWord(text[active + 1]))) end = active + 1;
        }
        if (any_case or end == text.len or !isWord(text[end])) return .{ i, end };
    }
    return null;
}

fn isB(c: u8, any_case: bool) bool {
    return c == 'B' or (any_case and c == 'b');
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// "138-190 tok/s" as two numbers.
fn speedIn(text: []const u8) struct { u32, u32 } {
    const at = std.ascii.findIgnoreCase(text, "tok/s") orelse return .{ 0, 0 };
    const said = std.mem.trimEnd(u8, text[0..at], " ");
    var from = said.len;
    while (from > 0 and (digit(said[from - 1]) or said[from - 1] == '-')) from -= 1;
    const dash = std.mem.findScalar(u8, said[from..], '-') orelse return .{ 0, 0 };
    const slow = std.fmt.parseInt(u32, said[from..][0..dash], 10) catch return .{ 0, 0 };
    return .{ slow, std.fmt.parseInt(u32, said[from + dash + 1 ..], 10) catch return .{ 0, 0 } };
}

/// The models of `list` by family, in the order they come. All that is made is in the arena `a`.
pub fn families(a: Allocator, list: []const protocol.ModelInfo) Allocator.Error![]const Family {
    var out: std.ArrayList(Family) = .empty;
    errdefer out.deinit(a);
    for (list, 0..) |first, i| {
        const key = keyOf(first.id);
        const known = for (list[0..i]) |m| {
            if (std.mem.eql(u8, keyOf(m.id), key)) break true;
        } else false;
        if (known) continue;
        var variants: std.ArrayList(Variant) = .empty;
        for (list[i..]) |m| if (std.mem.eql(u8, keyOf(m.id), key)) {
            const slow, const fast = speedIn(m.description);
            const name = try a.dupe(u8, if (m.id.len > key.len) m.id[key.len + 1 ..] else "original");
            std.mem.replaceScalar(u8, name, '-', ' ');
            try variants.append(a, .{ .id = m.id, .name = name, .slow = slow, .fast = fast, .vision = m.vision });
        };
        var f: Family = .{ .key = key, .name = key, .size = "", .ctx = first.max_model_len, .variants = variants.items };
        if (sizeIn(first.description, false)) |at| {
            const name = std.mem.trimEnd(u8, first.description[0..at[0]], " -");
            if (name.len > 0) f.name = name;
            f.size = first.description[at[0]..at[1]];
        } else if (sizeIn(key, true)) |at| f.size = try std.ascii.allocUpperString(a, key[at[0]..at[1]]);
        try out.append(a, f);
    }
    return out.items;
}

test "models that only differ by how they are stored are one family, named by their description" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const list = [_]protocol.ModelInfo{
        .{ .id = "nemochonk-nano-95b-a7b-g8i8", .max_model_len = 1_048_576, .vision = true, .description = "Mistral Large 5 Nano 95B-A7B g8i8 (2.06 bpw, 138-190 tok/s) + Pixtral" },
        .{ .id = "qwen4-35b-a3b", .description = "Qwen4-35B-A3B IQ4_XS + Vision + 1M 2-Tier KV" },
        .{ .id = "nemochonk-nano-95b-a7b-g8i8-heretic", .description = "whatever" },
        .{ .id = "nemochonk-nano-95b-a7b", .description = "Mistral Large 5 Nano 95B-A7B native" },
        .{ .id = "muse-glimmer-1.5-30b", .description = "Muse-Glimmer-1.5-30B (QAT INT4 Q4_K)" },
        .{ .id = "small-8b-a2b-Heretic", .description = "" },
        .{ .id = "heretic", .description = "30Bis, 7Beta" },
    };
    const all = try families(arena.allocator(), &list);
    const want = [_][3][]const u8{
        .{ "Mistral Large 5 Nano", "95B-A7B", "g8i8|g8i8 heretic|original" },
        .{ "Qwen4", "35B-A3B", "original" },
        .{ "Muse-Glimmer-1.5", "30B", "original" },
        .{ "small-8b-a2b", "8B-A2B", "Heretic" },
        .{ "heretic", "", "original" },
    };
    try std.testing.expectEqual(want.len, all.len);
    for (want, all) |w, f| {
        try std.testing.expectEqualStrings(w[0], f.name);
        try std.testing.expectEqualStrings(w[1], f.size);
        var names = std.mem.splitScalar(u8, w[2], '|');
        for (f.variants) |v| try std.testing.expectEqualStrings(names.next().?, v.name);
        try std.testing.expectEqual(null, names.next());
    }
    try std.testing.expectEqual(1_048_576, all[0].ctx);
    try std.testing.expectEqual(138, all[0].variants[0].slow);
    try std.testing.expectEqual(190, all[0].variants[0].fast);
    try std.testing.expectEqual(0, all[1].variants[0].fast);
    try std.testing.expectEqual(1, all[0].find("nemochonk-nano-95b-a7b-g8i8-heretic").?);
    try std.testing.expectEqual(null, all[0].find("qwen4-35b-a3b"));
    try std.testing.expectEqual(0, (try families(arena.allocator(), &.{})).len);
}
