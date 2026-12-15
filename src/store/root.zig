//! Append-only JSONL session tree store with atomic `.refs.json` branch pointers.
//! Pure filesystem I/O with zero network or LLM dependencies.

const std = @import("std");
const protocol = @import("protocol");

const log = std.log.scoped(.store);
const Allocator = std.mem.Allocator;

/// Errors returned by session store operations.
pub const Error = error{
    OutOfMemory,
    InvalidSessionId,
    InvalidBranchName,
    BranchExists,
    BranchNotFound,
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

/// Result returned by `Store.recordHeard` when recording a voice heard-boundary.
pub const HeardRecord = struct {
    node_id: []u8,
    heard_bytes: usize,
    content_bytes: usize,
    truncated: bool,

    /// Releases owned `node_id`.
    pub fn deinit(self: *HeardRecord, gpa: Allocator) void {
        gpa.free(self.node_id);
    }
};

/// Maximum number of active linearized sessions retained in `Store`'s LRU cache.
pub const linear_cache_capacity: usize = 8;

const LinearCacheEntry = struct {
    session_id: []u8,
    head_id: []u8,
    owned: OwnedNodes,
    last_used: u64,

    fn deinit(self: *LinearCacheEntry, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.head_id);
        self.owned.deinit();
    }
};

/// Persistent append-only session tree store backed by a directory of
/// `<id>.jsonl` and `<id>.refs.json` files.
pub const Store = struct {
    gpa: Allocator,
    io: std.Io,
    dir_path: []u8,
    id_counter: u64 = 0,
    mu: std.Io.Mutex = .init,
    linear_cache: [linear_cache_capacity]?LinearCacheEntry = @splat(null),
    cache_tick: u64 = 0,
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,

    /// Initializes the store at `dir_path`, creating the directory tree if needed.
    pub fn init(gpa: Allocator, io: std.Io, dir_path: []const u8) Error!Store {
        const owned = gpa.dupe(u8, dir_path) catch return error.OutOfMemory;
        errdefer gpa.free(owned);
        std.Io.Dir.cwd().createDirPath(io, owned) catch return error.IoFailed;
        return .{ .gpa = gpa, .io = io, .dir_path = owned };
    }

    /// Releases store path memory and all cached linearized sessions.
    pub fn deinit(self: *Store) void {
        self.mu.lockUncancelable(self.io);
        for (&self.linear_cache) |*slot| {
            if (slot.*) |*entry| {
                entry.deinit(self.gpa);
                slot.* = null;
            }
        }
        self.mu.unlock(self.io);
        self.gpa.free(self.dir_path);
    }

    /// Counts existing sessions by scanning `*.refs.json` files in `dir_path`.
    pub fn count(self: *const Store) u32 {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);
        var it = dir.iterate();
        var n: u32 = 0;
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".refs.json")) n += 1;
        }
        return n;
    }

    /// Creates a new session with `n0` (`meta`) and `n1` (`system`, pinned) and
    /// writes `<id>.jsonl` + `<id>.refs.json`. Returns allocated session ID (caller frees).
    pub fn createSession(
        self: *Store,
        cwd: []const u8,
        model: []const u8,
        system_prompt: []const u8,
    ) Error![]u8 {
        return self.createSessionWithClientTools(cwd, model, system_prompt, &.{});
    }

    /// Creates a new session with optional frontend `client_tools` pinned in `.refs.json`.
    pub fn createSessionWithClientTools(
        self: *Store,
        cwd: []const u8,
        model: []const u8,
        system_prompt: []const u8,
        client_tools: []const protocol.ClientToolDef,
    ) Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        self.id_counter += 1;
        const sid = self.gpa.print("s-{x}-{d}", .{ @as(u64, @bitCast(now_s)), self.id_counter }) catch return error.OutOfMemory;
        errdefer self.gpa.free(sid);

        const ns = self.gpa.print("tau-{s}-0", .{sid}) catch return error.OutOfMemory;
        defer self.gpa.free(ns);

        try self.appendJsonLine(sid, .{
            .id = "n0",
            .parent = null,
            .ts = now_s,
            .kind = .meta,
            .cwd = cwd,
            .model = model,
            .neutrino_ns = ns,
        }, true);
        try self.appendJsonLine(sid, .{
            .id = "n1",
            .parent = "n0",
            .ts = now_s,
            .kind = .system,
            .content = system_prompt,
        }, false);

        const init_branches = [_]protocol.BranchRef{.{ .name = "main", .head = "n1" }};
        try self.writeRefsAtomic(sid, .{
            .head = "n1",
            .pinned = "n1",
            .active_branch = "main",
            .branches = &init_branches,
            .next_seq = 2,
            .cwd = cwd,
            .model = model,
            .neutrino_ns = ns,
            .created_ts = now_s,
            .client_tools = client_tools,
        });
        return sid;
    }

    /// Appends a new node as a child of the active branch head (or `explicit_parent`),
    /// updates `head` and the active branch pointer atomically, and returns the new node ID.
    pub fn appendNode(
        self: *Store,
        session_id: []const u8,
        template: protocol.SessionNode,
    ) Error![]u8 {
        return self.appendNodeOnBranch(session_id, null, null, template);
    }

    /// Appends a node on `branch_opt` (or active branch), optionally overriding `parent_opt`.
    pub fn appendNodeOnBranch(
        self: *Store,
        session_id: []const u8,
        branch_opt: ?[]const u8,
        parent_opt: ?[]const u8,
        template: protocol.SessionNode,
    ) Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefsUnlocked(session_id);
        defer owned_refs.deinit();

        const target_branch = branch_opt orelse owned_refs.refs.active_branch;
        const base_head = findBranchHead(owned_refs.refs, target_branch) orelse
            (if (branch_opt != null) return error.BranchNotFound else owned_refs.refs.head);

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const node_id = self.gpa.print("n{d}", .{owned_refs.refs.next_seq}) catch return error.OutOfMemory;
        errdefer self.gpa.free(node_id);

        var node = template;
        node.id = node_id;
        node.parent = parent_opt orelse base_head;
        node.ts = if (template.ts != 0) template.ts else now_s;
        try self.appendJsonLine(session_id, node, false);

        const updated_branches = try self.upsertBranchSlice(owned_refs.refs.branches, target_branch, node_id);
        defer self.gpa.free(updated_branches);

        var next_refs = owned_refs.refs;
        next_refs.active_branch = target_branch;
        next_refs.head = node_id;
        next_refs.branches = updated_branches;
        next_refs.next_seq += 1;
        try self.writeRefsAtomic(session_id, next_refs);
        self.invalidateCacheLocked(session_id);
        return node_id;
    }

    /// Creates a named fork branch pointing to the current `head` (zero history copied)
    /// and switches `active_branch` to it. Returns allocated branch name (caller frees).
    pub fn forkBranch(self: *Store, session_id: []const u8, name_opt: ?[]const u8) Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefsUnlocked(session_id);
        defer owned_refs.deinit();

        const bname = if (name_opt) |raw| blk: {
            try validateBranchName(raw);
            break :blk self.gpa.dupe(u8, raw) catch return error.OutOfMemory;
        } else self.gpa.print("fork-{d}", .{owned_refs.refs.branches.len + 1}) catch return error.OutOfMemory;
        errdefer self.gpa.free(bname);

        if (findBranchHead(owned_refs.refs, bname) != null) return error.BranchExists;

        const updated = try self.upsertBranchSlice(owned_refs.refs.branches, bname, owned_refs.refs.head);
        defer self.gpa.free(updated);

        var next_refs = owned_refs.refs;
        next_refs.active_branch = bname;
        next_refs.branches = updated;
        try self.writeRefsAtomic(session_id, next_refs);
        self.invalidateCacheLocked(session_id);
        return bname;
    }

    /// Surgical compaction pointer update: appends a `.compact` node directly under
    /// `refs.pinned` (`n1`), rotates `neutrino_ns`, and moves `head` to the new node.
    /// Caller owns returned `node_id` and `new_ns`.
    pub fn commitCompact(
        self: *Store,
        session_id: []const u8,
        summary_text: []const u8,
    ) Error!struct { node_id: []u8, old_ns: []u8, new_ns: []u8 } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefsUnlocked(session_id);
        defer owned_refs.deinit();

        const old_ns = self.gpa.dupe(u8, owned_refs.refs.neutrino_ns) catch return error.OutOfMemory;
        errdefer self.gpa.free(old_ns);
        const new_ns = self.gpa.print("tau-{s}-{d}", .{ session_id, owned_refs.refs.next_seq }) catch return error.OutOfMemory;
        errdefer self.gpa.free(new_ns);

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const node_id = self.gpa.print("n{d}", .{owned_refs.refs.next_seq}) catch return error.OutOfMemory;
        errdefer self.gpa.free(node_id);

        try self.appendJsonLine(session_id, .{
            .id = node_id,
            .parent = owned_refs.refs.pinned,
            .ts = now_s,
            .kind = .compact,
            .content = summary_text,
            .neutrino_ns = new_ns,
        }, false);

        const updated = try self.upsertBranchSlice(owned_refs.refs.branches, owned_refs.refs.active_branch, node_id);
        defer self.gpa.free(updated);

        var next_refs = owned_refs.refs;
        next_refs.head = node_id;
        next_refs.branches = updated;
        next_refs.neutrino_ns = new_ns;
        next_refs.next_seq += 1;
        try self.writeRefsAtomic(session_id, next_refs);
        self.invalidateCacheLocked(session_id);
        return .{ .node_id = node_id, .old_ns = old_ns, .new_ns = new_ns };
    }

    /// Reads `<session_id>.refs.json` (thread-safe).
    pub fn loadRefs(self: *Store, session_id: []const u8) Error!OwnedRefs {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.loadRefsUnlocked(session_id);
    }

    fn loadRefsUnlocked(self: *const Store, session_id: []const u8) Error!OwnedRefs {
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

    /// Loads every node from `<session_id>.jsonl` in append order (thread-safe).
    pub fn loadAllNodes(self: *Store, session_id: []const u8) Error!OwnedNodes {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.loadAllNodesUnlocked(session_id);
    }

    fn loadAllNodesUnlocked(self: *const Store, session_id: []const u8) Error!OwnedNodes {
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

    /// Walks parent pointers from `refs.head` (or `branch_opt`) back to root in chronological order.
    pub fn linearizeHead(self: *Store, session_id: []const u8) Error!OwnedNodes {
        return self.linearizeBranch(session_id, null);
    }

    /// Walks parent pointers from `branch_opt`'s head (or active `head`) back to root.
    pub fn linearizeBranch(self: *Store, session_id: []const u8, branch_opt: ?[]const u8) Error!OwnedNodes {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsUnlocked(session_id);
        defer owned_refs.deinit();
        const start_head = if (branch_opt) |b|
            findBranchHead(owned_refs.refs, b) orelse return error.BranchNotFound
        else
            owned_refs.refs.head;

        // Fast path: return a cloned snapshot from the bounded LRU cache if
        // `(session_id, start_head)` is already linearized in memory.
        if (self.lookupCacheLocked(session_id, start_head)) |cached_nodes| {
            self.cache_hits += 1;
            return cloneOwnedNodes(self.gpa, cached_nodes) catch return error.OutOfMemory;
        }
        self.cache_misses += 1;

        var all = try self.loadAllNodesUnlocked(session_id);
        errdefer all.deinit();

        const a = all.arena.allocator();
        var by_id: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer by_id.deinit(a);
        for (all.nodes, 0..) |node, idx| {
            by_id.put(a, node.id, idx) catch return error.OutOfMemory;
        }

        var rev: std.ArrayList(protocol.SessionNode) = .empty;
        errdefer rev.deinit(a);
        var cur: ?[]const u8 = start_head;
        var guard: usize = 0;
        while (cur) |cid| : (guard += 1) {
            if (guard > all.nodes.len) return error.CorruptSession;
            const idx = by_id.get(cid) orelse return error.NodeNotFound;
            rev.append(a, all.nodes[idx]) catch return error.OutOfMemory;
            cur = all.nodes[idx].parent;
        }

        std.mem.reverse(protocol.SessionNode, rev.items);

        // Apply append-only `.heard` annotations onto their target `.assistant` nodes
        // in O(N + H) using an arena-backed index map, excluding synthetic `.heard`
        // records from the linearized conversation view.
        var clean: std.ArrayList(protocol.SessionNode) = .empty;
        errdefer clean.deinit(a);
        var clean_idx_by_id: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer clean_idx_by_id.deinit(a);
        for (rev.items) |node| {
            if (node.kind == .heard) {
                if (node.target_node_id) |tid| {
                    if (clean_idx_by_id.get(tid)) |idx| {
                        clean.items[idx].heard_bytes = node.heard_bytes;
                    }
                }
                continue;
            }
            const pos = clean.items.len;
            clean.append(a, node) catch return error.OutOfMemory;
            if (node.kind == .assistant) {
                clean_idx_by_id.put(a, node.id, pos) catch return error.OutOfMemory;
            }
        }

        all.nodes = clean.toOwnedSlice(a) catch return error.OutOfMemory;
        // Best-effort insert into the bounded LRU cache (skip on OOM so reads still succeed).
        self.storeCacheLocked(session_id, start_head, all.nodes);
        return all;
    }

    /// Records a voice **heard-boundary** annotation (`kind = .heard`) on `branch_opt`
    /// (or active branch) for `target_node_id_opt` (or the latest assistant node with
    /// non-empty content). JSONL stays strictly append-only; `linearizeBranch` merges
    /// the latest `heard_bytes` onto the referenced assistant node.
    pub fn recordHeard(
        self: *Store,
        session_id: []const u8,
        branch_opt: ?[]const u8,
        target_node_id_opt: ?[]const u8,
        heard_bytes: usize,
    ) Error!HeardRecord {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefsUnlocked(session_id);
        defer owned_refs.deinit();

        const target_branch = branch_opt orelse owned_refs.refs.active_branch;
        const start_head = if (branch_opt) |b|
            findBranchHead(owned_refs.refs, b) orelse return error.BranchNotFound
        else
            owned_refs.refs.head;

        var all = try self.loadAllNodesUnlocked(session_id);
        defer all.deinit();

        const a = all.arena.allocator();
        var by_id: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer by_id.deinit(a);
        for (all.nodes, 0..) |node, idx| {
            by_id.put(a, node.id, idx) catch return error.OutOfMemory;
        }

        var found_target: ?protocol.SessionNode = null;
        var cur: ?[]const u8 = start_head;
        var guard: usize = 0;
        while (cur) |cid| : (guard += 1) {
            if (guard > all.nodes.len) return error.CorruptSession;
            const idx = by_id.get(cid) orelse return error.NodeNotFound;
            const n = all.nodes[idx];
            if (target_node_id_opt) |want| {
                if (std.mem.eql(u8, n.id, want) and n.kind == .assistant) {
                    found_target = n;
                    break;
                }
            } else if (n.kind == .assistant and n.content != null and n.content.?.len > 0) {
                found_target = n;
                break;
            }
            cur = n.parent;
        }

        const target = found_target orelse return error.NodeNotFound;
        const content = target.content orelse "";
        const clamped = protocol.clampUtf8Boundary(content, heard_bytes);

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const ann_id = self.gpa.print("n{d}", .{owned_refs.refs.next_seq}) catch return error.OutOfMemory;
        defer self.gpa.free(ann_id);

        try self.appendJsonLine(session_id, .{
            .id = ann_id,
            .parent = start_head,
            .ts = now_s,
            .kind = .heard,
            .target_node_id = target.id,
            .heard_bytes = clamped,
        }, false);

        const updated_branches = try self.upsertBranchSlice(owned_refs.refs.branches, target_branch, ann_id);
        defer self.gpa.free(updated_branches);

        var next_refs = owned_refs.refs;
        next_refs.active_branch = target_branch;
        next_refs.head = ann_id;
        next_refs.branches = updated_branches;
        next_refs.next_seq += 1;
        try self.writeRefsAtomic(session_id, next_refs);
        self.invalidateCacheLocked(session_id);

        return .{
            .node_id = self.gpa.dupe(u8, target.id) catch return error.OutOfMemory,
            .heard_bytes = clamped,
            .content_bytes = content.len,
            .truncated = clamped < content.len,
        };
    }

    /// Moves the active branch's `head` pointer to `target_node_id` without deleting history.
    pub fn rollback(self: *Store, session_id: []const u8, target_node_id: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try validateSessionId(session_id);
        var owned_refs = try self.loadRefsUnlocked(session_id);
        defer owned_refs.deinit();
        var all = try self.loadAllNodesUnlocked(session_id);
        defer all.deinit();

        var found = false;
        for (all.nodes) |node| {
            if (std.mem.eql(u8, node.id, target_node_id)) {
                found = true;
                break;
            }
        }
        if (!found) return error.NodeNotFound;

        const updated = try self.upsertBranchSlice(owned_refs.refs.branches, owned_refs.refs.active_branch, target_node_id);
        defer self.gpa.free(updated);

        var next_refs = owned_refs.refs;
        next_refs.head = target_node_id;
        next_refs.branches = updated;
        try self.writeRefsAtomic(session_id, next_refs);
        self.invalidateCacheLocked(session_id);
    }

    /// Lists summaries for all stored sessions sorted by `created_ts` descending.
    pub fn listSessions(self: *Store) Error!OwnedSummaries {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir_path, .{ .iterate = true }) catch return error.IoFailed;
        defer dir.close(self.io);

        var list: std.ArrayList(protocol.SessionSummary) = .empty;
        errdefer list.deinit(a);
        var it = dir.iterate();
        while (it.next(self.io) catch return error.IoFailed) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".refs.json")) continue;
            const sid = entry.name[0 .. entry.name.len - ".refs.json".len];
            var owned_refs = self.loadRefsUnlocked(sid) catch continue;
            defer owned_refs.deinit();

            list.append(a, .{
                .id = a.dupe(u8, sid) catch return error.OutOfMemory,
                .cwd = a.dupe(u8, owned_refs.refs.cwd) catch return error.OutOfMemory,
                .model = a.dupe(u8, owned_refs.refs.model) catch return error.OutOfMemory,
                .head = a.dupe(u8, owned_refs.refs.head) catch return error.OutOfMemory,
                .branch = a.dupe(u8, owned_refs.refs.active_branch) catch return error.OutOfMemory,
                .node_count = owned_refs.refs.next_seq,
                .created_ts = owned_refs.refs.created_ts,
            }) catch return error.OutOfMemory;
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
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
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
        self.invalidateCacheLocked(session_id);
    }

    fn invalidateCacheLocked(self: *Store, session_id: []const u8) void {
        for (&self.linear_cache) |*slot| {
            if (slot.*) |*entry| {
                if (std.mem.eql(u8, entry.session_id, session_id)) {
                    entry.deinit(self.gpa);
                    slot.* = null;
                }
            }
        }
    }

    fn lookupCacheLocked(self: *Store, session_id: []const u8, head_id: []const u8) ?[]const protocol.SessionNode {
        for (&self.linear_cache) |*slot| {
            if (slot.*) |*entry| {
                if (std.mem.eql(u8, entry.session_id, session_id) and std.mem.eql(u8, entry.head_id, head_id)) {
                    self.cache_tick += 1;
                    entry.last_used = self.cache_tick;
                    return entry.owned.nodes;
                }
            }
        }
        return null;
    }

    fn storeCacheLocked(self: *Store, session_id: []const u8, head_id: []const u8, nodes: []const protocol.SessionNode) void {
        var cloned = cloneOwnedNodes(self.gpa, nodes) catch return;
        const sid_copy = self.gpa.dupe(u8, session_id) catch {
            cloned.deinit();
            return;
        };
        const head_copy = self.gpa.dupe(u8, head_id) catch {
            self.gpa.free(sid_copy);
            cloned.deinit();
            return;
        };

        var target_idx: usize = 0;
        var oldest_tick: u64 = std.math.maxInt(u64);
        for (self.linear_cache, 0..) |slot_opt, i| {
            if (slot_opt == null) {
                target_idx = i;
                break;
            }
            const entry = slot_opt.?;
            if (std.mem.eql(u8, entry.session_id, session_id)) {
                target_idx = i;
                break;
            }
            if (entry.last_used < oldest_tick) {
                oldest_tick = entry.last_used;
                target_idx = i;
            }
        }
        if (self.linear_cache[target_idx]) |*old| {
            old.deinit(self.gpa);
        }
        self.cache_tick += 1;
        self.linear_cache[target_idx] = .{
            .session_id = sid_copy,
            .head_id = head_copy,
            .owned = cloned,
            .last_used = self.cache_tick,
        };
    }

    fn upsertBranchSlice(
        self: *const Store,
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
        const out = try self.gpa.alloc(protocol.BranchRef, existing.len + @intFromBool(!found));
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

        const body = std.json.Stringify.valueAlloc(self.gpa, refs, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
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

fn findBranchHead(refs: protocol.SessionRefs, name: []const u8) ?[]const u8 {
    for (refs.branches) |b| {
        if (std.mem.eql(u8, b.name, name)) return b.head;
    }
    return null;
}

fn validateSessionId(sid: []const u8) Error!void {
    if (sid.len == 0 or sid.len > 64) return error.InvalidSessionId;
    for (sid) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return error.InvalidSessionId;
    }
}

fn validateBranchName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 48) return error.InvalidBranchName;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '/';
        if (!ok) return error.InvalidBranchName;
    }
}

test "Store supports forkBranch, independent branches, rollback, and surgical commitCompact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_dir = "/tmp/tau-m2-store-test";
    try std.Io.Dir.cwd().deleteTree(io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var st = try Store.init(gpa, io, test_dir);
    defer st.deinit();

    const sid = try st.createSession("/tmp", "qwen4-35b-a3b", "You are tau.");
    defer gpa.free(sid);

    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "Base prompt" });
    defer gpa.free(n2);

    // Fork into branch "exp" and add a node there; main stays at n2.
    const bname = try st.forkBranch(sid, "exp");
    defer gpa.free(bname);
    const n3 = try st.appendNodeOnBranch(sid, "exp", null, .{ .id = "", .kind = .assistant, .content = "Exp reply" });
    defer gpa.free(n3);

    var main_lin = try st.linearizeBranch(sid, "main");
    defer main_lin.deinit();
    try std.testing.expectEqual(@as(usize, 3), main_lin.nodes.len);
    try std.testing.expectEqualStrings("n2", main_lin.nodes[2].id);

    var exp_lin = try st.linearizeBranch(sid, "exp");
    defer exp_lin.deinit();
    try std.testing.expectEqual(@as(usize, 4), exp_lin.nodes.len);
    try std.testing.expectEqualStrings("n3", exp_lin.nodes[3].id);

    // Surgical compact rewinds directly onto pinned n1 and rotates namespace!
    const cmp = try st.commitCompact(sid, "Compacted summary.");
    defer gpa.free(cmp.node_id);
    defer gpa.free(cmp.old_ns);
    defer gpa.free(cmp.new_ns);
    try std.testing.expect(!std.mem.eql(u8, cmp.old_ns, cmp.new_ns));

    var after_cmp = try st.linearizeHead(sid);
    defer after_cmp.deinit();
    try std.testing.expectEqual(@as(usize, 3), after_cmp.nodes.len);
    try std.testing.expectEqualStrings("n1", after_cmp.nodes[1].id);
    try std.testing.expectEqual(protocol.NodeKind.compact, after_cmp.nodes[2].kind);
}

test "Store.recordHeard appends heard-boundary annotations and merges on linearizeHead" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_dir = "/tmp/tau-voice-heard-store-test";
    try std.Io.Dir.cwd().deleteTree(io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var st = try Store.init(gpa, io, test_dir);
    defer st.deinit();

    const sid = try st.createSession("/tmp", "qwen4-35b-a3b", "Voice persona");
    defer gpa.free(sid);

    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "Parle moi de Zig" });
    defer gpa.free(n2);
    const reply = "Zig est un langage syst\xc3\xa8me rapide.";
    const n3 = try st.appendNode(sid, .{ .id = "", .kind = .assistant, .content = reply });
    defer gpa.free(n3);

    // Byte 24 lands inside 'è' (0xC3 at 23, 0xA8 at 24) -> clamps to 23.
    var rec = try st.recordHeard(sid, null, null, 24);
    defer rec.deinit(gpa);
    try std.testing.expectEqualStrings("n3", rec.node_id);
    try std.testing.expectEqual(@as(usize, 23), rec.heard_bytes);
    try std.testing.expect(rec.truncated);

    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    // Synthetic `.heard` node is merged onto n3 and excluded from linearized conversation!
    try std.testing.expectEqual(@as(usize, 4), lin.nodes.len);
    try std.testing.expectEqualStrings("n3", lin.nodes[3].id);
    try std.testing.expectEqual(@as(?usize, 23), lin.nodes[3].heard_bytes);
}

fn cloneOwnedNodes(gpa: Allocator, src: []const protocol.SessionNode) Allocator.Error!OwnedNodes {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const out = try a.alloc(protocol.SessionNode, src.len);
    for (src, 0..) |n, i| {
        const imgs = try a.alloc([]const u8, n.images.len);
        for (n.images, 0..) |img, j| imgs[j] = try a.dupe(u8, img);

        const calls = try a.alloc(protocol.ToolCall, n.tool_calls.len);
        for (n.tool_calls, 0..) |tc, j| {
            calls[j] = .{
                .id = try a.dupe(u8, tc.id),
                .name = try a.dupe(u8, tc.name),
                .arguments = try a.dupe(u8, tc.arguments),
            };
        }

        out[i] = .{
            .id = try a.dupe(u8, n.id),
            .parent = if (n.parent) |p| try a.dupe(u8, p) else null,
            .ts = n.ts,
            .kind = n.kind,
            .content = if (n.content) |c| try a.dupe(u8, c) else null,
            .reasoning = if (n.reasoning) |r| try a.dupe(u8, r) else null,
            .images = imgs,
            .tool_calls = calls,
            .call_id = if (n.call_id) |c| try a.dupe(u8, c) else null,
            .tool_name = if (n.tool_name) |t| try a.dupe(u8, t) else null,
            .exit_code = n.exit_code,
            .cwd = if (n.cwd) |c| try a.dupe(u8, c) else null,
            .model = if (n.model) |m| try a.dupe(u8, m) else null,
            .neutrino_ns = if (n.neutrino_ns) |ns| try a.dupe(u8, ns) else null,
            .heard_bytes = n.heard_bytes,
            .target_node_id = if (n.target_node_id) |t| try a.dupe(u8, t) else null,
        };
    }
    return .{ .arena = arena, .nodes = out };
}

test "Store bounded LRU cache hits on repeat reads, invalidates on mutations & evicts cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var st = try Store.init(gpa, io, tmp_path);
    defer st.deinit();

    // Create 10 sessions (> linear_cache_capacity=8) to exercise LRU eviction.
    var sids: [10][]u8 = undefined;
    var created: usize = 0;
    defer for (sids[0..created]) |s| gpa.free(s);
    for (0..10) |i| {
        sids[i] = try st.createSession(tmp_path, "mock-model", "sys");
        created = i + 1;
        var lin = try st.linearizeHead(sids[i]);
        lin.deinit();
    }
    try std.testing.expectEqual(@as(u64, 10), st.cache_misses);
    try std.testing.expectEqual(@as(u64, 0), st.cache_hits);

    // Most recent session must hit cache.
    var hit1 = try st.linearizeHead(sids[9]);
    defer hit1.deinit();
    try std.testing.expectEqual(@as(u64, 1), st.cache_hits);
    try std.testing.expectEqual(@as(usize, 2), hit1.nodes.len);

    // Appending a node invalidates cache -> next read is a miss with 3 nodes.
    const user_node_id = try st.appendNode(sids[9], .{ .id = "", .kind = .user, .content = "hi" });
    defer gpa.free(user_node_id);
    var after_append = try st.linearizeHead(sids[9]);
    defer after_append.deinit();
    try std.testing.expectEqual(@as(u64, 11), st.cache_misses);
    try std.testing.expectEqual(@as(usize, 3), after_append.nodes.len);

    // Repeat read hits cache again.
    var hit2 = try st.linearizeHead(sids[9]);
    defer hit2.deinit();
    try std.testing.expectEqual(@as(u64, 2), st.cache_hits);

    // Deleting a cached session invalidates & frees its cache slot cleanly.
    try st.deleteSession(sids[9]);
}

test {
    _ = @import("qa_test.zig");
}
