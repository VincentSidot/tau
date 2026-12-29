//! An entry of the knowledge base as one Markdown file: its head between two `---`, then its text.
//! The same few forms as kerr writes and reads (`kerr-core/src/frontmatter.rs`): `key: value`,
//! `key: >` with indented lines, and `key:` with `- item` lines.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// The head of an entry, as kerr takes it.
pub const Head = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    category: []const u8 = "",
    description: []const u8 = "",
    aliases: []const []const u8 = &.{},
    essential: bool = false,
    verified_at: ?[]const u8 = null,
    related: []const []const u8 = &.{},
    depends_on: []const []const u8 = &.{},
    supersedes: []const []const u8 = &.{},
};

/// A file that was read. Its texts are in the arena it was read with.
pub const Sheet = struct { head: Head, body: []const u8 };

/// What a file says, or why it cannot be read, in a sentence.
pub const Read = union(enum) { sheet: Sheet, why: []const u8 };

const Key = std.meta.FieldEnum(Head);
const all_keys = "id, title, category, description, aliases, essential, verified_at, related, depends_on, supersedes";
const wrap_at = 76;

/// Writes an entry (caller frees).
pub fn write(gpa: Allocator, head: *const Head, body: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "---\nid: {s}\n", .{head.id});
    try scalar(&out, gpa, "title", head.title);
    try out.print(gpa, "category: {s}\n", .{head.category});
    const said = head.description;
    if (said.len > 72 or std.mem.findAny(u8, said, "\n:") != null) {
        try out.appendSlice(gpa, "description: >");
        var row: usize = wrap_at;
        var it = std.mem.tokenizeAny(u8, said, " \t\r\n");
        while (it.next()) |word| {
            if (row + 1 + word.len > wrap_at) {
                try out.appendSlice(gpa, "\n  ");
                row = word.len;
            } else {
                try out.append(gpa, ' ');
                row += 1 + word.len;
            }
            try out.appendSlice(gpa, word);
        }
        try out.append(gpa, '\n');
    } else try scalar(&out, gpa, "description", said);
    try list(&out, gpa, "aliases", head.aliases);
    try out.print(gpa, "essential: {}\n", .{head.essential});
    if (head.verified_at) |d| try out.print(gpa, "verified_at: {s}\n", .{d});
    try list(&out, gpa, "related", head.related);
    try list(&out, gpa, "depends_on", head.depends_on);
    try list(&out, gpa, "supersedes", head.supersedes);
    try out.appendSlice(gpa, "---\n");
    const text = std.mem.trimStart(u8, body, "\n");
    if (text.len > 0) {
        try out.print(gpa, "\n{s}", .{text});
        if (text[text.len - 1] != '\n') try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn scalar(out: *std.ArrayList(u8), gpa: Allocator, key: []const u8, value: []const u8) Allocator.Error!void {
    const t = std.mem.trim(u8, value, " \t\r\n");
    // Read without quotes, it would be something else.
    const bare = t.len == 0 or (std.mem.findScalar(u8, "[>#", t[0]) == null and unquoted(t).len == t.len);
    if (bare) try out.print(gpa, "{s}: {s}\n", .{ key, t }) else try out.print(gpa, "{s}: \"{s}\"\n", .{ key, t });
}

fn list(out: *std.ArrayList(u8), gpa: Allocator, key: []const u8, items: []const []const u8) Allocator.Error!void {
    if (items.len == 0) return;
    try out.print(gpa, "{s}:\n", .{key});
    for (items) |it| try out.print(gpa, "  - {s}\n", .{std.mem.trim(u8, it, " \t\r\n")});
}

const Value = union(enum) { one: []const u8, many: []const []const u8 };

/// Reads a file. Its texts, and the reason if there is one, are made in `a`, an arena.
pub fn read(a: Allocator, raw: []const u8) Allocator.Error!Read {
    if (!std.unicode.utf8ValidateSlice(raw)) return .{ .why = "The file is not UTF-8 text" };
    const text = try std.mem.replaceOwned(u8, a, raw, "\r\n", "\n");
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    const all = lines.items;
    if (!std.mem.eql(u8, trimmed(all[0]), "---")) return .{ .why = "Line 1 must be ---, the start of the head" };
    const end = for (all[1..], 1..) |l, i| {
        if (std.mem.eql(u8, trimmed(l), "---")) break i;
    } else return .{ .why = "The head has no end: a second --- is missing" };

    var head: Head = .{};
    var seen: std.EnumSet(Key) = .empty;
    var i: usize = 1;
    while (i < end) {
        const line = all[i];
        const n = i + 1;
        if (trimmed(line).len == 0 or trimmed(line)[0] == '#') {
            i += 1;
            continue;
        }
        if (isInside(line)) return bad(a, n, "is indented under nothing", .{});
        const colon = std.mem.findScalar(u8, line, ':') orelse return bad(a, n, "should be \"key: value\"", .{});
        const name = trimmed(line[0..colon]);
        const key = std.meta.stringToEnum(Key, name) orelse return bad(a, n, "has a key kerr does not know, \"{s}\". It knows {s}", .{ name, all_keys });
        if (seen.contains(key)) return bad(a, n, "says \"{s}\" a second time", .{name});
        seen.insert(key);
        const rest = trimmed(line[colon + 1 ..]);
        i += 1;
        const value: Value = if (std.mem.eql(u8, rest, ">")) .{ .one = try folded(a, all, &i, end) } else if (rest.len == 0) blk: {
            var items: std.ArrayList([]const u8) = .empty;
            while (i < end) : (i += 1) {
                const t = trimmed(all[i]);
                if (t.len == 0 or t[0] == '#') continue;
                if (std.mem.startsWith(u8, t, "- ")) try items.append(a, unquoted(trimmed(t[2..]))) else if (t.len == 1 and t[0] == '-')
                    return bad(a, i + 1, "is an empty item under \"{s}\"", .{name})
                else if (isInside(all[i])) return bad(a, i + 1, "should be \"- item\" under \"{s}\"", .{name}) else break;
            }
            break :blk .{ .many = items.items };
        } else if (rest[0] == '[' and rest[rest.len - 1] == ']' and rest.len > 1) blk: {
            var items: std.ArrayList([]const u8) = .empty;
            var parts = std.mem.splitScalar(u8, rest[1 .. rest.len - 1], ',');
            while (parts.next()) |x| {
                const one = unquoted(trimmed(x));
                if (one.len > 0) try items.append(a, one);
            }
            break :blk .{ .many = items.items };
        } else .{ .one = unquoted(rest) };

        switch (key) {
            inline .id, .title, .category, .description, .verified_at => |k| {
                const one = oneOf(value) orelse return bad(a, n, "wants words after \"{s}\", not a list", .{name});
                if (k != .verified_at) @field(head, @tagName(k)) = one else if (one.len > 0) head.verified_at = one;
            },
            .essential => {
                const one = oneOf(value) orelse "";
                const on = std.mem.eql(u8, one, "true");
                if (!on and !std.mem.eql(u8, one, "false")) return bad(a, n, "wants true or false after \"essential\"", .{});
                head.essential = on;
            },
            inline .aliases, .related, .depends_on, .supersedes => |k| switch (value) {
                .many => |items| @field(head, @tagName(k)) = items,
                .one => return bad(a, n, "wants a list under \"{s}\"", .{name}),
            },
        }
    }
    inline for (.{ Key.id, Key.title, Key.category, Key.description }) |k| {
        if (!seen.contains(k)) return .{ .why = "The head has no \"" ++ @tagName(k) ++ "\"" };
    }
    const body = try std.mem.join(a, "\n", all[end + 1 ..]);
    return .{ .sheet = .{ .head = head, .body = std.mem.trimStart(u8, body, "\n") } };
}

fn bad(a: Allocator, line: usize, comptime fmt: []const u8, args: anytype) Allocator.Error!Read {
    return .{ .why = try a.print("Line {d} " ++ fmt, .{line} ++ args) };
}

/// The words of indented lines from `i` on; an empty one between two of them starts a new line.
fn folded(a: Allocator, all: []const []const u8, i: *usize, end: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (i.* < end) : (i.* += 1) {
        const t = trimmed(all[i.*]);
        const open = out.items.len > 0 and out.items[out.items.len - 1] != '\n';
        if (t.len == 0) {
            if (i.* + 1 >= end or !isInside(all[i.* + 1])) break;
            if (open) try out.append(a, '\n');
            continue;
        }
        if (!isInside(all[i.*])) break;
        if (open) try out.append(a, ' ');
        try out.appendSlice(a, t);
    }
    return std.mem.trim(u8, out.items, " \t\n");
}

fn oneOf(v: Value) ?[]const u8 {
    return switch (v) {
        .one => |s| s,
        .many => |items| if (items.len == 0) "" else null,
    };
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn isInside(line: []const u8) bool {
    return line.len > 0 and (line[0] == ' ' or line[0] == '\t');
}

fn unquoted(s: []const u8) []const u8 {
    const whole = s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0];
    return if (whole) s[1 .. s.len - 1] else s;
}

test "an entry goes to a file and comes back the same" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "Water that freezes splits it: empty the barrel before the first cold night, and leave the tap open until spring.";
    const head: Head = .{ .id = "rain", .title = "\"Rain\" and \"frost\"", .category = "garden", .description = long, .aliases = &.{ "barrel", "tonneau d'eau" }, .essential = true, .verified_at = "2026-01-02", .related = &.{"tap"} };
    const file = try write(a, &head, "Empty it.\n\n---\n\n- the tap\n");
    try std.testing.expect(std.mem.startsWith(u8, file, "---\nid: rain\ntitle: \"\"Rain\" and \"frost\"\"\ncategory: garden\ndescription: >\n  Water"));
    const back = (try read(a, file)).sheet;
    try std.testing.expectEqualDeep(head, back.head);
    try std.testing.expectEqualStrings("Empty it.\n\n---\n\n- the tap\n", back.body);
    // As an editor on Windows writes it, with the short form of a list and a note.
    const other = (try read(a, "---\r\nid: x\r\n# mine\r\ntitle: 'T'\r\ncategory: c\r\ndescription:\r\naliases: [a, \"b\"]\r\n---\r\nHi\r\n")).sheet;
    try std.testing.expectEqualStrings("T", other.head.title);
    try std.testing.expectEqualStrings("b", other.head.aliases[1]);
    try std.testing.expectEqualStrings("Hi\n", other.body);
}

test "what cannot be read is said with its line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "hello", "Line 1 must be" },
        .{ "---\nid: x\n", "has no end" },
        .{ "---\nid: x\ntitel: y\n---\n", "Line 3 has a key kerr does not know, \"titel\"" },
        .{ "---\nid: x\nid: y\n---\n", "Line 3 says \"id\" a second time" },
        .{ "---\nid: x\ntitle: y\n---\n", "no \"category\"" },
        .{ "---\naliases: one\n---\n", "Line 2 wants a list" },
        .{ "---\naliases:\n  one\n---\n", "Line 3 should be \"- item\"" },
        .{ "---\nessential: yes\n---\n", "wants true or false" },
        .{ "---\n  id: x\n---\n", "Line 2 is indented" },
        .{ "---\nid\n---\n", "Line 2 should be" },
    }) |c| {
        const why = (try read(a, c[0])).why;
        errdefer std.debug.print("{s}\n", .{why});
        try std.testing.expect(std.mem.find(u8, why, c[1]) != null);
    }
}
