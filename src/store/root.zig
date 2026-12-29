//! Append-only JSONL session tree store with atomic `.refs.json` branch pointers.
//! Pure filesystem I/O with zero network or LLM dependencies.

const std = @import("std");
const protocol = @import("protocol");
const cache_mod = @import("cache.zig");
/// In-memory store for `--private` (`p-*`) sessions, media, and artifacts (`#91`).
pub const mem = @import("mem.zig");
const mem_mod = mem;
const store_io = @import("io.zig");
/// Sidecar content-addressed media storage for session images (`#31`).
pub const media = @import("media.zig");
/// Encrypted-at-rest session vault crypto & key-slot manager (`#32`).
pub const vault = @import("vault.zig");
/// Encrypted session file I/O & atomic migration helpers (`#32`).
pub const vault_io = @import("vault_io.zig");
/// Session metadata patch, filter, and summary cache helpers (`#49`).
pub const meta = @import("meta.zig");
/// Vault-aware & RAM-backed per-session image artifact store (`#53`).
pub const artifacts = @import("artifacts.zig");

const Allocator = std.mem.Allocator;

/// Maximum number of active linearized sessions retained in `Store`'s LRU cache.
pub const linear_cache_capacity = cache_mod.linear_cache_capacity;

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
    VaultLocked,
    VaultNotInitialized,
    VaultAlreadyInitialized,
    InvalidPassphrase,
    SlotNotFound,
    LastSlotCannotDelete,
    ArtifactQuotaExceeded,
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

/// Persistent append-only session tree store backed by a directory of
/// `<id>.jsonl` and `<id>.refs.json` files.
pub const Store = struct {
    gpa: Allocator,
    io: std.Io,
    dir_path: []u8,
    id_counter: u64 = 0,
    mu: std.Io.Mutex = .init,
    cache: cache_mod.LinearCache = .{},
    mem: mem_mod.MemStore = .{},
    vault: vault.Vault = .{},
    summary_cache: meta.SummaryCache = .{},
    healed_ts: meta.HealedSet = .{},
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,

    /// Initializes the store at `dir_path`, creating the directory tree if needed.
    pub fn init(gpa: Allocator, io: std.Io, dir_path: []const u8) Error!Store {
        const owned = gpa.dupe(u8, dir_path) catch return error.OutOfMemory;
        errdefer gpa.free(owned);
        std.Io.Dir.cwd().createDirPath(io, owned) catch return error.IoFailed;
        const v = try vault.Vault.probe(gpa, io, owned);
        return .{ .gpa = gpa, .io = io, .dir_path = owned, .vault = v, .mem = .{ .io = io } };
    }

    /// Releases store path memory, cached sessions, and securely zeroizes all vault keys.
    pub fn deinit(self: *Store) void {
        self.mu.lockUncancelable(self.io);
        self.summary_cache.invalidate();
        self.healed_ts.deinit(self.gpa);
        self.cache.deinit(self.gpa);
        self.mem.deinit(self.gpa);
        self.vault.deinit(self.gpa);
        self.mu.unlock(self.io);
        self.gpa.free(self.dir_path);
    }

    /// Counts existing sessions by scanning `*.refs.json` and `*.refs.json.enc` files in `dir_path`.
    pub fn count(self: *const Store) u32 {
        const c = self.sessionCountsByEncryption();
        return c.encrypted + c.plain;
    }

    /// Counts encrypted vs cleartext on-disk sessions without requiring the vault to be unlocked.
    pub fn sessionCountsByEncryption(self: *const Store) struct { encrypted: u32, plain: u32 } {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir_path, .{ .iterate = true }) catch return .{ .encrypted = 0, .plain = 0 };
        defer dir.close(self.io);
        var it = dir.iterate();
        var enc: u32 = 0;
        var plain: u32 = 0;
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.endsWith(u8, entry.name, ".refs.json.enc")) {
                enc += 1;
            } else if (std.mem.endsWith(u8, entry.name, ".refs.json")) {
                plain += 1;
            }
        }
        return .{ .encrypted = enc, .plain = plain };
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
        return self.createSessionOpts(cwd, model, system_prompt, client_tools, false);
    }

    /// Creates a new session — persisted on disk (`s-...`) or strictly RAM-only (`p-...`, zero disk I/O) when `private == true`.
    pub fn createSessionOpts(
        self: *Store,
        cwd: []const u8,
        model: []const u8,
        system_prompt: []const u8,
        client_tools: []const protocol.ClientToolDef,
        private: bool,
    ) Error![]u8 {
        return self.createSessionWithMode(cwd, model, system_prompt, client_tools, if (private) .private else null);
    }

    /// Creates a new session with explicit privacy mode (`encrypted`, `private`, or `plain`).
    /// When `mode_opt == null`, defaults to `.encrypted` once a vault is initialized, else `.plain`.
    pub fn createSessionWithMode(
        self: *Store,
        cwd: []const u8,
        model: []const u8,
        system_prompt: []const u8,
        client_tools: []const protocol.ClientToolDef,
        mode_opt: ?protocol.vault.SessionMode,
    ) Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const mode: protocol.vault.SessionMode = mode_opt orelse (if (self.vault.initialized) .encrypted else .plain);
        if (mode == .encrypted) {
            if (!self.vault.initialized) return error.VaultNotInitialized;
            if (!self.vault.unlocked) return error.VaultLocked;
        }
        const private = mode == .private;
        const encrypted = mode == .encrypted;

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        self.id_counter += 1;
        const prefix: []const u8 = if (private) "p" else "s";
        const sid = self.gpa.print("{s}-{x}-{d}", .{ prefix, @as(u64, @bitCast(now_s)), self.id_counter }) catch return error.OutOfMemory;
        errdefer self.gpa.free(sid);

        const ns = self.gpa.print("tau-{s}-0", .{sid}) catch return error.OutOfMemory;
        defer self.gpa.free(ns);

        if (private) {
            try self.mem.create(self.gpa, sid);
        }
        errdefer if (private) {
            _ = self.mem.delete(self.gpa, sid);
        };

        const dek_opt: ?[vault.key_len]u8 = if (encrypted)
            try vault_io.createSessionDek(&self.vault, self.gpa, self.io, sid)
        else
            null;
        errdefer if (encrypted) self.vault.evictDek(self.gpa, sid);

        const n0: protocol.SessionNode = .{
            .id = "n0",
            .parent = null,
            .ts = now_s,
            .kind = .meta,
            .cwd = cwd,
            .model = model,
            .neutrino_ns = ns,
        };
        const n1: protocol.SessionNode = .{
            .id = "n1",
            .parent = "n0",
            .ts = now_s,
            .kind = .system,
            .content = system_prompt,
        };

        if (dek_opt) |dek| {
            try vault_io.appendEncryptedNode(self.gpa, self.io, self.dir_path, sid, dek, 0, n0, true);
            try vault_io.appendEncryptedNode(self.gpa, self.io, self.dir_path, sid, dek, 1, n1, false);
        } else {
            try self.appendJsonLineLocked(sid, 0, n0, true);
            try self.appendJsonLineLocked(sid, 1, n1, false);
        }

        const init_branches = [_]protocol.BranchRef{.{ .name = "main", .head = "n1" }};
        const refs: protocol.SessionRefs = .{
            .head = "n1",
            .pinned = "n1",
            .active_branch = "main",
            .branches = &init_branches,
            .next_seq = 2,
            .cwd = cwd,
            .model = model,
            .neutrino_ns = ns,
            .created_ts = now_s,
            .updated_ts = now_s,
            .client_tools = client_tools,
        };
        if (dek_opt) |dek| {
            try vault_io.writeEncryptedRefsAtomic(&self.vault, self.gpa, self.io, self.dir_path, sid, dek, refs);
        } else {
            try self.writeRefsLocked(sid, refs);
        }
        self.healed_ts.mark(self.gpa, sid);
        self.summary_cache.invalidate();
        return sid;
    }

    fn loadRefsLocked(self: *Store, session_id: []const u8) Error!OwnedRefs {
        var owned = if (protocol.isPrivateSessionId(session_id))
            try self.mem.loadRefs(self.gpa, session_id)
        else blk: {
            try store_io.validateSessionId(session_id);
            if (try vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id)) {
                break :blk try vault_io.loadEncryptedRefsFile(&self.vault, self.gpa, self.io, self.dir_path, session_id);
            }
            break :blk try store_io.loadRefsFile(self.gpa, self.io, self.dir_path, session_id);
        };
        errdefer owned.deinit();
        self.healUpdatedTsOnceLocked(session_id, &owned.refs);
        return owned;
    }

    fn healUpdatedTsOnceLocked(self: *Store, session_id: []const u8, refs: *protocol.SessionRefs) void {
        if (self.healed_ts.contains(session_id)) return;
        self.healed_ts.mark(self.gpa, session_id);
        var all = self.loadAllNodesLocked(session_id) catch return;
        defer all.deinit();
        const true_ts = meta.lastNodeTs(all.nodes, refs.created_ts);
        if (refs.updated_ts == null or refs.updated_ts.? != true_ts) {
            refs.updated_ts = true_ts;
            self.writeRefsLocked(session_id, refs.*) catch return;
        }
    }

    fn loadAllNodesLocked(self: *Store, session_id: []const u8) Error!OwnedNodes {
        if (protocol.isPrivateSessionId(session_id)) {
            return self.mem.loadAllNodes(self.gpa, session_id);
        }
        try store_io.validateSessionId(session_id);
        if (try vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id)) {
            return vault_io.loadEncryptedNodesFile(&self.vault, self.gpa, self.io, self.dir_path, session_id);
        }
        return store_io.loadAllNodesFile(self.gpa, self.io, self.dir_path, session_id);
    }

    fn appendJsonLineLocked(self: *Store, session_id: []const u8, seq: u32, node: protocol.SessionNode, create_new: bool) Error!void {
        if (protocol.isPrivateSessionId(session_id)) {
            return self.mem.appendNode(self.gpa, session_id, node);
        }
        if (!create_new and try vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id)) {
            const dek = try vault_io.resolveSessionDek(&self.vault, self.gpa, self.io, self.dir_path, session_id);
            return vault_io.appendEncryptedNode(self.gpa, self.io, self.dir_path, session_id, dek, seq, node, false);
        }
        return store_io.appendJsonLine(self.gpa, self.io, self.dir_path, session_id, node, create_new);
    }

    fn writeRefsLocked(self: *Store, session_id: []const u8, refs: protocol.SessionRefs) Error!void {
        if (protocol.isPrivateSessionId(session_id)) {
            return self.mem.writeRefs(self.gpa, session_id, refs);
        }
        if (try vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id)) {
            const dek = try vault_io.resolveSessionDek(&self.vault, self.gpa, self.io, self.dir_path, session_id);
            return vault_io.writeEncryptedRefsAtomic(&self.vault, self.gpa, self.io, self.dir_path, session_id, dek, refs);
        }
        return store_io.writeRefsAtomic(self.gpa, self.io, self.dir_path, session_id, refs);
    }

    /// Appends a new node as a child of the active branch head, updating refs atomically.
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
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();

        const target_branch = branch_opt orelse owned_refs.refs.active_branch;
        const base_head = store_io.findBranchHead(owned_refs.refs, target_branch) orelse
            (if (branch_opt != null) return error.BranchNotFound else owned_refs.refs.head);

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const node_id = self.gpa.print("n{d}", .{owned_refs.refs.next_seq}) catch return error.OutOfMemory;
        errdefer self.gpa.free(node_id);

        var ext_imgs = try media.externalizeImagesLocked(self, session_id, template.images);
        defer ext_imgs.deinit();

        var node = template;
        node.id = node_id;
        node.parent = parent_opt orelse base_head;
        node.ts = if (template.ts != 0) template.ts else now_s;
        node.images = ext_imgs.images;
        try self.appendJsonLineLocked(session_id, owned_refs.refs.next_seq, node, false);

        const updated_branches = try store_io.upsertBranchSlice(self.gpa, owned_refs.refs.branches, target_branch, node_id);
        defer self.gpa.free(updated_branches);

        var next_refs = owned_refs.refs;
        next_refs.active_branch = target_branch;
        next_refs.head = node_id;
        next_refs.branches = updated_branches;
        next_refs.next_seq += 1;
        next_refs.updated_ts = node.ts;
        try self.writeRefsLocked(session_id, next_refs);
        self.healed_ts.mark(self.gpa, session_id);
        self.cache.invalidate(self.gpa, session_id);
        self.summary_cache.invalidate();
        return node_id;
    }

    /// Creates a named fork branch pointing to the current `head` (zero history copied)
    /// and switches `active_branch` to it. Returns allocated branch name (caller frees).
    pub fn forkBranch(self: *Store, session_id: []const u8, name_opt: ?[]const u8) Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();

        const bname = if (name_opt) |raw| blk: {
            try store_io.validateBranchName(raw);
            break :blk self.gpa.dupe(u8, raw) catch return error.OutOfMemory;
        } else self.gpa.print("fork-{d}", .{owned_refs.refs.branches.len + 1}) catch return error.OutOfMemory;
        errdefer self.gpa.free(bname);

        if (store_io.findBranchHead(owned_refs.refs, bname) != null) return error.BranchExists;

        const updated = try store_io.upsertBranchSlice(self.gpa, owned_refs.refs.branches, bname, owned_refs.refs.head);
        defer self.gpa.free(updated);

        var next_refs = owned_refs.refs;
        next_refs.active_branch = bname;
        next_refs.branches = updated;
        try self.writeRefsLocked(session_id, next_refs);
        self.cache.invalidate(self.gpa, session_id);
        self.summary_cache.invalidate();
        return bname;
    }

    /// Owned metadata returned by `commitCompact` and `commitCompactWithImages`.
    pub const CompactCommit = struct {
        node_id: []u8,
        old_ns: []u8,
        new_ns: []u8,
    };

    /// Surgical compaction pointer update: appends a `.compact` node directly under
    /// `refs.pinned` (`n1`), rotates `neutrino_ns`, and moves `head` to the new node.
    pub fn commitCompact(
        self: *Store,
        session_id: []const u8,
        summary_text: []const u8,
    ) Error!CompactCommit {
        return self.commitCompactWithImages(session_id, summary_text, &.{});
    }

    /// Multimodal surgical compaction (`#36`): appends a `.compact` node (with optional preserved
    /// `images` externalized to session media) directly under `refs.pinned` (`n1`), rotates
    /// `neutrino_ns`, and moves `head` to the new node.
    pub fn commitCompactWithImages(
        self: *Store,
        session_id: []const u8,
        summary_text: []const u8,
        images: []const []const u8,
    ) Error!CompactCommit {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();

        const old_ns = self.gpa.dupe(u8, owned_refs.refs.neutrino_ns) catch return error.OutOfMemory;
        errdefer self.gpa.free(old_ns);
        const new_ns = self.gpa.print("tau-{s}-{d}", .{ session_id, owned_refs.refs.next_seq }) catch return error.OutOfMemory;
        errdefer self.gpa.free(new_ns);

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).toNanoseconds(), std.time.ns_per_s));
        const node_id = self.gpa.print("n{d}", .{owned_refs.refs.next_seq}) catch return error.OutOfMemory;
        errdefer self.gpa.free(node_id);

        var ext_imgs = try media.externalizeImagesLocked(self, session_id, images);
        defer ext_imgs.deinit();

        try self.appendJsonLineLocked(session_id, owned_refs.refs.next_seq, .{
            .id = node_id,
            .parent = owned_refs.refs.pinned,
            .ts = now_s,
            .kind = .compact,
            .content = summary_text,
            .images = ext_imgs.images,
            .neutrino_ns = new_ns,
        }, false);

        const updated = try store_io.upsertBranchSlice(self.gpa, owned_refs.refs.branches, owned_refs.refs.active_branch, node_id);
        defer self.gpa.free(updated);

        var next_refs = owned_refs.refs;
        next_refs.head = node_id;
        next_refs.branches = updated;
        next_refs.neutrino_ns = new_ns;
        next_refs.next_seq += 1;
        next_refs.updated_ts = now_s;
        try self.writeRefsLocked(session_id, next_refs);
        self.healed_ts.mark(self.gpa, session_id);
        self.cache.invalidate(self.gpa, session_id);
        self.summary_cache.invalidate();
        return .{ .node_id = node_id, .old_ns = old_ns, .new_ns = new_ns };
    }

    /// Reads `<session_id>.refs.json` (or RAM buffer for `--private` sessions; thread-safe).
    pub fn loadRefs(self: *Store, session_id: []const u8) Error!OwnedRefs {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.loadRefsLocked(session_id);
    }

    /// Loads every node from `<session_id>.jsonl` (or RAM buffer for `--private` sessions; thread-safe).
    pub fn loadAllNodes(self: *Store, session_id: []const u8) Error!OwnedNodes {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.loadAllNodesLocked(session_id);
    }

    /// Walks parent pointers from `refs.head` back to root in chronological order.
    pub fn linearizeHead(self: *Store, session_id: []const u8) Error!OwnedNodes {
        return self.linearizeBranch(session_id, null);
    }

    /// Walks parent pointers from `branch_opt`'s head (or active `head`) back to root.
    pub fn linearizeBranch(self: *Store, session_id: []const u8, branch_opt: ?[]const u8) Error!OwnedNodes {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();
        const start_head = if (branch_opt) |b|
            store_io.findBranchHead(owned_refs.refs, b) orelse return error.BranchNotFound
        else
            owned_refs.refs.head;

        if (self.cache.lookup(session_id, start_head)) |cached_nodes| {
            self.cache_hits += 1;
            return cache_mod.cloneOwnedNodes(self.gpa, cached_nodes) catch return error.OutOfMemory;
        }
        self.cache_misses += 1;

        var all = try self.loadAllNodesLocked(session_id);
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
        self.cache.put(self.gpa, session_id, start_head, all.nodes);
        return all;
    }

    /// Records a voice **heard-boundary** annotation (`kind = .heard`) on `branch_opt`
    /// (or active branch) for `target_node_id_opt` (or the latest assistant node with
    /// non-empty content).
    pub fn recordHeard(
        self: *Store,
        session_id: []const u8,
        branch_opt: ?[]const u8,
        target_node_id_opt: ?[]const u8,
        heard_bytes: usize,
    ) Error!HeardRecord {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();

        const target_branch = branch_opt orelse owned_refs.refs.active_branch;
        const start_head = if (branch_opt) |b|
            store_io.findBranchHead(owned_refs.refs, b) orelse return error.BranchNotFound
        else
            owned_refs.refs.head;

        var all = try self.loadAllNodesLocked(session_id);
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

        try self.appendJsonLineLocked(session_id, owned_refs.refs.next_seq, .{
            .id = ann_id,
            .parent = start_head,
            .ts = now_s,
            .kind = .heard,
            .target_node_id = target.id,
            .heard_bytes = clamped,
        }, false);

        const updated_branches = try store_io.upsertBranchSlice(self.gpa, owned_refs.refs.branches, target_branch, ann_id);
        defer self.gpa.free(updated_branches);

        var next_refs = owned_refs.refs;
        next_refs.active_branch = target_branch;
        next_refs.head = ann_id;
        next_refs.branches = updated_branches;
        next_refs.next_seq += 1;
        next_refs.updated_ts = now_s;
        try self.writeRefsLocked(session_id, next_refs);
        self.healed_ts.mark(self.gpa, session_id);
        self.cache.invalidate(self.gpa, session_id);
        self.summary_cache.invalidate();

        return .{
            .node_id = self.gpa.dupe(u8, target.id) catch return error.OutOfMemory,
            .heard_bytes = clamped,
            .content_bytes = content.len,
            .truncated = clamped < content.len,
        };
    }

    /// Updates the session's active `model` ID atomically in `.refs.json` (or RAM for `--private`).
    pub fn setSessionModel(self: *Store, session_id: []const u8, model: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();
        var next_refs = owned_refs.refs;
        next_refs.model = model;
        try self.writeRefsLocked(session_id, next_refs);
        self.summary_cache.invalidate();
    }

    /// Atomically applies a tri-state metadata patch to `session_id`'s refs without moving `updated_ts` (`#49`, `#57.5`).
    pub fn patchMetadata(self: *Store, session_id: []const u8, patch: meta.MetadataPatch) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();
        const next_refs = meta.applyPatch(owned_refs.refs, patch);
        try self.writeRefsLocked(session_id, next_refs);
        self.summary_cache.invalidate();
    }

    /// Sets an auto-generated title ONLY when `title_source != "manual"` unless `force == true`,
    /// without moving `updated_ts` (`#49`, `#57.5`).
    pub fn setAutoTitleIfNotManual(self: *Store, session_id: []const u8, title: []const u8, force: bool) Error!bool {
        return self.setAutoTitleRefined(session_id, title, force, false);
    }

    /// Sets or refines an auto-generated title without moving `updated_ts` (`#49`, `#96`).
    /// When `mark_refined == true`, allows updating an existing `"auto"` title exactly once
    /// (`title_auto_refined` flips to `true`) and returns `true` only when the title text changed.
    pub fn setAutoTitleRefined(self: *Store, session_id: []const u8, title: []const u8, force: bool, mark_refined: bool) Error!bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();
        if (!force) {
            if (owned_refs.refs.title_source) |src| {
                if (std.mem.eql(u8, src, "manual")) return false;
            }
            if (owned_refs.refs.title != null) {
                if (!mark_refined or (owned_refs.refs.title_auto_refined orelse false)) return false;
            }
        }
        const changed = if (owned_refs.refs.title) |old| !std.mem.eql(u8, old, title) else true;
        var next_refs = owned_refs.refs;
        next_refs.title = title;
        next_refs.title_source = "auto";
        if (mark_refined) next_refs.title_auto_refined = true;
        try self.writeRefsLocked(session_id, next_refs);
        self.summary_cache.invalidate();
        return changed;
    }

    /// Moves the active branch's `head` pointer to `target_node_id` without deleting history.
    pub fn rollback(self: *Store, session_id: []const u8, target_node_id: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var owned_refs = try self.loadRefsLocked(session_id);
        defer owned_refs.deinit();
        var all = try self.loadAllNodesLocked(session_id);
        defer all.deinit();

        var found = false;
        for (all.nodes) |node| {
            if (std.mem.eql(u8, node.id, target_node_id)) {
                found = true;
                break;
            }
        }
        if (!found) return error.NodeNotFound;

        const updated = try store_io.upsertBranchSlice(self.gpa, owned_refs.refs.branches, owned_refs.refs.active_branch, target_node_id);
        defer self.gpa.free(updated);

        var next_refs = owned_refs.refs;
        next_refs.head = target_node_id;
        next_refs.branches = updated;
        try self.writeRefsLocked(session_id, next_refs);
        self.cache.invalidate(self.gpa, session_id);
        self.summary_cache.invalidate();
    }

    /// Lists summaries for all stored sessions sorted by `updated_ts` descending (`#49`).
    pub fn listSessions(self: *Store) Error!OwnedSummaries {
        return self.listSessionsFiltered(.{});
    }

    /// Lists summaries matching `filter`, backed by an in-RAM summary cache (`#49`).
    pub fn listSessionsFiltered(self: *Store, filter: meta.ListFilter) Error!OwnedSummaries {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.vault.initialized and !self.vault.unlocked) return error.VaultLocked;
        if (self.summary_cache.arena == null) try self.rebuildSummaryCacheLocked();

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(protocol.SessionSummary) = .empty;
        errdefer out.deinit(a);
        for (self.summary_cache.items) |s| {
            if (!meta.matchesFilter(s, filter)) continue;
            try out.append(a, try meta.cloneSummary(a, s));
            if (filter.limit) |lim| if (out.items.len >= lim) break;
        }
        return .{ .arena = arena, .items = try out.toOwnedSlice(a) };
    }

    fn rebuildSummaryCacheLocked(self: *Store) Error!void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir_path, .{ .iterate = true }) catch return error.IoFailed;
        defer dir.close(self.io);
        var list: std.ArrayList(protocol.SessionSummary) = .empty;
        errdefer list.deinit(a);
        var it = dir.iterate();
        while (it.next(self.io) catch return error.IoFailed) |entry| {
            if (entry.kind != .file) continue;
            const is_enc = std.mem.endsWith(u8, entry.name, ".refs.json.enc");
            const is_plain = !is_enc and std.mem.endsWith(u8, entry.name, ".refs.json");
            if (!is_enc and !is_plain) continue;
            const sid = entry.name[0 .. entry.name.len - @as(usize, if (is_enc) ".refs.json.enc".len else ".refs.json".len)];
            var owned_refs = (if (is_enc)
                vault_io.loadEncryptedRefsFile(&self.vault, self.gpa, self.io, self.dir_path, sid)
            else
                store_io.loadRefsFile(self.gpa, self.io, self.dir_path, sid)) catch continue;
            defer owned_refs.deinit();
            self.healUpdatedTsOnceLocked(sid, &owned_refs.refs);
            list.append(a, try meta.summaryFromRefs(a, sid, owned_refs.refs, is_enc)) catch return error.OutOfMemory;
        }
        const slice = list.toOwnedSlice(a) catch return error.OutOfMemory;
        std.mem.sort(protocol.SessionSummary, slice, {}, struct {
            fn lessThan(_: void, l: protocol.SessionSummary, r: protocol.SessionSummary) bool {
                const lts = if (l.updated_ts > 0) l.updated_ts else l.created_ts;
                const rts = if (r.updated_ts > 0) r.updated_ts else r.created_ts;
                return if (lts != rts) lts > rts else l.created_ts > r.created_ts;
            }
        }.lessThan);
        self.summary_cache.replace(arena, slice);
    }

    /// Removes `<session_id>` from RAM (if `--private`) or deletes its disk files (`.enc` or plain) + `.media/`.
    pub fn deleteSession(self: *Store, session_id: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try store_io.validateSessionId(session_id);
        if (protocol.isPrivateSessionId(session_id)) {
            if (!self.mem.delete(self.gpa, session_id)) return error.SessionNotFound;
            self.cache.invalidate(self.gpa, session_id);
            return;
        }
        const is_enc = try vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id);
        if (is_enc and !self.vault.unlocked) return error.VaultLocked;

        const rpath = (if (is_enc)
            vault_io.encRefsPath(self.gpa, self.dir_path, session_id)
        else
            store_io.refsPath(self.gpa, self.dir_path, session_id)) catch return error.OutOfMemory;
        defer self.gpa.free(rpath);
        const jpath = (if (is_enc)
            vault_io.encJsonlPath(self.gpa, self.dir_path, session_id)
        else
            store_io.jsonlPath(self.gpa, self.dir_path, session_id)) catch return error.OutOfMemory;
        defer self.gpa.free(jpath);
        const mdir = try media.mediaDirPathAlloc(self.gpa, self.dir_path, session_id);
        defer self.gpa.free(mdir);
        const adir = try artifacts.artifactsDirPathAlloc(self.gpa, self.dir_path, session_id);
        defer self.gpa.free(adir);

        std.Io.Dir.cwd().deleteFile(self.io, rpath) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return error.IoFailed,
        };
        std.Io.Dir.cwd().deleteFile(self.io, jpath) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return error.IoFailed,
        };
        media.deleteMediaDirPath(self, session_id, mdir);
        artifacts.deleteArtifactsDirPath(self, session_id, adir);
        self.vault.evictDek(self.gpa, session_id);
        self.cache.invalidate(self.gpa, session_id);
        self.summary_cache.invalidate();
    }

    // ---- Vault management API (`#32`) --------------------------------------

    /// Returns `true` when `session_id` is stored encrypted at rest.
    pub fn isSessionEncrypted(self: *Store, session_id: []const u8) bool {
        if (protocol.isPrivateSessionId(session_id)) return false;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id) catch false;
    }

    /// Initializes the session vault with a passphrase slot and unlocks it in memory.
    pub fn vaultInit(self: *Store, passphrase: []const u8, label_opt: ?[]const u8, opts: vault.Argon2Opts) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.vault.initNew(self.gpa, self.io, self.dir_path, passphrase, label_opt, opts);
    }

    /// Unlocks the vault using a passphrase or raw 32-byte `kek_b64` (`os_keyring` / `webauthn_prf`).
    pub fn vaultUnlock(self: *Store, passphrase_opt: ?[]const u8, kek_b64_opt: ?[]const u8, slot_id_opt: ?[]const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.vault.unlock(self.gpa, self.io, self.dir_path, passphrase_opt, kek_b64_opt, slot_id_opt);
    }

    /// Locks the vault, clears the linear session cache, and wipes all keys in memory.
    pub fn vaultLock(self: *Store) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.vault.lock(self.gpa);
        self.summary_cache.invalidate();
        self.healed_ts.clear(self.gpa);
        self.cache.deinit(self.gpa);
        self.cache = .{};
    }

    /// Adds a new key slot (`passphrase`, `os_keyring`, or `webauthn_prf`) to the unlocked vault.
    pub fn vaultAddSlot(
        self: *Store,
        kind: protocol.vault.SlotKind,
        label_opt: ?[]const u8,
        passphrase_opt: ?[]const u8,
        kek_b64_opt: ?[]const u8,
        opts: vault.Argon2Opts,
    ) Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.vault.addSlot(self.gpa, self.io, self.dir_path, kind, label_opt, passphrase_opt, kek_b64_opt, opts);
    }

    /// Removes key slot `slot_id` (refuses to delete the last remaining slot).
    pub fn vaultRemoveSlot(self: *Store, slot_id: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.vault.removeSlot(self.gpa, self.io, self.dir_path, slot_id);
    }

    /// Atomically migrates all cleartext sessions in `dir_path` into AEAD-encrypted files.
    pub fn vaultMigrate(self: *Store) Error!protocol.vault.VaultMigrateResponse {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return vault_io.migratePlainSessionsLocked(self);
    }

    /// Re-wraps a single encrypted session's `DEK_session` under `guest_passphrase` for pinpoint sharing.
    pub fn vaultExportSession(
        self: *Store,
        session_id: []const u8,
        guest_passphrase: []const u8,
        opts: vault.Argon2Opts,
    ) Error!vault.OwnedSessionExport {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try store_io.validateSessionId(session_id);
        const dek = try vault_io.resolveSessionDek(&self.vault, self.gpa, self.io, self.dir_path, session_id);
        return vault.exportSessionDek(self.gpa, self.io, session_id, dek, guest_passphrase, opts);
    }

    /// Copies the unlocked Neutrino vault `KV_KEY` (base64, 44 bytes) and `key_id` (`"vault:<hex8>"`, 22 bytes).
    /// Returns `false` if the vault is locked or uninitialized.
    pub fn copyNeutrinoKvKey(self: *Store, key_b64_out: *[44]u8, key_id_out: *[vault.kv_key_id_len]u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.vault.unlocked) return false;
        _ = self.vault.encodeKvKeyB64(key_b64_out) orelse return false;
        key_id_out.* = self.vault.kv_key_id;
        return true;
    }

    /// Returns the vault's `kv_key_id` into `out` ONLY if `session_id` is an encrypted session and vault is unlocked.
    pub fn sessionKvKeyId(self: *Store, session_id: []const u8, out: *[vault.kv_key_id_len]u8) ?[]const u8 {
        if (protocol.isPrivateSessionId(session_id)) return null;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.vault.unlocked) return null;
        const is_enc = vault_io.isEncryptedSession(self.gpa, self.io, self.dir_path, session_id) catch return null;
        if (!is_enc) return null;
        out.* = self.vault.kv_key_id;
        return out;
    }

    /// Lists public key-slot metadata (safe while locked).
    pub fn vaultListSlots(self: *Store) Error!vault.OwnedSlotInfos {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.vault.listSlots(self.gpa, self.io, self.dir_path);
    }

    /// Returns lightweight initialized/unlocked state flags.
    pub fn vaultFlags(self: *Store) struct { initialized: bool, unlocked: bool } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return .{ .initialized = self.vault.initialized, .unlocked = self.vault.unlocked };
    }

    /// Reads raw bytes of sidecar media `filename` for `session_id` (disk or RAM `--private`).
    pub fn readMedia(self: *Store, gpa: Allocator, session_id: []const u8, filename: []const u8) Error![]u8 {
        return media.readMediaBytes(self, gpa, session_id, filename);
    }

    /// Persists raw image bytes directly as content-addressed session media (`#89`), returning `"media:<file>"`.
    pub fn putMedia(self: *Store, gpa: Allocator, session_id: []const u8, ext: []const u8, raw_bytes: []const u8) Error![]u8 {
        return media.putMediaBytes(self, gpa, session_id, ext, raw_bytes);
    }

    /// Resolves `media:<file>` refs on `nodes` for LLM serialization (`neutrino://media/`, `file://`, or inline base64).
    pub fn resolveNodesForLlm(self: *Store, gpa: Allocator, session_id: []const u8, nodes: []const protocol.SessionNode, opts: media.ResolveOptions) Error!media.ResolvedNodes {
        return media.resolveNodesForLlm(self, gpa, session_id, nodes, opts);
    }
};

test {
    _ = media;
    _ = artifacts;
    _ = mem_mod;
    _ = vault;
    _ = vault_io;
    _ = meta;
    _ = @import("store_test.zig");
    _ = @import("tests_vault.zig");
    _ = @import("qa_test.zig");
}
