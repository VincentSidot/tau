//! Read-only `/void/scripts/` loader (`.tau/scripts/*.clj` overriding `~/.config/tau/scripts/*.clj`),
//! `/void promote` helper, and `VoidStats` telemetry snapshot (`#24`).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Aggregated RAM & binding telemetry for a session's `VoidFS` (exposed in `/usage` and `/void`).
pub const VoidStats = struct {
    scratch_files: u32 = 0,
    scratch_bytes: u64 = 0,
    value_bindings: u32 = 0,
    value_bytes: u64 = 0,
    stale_bindings: u32 = 0,
    media_blobs: u32 = 0,
    media_bytes: u64 = 0,
    agent_count: u32 = 0,
    group_count: u32 = 0,
};

/// Lists available `.clj` scripts across `global_dir/scripts` and `project_dir/.tau/scripts`.
pub fn listScriptsAlloc(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    project_cwd: ?[]const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |s| gpa.free(s);
        seen.deinit(gpa);
    }

    const sources = [_]struct { base: ?[]const u8, sub: []const u8, tag: []const u8 }{
        .{ .base = project_cwd, .sub = ".tau/scripts", .tag = "project" },
        .{ .base = global_config_dir, .sub = "scripts", .tag = "global" },
    };
    for (sources) |src| {
        const b = src.base orelse continue;
        if (b.len == 0) continue;
        const dir_path = try gpa.print("{s}/{s}", .{ b, src.sub });
        defer gpa.free(dir_path);
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".clj")) continue;
            var dup = false;
            for (seen.items) |s| {
                if (std.mem.eql(u8, s, entry.name)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            try seen.append(gpa, try gpa.dupe(u8, entry.name));
            try out.print(gpa, "/void/scripts/{s}  [{s}]\n", .{ entry.name, src.tag });
        }
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "(no scripts in .tau/scripts/ or ~/.config/tau/scripts/)\n");
    return out.toOwnedSlice(gpa);
}

/// Reads a single script file from `<project_cwd>/.tau/scripts/<name>` (falling back to `<global>/scripts/<name>`).
pub fn readScriptAlloc(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    project_cwd: ?[]const u8,
    rel_name: []const u8,
) error{ OutOfMemory, InvalidPath, NotFound }![]u8 {
    if (rel_name.len == 0 or std.mem.findScalar(u8, rel_name, '/') != null or std.mem.find(u8, rel_name, "..") != null) {
        return error.InvalidPath;
    }
    const candidates = [_]struct { base: ?[]const u8, sub: []const u8 }{
        .{ .base = project_cwd, .sub = ".tau/scripts" },
        .{ .base = global_config_dir, .sub = "scripts" },
    };
    for (candidates) |cand| {
        const b = cand.base orelse continue;
        if (b.len == 0) continue;
        const full = try gpa.print("{s}/{s}/{s}", .{ b, cand.sub, rel_name });
        defer gpa.free(full);
        if (std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(512 * 1024))) |raw| {
            return raw;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        }
    }
    return error.NotFound;
}

/// Persists `content` from `/void/self/scratch/` into `<project_cwd>/.tau/scripts/<target_name>`
/// (appending `.clj` if absent) and returns the written host path (caller frees).
pub fn promoteScriptAlloc(
    gpa: Allocator,
    io: std.Io,
    project_cwd: []const u8,
    target_name: []const u8,
    content: []const u8,
) error{ OutOfMemory, InvalidPath, IoFailed }![]u8 {
    if (project_cwd.len == 0 or target_name.len == 0 or
        std.mem.findScalar(u8, target_name, '/') != null or
        std.mem.find(u8, target_name, "..") != null)
    {
        return error.InvalidPath;
    }
    const scripts_dir = try gpa.print("{s}/.tau/scripts", .{project_cwd});
    defer gpa.free(scripts_dir);
    std.Io.Dir.cwd().createDirPath(io, scripts_dir) catch return error.IoFailed;

    const fname = if (std.mem.endsWith(u8, target_name, ".clj"))
        try gpa.dupe(u8, target_name)
    else
        try gpa.print("{s}.clj", .{target_name});
    defer gpa.free(fname);

    const dest = try gpa.print("{s}/{s}", .{ scripts_dir, fname });
    errdefer gpa.free(dest);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = content }) catch return error.IoFailed;
    return dest;
}

test "scripts mount discovers project override over global and promotes scratch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const gdir = try gpa.print("{s}/global", .{root});
    defer gpa.free(gdir);
    const pdir = try gpa.print("{s}/proj", .{root});
    defer gpa.free(pdir);

    const gscripts = try gpa.print("{s}/scripts", .{gdir});
    defer gpa.free(gscripts);
    try std.Io.Dir.cwd().createDirPath(io, gscripts);
    const gfile = try gpa.print("{s}/util.clj", .{gscripts});
    defer gpa.free(gfile);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gfile, .data = "(defn! hi [] :global)" });

    const promoted = try promoteScriptAlloc(gpa, io, pdir, "util", "(defn! hi [] :project)");
    defer gpa.free(promoted);
    try std.testing.expect(std.mem.endsWith(u8, promoted, ".tau/scripts/util.clj"));

    const listing = try listScriptsAlloc(gpa, io, gdir, pdir);
    defer gpa.free(listing);
    try std.testing.expect(std.mem.find(u8, listing, "/void/scripts/util.clj  [project]") != null);

    const body = try readScriptAlloc(gpa, io, gdir, pdir, "util.clj");
    defer gpa.free(body);
    try std.testing.expectEqualStrings("(defn! hi [] :project)", body);
}
