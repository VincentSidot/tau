//! Append-only JSONL session tree store with atomic `.refs.json` pointers.
//! Pure filesystem I/O with zero network or LLM dependencies.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Errors returned by session store operations.
pub const Error = error{
    OutOfMemory,
    InvalidSessionId,
    SessionNotFound,
    NodeNotFound,
    CorruptSession,
    IoFailed,
};

/// Arena-owned list of session nodes parsed from a `.jsonl` file.
pub const OwnedNodes = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []protocol.SessionNode,

    /// Releases all parsed node strings and slices.
    pub fn deinit(self: *OwnedNodes) void {
        self.arena.deinit();
    }
};

/// Arena-owned list of session summaries returned by `Store.listSessions`.
pub const OwnedSummaries = struct {
    arena: std.heap.ArenaAllocator,
    items: []protocol.SessionSummary,

    /// Releases all summary strings and slice storage.
    pub fn deinit(self: *OwnedSummaries) void {
        self.arena.deinit();
    }
};

/// Arena-owned session refs snapshot.
pub const OwnedRefs = struct {
    arena: std.heap.ArenaAllocator,
    refs: protocol.SessionRefs,

    /// Releases parsed ref strings.
    pub fn deinit(self: *OwnedRefs) void {
        self.arena.deinit();
    }
};

/// Persistent append-only session tree store backed by a directory of
/// `<id>.jsonl` and `<id>.refs.json` files.
pub const Store = struct {
    gpa: Allocator,
    io: std.Io,
    dir_path: []u8,
    id_counter: u64 = 0,

    /// Initializes the store at `dir_path`, creating the directory tree if needed.
    pub fn init(gpa: Allocator, io: std.Io, dir_path: []const u8) Error!Store {
        const owned = gpa.dupe(u8, dir_path) catch return error.OutOfMemory;
        errdefer gpa.free(owned);
        std.Io.Dir.cwd().createDirPath(io, owned) catch return error.IoFailed;
        return .{
            .gpa = gpa,
            .io = io,
            .dir_path = owned,
        };
    }

    /// Releases store path memory.
    pub fn deinit(self: *Store) void {
        self.gpa.free(self.dir_path);
    }

    /// Counts existing sessions by scanning `*.refs.json` files in `dir_path`.
    pub fn count(self: *const Store) u32 {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);
        var it = dir.iterate();
        var n: u32 = 0;
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".refs.json")) {
                n += 1;
            }
        }
        return n;
    }

    /// Creates a new session with `n0` (`meta`) and `n1` (`system`, pinned) and
    /// writes `<id>.jsonl` + `<id>.refs.json`. Caller owns returned `id` inside `OwnedRefs`
    /// or can use `getSummary`. Returns the newly allocated session ID (caller frees).
    pub fn createSession(
        self: *Store,
        cwd: []const u8,
        model: []const u8,
        system_prompt: []const u8,
    ) Error![]u8 {
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        self.id_counter += 1;
        const sid = self.gpa.print("s-{x}-{d}", .{ @as(u64, @bitCast(now_s)), self.id_counter }) catch return error.OutOfMemory;
        errdefer self.gpa.free(sid);

        const ns = self.gpa.print("tau-{s}", .{sid}) catch return error.OutOfMemory;
        defer self.gpa.free(ns);

        const meta_node: protocol.SessionNode = .{
            .id = "n0",
            .parent = null,
            .ts = now_s,
            .kind = .meta,
            .cwd = cwd,
            .model = model,
            .neutrino_ns = ns,
        };
        const sys_node: protocol.SessionNode = .{
            .id = "n1",
            .parent = "n0",
            .ts = now_s,
            .kind = .system,
            .content = system_prompt,
        };

        try self.appendJsonLine(sid, meta_node, true);
        try self.appendJsonLine(sid, sys_node, false);

        const refs: protocol.SessionRefs = .{
            .head = "n1",
            .pinned = "n1",
            .next_seq = 2,
            .cwd = cwd,
            .model = model,
            .neutrino_ns = ns,
            .created_ts = now_s,
        };
        try self.writeRefsAtomic(sid, refs);
        return sid;
    }

    /// Appends a new node as a child of the session's current `head`, advances
    /// `head` atomically, and returns the allocated node ID (caller frees).
    pub fn appendNode(
        self: *Store,
        session_id: []const u8,
        template: protocol.SessionNode,
    ) Error![]u8 {
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefs(session_id);
        defer owned_refs.deinit();

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const node_id = self.gpa.print("n{d}", .{owned_refs.refs.next_seq}) catch return error.OutOfMemory;
        errdefer self.gpa.free(node_id);

        var node = template;
        node.id = node_id;
        node.parent = owned_refs.refs.head;
        node.ts = if (template.ts != 0) template.ts else now_s;

        try self.appendJsonLine(session_id, node, false);

        var next_refs = owned_refs.refs;
        next_refs.head = node_id;
        next_refs.next_seq += 1;
        try self.writeRefsAtomic(session_id, next_refs);
        return node_id;
    }

    /// Reads `<session_id>.refs.json`.
    pub fn loadRefs(self: *const Store, session_id: []const u8) Error!OwnedRefs {
        try validateSessionId(session_id);
        const path = self.refsPath(session_id) catch return error.OutOfMemory;
        defer self.gpa.free(path);

        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer self.gpa.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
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

    /// Loads every node from `<session_id>.jsonl` in append order.
    pub fn loadAllNodes(self: *const Store, session_id: []const u8) Error!OwnedNodes {
        try validateSessionId(session_id);
        const path = self.jsonlPath(session_id) catch return error.OutOfMemory;
        defer self.gpa.free(path);

        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 << 20)) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer self.gpa.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var list: std.ArrayList(protocol.SessionNode) = .empty;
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

    /// Walks parent pointers from `refs.head` back to the root and returns the
    /// active branch nodes in chronological order (`[n0, n1, ..., head]`).
    pub fn linearizeHead(self: *const Store, session_id: []const u8) Error!OwnedNodes {
        var owned_refs = try self.loadRefs(session_id);
        defer owned_refs.deinit();
        var all = try self.loadAllNodes(session_id);
        errdefer all.deinit();

        const a = all.arena.allocator();
        var by_id = std.StringHashMap(usize).init(self.gpa);
        defer by_id.deinit();
        for (all.nodes, 0..) |node, idx| {
            by_id.put(node.id, idx) catch return error.OutOfMemory;
        }

        var rev: std.ArrayList(protocol.SessionNode) = .empty;
        var cur: ?[]const u8 = owned_refs.refs.head;
        var guard: usize = 0;
        while (cur) |cid| : (guard += 1) {
            if (guard > all.nodes.len) return error.CorruptSession;
            const idx = by_id.get(cid) orelse return error.NodeNotFound;
            rev.append(a, all.nodes[idx]) catch return error.OutOfMemory;
            cur = all.nodes[idx].parent;
        }

        std.mem.reverse(protocol.SessionNode, rev.items);
        all.nodes = rev.toOwnedSlice(a) catch return error.OutOfMemory;
        return all;
    }

    /// Moves the session's `head` pointer to `target_node_id` without deleting
    /// any history (tree-structured rollback).
    pub fn rollback(self: *Store, session_id: []const u8, target_node_id: []const u8) Error!void {
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefs(session_id);
        defer owned_refs.deinit();
        var all = try self.loadAllNodes(session_id);
        defer all.deinit();

        var found = false;
        for (all.nodes) |node| {
            if (std.mem.eql(u8, node.id, target_node_id)) {
                found = true;
                break;
            }
        }
        if (!found) return error.NodeNotFound;

        var next_refs = owned_refs.refs;
        next_refs.head = target_node_id;
        try self.writeRefsAtomic(session_id, next_refs);
    }

    /// Lists summaries for all stored sessions sorted by `created_ts` descending.
    pub fn listSessions(self: *const Store) Error!OwnedSummaries {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir_path, .{ .iterate = true }) catch return error.IoFailed;
        defer dir.close(self.io);

        var list: std.ArrayList(protocol.SessionSummary) = .empty;
        var it = dir.iterate();
        while (it.next(self.io) catch return error.IoFailed) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".refs.json")) continue;
            const sid = entry.name[0 .. entry.name.len - ".refs.json".len];
            var owned_refs = self.loadRefs(sid) catch continue;
            defer owned_refs.deinit();

            const summary: protocol.SessionSummary = .{
                .id = a.dupe(u8, sid) catch return error.OutOfMemory,
                .cwd = a.dupe(u8, owned_refs.refs.cwd) catch return error.OutOfMemory,
                .model = a.dupe(u8, owned_refs.refs.model) catch return error.OutOfMemory,
                .head = a.dupe(u8, owned_refs.refs.head) catch return error.OutOfMemory,
                .node_count = owned_refs.refs.next_seq,
                .created_ts = owned_refs.refs.created_ts,
            };
            list.append(a, summary) catch return error.OutOfMemory;
        }

        const slice = list.toOwnedSlice(a) catch return error.OutOfMemory;
        std.mem.sort(protocol.SessionSummary, slice, {}, struct {
            fn lessThan(_: void, lhs: protocol.SessionSummary, rhs: protocol.SessionSummary) bool {
                return lhs.created_ts > rhs.created_ts;
            }
        }.lessThan);
        return .{ .arena = arena, .items = slice };
    }

    /// Removes both `<session_id>.jsonl` and `<session_id>.refs.json`.
    pub fn deleteSession(self: *Store, session_id: []const u8) Error!void {
        try validateSessionId(session_id);
        const rpath = self.refsPath(session_id) catch return error.OutOfMemory;
        defer self.gpa.free(rpath);
        const jpath = self.jsonlPath(session_id) catch return error.OutOfMemory;
        defer self.gpa.free(jpath);

        std.Io.Dir.cwd().deleteFile(self.io, rpath) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return error.IoFailed,
        };
        std.Io.Dir.cwd().deleteFile(self.io, jpath) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return error.IoFailed,
        };
    }

    fn jsonlPath(self: *const Store, sid: []const u8) Allocator.Error![]u8 {
        return self.gpa.print("{s}/{s}.jsonl", .{ self.dir_path, sid });
    }

    fn refsPath(self: *const Store, sid: []const u8) Allocator.Error![]u8 {
        return self.gpa.print("{s}/{s}.refs.json", .{ self.dir_path, sid });
    }

    fn appendJsonLine(self: *Store, sid: []const u8, node: protocol.SessionNode, create_new: bool) Error!void {
        const path = self.jsonlPath(sid) catch return error.OutOfMemory;
        defer self.gpa.free(path);

        const line = std.json.Stringify.valueAlloc(self.gpa, node, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
        defer self.gpa.free(line);

        var file = if (create_new)
            std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true }) catch return error.IoFailed
        else
            std.Io.Dir.cwd().openFile(self.io, path, .{ .mode = .write_only }) catch |err| switch (err) {
                error.FileNotFound => return error.SessionNotFound,
                else => return error.IoFailed,
            };
        defer file.close(self.io);

        const stat = file.stat(self.io) catch return error.IoFailed;
        file.writePositionalAll(self.io, line, stat.size) catch return error.IoFailed;
        file.writePositionalAll(self.io, "\n", stat.size + line.len) catch return error.IoFailed;
    }

    fn writeRefsAtomic(self: *Store, sid: []const u8, refs: protocol.SessionRefs) Error!void {
        const final_path = self.refsPath(sid) catch return error.OutOfMemory;
        defer self.gpa.free(final_path);
        const tmp_path = self.gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
        defer self.gpa.free(tmp_path);

        const body = std.json.Stringify.valueAlloc(self.gpa, refs, .{}) catch return error.OutOfMemory;
        defer self.gpa.free(body);

        {
            var f = std.Io.Dir.cwd().createFile(self.io, tmp_path, .{ .truncate = true }) catch return error.IoFailed;
            defer f.close(self.io);
            var wbuf: [1024]u8 = undefined;
            var w = f.writer(self.io, &wbuf);
            w.interface.writeAll(body) catch return error.IoFailed;
            w.interface.writeAll("\n") catch return error.IoFailed;
            w.interface.flush() catch return error.IoFailed;
        }
        std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, self.io) catch return error.IoFailed;
    }
};

fn validateSessionId(sid: []const u8) Error!void {
    if (sid.len == 0 or sid.len > 64) return error.InvalidSessionId;
    for (sid) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return error.InvalidSessionId;
    }
}

test "Store create, append, rollback, branch linearize, list, and delete" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_dir = "/tmp/tau-m1-store-test";
    try std.Io.Dir.cwd().deleteTree(io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch |err| {
        std.log.warn("cleanup failed: {t}", .{err});
    };

    var st = try Store.init(gpa, io, test_dir);
    defer st.deinit();
    try std.testing.expectEqual(@as(u32, 0), st.count());

    const sid = try st.createSession("/tmp", "qwen4-35b-a3b", "You are tau.");
    defer gpa.free(sid);
    try std.testing.expectEqual(@as(u32, 1), st.count());

    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "Hello" });
    defer gpa.free(n2);
    try std.testing.expectEqualStrings("n2", n2);

    const n3 = try st.appendNode(sid, .{ .id = "", .kind = .assistant, .content = "Hi there" });
    defer gpa.free(n3);

    // Rollback to n2 and append an alternative assistant branch n4!
    try st.rollback(sid, n2);
    const n4 = try st.appendNode(sid, .{ .id = "", .kind = .assistant, .content = "Alternative reply" });
    defer gpa.free(n4);
    try std.testing.expectEqualStrings("n4", n4);

    // Linearized head must follow n0 -> n1 -> n2 -> n4 (skipping rolled-back n3), while all 5 nodes remain in jsonl.
    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 4), lin.nodes.len);
    try std.testing.expectEqualStrings("n4", lin.nodes[3].id);
    try std.testing.expectEqualStrings("Alternative reply", lin.nodes[3].content.?);

    var all = try st.loadAllNodes(sid);
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 5), all.nodes.len);

    var list = try st.listSessions();
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqualStrings(sid, list.items[0].id);

    try st.deleteSession(sid);
    try std.testing.expectEqual(@as(u32, 0), st.count());
}
