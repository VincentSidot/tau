//! Pure filesystem I/O helpers (JSONL append, atomic `.refs.json` writes,
//! path formatting, branch slice helpers, and identifier validation) for `store.Store`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Formats `<dir_path>/<sid>.jsonl`.
pub fn jsonlPath(gpa: Allocator, dir_path: []const u8, sid: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/{s}.jsonl", .{ dir_path, sid });
}

/// Formats `<dir_path>/<sid>.refs.json`.
pub fn refsPath(gpa: Allocator, dir_path: []const u8, sid: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/{s}.refs.json", .{ dir_path, sid });
}

/// Parses a `.refs.json` payload into an arena-owned `OwnedRefs`.
pub fn parseRefsJson(gpa: Allocator, raw: []const u8) store.Error!store.OwnedRefs {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(protocol.SessionRefs, arena.allocator(), raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };
    return .{ .arena = arena, .refs = parsed };
}

/// Parses a JSONL session stream into an arena-owned `OwnedNodes`.
pub fn parseNodesJsonl(gpa: Allocator, raw: []const u8) store.Error!store.OwnedNodes {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayList(protocol.SessionNode) = .empty;
    errdefer list.deinit(a);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const node = std.json.parseFromSliceLeaky(protocol.SessionNode, a, trimmed, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptSession,
        };
        list.append(a, node) catch return error.OutOfMemory;
    }
    const slice = list.toOwnedSlice(a) catch return error.OutOfMemory;
    return .{ .arena = arena, .nodes = slice };
}

/// Loads and parses `<dir_path>/<session_id>.refs.json`.
pub fn loadRefsFile(gpa: Allocator, io: std.Io, dir_path: []const u8, session_id: []const u8) store.Error!store.OwnedRefs {
    try validateSessionId(session_id);
    const path = refsPath(gpa, dir_path, session_id) catch return error.OutOfMemory;
    defer gpa.free(path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);
    return parseRefsJson(gpa, raw);
}

/// Loads and parses all JSONL nodes from `<dir_path>/<session_id>.jsonl`.
pub fn loadAllNodesFile(gpa: Allocator, io: std.Io, dir_path: []const u8, session_id: []const u8) store.Error!store.OwnedNodes {
    try validateSessionId(session_id);
    const path = jsonlPath(gpa, dir_path, session_id) catch return error.OutOfMemory;
    defer gpa.free(path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);
    return parseNodesJsonl(gpa, raw);
}

/// Appends one `SessionNode` as a single JSONL line to `<dir_path>/<sid>.jsonl`.
pub fn appendJsonLine(
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    node: protocol.SessionNode,
    create_new: bool,
) store.Error!void {
    const path = jsonlPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(path);
    const line = std.json.Stringify.valueAlloc(gpa, node, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    defer gpa.free(line);

    var file = if (create_new)
        std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return error.IoFailed
    else
        std.Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return error.IoFailed,
        };
    defer file.close(io);

    const stat = file.stat(io) catch return error.IoFailed;
    file.writePositionalAll(io, line, stat.size) catch return error.IoFailed;
    file.writePositionalAll(io, "\n", stat.size + line.len) catch return error.IoFailed;
}

/// Atomically writes `<dir_path>/<sid>.refs.json` via a `.tmp` file + rename.
pub fn writeRefsAtomic(
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    refs: protocol.SessionRefs,
) store.Error!void {
    const final_path = refsPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(final_path);
    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
    defer gpa.free(tmp_path);

    const body = std.json.Stringify.valueAlloc(gpa, refs, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    defer gpa.free(body);

    {
        var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch return error.IoFailed;
        defer f.close(io);
        var wbuf: [1024]u8 = undefined;
        var w = f.writer(io, &wbuf);
        w.interface.writeAll(body) catch return error.IoFailed;
        w.interface.writeAll("\n") catch return error.IoFailed;
        w.interface.flush() catch return error.IoFailed;
    }
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io) catch return error.IoFailed;
}

/// Returns a new branch slice with `name` updated to `head` (or appended if absent).
pub fn upsertBranchSlice(
    gpa: Allocator,
    existing: []const protocol.BranchRef,
    name: []const u8,
    head: []const u8,
) Allocator.Error![]protocol.BranchRef {
    var found = false;
    for (existing) |b| {
        if (std.mem.eql(u8, b.name, name)) {
            found = true;
            break;
        }
    }
    const out = try gpa.alloc(protocol.BranchRef, existing.len + @intFromBool(!found));
    for (existing, 0..) |b, i| {
        out[i] = if (std.mem.eql(u8, b.name, name))
            .{ .name = b.name, .head = head, .neutrino_sid = b.neutrino_sid }
        else
            b;
    }
    if (!found) {
        out[existing.len] = .{ .name = name, .head = head };
    }
    return out;
}

/// Finds the current head node ID for branch `name` in `refs`.
pub fn findBranchHead(refs: protocol.SessionRefs, name: []const u8) ?[]const u8 {
    for (refs.branches) |b| {
        if (std.mem.eql(u8, b.name, name)) return b.head;
    }
    return null;
}

/// Validates a session identifier against path traversal and illegal characters.
pub fn validateSessionId(sid: []const u8) store.Error!void {
    if (sid.len == 0 or sid.len > 64) return error.InvalidSessionId;
    for (sid) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return error.InvalidSessionId;
    }
}

/// Validates a branch name against illegal characters and excessive length.
pub fn validateBranchName(name: []const u8) store.Error!void {
    if (name.len == 0 or name.len > 48) return error.InvalidBranchName;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '/';
        if (!ok) return error.InvalidBranchName;
    }
}
