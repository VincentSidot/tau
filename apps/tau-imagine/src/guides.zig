//! Per-model image prompting guides embedded in `tau-imagine`, user overrides in
//! `~/.config/tau/image-guides/`, HTTP CRUD helpers, and read-only source update
//! checker (`tau-imagine guides check`) (`#61`).

const std = @import("std");
const dc = @import("daemon_client.zig");

const Allocator = std.mem.Allocator;

/// Errors returned by guide CRUD operations.
pub const GuideError = error{
    OutOfMemory,
    InvalidId,
    NotFound,
    IoFailed,
};

/// Embedded guide entry shipped in the binary.
const BuiltinGuide = struct {
    id: []const u8,
    raw: []const u8,
};

const ideogram_schema_fragment: []const u8 = @embedFile("guides/ideogram-4.6.schema.md");

const builtin_guides = [_]BuiltinGuide{
    .{ .id = "qwen-image-2.1.draw", .raw = @embedFile("guides/qwen-image-2.1.draw.md") },
    .{ .id = "qwen-image-2.1.edit", .raw = @embedFile("guides/qwen-image-2.1.edit.md") },
    .{ .id = "ideogram-4.6.draw", .raw = @embedFile("guides/ideogram-4.6.draw.md") ++ "\n" ++ ideogram_schema_fragment },
    .{ .id = "ideogram-4.6.edit", .raw = @embedFile("guides/ideogram-4.6.edit.md") ++ "\n" ++ ideogram_schema_fragment },
    .{ .id = "generic.draw", .raw = @embedFile("guides/generic.draw.md") },
    .{ .id = "generic.edit", .raw = @embedFile("guides/generic.edit.md") },
};

/// Recorded upstream source URL and optional SHA-256 hash (`#65`).
pub const SourcePin = struct {
    url: []const u8,
    sha256: []const u8 = "",
};

/// Parsed metadata and body of one image prompting guide.
pub const GuideDoc = struct {
    id: []const u8,
    family: []const u8 = "generic",
    version: []const u8 = "1.0.0",
    sources: []const []const u8 = &.{},
    source_pins: []const SourcePin = &.{},
    checked: []const u8 = "",
    body: []const u8,
    raw: []const u8,
    builtin: bool = false,
    overridden: bool = false,
    fallback: bool = false,
};

/// Summary entry returned by `GET /image-guides`.
pub const GuideSummary = struct {
    id: []const u8,
    family: []const u8,
    version: []const u8,
    sources: []const []const u8 = &.{},
    source_pins: []const SourcePin = &.{},
    checked: []const u8 = "",
    builtin: bool = false,
    overridden: bool = false,
};

/// Arena-owned single guide.
pub const OwnedGuide = struct {
    arena: std.heap.ArenaAllocator,
    doc: GuideDoc,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedGuide) void {
        self.arena.deinit();
    }
};

/// Arena-owned list of guide summaries.
pub const OwnedGuideList = struct {
    arena: std.heap.ArenaAllocator,
    guides: []const GuideSummary,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedGuideList) void {
        self.arena.deinit();
    }
};

/// Computes the default user guide override directory (`~/.config/tau/image-guides`).
pub fn defaultGuidesDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_CONFIG_HOME")) |ch| {
        if (ch.len > 0) return gpa.print("{s}/tau/image-guides", .{ch});
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) return gpa.print("{s}/.config/tau/image-guides", .{home});
    }
    return gpa.dupe(u8, "/tmp/tau-image-guides");
}

/// Validates a guide ID (alphanumeric, `-`, `_`, `.`; rejects traversal, slashes, >64 bytes).
pub fn validateId(id: []const u8) GuideError!void {
    if (id.len == 0 or id.len > 64) return error.InvalidId;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..") or std.mem.find(u8, id, "..") != null) {
        return error.InvalidId;
    }
    for (id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return error.InvalidId;
    }
}

/// Finds an embedded built-in guide by exact ID.
pub fn findBuiltin(id: []const u8) ?[]const u8 {
    for (builtin_guides) |g| {
        if (std.ascii.eqlIgnoreCase(g.id, id)) return g.raw;
    }
    return null;
}

/// Parses optional YAML-like frontmatter (`--- ... ---`) and markdown body into `GuideDoc`.
pub fn parseGuideMarkdown(
    a: Allocator,
    id: []const u8,
    raw: []const u8,
    is_builtin: bool,
    is_overridden: bool,
) Allocator.Error!GuideDoc {
    var family: []const u8 = "generic";
    var version: []const u8 = "1.0.0";
    var checked: []const u8 = "";
    var sources: std.ArrayList([]const u8) = .empty;
    errdefer sources.deinit(a);
    var pins: std.ArrayList(SourcePin) = .empty;
    errdefer pins.deinit(a);

    var body = raw;
    if (std.mem.startsWith(u8, raw, "---\n") or std.mem.startsWith(u8, raw, "---\r\n")) {
        const after_first = if (std.mem.startsWith(u8, raw, "---\r\n")) raw[5..] else raw[4..];
        if (std.mem.find(u8, after_first, "\n---")) |end_idx| {
            const fm = after_first[0..end_idx];
            var rest = after_first[end_idx + 4 ..];
            if (std.mem.startsWith(u8, rest, "\r\n")) rest = rest[2..] else if (std.mem.startsWith(u8, rest, "\n")) rest = rest[1..];
            body = std.mem.trim(u8, rest, " \t\r\n");

            var in_sources = false;
            var in_hashes = false;
            var lines = std.mem.splitScalar(u8, fm, '\n');
            while (lines.next()) |line_raw| {
                const line = std.mem.trim(u8, line_raw, " \t\r");
                if (line.len == 0) continue;
                if (std.mem.startsWith(u8, line, "- ") and in_sources) {
                    const entry = std.mem.trim(u8, line[2..], " \t\"'");
                    if (entry.len > 0) {
                        if (std.mem.find(u8, entry, " sha256:")) |hi| {
                            const u = std.mem.trim(u8, entry[0..hi], " \t");
                            const h = std.mem.trim(u8, entry[hi + " sha256:".len ..], " \t");
                            const u_dup = try a.dupe(u8, u);
                            try sources.append(a, u_dup);
                            try pins.append(a, .{ .url = u_dup, .sha256 = try a.dupe(u8, h) });
                        } else {
                            const u_dup = try a.dupe(u8, entry);
                            try sources.append(a, u_dup);
                            try pins.append(a, .{ .url = u_dup });
                        }
                    }
                    continue;
                }
                if (std.mem.startsWith(u8, line, "- ") and in_hashes) {
                    const entry = std.mem.trim(u8, line[2..], " \t\"'");
                    if (std.mem.findScalar(u8, entry, ' ')) |sp| {
                        const tok1 = std.mem.trim(u8, entry[0..sp], " \t");
                        const tok2 = std.mem.trim(u8, entry[sp + 1 ..], " \t");
                        const u_part = if (std.mem.startsWith(u8, tok1, "http")) tok1 else tok2;
                        const h_part = if (std.mem.startsWith(u8, tok1, "http")) tok2 else tok1;
                        for (pins.items) |*p| {
                            if (std.mem.eql(u8, p.url, u_part)) p.sha256 = try a.dupe(u8, h_part);
                        }
                    }
                    continue;
                }
                in_sources = false;
                in_hashes = false;
                if (std.mem.startsWith(u8, line, "family:")) {
                    family = try a.dupe(u8, std.mem.trim(u8, line["family:".len..], " \t\"'"));
                } else if (std.mem.startsWith(u8, line, "version:")) {
                    version = try a.dupe(u8, std.mem.trim(u8, line["version:".len..], " \t\"'"));
                } else if (std.mem.startsWith(u8, line, "checked:")) {
                    checked = try a.dupe(u8, std.mem.trim(u8, line["checked:".len..], " \t\"'"));
                } else if (std.mem.startsWith(u8, line, "source_sha256:")) {
                    const h = try a.dupe(u8, std.mem.trim(u8, line["source_sha256:".len..], " \t\"'"));
                    if (pins.items.len > 0 and pins.items[0].sha256.len == 0) pins.items[0].sha256 = h;
                } else if (std.mem.startsWith(u8, line, "sources:")) {
                    const rest_s = std.mem.trim(u8, line["sources:".len..], " \t");
                    if (!std.mem.eql(u8, rest_s, "[]")) in_sources = true;
                } else if (std.mem.startsWith(u8, line, "source_hashes:")) {
                    const rest_h = std.mem.trim(u8, line["source_hashes:".len..], " \t");
                    if (!std.mem.eql(u8, rest_h, "[]")) in_hashes = true;
                }
            }
        }
    }

    return .{
        .id = try a.dupe(u8, id),
        .family = family,
        .version = version,
        .sources = try sources.toOwnedSlice(a),
        .source_pins = try pins.toOwnedSlice(a),
        .checked = checked,
        .body = try a.dupe(u8, body),
        .raw = try a.dupe(u8, raw),
        .builtin = is_builtin,
        .overridden = is_overridden,
    };
}

/// Loads one guide by `id` (`guides_dir/<id>.md` wins over embedded built-in).
pub fn loadGuide(gpa: Allocator, io: std.Io, guides_dir: ?[]const u8, id: []const u8) GuideError!OwnedGuide {
    try validateId(id);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const builtin_raw = findBuiltin(id);
    if (guides_dir) |gd| {
        if (gd.len > 0) {
            const path = try a.print("{s}/{s}.md", .{ gd, id });
            if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024))) |user_raw| {
                const doc = try parseGuideMarkdown(a, id, user_raw, builtin_raw != null, true);
                return .{ .arena = arena, .doc = doc };
            } else |_| {
                // Fall back to embedded guide when user override file is absent.
            }
        }
    }

    if (builtin_raw) |br| {
        const doc = try parseGuideMarkdown(a, id, br, true, false);
        return .{ .arena = arena, .doc = doc };
    }
    return error.NotFound;
}

/// Lists all embedded guides (reflecting user overrides) plus any additional user `.md` guides.
pub fn listGuides(gpa: Allocator, io: std.Io, guides_dir: ?[]const u8) Allocator.Error!OwnedGuideList {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(GuideSummary) = .empty;
    errdefer out.deinit(a);

    for (builtin_guides) |bg| {
        var loaded = loadGuide(gpa, io, guides_dir, bg.id) catch continue;
        defer loaded.deinit();
        try out.append(a, try cloneSummary(a, loaded.doc));
    }

    if (guides_dir) |gd| {
        if (gd.len > 0) {
            if (std.Io.Dir.cwd().openDir(io, gd, .{ .iterate = true })) |dir_val| {
                var dir = dir_val;
                defer dir.close(io);
                var it = dir.iterate();
                while (it.next(io) catch null) |entry| {
                    if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
                    const id = entry.name[0 .. entry.name.len - 3];
                    if (findBuiltin(id) != null) continue;
                    var loaded = loadGuide(gpa, io, guides_dir, id) catch continue;
                    defer loaded.deinit();
                    try out.append(a, try cloneSummary(a, loaded.doc));
                }
            } else |_| {
                // Missing user overrides dir is normal.
            }
        }
    }

    return .{ .arena = arena, .guides = try out.toOwnedSlice(a) };
}

fn cloneSummary(a: Allocator, doc: GuideDoc) Allocator.Error!GuideSummary {
    const srcs = try a.alloc([]const u8, doc.sources.len);
    for (doc.sources, 0..) |s, i| srcs[i] = try a.dupe(u8, s);
    const pins = try a.alloc(SourcePin, doc.source_pins.len);
    for (doc.source_pins, 0..) |p, i| {
        pins[i] = .{ .url = try a.dupe(u8, p.url), .sha256 = try a.dupe(u8, p.sha256) };
    }
    return .{
        .id = try a.dupe(u8, doc.id),
        .family = try a.dupe(u8, doc.family),
        .version = try a.dupe(u8, doc.version),
        .sources = srcs,
        .source_pins = pins,
        .checked = try a.dupe(u8, doc.checked),
        .builtin = doc.builtin,
        .overridden = doc.overridden,
    };
}

/// Saves or updates a user override file `<guides_dir>/<id>.md` atomically.
pub fn putUserGuide(gpa: Allocator, io: std.Io, guides_dir: ?[]const u8, id: []const u8, content: []const u8) GuideError!void {
    try validateId(id);
    const gd = guides_dir orelse return error.IoFailed;
    if (gd.len == 0) return error.IoFailed;
    std.Io.Dir.cwd().createDirPath(io, gd) catch return error.IoFailed;

    const final_path = try gpa.print("{s}/{s}.md", .{ gd, id });
    defer gpa.free(final_path);
    const tmp_path = try gpa.print("{s}.tmp", .{final_path});
    defer gpa.free(tmp_path);

    {
        const f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch return error.IoFailed;
        defer f.close(io);
        f.writeStreamingAll(io, content) catch return error.IoFailed;
    }
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io) catch return error.IoFailed;
}

/// Removes a user override `<guides_dir>/<id>.md` (restoring the embedded guide when `id` is built-in).
pub fn deleteUserGuide(gpa: Allocator, io: std.Io, guides_dir: ?[]const u8, id: []const u8) GuideError!void {
    try validateId(id);
    const gd = guides_dir orelse return error.NotFound;
    const path = try gpa.print("{s}/{s}.md", .{ gd, id });
    defer gpa.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        else => return error.IoFailed,
    };
}

/// Resolves the prompting guide for the actual drawing model (`model_id`, resolving `"auto"` via `caps`).
/// Lookup order: exact `<model_id>.<op>`, `<family>.<op>`, family substring match, else `generic.<op>` (`fallback = true`).
pub fn resolveGuideForModel(
    gpa: Allocator,
    io: std.Io,
    guides_dir: ?[]const u8,
    caps: *const dc.CapabilitiesInfo,
    model_id: ?[]const u8,
    is_edit: bool,
) Allocator.Error!OwnedGuide {
    const op: []const u8 = if (is_edit) "edit" else "draw";
    const resolved_model = caps.findModel(model_id);
    const target_id: []const u8 = if (resolved_model) |m| m.id else (model_id orelse "");
    const target_family: []const u8 = if (resolved_model) |m| m.family else target_id;

    // 1. Exact model id override (e.g. `qwen-image-2.1-turbo.draw`).
    if (target_id.len > 0) {
        if (tryLoadNormalized(gpa, io, guides_dir, target_id, op)) |g| return g;
    }
    // 2. Model family guide (e.g. `Qwen-Image-2.1` -> `qwen-image-2.1.draw`, `Ideogram-4.6` -> `ideogram-4.6.draw`).
    if (target_family.len > 0) {
        if (tryLoadNormalized(gpa, io, guides_dir, target_family, op)) |g| return g;
        if (containsIgnoreCase(target_family, "qwen") or containsIgnoreCase(target_id, "qwen")) {
            if (loadGuide(gpa, io, guides_dir, if (is_edit) "qwen-image-2.1.edit" else "qwen-image-2.1.draw") catch null) |g| return g;
        }
        if (containsIgnoreCase(target_family, "ideogram") or containsIgnoreCase(target_id, "ideogram")) {
            if (loadGuide(gpa, io, guides_dir, if (is_edit) "ideogram-4.6.edit" else "ideogram-4.6.draw") catch null) |g| return g;
        }
    }

    // 3. Generic fallback (marks `fallback = true`).
    const gen_id = if (is_edit) "generic.edit" else "generic.draw";
    var gen = loadGuide(gpa, io, guides_dir, gen_id) catch blk: {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const doc = try parseGuideMarkdown(arena.allocator(), gen_id, findBuiltin(gen_id).?, true, false);
        break :blk OwnedGuide{ .arena = arena, .doc = doc };
    };
    gen.doc.fallback = true;
    return gen;
}

fn tryLoadNormalized(gpa: Allocator, io: std.Io, guides_dir: ?[]const u8, stem: []const u8, op: []const u8) ?OwnedGuide {
    var lower_buf: [64]u8 = undefined;
    if (stem.len + 1 + op.len > lower_buf.len) return null;
    for (stem, 0..) |c, i| {
        lower_buf[i] = if (c == ' ' or c == '/') '-' else std.ascii.toLower(c);
    }
    lower_buf[stem.len] = '.';
    @memcpy(lower_buf[stem.len + 1 .. stem.len + 1 + op.len], op);
    const id = lower_buf[0 .. stem.len + 1 + op.len];
    return loadGuide(gpa, io, guides_dir, id) catch null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Status of one upstream prompt-guide source check (`#65`).
pub const SourceCheckStatus = enum {
    unchanged,
    changed,
    unpinned,
    unreachable_source,
};

/// Result of checking one guide's declared upstream source URL (`tau-imagine guides check`, `#65`).
pub const SourceCheckEntry = struct {
    guide_id: []u8,
    url: []u8,
    checked_date: []u8,
    recorded_sha256: []u8,
    live_sha256: []u8,
    status: SourceCheckStatus,
    bytes: usize = 0,
    diff: []u8,

    /// Releases owned strings.
    pub fn deinit(self: *SourceCheckEntry, gpa: Allocator) void {
        gpa.free(self.guide_id);
        gpa.free(self.url);
        gpa.free(self.checked_date);
        gpa.free(self.recorded_sha256);
        gpa.free(self.live_sha256);
        gpa.free(self.diff);
    }
};

/// Injectable source fetcher for `checkGuideSources` (never writes to any guide file).
pub const SourceFetcher = struct {
    ctx: *anyopaque,
    fetchFn: *const fn (ctx: *anyopaque, gpa: Allocator, url: []const u8) ?[]u8,
};

/// Computes lowercase hex SHA-256 digest of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

/// Computes a compact line-by-line diff (`- old` / `+ new`, capped at 40 diff lines) (`#65`).
pub fn computeCompactDiff(gpa: Allocator, old_text: []const u8, new_text: []const u8) Allocator.Error![]u8 {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(gpa);
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(gpa);

    var oit = std.mem.splitScalar(u8, old_text, '\n');
    while (oit.next()) |l| try old_lines.append(gpa, std.mem.trimEnd(u8, l, "\r"));
    var nit = std.mem.splitScalar(u8, new_text, '\n');
    while (nit.next()) |l| try new_lines.append(gpa, std.mem.trimEnd(u8, l, "\r"));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var shown: usize = 0;
    const max_diff_lines: usize = 40;
    const max_len = @max(old_lines.items.len, new_lines.items.len);
    for (0..max_len) |idx| {
        const ol = if (idx < old_lines.items.len) old_lines.items[idx] else null;
        const nl = if (idx < new_lines.items.len) new_lines.items[idx] else null;
        if (ol != null and nl != null and std.mem.eql(u8, ol.?, nl.?)) continue;
        if (shown >= max_diff_lines) {
            try out.appendSlice(gpa, "... (diff truncated)\n");
            break;
        }
        if (ol) |o| {
            try out.print(gpa, "- L{d}: {s}\n", .{ idx + 1, o });
            shown += 1;
        }
        if (nl) |n| {
            try out.print(gpa, "+ L{d}: {s}\n", .{ idx + 1, n });
            shown += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Checks all declared upstream `sources` across every guide in read-only mode (`#61`, `#65`).
/// Compares live SHA-256 against the recorded hash & `checked` date and computes a line diff
/// when a cached baseline (`<guides_dir>/.baselines/<guide_id>.<idx>.txt`) exists.
/// NEVER modifies any guide file automatically.
pub fn checkGuideSources(
    gpa: Allocator,
    io: std.Io,
    guides_dir: ?[]const u8,
    fetcher: SourceFetcher,
) Allocator.Error![]SourceCheckEntry {
    var listed = try listGuides(gpa, io, guides_dir);
    defer listed.deinit();

    var results: std.ArrayList(SourceCheckEntry) = .empty;
    errdefer {
        for (results.items) |*r| r.deinit(gpa);
        results.deinit(gpa);
    }

    for (listed.guides) |g| {
        for (g.source_pins, 0..) |pin, idx| {
            if (fetcher.fetchFn(fetcher.ctx, gpa, pin.url)) |fetched| {
                defer gpa.free(fetched);
                const live_hex = sha256Hex(fetched);
                const status: SourceCheckStatus = if (pin.sha256.len == 0)
                    .unpinned
                else if (std.ascii.eqlIgnoreCase(pin.sha256, &live_hex))
                    .unchanged
                else
                    .changed;

                var diff_text: []u8 = &.{};
                if (status == .changed) {
                    var baseline_opt: ?[]u8 = null;
                    defer if (baseline_opt) |b| gpa.free(b);
                    if (guides_dir) |gd| {
                        if (gd.len > 0) {
                            const bpath = try gpa.print("{s}/.baselines/{s}.{d}.txt", .{ gd, g.id, idx });
                            defer gpa.free(bpath);
                            baseline_opt = std.Io.Dir.cwd().readFileAlloc(io, bpath, gpa, .limited(512 * 1024)) catch null;
                        }
                    }
                    if (baseline_opt) |base| {
                        diff_text = try computeCompactDiff(gpa, base, fetched);
                    } else {
                        const clip = fetched[0..@min(fetched.len, 240)];
                        diff_text = try gpa.print("hash changed (checked={s}, recorded={s}, live={s}); excerpt:\n{s}\n", .{
                            g.checked, pin.sha256[0..@min(pin.sha256.len, 12)], live_hex[0..12], clip,
                        });
                    }
                } else {
                    diff_text = try gpa.dupe(u8, "");
                }

                try results.append(gpa, .{
                    .guide_id = try gpa.dupe(u8, g.id),
                    .url = try gpa.dupe(u8, pin.url),
                    .checked_date = try gpa.dupe(u8, g.checked),
                    .recorded_sha256 = try gpa.dupe(u8, pin.sha256),
                    .live_sha256 = try gpa.dupe(u8, &live_hex),
                    .status = status,
                    .bytes = fetched.len,
                    .diff = diff_text,
                });
            } else {
                try results.append(gpa, .{
                    .guide_id = try gpa.dupe(u8, g.id),
                    .url = try gpa.dupe(u8, pin.url),
                    .checked_date = try gpa.dupe(u8, g.checked),
                    .recorded_sha256 = try gpa.dupe(u8, pin.sha256),
                    .live_sha256 = try gpa.dupe(u8, ""),
                    .status = .unreachable_source,
                    .bytes = 0,
                    .diff = try gpa.dupe(u8, "unreachable (no guide modified)"),
                });
            }
        }
    }
    return results.toOwnedSlice(gpa);
}

/// Production fetcher using bounded `curl -fsSL --max-time 8` for `tau-imagine guides check`.
pub fn fetchUrlWithCurl(io: std.Io, gpa: Allocator, url: []const u8) ?[]u8 {
    if (!std.mem.startsWith(u8, url, "https://")) return null;
    var child = std.process.spawn(io, .{
        .argv = &.{ "curl", "-fsSL", "--max-time", "8", url },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    errdefer child.kill(io);

    var out: []u8 = &.{};
    if (child.stdout) |out_f| {
        var rbuf: [4096]u8 = undefined;
        var r = out_f.reader(io, &rbuf);
        out = r.interface.allocRemaining(gpa, .limited(512 * 1024)) catch return null;
    }
    const term = child.wait(io) catch {
        if (out.len > 0) gpa.free(out);
        return null;
    };
    const ok = switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        if (out.len > 0) gpa.free(out);
        return null;
    }
    return out;
}

test "guides #61: model/auto resolution, ~/.config override & DELETE restore, unreachable source leaves guides untouched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(gdir);

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\  {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text"},
        \\  {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox"},
        \\  {"id":"mystery-model","family":"Mystery-1","prompt_format":"natural_text"}
        \\]}}
    );
    defer caps.deinit(gpa);

    // 1. Model resolution including `"auto"` picks the actual drawing model's guide.
    var g_auto = try resolveGuideForModel(gpa, io, gdir, &caps, "auto", false);
    defer g_auto.deinit();
    try std.testing.expectEqualStrings("qwen-image-2.1.draw", g_auto.doc.id);
    try std.testing.expect(!g_auto.doc.fallback);

    var g_ideo = try resolveGuideForModel(gpa, io, gdir, &caps, "ideogram-4.6", false);
    defer g_ideo.deinit();
    try std.testing.expectEqualStrings("ideogram-4.6.draw", g_ideo.doc.id);

    var g_edit = try resolveGuideForModel(gpa, io, gdir, &caps, "qwen-image-2.1-turbo", true);
    defer g_edit.deinit();
    try std.testing.expectEqualStrings("qwen-image-2.1.edit", g_edit.doc.id);

    var g_fb = try resolveGuideForModel(gpa, io, gdir, &caps, "mystery-model", false);
    defer g_fb.deinit();
    try std.testing.expectEqualStrings("generic.draw", g_fb.doc.id);
    try std.testing.expect(g_fb.doc.fallback);

    // 2. User override file wins; DELETE brings embedded guide back!
    try putUserGuide(gpa, io, gdir, "qwen-image-2.1.draw", "---\nfamily: Qwen-Image-2.1\nversion: 2.0.0\nchecked: 2026-12-28\n---\nCUSTOM USER GUIDE");
    var g_ovr = try loadGuide(gpa, io, gdir, "qwen-image-2.1.draw");
    defer g_ovr.deinit();
    try std.testing.expect(g_ovr.doc.overridden);
    try std.testing.expectEqualStrings("2.0.0", g_ovr.doc.version);
    try std.testing.expectEqualStrings("CUSTOM USER GUIDE", g_ovr.doc.body);

    try deleteUserGuide(gpa, io, gdir, "qwen-image-2.1.draw");
    var g_restored = try loadGuide(gpa, io, gdir, "qwen-image-2.1.draw");
    defer g_restored.deinit();
    try std.testing.expect(!g_restored.doc.overridden);
    try std.testing.expectEqualStrings("1.0.0", g_restored.doc.version);

    // 3. Unreachable source in `checkGuideSources` reports cleanly and changes nothing.
    const dummy_fetcher = struct {
        fn failFetch(_: *anyopaque, _: Allocator, _: []const u8) ?[]u8 {
            return null;
        }
    };
    var dummy: u8 = 0;
    const checks = try checkGuideSources(gpa, io, gdir, .{ .ctx = &dummy, .fetchFn = dummy_fetcher.failFetch });
    defer {
        for (checks) |*c| c.deinit(gpa);
        gpa.free(checks);
    }
    try std.testing.expect(checks.len >= 3);
    for (checks) |c| try std.testing.expectEqual(.unreachable_source, c.status);

    var g_after = try loadGuide(gpa, io, gdir, "qwen-image-2.1.draw");
    defer g_after.deinit();
    try std.testing.expect(!g_after.doc.overridden);
    try std.testing.expectEqualStrings(g_restored.doc.raw, g_after.doc.raw);

    // 4. `#65.3`: source SHA-256 hash comparison reports `unchanged` vs `changed` + line diff, never modifies guide.
    const old_src = "rule 1: use present tense\nrule 2: quote text verbatim\n";
    const new_src = "rule 1: use present tense\nrule 2: quote text verbatim in English\n";
    const old_hex = sha256Hex(old_src);
    const pinned_md = try gpa.print(
        "---\nfamily: Custom\nversion: 1.0.0\nsources:\n  - https://example.test/guide.txt sha256:{s}\nchecked: 2026-12-28\n---\nGuide body",
        .{old_hex},
    );
    defer gpa.free(pinned_md);
    try putUserGuide(gpa, io, gdir, "custom.draw", pinned_md);
    const base_dir = try gpa.print("{s}/.baselines", .{gdir});
    defer gpa.free(base_dir);
    try std.Io.Dir.cwd().createDirPath(io, base_dir);
    const base_file = try gpa.print("{s}/custom.draw.0.txt", .{base_dir});
    defer gpa.free(base_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = base_file, .data = old_src });

    const StaticFetcher = struct {
        payload: []const u8,
        fn fetch(raw: *anyopaque, a: Allocator, url: []const u8) ?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u8, url, "https://example.test/guide.txt")) return null;
            return a.dupe(u8, self.payload) catch null;
        }
    };

    var f_same: StaticFetcher = .{ .payload = old_src };
    const chk_same = try checkGuideSources(gpa, io, gdir, .{ .ctx = &f_same, .fetchFn = StaticFetcher.fetch });
    defer {
        for (chk_same) |*c| c.deinit(gpa);
        gpa.free(chk_same);
    }
    var saw_unchanged = false;
    for (chk_same) |c| {
        if (std.mem.eql(u8, c.guide_id, "custom.draw")) {
            try std.testing.expectEqual(SourceCheckStatus.unchanged, c.status);
            try std.testing.expectEqualStrings("2026-12-28", c.checked_date);
            saw_unchanged = true;
        }
    }
    try std.testing.expect(saw_unchanged);

    var f_diff: StaticFetcher = .{ .payload = new_src };
    const chk_diff = try checkGuideSources(gpa, io, gdir, .{ .ctx = &f_diff, .fetchFn = StaticFetcher.fetch });
    defer {
        for (chk_diff) |*c| c.deinit(gpa);
        gpa.free(chk_diff);
    }
    var saw_changed = false;
    for (chk_diff) |c| {
        if (std.mem.eql(u8, c.guide_id, "custom.draw")) {
            try std.testing.expectEqual(SourceCheckStatus.changed, c.status);
            try std.testing.expect(std.mem.find(u8, c.diff, "- L2: rule 2: quote text verbatim") != null);
            try std.testing.expect(std.mem.find(u8, c.diff, "+ L2: rule 2: quote text verbatim in English") != null);
            saw_changed = true;
        }
    }
    try std.testing.expect(saw_changed);

    // Guide file itself MUST remain byte-for-byte untouched!
    var g_custom_after = try loadGuide(gpa, io, gdir, "custom.draw");
    defer g_custom_after.deinit();
    try std.testing.expectEqualStrings(pinned_md, g_custom_after.doc.raw);
}
