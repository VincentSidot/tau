//! Working folder validation, canonicalization, browsing, search, recent list,
//! and persistent default folder routes (`GET /folders`, `PUT /folders/default`, `#87`).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const grants = @import("grants.zig");

const log = std.log.scoped(.folders);
const Allocator = std.mem.Allocator;

/// Maximum folder entries returned by `GET /folders?path=...` (both list and `&q=` search).
pub const max_folder_entries: usize = 500;
/// Maximum directory depth explored during `GET /folders?path=...&q=...`.
pub const max_search_depth: usize = 6;
/// Wall-clock time budget (ms) for recursive `&q=` folder search.
pub const max_search_ms: i64 = 500;

const skip_search_dirs = [_][]const u8{
    ".git",
    "node_modules",
    ".zig-cache",
    "zig-out",
    "target",
    "dist",
    "build",
    "__pycache__",
    ".venv",
    "venv",
    ".cache",
};

/// Errors returned while validating and canonicalizing a working folder path.
pub const DirError = error{
    OutOfMemory,
    InvalidPath,
    NotFound,
    NotADirectory,
    PermissionDenied,
    IoFailed,
};

/// Human-readable 400 error message for a `DirError`.
pub fn dirErrorMessage(err: DirError) []const u8 {
    return switch (err) {
        error.InvalidPath => "invalid working folder path",
        error.NotFound => "working folder does not exist",
        error.NotADirectory => "working folder path is not a directory",
        error.PermissionDenied => "working folder is not readable",
        error.IoFailed => "cannot inspect working folder",
        error.OutOfMemory => "out of memory",
    };
}

/// Resolves the canonical home directory path (prefers `d.config.home_dir`, then `$HOME`, then process CWD).
pub fn homeDirAlloc(d: *const daemon_mod.Daemon, gpa: Allocator) Allocator.Error!?[]u8 {
    var raw_owned: ?[]u8 = null;
    defer if (raw_owned) |r| gpa.free(r);

    const raw: ?[]const u8 = if (d.config.home_dir) |h|
        (if (h.len > 0) h else null)
    else blk: {
        raw_owned = try readEnvHomeAlloc(gpa, d.io);
        break :blk raw_owned;
    };

    if (raw) |h| {
        if (std.Io.Dir.cwd().realPathFileAlloc(d.io, h, gpa)) |canon_z| {
            defer gpa.free(canon_z);
            return try gpa.dupe(u8, canon_z);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try gpa.dupe(u8, h),
        }
    }
    const cwd_z = std.process.currentPathAlloc(d.io, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(cwd_z);
    return try gpa.dupe(u8, std.mem.sliceTo(cwd_z, 0));
}

fn readEnvHomeAlloc(gpa: Allocator, io: std.Io) Allocator.Error!?[]u8 {
    if (comptime builtin.link_libc) {
        const ptr = std.c.getenv("HOME") orelse return null;
        const s = std.mem.sliceTo(ptr, 0);
        if (s.len == 0) return null;
        return try gpa.dupe(u8, s);
    }
    if (comptime builtin.os.tag == .linux) {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, "/proc/self/environ", gpa, .limited(256 * 1024)) catch return null;
        defer gpa.free(raw);
        var it = std.mem.splitScalar(u8, raw, 0);
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry, "HOME=")) {
                const v = entry["HOME=".len..];
                if (v.len > 0) return try gpa.dupe(u8, v);
            }
        }
    }
    return null;
}

/// Expands leading `~` / `~/`, resolves to an absolute canonical real path, and verifies the
/// target exists, is a directory, and is readable by `tau`.
pub fn resolveAndValidateDir(
    d: *const daemon_mod.Daemon,
    gpa: Allocator,
    raw_path: []const u8,
) DirError![]u8 {
    if (raw_path.len == 0 or std.mem.findScalar(u8, raw_path, 0) != null) return error.InvalidPath;

    var expanded_owned: ?[]u8 = null;
    defer if (expanded_owned) |e| gpa.free(e);

    const candidate: []const u8 = if (std.mem.eql(u8, raw_path, "~")) blk: {
        const home = (try homeDirAlloc(d, gpa)) orelse return error.InvalidPath;
        expanded_owned = home;
        break :blk home;
    } else if (std.mem.startsWith(u8, raw_path, "~/")) blk: {
        const home = (try homeDirAlloc(d, gpa)) orelse return error.InvalidPath;
        defer gpa.free(home);
        const rest = raw_path["~/".len..];
        const joined = if (std.mem.endsWith(u8, home, "/"))
            try gpa.print("{s}{s}", .{ home, rest })
        else
            try gpa.print("{s}/{s}", .{ home, rest });
        expanded_owned = joined;
        break :blk joined;
    } else raw_path;

    const canonical_z = std.Io.Dir.cwd().realPathFileAlloc(d.io, candidate, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return error.NotFound,
        error.NotDir => return error.NotADirectory,
        error.AccessDenied => return error.PermissionDenied,
        else => return error.IoFailed,
    };
    defer gpa.free(canonical_z);
    const canonical = try gpa.dupe(u8, canonical_z);
    errdefer gpa.free(canonical);

    var dir = std.Io.Dir.cwd().openDir(d.io, canonical, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        error.NotDir => return error.NotADirectory,
        error.AccessDenied => return error.PermissionDenied,
        else => return error.IoFailed,
    };
    defer dir.close(d.io);

    // Probe one iteration step to guarantee directory read permission even on lazy opens.
    var it = dir.iterate();
    _ = it.next(d.io) catch |err| switch (err) {
        error.AccessDenied => return error.PermissionDenied,
        else => return error.IoFailed,
    };

    return canonical;
}

/// Returns the stored default working folder if configured and still a valid readable directory, else `null`.
pub fn loadDefaultFolder(d: *daemon_mod.Daemon, gpa: Allocator) Allocator.Error!?[]u8 {
    if (d.config.global_config_dir) |gd| {
        if (readDefaultFolderZon(gpa, d.io, gd)) |p| {
            defer gpa.free(p);
            if (resolveAndValidateDir(d, gpa, p)) |canon| {
                return canon;
            } else |err| {
                log.debug("stored default-folder.zon ignored ({t})", .{err});
            }
        }
    }
    d.mu.lockUncancelable(d.io);
    const cached_copy: ?[]u8 = if (d.default_folder) |df| try gpa.dupe(u8, df) else null;
    d.mu.unlock(d.io);
    if (cached_copy) |cc| {
        defer gpa.free(cc);
        if (resolveAndValidateDir(d, gpa, cc)) |canon| {
            return canon;
        } else |err| {
            log.debug("cached default folder ignored ({t})", .{err});
        }
    }
    return null;
}

/// Resolves the working folder for `POST /sessions`:
/// explicit `cwd` -> mode `cwd` -> stored default folder -> `$HOME`. Always validated & canonical.
pub fn resolveSessionCreateCwd(
    d: *daemon_mod.Daemon,
    gpa: Allocator,
    explicit_cwd: ?[]const u8,
    mode_cwd: ?[]const u8,
) DirError![]u8 {
    if (explicit_cwd) |c| {
        return resolveAndValidateDir(d, gpa, c);
    }
    if (mode_cwd) |mc| {
        if (mc.len > 0) return resolveAndValidateDir(d, gpa, mc);
    }
    if (try loadDefaultFolder(d, gpa)) |def| {
        return def;
    }
    const home = (try homeDirAlloc(d, gpa)) orelse return error.InvalidPath;
    defer gpa.free(home);
    return resolveAndValidateDir(d, gpa, home);
}

/// Dispatches `GET /folders` and `PUT /folders/default`.
pub fn dispatch(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (std.mem.eql(u8, path, "/folders")) {
        if (grants.isShareGrantRequest(req, query)) {
            try routes.respondError(d.gpa, req, .forbidden, "share link cannot list folders");
            return true;
        }
        if (method != .GET) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        if (routes.queryParam(query, "path")) |raw_p| {
            try handleBrowseFolders(d, req, raw_p, query);
        } else {
            try handleFoldersHome(d, req);
        }
        return true;
    }

    if (std.mem.eql(u8, path, "/folders/default")) {
        if (grants.isShareGrantRequest(req, query)) {
            try routes.respondError(d.gpa, req, .forbidden, "share link cannot change default folder");
            return true;
        }
        if (method != .PUT) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        try handlePutDefaultFolder(d, req);
        return true;
    }

    return false;
}

const RecentFolderItem = struct {
    path: []const u8,
    name: []const u8,
    git: bool,
    last_used: i64,
};

const FoldersHomeResponse = struct {
    home: []const u8,
    default: []const u8,
    recent: []const RecentFolderItem,
};

const FolderEntry = struct {
    path: []const u8,
    name: []const u8,
    git: bool,
    link: ?[]const u8 = null,
};

const BrowseFoldersResponse = struct {
    path: []const u8,
    name: []const u8,
    parent: ?[]const u8,
    git: bool,
    folders: []const FolderEntry,
    more: bool,
};

fn handleFoldersHome(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const home = (try homeDirAlloc(d, a)) orelse "/";
    const def = (try loadDefaultFolder(d, a)) orelse home;

    var recent_list: std.ArrayList(RecentFolderItem) = .empty;
    defer recent_list.deinit(a);
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen.deinit(a);

    d.mu.lockUncancelable(d.io);
    const sessions_res = d.engine.store.listSessions();
    d.mu.unlock(d.io);

    if (sessions_res) |list_val| {
        var list = list_val;
        defer list.deinit();
        for (list.items) |s| {
            // Never leak folders of private (`p-*`) sessions.
            if (s.private or protocol.isPrivateSessionId(s.id)) continue;
            const canon = resolveAndValidateDir(d, a, s.cwd) catch continue;
            const ts = if (s.updated_ts > 0) s.updated_ts else s.created_ts;
            if (seen.get(canon)) |existing_idx| {
                if (ts > recent_list.items[existing_idx].last_used) {
                    recent_list.items[existing_idx].last_used = ts;
                }
            } else {
                try seen.put(a, canon, recent_list.items.len);
                try recent_list.append(a, .{
                    .path = canon,
                    .name = folderBaseName(canon),
                    .git = isGitDir(d.io, a, canon),
                    .last_used = ts,
                });
            }
        }
    } else |err| {
        log.debug("recent folders skipped while listing sessions ({t})", .{err});
    }

    std.mem.sort(RecentFolderItem, recent_list.items, {}, struct {
        fn lessThan(_: void, l: RecentFolderItem, r: RecentFolderItem) bool {
            if (l.last_used != r.last_used) return l.last_used > r.last_used;
            return std.mem.order(u8, l.path, r.path) == .lt;
        }
    }.lessThan);

    try routes.respondJson(d.gpa, req, .ok, FoldersHomeResponse{
        .home = home,
        .default = def,
        .recent = recent_list.items,
    });
}

fn handleBrowseFolders(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    raw_path_enc: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const decoded_path = try protocol.urlDecode(a, raw_path_enc);
    const canonical = resolveAndValidateDir(d, a, decoded_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try routes.respondError(d.gpa, req, .bad_request, dirErrorMessage(err));
            return;
        },
    };

    const show_hidden = if (routes.queryParam(query, "hidden")) |v|
        std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true")
    else
        false;

    var q_decoded: []const u8 = "";
    if (routes.queryParam(query, "q")) |raw_q| {
        if (raw_q.len > 0) q_decoded = try protocol.urlDecode(a, raw_q);
    }

    var folders: std.ArrayList(FolderEntry) = .empty;
    defer folders.deinit(a);
    var more = false;

    if (q_decoded.len > 0) {
        const deadline_ns: i96 = std.Io.Clock.awake.now(d.io).nanoseconds + @as(i96, max_search_ms) * std.time.ns_per_ms;
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        defer visited.deinit(a);
        try visited.put(a, canonical, {});
        try searchFoldersRec(d.io, a, canonical, canonical, q_decoded, show_hidden, 0, deadline_ns, &visited, &folders, &more);
    } else {
        try listDirectSubfolders(d.io, a, canonical, show_hidden, &folders, &more);
    }

    std.mem.sort(FolderEntry, folders.items, {}, struct {
        fn lessThan(_: void, l: FolderEntry, r: FolderEntry) bool {
            const o = std.mem.order(u8, l.name, r.name);
            if (o != .eq) return o == .lt;
            return std.mem.order(u8, l.path, r.path) == .lt;
        }
    }.lessThan);

    var out_items = folders.items;
    if (out_items.len > max_folder_entries) {
        out_items = out_items[0..max_folder_entries];
        more = true;
    }

    const parent: ?[]const u8 = if (std.mem.eql(u8, canonical, "/"))
        null
    else
        std.Io.Dir.path.dirname(canonical);

    try routes.respondJson(d.gpa, req, .ok, BrowseFoldersResponse{
        .path = canonical,
        .name = folderBaseName(canonical),
        .parent = parent,
        .git = isGitDir(d.io, a, canonical),
        .folders = out_items,
        .more = more,
    });
}

fn listDirectSubfolders(
    io: std.Io,
    a: Allocator,
    canonical: []const u8,
    show_hidden: bool,
    out: *std.ArrayList(FolderEntry),
    more: *bool,
) Allocator.Error!void {
    var dir = std.Io.Dir.cwd().openDir(io, canonical, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    const scan_cap: usize = max_folder_entries * 4;
    while (it.next(io) catch null) |entry| {
        if (!show_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
        if (entry.kind != .directory and entry.kind != .sym_link) continue;

        const child_path = try joinChildPath(a, canonical, entry.name);
        var link_target: ?[]const u8 = null;
        var probe_path: []const u8 = child_path;
        if (entry.kind == .sym_link) {
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, child_path, a) catch continue;
            var probe = std.Io.Dir.cwd().openDir(io, real, .{}) catch continue;
            probe.close(io);
            link_target = real;
            probe_path = real;
        }
        if (out.items.len >= scan_cap) {
            more.* = true;
            break;
        }
        try out.append(a, .{
            .path = child_path,
            .name = try a.dupe(u8, entry.name),
            .git = isGitDir(io, a, probe_path),
            .link = link_target,
        });
    }
}

fn searchFoldersRec(
    io: std.Io,
    a: Allocator,
    root_canon: []const u8,
    cur_dir: []const u8,
    query: []const u8,
    show_hidden: bool,
    depth: usize,
    deadline_ns: i96,
    visited: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList(FolderEntry),
    more: *bool,
) Allocator.Error!void {
    if (depth >= max_search_depth) {
        more.* = true;
        return;
    }
    if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) {
        more.* = true;
        return;
    }
    if (out.items.len >= max_folder_entries) {
        more.* = true;
        return;
    }

    var dir = std.Io.Dir.cwd().openDir(io, cur_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) {
            more.* = true;
            return;
        }
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (isSkippedSearchDir(entry.name)) continue;
        if (!show_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;

        const child_path = try joinChildPath(a, cur_dir, entry.name);
        if (entry.kind == .sym_link) {
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, child_path, a) catch continue;
            var probe = std.Io.Dir.cwd().openDir(io, real, .{}) catch continue;
            probe.close(io);

            // Match symlink by name wherever it leads (`#95`), reporting real target in `link`.
            if (asciiContainsIgnoreCase(entry.name, query)) {
                if (out.items.len >= max_folder_entries) {
                    more.* = true;
                    return;
                }
                try out.append(a, .{
                    .path = child_path,
                    .name = try a.dupe(u8, entry.name),
                    .git = isGitDir(io, a, real),
                    .link = real,
                });
            }
            // Descend into a symlink ONLY when it leads strictly inside `root_canon` and not yet visited (`#95`).
            if (isStrictlyWithinDir(real, root_canon) and !visited.contains(real)) {
                try visited.put(a, real, {});
                try searchFoldersRec(io, a, root_canon, child_path, query, show_hidden, depth + 1, deadline_ns, visited, out, more);
            }
            continue;
        }

        if (visited.contains(child_path)) continue;
        try visited.put(a, child_path, {});

        if (asciiContainsIgnoreCase(entry.name, query)) {
            if (out.items.len >= max_folder_entries) {
                more.* = true;
                return;
            }
            try out.append(a, .{
                .path = child_path,
                .name = try a.dupe(u8, entry.name),
                .git = isGitDir(io, a, child_path),
            });
        }
        try searchFoldersRec(io, a, root_canon, child_path, query, show_hidden, depth + 1, deadline_ns, visited, out, more);
    }
}

fn handlePutDefaultFolder(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(std.json.Value, d.gpa, body, .{}) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try routes.respondError(d.gpa, req, .bad_request, "payload must be a JSON object");
        return;
    }
    const path_val = parsed.value.object.get("path") orelse {
        try routes.respondError(d.gpa, req, .bad_request, "missing required 'path' field");
        return;
    };

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const home = (try homeDirAlloc(d, a)) orelse "/";

    const PutResp = struct {
        home: []const u8,
        default: []const u8,
    };

    switch (path_val) {
        .null => {
            clearDefaultFolder(d);
            try routes.respondJson(d.gpa, req, .ok, PutResp{ .home = home, .default = home });
        },
        .string => |s| {
            if (s.len == 0) {
                clearDefaultFolder(d);
                try routes.respondJson(d.gpa, req, .ok, PutResp{ .home = home, .default = home });
                return;
            }
            const canon = resolveAndValidateDir(d, a, s) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try routes.respondError(d.gpa, req, .bad_request, dirErrorMessage(err));
                    return;
                },
            };
            saveDefaultFolder(d, canon) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try routes.respondError(d.gpa, req, .internal_server_error, "failed saving default folder");
                    return;
                },
            };
            try routes.respondJson(d.gpa, req, .ok, PutResp{ .home = home, .default = canon });
        },
        else => {
            try routes.respondError(d.gpa, req, .bad_request, "'path' must be a string or null");
        },
    }
}

fn clearDefaultFolder(d: *daemon_mod.Daemon) void {
    d.mu.lockUncancelable(d.io);
    if (d.default_folder) |old| {
        d.gpa.free(old);
        d.default_folder = null;
    }
    d.mu.unlock(d.io);

    if (d.config.global_config_dir) |gd| {
        const fpath = d.gpa.print("{s}/default-folder.zon", .{gd}) catch return;
        defer d.gpa.free(fpath);
        std.Io.Dir.cwd().deleteFile(d.io, fpath) catch |err| {
            if (err != error.FileNotFound) log.debug("clear default-folder.zon skipped ({t})", .{err});
        };
    }
}

fn saveDefaultFolder(d: *daemon_mod.Daemon, canonical: []const u8) (Allocator.Error || error{IoFailed})!void {
    const dup = try d.gpa.dupe(u8, canonical);
    d.mu.lockUncancelable(d.io);
    if (d.default_folder) |old| d.gpa.free(old);
    d.default_folder = dup;
    d.mu.unlock(d.io);

    if (d.config.global_config_dir) |gd| {
        std.Io.Dir.cwd().createDirPath(d.io, gd) catch return error.IoFailed;
        const fpath = try d.gpa.print("{s}/default-folder.zon", .{gd});
        defer d.gpa.free(fpath);
        const tmp = try d.gpa.print("{s}.tmp", .{fpath});
        defer d.gpa.free(tmp);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(d.gpa);
        try buf.appendSlice(d.gpa, ".{\n    .path = ");
        try protocol.appendJsonString(d.gpa, &buf, canonical);
        try buf.appendSlice(d.gpa, ",\n}\n");

        const f = std.Io.Dir.cwd().createFile(d.io, tmp, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return error.IoFailed;
        var wbuf: [1024]u8 = undefined;
        var w = f.writer(d.io, &wbuf);
        const werr = w.interface.writeAll(buf.items);
        const ferr = w.interface.flush();
        f.close(d.io);
        werr catch return error.IoFailed;
        ferr catch return error.IoFailed;
        std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), fpath, d.io) catch return error.IoFailed;
    }
}

const DefaultFolderZon = struct {
    path: ?[]const u8 = null,
};

fn readDefaultFolderZon(gpa: Allocator, io: std.Io, global_config_dir: []const u8) ?[]u8 {
    const fpath = gpa.print("{s}/default-folder.zon", .{global_config_dir}) catch return null;
    defer gpa.free(fpath);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, fpath, a, .limited(16 * 1024)) catch return null;
    const z = a.allocSentinel(u8, bytes.len, 0) catch return null;
    @memcpy(z, bytes);
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(DefaultFolderZon, .{
        .gpa = a,
        .arena = a,
        .source = z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch return null;
    const p = parsed.path orelse return null;
    if (p.len == 0) return null;
    return gpa.dupe(u8, p) catch null;
}

fn joinChildPath(a: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (std.mem.eql(u8, parent, "/")) return a.print("/{s}", .{name});
    return a.print("{s}/{s}", .{ parent, name });
}

fn folderBaseName(p: []const u8) []const u8 {
    if (std.mem.eql(u8, p, "/")) return "/";
    const base = std.Io.Dir.path.basename(p);
    return if (base.len > 0) base else p;
}

fn isStrictlyWithinDir(candidate: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return candidate.len > 1 and candidate[0] == '/';
    if (candidate.len <= root.len) return false;
    return std.mem.startsWith(u8, candidate, root) and candidate[root.len] == '/';
}

fn isGitDir(io: std.Io, a: Allocator, dir_path: []const u8) bool {
    const gpath = joinChildPath(a, dir_path, ".git") catch return false;
    if (std.Io.Dir.cwd().openDir(io, gpath, .{})) |d_val| {
        var d = d_val;
        d.close(io);
        return true;
    } else |err| {
        if (err != error.FileNotFound and err != error.NotDir) {
            log.debug("git dir probe {s}: {t}", .{ gpath, err });
        }
    }
    if (std.Io.Dir.cwd().openFile(io, gpath, .{ .mode = .read_only })) |f| {
        f.close(io);
        return true;
    } else |err| {
        if (err != error.FileNotFound) {
            log.debug("git file probe {s}: {t}", .{ gpath, err });
        }
    }
    return false;
}

fn isSkippedSearchDir(name: []const u8) bool {
    for (skip_search_dirs) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
