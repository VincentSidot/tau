//! Zero-dependency Agent Skills (`SKILL.md`) discovery and composition (`#33`).
//!
//! Discovers skills from:
//! 1. Global:  `<global_config_dir>/skills/<slug>/SKILL.md` (`~/.config/tau/skills/`)
//! 2. Project: `<cwd>/.tau/skills/<slug>/SKILL.md` (overrides global on matching `name`)
//!
//! Supports zero-KV-invalidation composition at session creation (`composeSystemWithSkills`)
//! and append-only mid-session activation (`POST /sessions/:id/skills`).

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.skills);

/// Maximum size of a single `SKILL.md` file (256 KiB).
pub const max_skill_bytes: usize = 256 * 1024;

/// Parsed Agent Skill entry (arena-owned).
pub const SkillEntry = struct {
    name: []const u8,
    description: []const u8,
    scope: []const u8,
    path: []const u8,
    body: []const u8,
    bytes: usize,
};

/// Arena-owned list of discovered skills sorted by `name`.
pub const OwnedSkillList = struct {
    arena: std.heap.ArenaAllocator,
    items: []SkillEntry,

    /// Releases all arena memory.
    pub fn deinit(self: *OwnedSkillList) void {
        self.arena.deinit();
    }
};

/// Arena-owned single skill lookup result.
pub const OwnedSkillDetail = struct {
    arena: std.heap.ArenaAllocator,
    skill: SkillEntry,

    /// Releases all arena memory.
    pub fn deinit(self: *OwnedSkillDetail) void {
        self.arena.deinit();
    }
};

/// Discovers global + project skills, resolving project overrides by `name`.
pub fn discoverSkills(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    cwd: ?[]const u8,
) Allocator.Error!OwnedSkillList {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var by_name = std.StringHashMap(SkillEntry).init(a);
    errdefer by_name.deinit();
    if (global_config_dir) |gdir| {
        if (gdir.len > 0) {
            const sdir = try a.print("{s}/skills", .{gdir});
            try scanSkillsDir(a, io, sdir, "global", &by_name);
        }
    }
    if (cwd) |cdir| {
        if (cdir.len > 0) {
            const sdir = try a.print("{s}/.tau/skills", .{cdir});
            try scanSkillsDir(a, io, sdir, "project", &by_name);
        }
    }

    var list: std.ArrayList(SkillEntry) = .empty;
    errdefer list.deinit(a);
    var it = by_name.valueIterator();
    while (it.next()) |val| {
        try list.append(a, val.*);
    }
    std.mem.sort(SkillEntry, list.items, {}, struct {
        fn lessThan(_: void, lhs: SkillEntry, rhs: SkillEntry) bool {
            return std.mem.order(u8, lhs.name, rhs.name) == .lt;
        }
    }.lessThan);

    const items = try list.toOwnedSlice(a);
    return .{ .arena = arena, .items = items };
}

/// Finds a single skill by `name` (case-sensitive match), or returns `null`.
pub fn findSkill(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    cwd: ?[]const u8,
    name: []const u8,
) Allocator.Error!?OwnedSkillDetail {
    var listed = try discoverSkills(gpa, io, global_config_dir, cwd);
    defer listed.deinit();

    for (listed.items) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const dup: SkillEntry = .{
                .name = try a.dupe(u8, entry.name),
                .description = try a.dupe(u8, entry.description),
                .scope = try a.dupe(u8, entry.scope),
                .path = try a.dupe(u8, entry.path),
                .body = try a.dupe(u8, entry.body),
                .bytes = entry.bytes,
            };
            return .{ .arena = arena, .skill = dup };
        }
    }
    return null;
}

/// Builds a position-0 system prompt combining `base_system` with the requested `selected_names`.
/// Returns `null` when `selected_names` is empty or matches no installed skill.
pub fn composeSystemWithSkills(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    cwd: ?[]const u8,
    base_system: []const u8,
    selected_names: []const []const u8,
) Allocator.Error!?[]u8 {
    if (selected_names.len == 0) return null;
    var listed = try discoverSkills(gpa, io, global_config_dir, cwd);
    defer listed.deinit();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, base_system);

    var attached: usize = 0;
    for (selected_names) |want| {
        const clean = std.mem.trim(u8, want, " \t\r\n");
        if (clean.len == 0) continue;
        for (listed.items) |entry| {
            if (std.mem.eql(u8, entry.name, clean)) {
                try out.print(gpa, "\n\n---\n\n# Active Skill: {s}\n\n{s}", .{ entry.name, entry.body });
                attached += 1;
                break;
            }
        }
    }
    if (attached == 0) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

/// Converts discovered `SkillEntry` items into wire `protocol.SkillSummary` structs.
pub fn toSummaries(a: Allocator, entries: []const SkillEntry) Allocator.Error![]protocol.SkillSummary {
    const out = try a.alloc(protocol.SkillSummary, entries.len);
    for (entries, 0..) |e, i| {
        out[i] = .{
            .name = e.name,
            .description = e.description,
            .scope = e.scope,
            .bytes = e.bytes,
            .path = e.path,
        };
    }
    return out;
}

fn scanSkillsDir(
    a: Allocator,
    io: std.Io,
    dir_path: []const u8,
    scope: []const u8,
    out_map: *std.StringHashMap(SkillEntry),
) Allocator.Error!void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| {
        log.debug("skills dir '{s}' skipped: {t}", .{ dir_path, err });
        return;
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.name.len == 0 or ent.name[0] == '.') continue;
        if (ent.kind != .directory and ent.kind != .sym_link) continue;
        const skill_path = try a.print("{s}/{s}/SKILL.md", .{ dir_path, ent.name });
        const raw = std.Io.Dir.cwd().readFileAlloc(io, skill_path, a, .limited(max_skill_bytes)) catch |err| {
            log.debug("skill file '{s}' skipped: {t}", .{ skill_path, err });
            continue;
        };
        const parsed = parseSkillMarkdown(raw, ent.name);
        const name_copy = try a.dupe(u8, parsed.name);
        try out_map.put(name_copy, .{
            .name = name_copy,
            .description = try a.dupe(u8, parsed.description),
            .scope = scope,
            .path = skill_path,
            .body = try a.dupe(u8, parsed.body),
            .bytes = raw.len,
        });
    }
}

const ParsedSkill = struct {
    name: []const u8,
    description: []const u8,
    body: []const u8,
};

/// Parses optional YAML frontmatter (`---` ... `---`) from a `SKILL.md` file.
pub fn parseSkillMarkdown(raw: []const u8, fallback_name: []const u8) ParsedSkill {
    var name: []const u8 = fallback_name;
    var description: []const u8 = "";
    var body: []const u8 = std.mem.trim(u8, raw, " \t\r\n");

    const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "---")) {
        const after_open = trimmed[3..];
        const nl_idx = std.mem.findScalar(u8, after_open, '\n') orelse return .{
            .name = name,
            .description = description,
            .body = body,
        };
        const fm_start = after_open[nl_idx + 1 ..];
        var lines = std.mem.splitScalar(u8, fm_start, '\n');
        var offset: usize = 0;
        var found_end = false;
        while (lines.next()) |line| {
            const line_trim = std.mem.trim(u8, line, " \t\r");
            offset += line.len + 1;
            if (std.mem.eql(u8, line_trim, "---")) {
                found_end = true;
                break;
            }
            if (std.mem.startsWith(u8, line_trim, "name:")) {
                const v = stripQuotes(std.mem.trim(u8, line_trim["name:".len..], " \t\r"));
                if (v.len > 0) name = v;
            } else if (std.mem.startsWith(u8, line_trim, "description:")) {
                const v = stripQuotes(std.mem.trim(u8, line_trim["description:".len..], " \t\r"));
                if (v.len > 0) description = v;
            }
        }
        if (found_end and offset <= fm_start.len) {
            body = std.mem.trim(u8, fm_start[offset..], " \t\r\n");
        }
    }
    return .{ .name = name, .description = description, .body = body };
}

fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

// ---- Unit tests ------------------------------------------------------------

test "discoverSkills loads global + project SKILL.md with project override and composes prompt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(base);

    const g_review = try gpa.print("{s}/cfg/skills/code-review", .{base});
    defer gpa.free(g_review);
    const g_verify = try gpa.print("{s}/cfg/skills/verify", .{base});
    defer gpa.free(g_verify);
    const p_review = try gpa.print("{s}/proj/.tau/skills/code-review", .{base});
    defer gpa.free(p_review);

    try std.Io.Dir.cwd().createDirPath(io, g_review);
    try std.Io.Dir.cwd().createDirPath(io, g_verify);
    try std.Io.Dir.cwd().createDirPath(io, p_review);

    const f1 = try gpa.print("{s}/SKILL.md", .{g_review});
    defer gpa.free(f1);
    const f2 = try gpa.print("{s}/SKILL.md", .{g_verify});
    defer gpa.free(f2);
    const f3 = try gpa.print("{s}/SKILL.md", .{p_review});
    defer gpa.free(f3);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = f1,
        .data = "---\nname: code-review\ndescription: Global review\n---\n\nGlobal body",
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = f2,
        .data = "---\nname: verification-before-completion\ndescription: \"Iron law\"\n---\n\nVerify everything.",
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = f3,
        .data = "---\nname: code-review\ndescription: Project review override\n---\n\nProject override body",
    });

    const cfg_dir = try gpa.print("{s}/cfg", .{base});
    defer gpa.free(cfg_dir);
    const proj_dir = try gpa.print("{s}/proj", .{base});
    defer gpa.free(proj_dir);

    var listed = try discoverSkills(gpa, io, cfg_dir, proj_dir);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    try std.testing.expectEqualStrings("code-review", listed.items[0].name);
    try std.testing.expectEqualStrings("project", listed.items[0].scope);
    try std.testing.expectEqualStrings("Project review override", listed.items[0].description);
    try std.testing.expectEqualStrings("verification-before-completion", listed.items[1].name);
    try std.testing.expectEqualStrings("Iron law", listed.items[1].description);

    const sel = [_][]const u8{ "code-review", "verification-before-completion" };
    const composed = (try composeSystemWithSkills(gpa, io, cfg_dir, proj_dir, "Base system.", &sel)).?;
    defer gpa.free(composed);
    try std.testing.expect(std.mem.find(u8, composed, "Base system.") != null);
    try std.testing.expect(std.mem.find(u8, composed, "Project override body") != null);
    try std.testing.expect(std.mem.find(u8, composed, "Verify everything.") != null);
}
