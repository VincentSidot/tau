//! Bounded in-RAM session storage for `--private` ephemeral sessions (`p-...`).
//! Stores identical JSONL and `.refs.json` payloads strictly in memory with zero
//! disk I/O and bounded capacity so daemon memory remains capped even if clients crash.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");
const store_io = @import("io.zig");

const Allocator = std.mem.Allocator;

/// Maximum concurrent RAM-only `--private` sessions retained by a daemon.
pub const max_private_sessions: usize = 64;
/// Maximum total RAM artifact bytes retained per `--private` session (`#53`).
pub const max_private_artifact_bytes: usize = 64 << 20;

const MemSession = struct {
    id: []u8,
    jsonl: std.ArrayList(u8) = .empty,
    refs_json: std.ArrayList(u8) = .empty,
    media: std.StringHashMapUnmanaged([]u8) = .empty,
    artifacts: std.StringHashMapUnmanaged([]u8) = .empty,
    artifact_bytes: usize = 0,
    last_touch: u64 = 0,

    fn deinit(self: *MemSession, gpa: Allocator) void {
        gpa.free(self.id);
        self.jsonl.deinit(gpa);
        self.refs_json.deinit(gpa);
        var it = self.media.iterator();
        while (it.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            gpa.free(kv.value_ptr.*);
        }
        self.media.deinit(gpa);
        var ait = self.artifacts.iterator();
        while (ait.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            gpa.free(kv.value_ptr.*);
        }
        self.artifacts.deinit(gpa);
    }
};

/// Bounded in-RAM backing store for `--private` sessions (protected by `Store.mu`).
pub const MemStore = struct {
    entries: std.ArrayList(MemSession) = .empty,
    clock: u64 = 0,

    /// Releases every retained RAM session.
    pub fn deinit(self: *MemStore, gpa: Allocator) void {
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.deinit(gpa);
    }

    /// Allocates a new RAM-only slot for `sid`, evicting the oldest if at capacity.
    pub fn create(self: *MemStore, gpa: Allocator, sid: []const u8) store.Error!void {
        while (self.entries.items.len >= max_private_sessions) {
            self.evictOldest(gpa);
        }
        const id_copy = gpa.dupe(u8, sid) catch return error.OutOfMemory;
        errdefer gpa.free(id_copy);
        self.clock += 1;
        self.entries.append(gpa, .{
            .id = id_copy,
            .last_touch = self.clock,
        }) catch return error.OutOfMemory;
    }

    /// Appends one serialized `SessionNode` JSON line to `sid` in RAM.
    pub fn appendNode(self: *MemStore, gpa: Allocator, sid: []const u8, node: protocol.SessionNode) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const line = std.json.Stringify.valueAlloc(gpa, node, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
        defer gpa.free(line);
        entry.jsonl.ensureUnusedCapacity(gpa, line.len + 1) catch return error.OutOfMemory;
        entry.jsonl.appendSliceAssumeCapacity(line);
        entry.jsonl.appendAssumeCapacity('\n');
        self.clock += 1;
        entry.last_touch = self.clock;
    }

    /// Replaces the serialized `SessionRefs` JSON payload for `sid` in RAM.
    pub fn writeRefs(self: *MemStore, gpa: Allocator, sid: []const u8, refs: protocol.SessionRefs) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const body = std.json.Stringify.valueAlloc(gpa, refs, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
        defer gpa.free(body);
        entry.refs_json.clearRetainingCapacity();
        entry.refs_json.appendSlice(gpa, body) catch return error.OutOfMemory;
        self.clock += 1;
        entry.last_touch = self.clock;
    }

    /// Parses and returns `OwnedRefs` from `sid`'s RAM buffer.
    pub fn loadRefs(self: *MemStore, gpa: Allocator, sid: []const u8) store.Error!store.OwnedRefs {
        try store_io.validateSessionId(sid);
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        self.clock += 1;
        entry.last_touch = self.clock;
        return store_io.parseRefsJson(gpa, entry.refs_json.items);
    }

    /// Parses and returns all `SessionNode`s from `sid`'s RAM JSONL buffer.
    pub fn loadAllNodes(self: *MemStore, gpa: Allocator, sid: []const u8) store.Error!store.OwnedNodes {
        try store_io.validateSessionId(sid);
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        self.clock += 1;
        entry.last_touch = self.clock;
        return store_io.parseNodesJsonl(gpa, entry.jsonl.items);
    }

    /// Stores a content-addressed media blob strictly in RAM for `--private` session `sid`.
    pub fn putMedia(self: *MemStore, gpa: Allocator, sid: []const u8, filename: []const u8, bytes: []const u8) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        if (entry.media.contains(filename)) return;
        const k = gpa.dupe(u8, filename) catch return error.OutOfMemory;
        errdefer gpa.free(k);
        const v = gpa.dupe(u8, bytes) catch return error.OutOfMemory;
        errdefer gpa.free(v);
        entry.media.put(gpa, k, v) catch return error.OutOfMemory;
        self.clock += 1;
        entry.last_touch = self.clock;
    }

    /// Returns an owned copy of RAM media `filename` for `--private` session `sid`.
    pub fn getMediaAlloc(self: *MemStore, gpa: Allocator, sid: []const u8, filename: []const u8) store.Error![]u8 {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const bytes = entry.media.get(filename) orelse return error.NodeNotFound;
        self.clock += 1;
        entry.last_touch = self.clock;
        return gpa.dupe(u8, bytes) catch return error.OutOfMemory;
    }

    /// Stores an artifact blob strictly in RAM for `--private` session `sid` with bounded quota (`#53`).
    pub fn putArtifact(self: *MemStore, gpa: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const existing_len: usize = if (entry.artifacts.get(rel)) |old| old.len else 0;
        const next_total = entry.artifact_bytes - existing_len + bytes.len;
        if (next_total > max_private_artifact_bytes) return error.ArtifactQuotaExceeded;

        const v = gpa.dupe(u8, bytes) catch return error.OutOfMemory;
        errdefer gpa.free(v);
        if (entry.artifacts.getPtr(rel)) |val_ptr| {
            gpa.free(val_ptr.*);
            val_ptr.* = v;
        } else {
            const k = gpa.dupe(u8, rel) catch return error.OutOfMemory;
            errdefer gpa.free(k);
            entry.artifacts.put(gpa, k, v) catch return error.OutOfMemory;
        }
        entry.artifact_bytes = next_total;
        self.clock += 1;
        entry.last_touch = self.clock;
    }

    /// Returns an owned copy of RAM artifact `rel` for `--private` session `sid` (`#53`).
    pub fn getArtifactAlloc(self: *MemStore, gpa: Allocator, sid: []const u8, rel: []const u8) store.Error![]u8 {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const bytes = entry.artifacts.get(rel) orelse return error.NodeNotFound;
        self.clock += 1;
        entry.last_touch = self.clock;
        return gpa.dupe(u8, bytes) catch return error.OutOfMemory;
    }

    /// Returns `true` when RAM artifact `rel` exists for `--private` session `sid` (`#53`).
    pub fn hasArtifact(self: *MemStore, sid: []const u8, rel: []const u8) store.Error!bool {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        return entry.artifacts.contains(rel);
    }

    /// Appends sorted filenames matching `prefix` (e.g. `"iters/"`) and `ext` (e.g. `".png"`) for `--private` session `sid`.
    pub fn listArtifactNamesAlloc(
        self: *MemStore,
        gpa: Allocator,
        sid: []const u8,
        prefix: []const u8,
        ext: []const u8,
        out: *std.ArrayList([]u8),
    ) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        var it = entry.artifacts.keyIterator();
        while (it.next()) |kptr| {
            const k = kptr.*;
            if (!std.mem.startsWith(u8, k, prefix)) continue;
            const name = k[prefix.len..];
            if (!std.mem.endsWith(u8, name, ext)) continue;
            const dup = gpa.dupe(u8, name) catch return error.OutOfMemory;
            out.append(gpa, dup) catch {
                gpa.free(dup);
                return error.OutOfMemory;
            };
        }
        std.mem.sort([]u8, out.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
    }

    /// Removes and frees `sid` from RAM. Returns `true` if found and removed.
    pub fn delete(self: *MemStore, gpa: Allocator, sid: []const u8) bool {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.id, sid)) {
                var removed = self.entries.swapRemove(i);
                removed.deinit(gpa);
                return true;
            }
        }
        return false;
    }

    /// Returns `true` when RAM-only `--private` session `sid` exists.
    pub fn hasSession(self: *const MemStore, sid: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.id, sid)) return true;
        }
        return false;
    }

    fn findMut(self: *MemStore, sid: []const u8) ?*MemSession {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, sid)) return e;
        }
        return null;
    }

    fn evictOldest(self: *MemStore, gpa: Allocator) void {
        if (self.entries.items.len == 0) return;
        var oldest: usize = 0;
        for (self.entries.items[1..], 1..) |e, i| {
            if (e.last_touch < self.entries.items[oldest].last_touch) oldest = i;
        }
        var removed = self.entries.swapRemove(oldest);
        removed.deinit(gpa);
    }
};

test "Store --private sessions live strictly in RAM with zero disk files and vanish on delete" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var st = try store.Store.init(gpa, io, tmp_path);
    defer st.deinit();

    const sid = try st.createSessionOpts(tmp_path, "mock-model", "You are tau.", &.{}, true);
    defer gpa.free(sid);
    try std.testing.expect(protocol.isPrivateSessionId(sid));

    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "secret prompt" });
    defer gpa.free(n2);
    const bname = try st.forkBranch(sid, "alt");
    defer gpa.free(bname);
    const n3 = try st.appendNodeOnBranch(sid, "alt", null, .{ .id = "", .kind = .assistant, .content = "secret reply" });
    defer gpa.free(n3);

    var lin = try st.linearizeBranch(sid, "alt");
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 4), lin.nodes.len);
    try std.testing.expectEqualStrings("secret reply", lin.nodes[3].content.?);

    try std.testing.expectEqual(@as(u32, 0), st.count());
    var listed = try st.listSessions();
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 0), listed.items.len);

    var dir = try std.Io.Dir.cwd().openDir(io, tmp_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    try std.testing.expect((try it.next(io)) == null);

    try st.deleteSession(sid);
    try std.testing.expectError(error.SessionNotFound, st.loadRefs(sid));
}
