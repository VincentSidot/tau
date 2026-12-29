//! Bounded in-RAM session storage for `--private` ephemeral sessions (`p-...`).
//! Stores JSONL, `.refs.json`, media, and artifacts strictly in memory with zero
//! disk I/O, content-addressed deduplication shared between media & artifacts,
//! per-session + global RAM budgets, never silently evicting older private
//! sessions, and idle timestamps for automatic expiration (`#91`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");
const store_io = @import("io.zig");

const Allocator = std.mem.Allocator;

/// Maximum concurrent RAM-only `--private` sessions retained by a daemon.
pub const max_private_sessions: usize = 64;
/// Default maximum combined media + artifact RAM bytes retained per `--private` session (`512 MiB`, `#91`).
pub const default_private_session_bytes: usize = 512 << 20;
/// Default maximum combined RAM bytes across ALL `--private` sessions together (`1 GiB`, `#91`).
pub const default_private_total_bytes: usize = 1024 << 20;
/// Legacy alias kept for compatibility (`#53`).
pub const max_private_artifact_bytes: usize = default_private_session_bytes;

const RefBlob = struct {
    data: []u8,
    ref_count: usize,
};

const MemSession = struct {
    id: []u8,
    jsonl: std.ArrayList(u8) = .empty,
    refs_json: std.ArrayList(u8) = .empty,
    /// Content-addressed deduplicated byte storage shared between `media` and `artifacts` (`#91`).
    blobs: std.AutoHashMapUnmanaged([32]u8, RefBlob) = .empty,
    /// `filename` -> SHA-256 key into `blobs`.
    media: std.StringHashMapUnmanaged([32]u8) = .empty,
    /// `rel` artifact path -> SHA-256 key into `blobs`.
    artifacts: std.StringHashMapUnmanaged([32]u8) = .empty,
    /// Total unique bytes held in `blobs` for this session.
    total_bytes: usize = 0,
    last_touch: u64 = 0,
    last_activity_ts: i64 = 0,

    fn deinit(self: *MemSession, gpa: Allocator) void {
        gpa.free(self.id);
        self.jsonl.deinit(gpa);
        self.refs_json.deinit(gpa);
        var mit = self.media.keyIterator();
        while (mit.next()) |k| gpa.free(k.*);
        self.media.deinit(gpa);
        var ait = self.artifacts.keyIterator();
        while (ait.next()) |k| gpa.free(k.*);
        self.artifacts.deinit(gpa);
        var bit = self.blobs.valueIterator();
        while (bit.next()) |v| gpa.free(v.data);
        self.blobs.deinit(gpa);
    }

    fn acquireBlob(
        self: *MemSession,
        gpa: Allocator,
        hash: [32]u8,
        bytes: []const u8,
        global_bytes: *usize,
        max_session_bytes: usize,
        max_total_bytes: usize,
        reclaim_hash_opt: ?[32]u8,
    ) store.Error!void {
        if (self.blobs.getPtr(hash)) |existing| {
            existing.ref_count += 1;
            return;
        }
        var reclaim_bytes: usize = 0;
        if (reclaim_hash_opt) |rh| {
            if (!std.mem.eql(u8, &rh, &hash)) {
                if (self.blobs.get(rh)) |old_b| {
                    if (old_b.ref_count == 1) reclaim_bytes = old_b.data.len;
                }
            }
        }
        const next_session = (self.total_bytes - reclaim_bytes) + bytes.len;
        const next_global = (global_bytes.* - reclaim_bytes) + bytes.len;
        if (next_session > max_session_bytes or next_global > max_total_bytes) {
            return error.ArtifactQuotaExceeded;
        }
        const dup = gpa.dupe(u8, bytes) catch return error.OutOfMemory;
        errdefer gpa.free(dup);
        self.blobs.put(gpa, hash, .{ .data = dup, .ref_count = 1 }) catch return error.OutOfMemory;
        self.total_bytes += bytes.len;
        global_bytes.* += bytes.len;
    }

    fn releaseBlob(self: *MemSession, gpa: Allocator, hash: [32]u8, global_bytes: *usize) void {
        if (self.blobs.getPtr(hash)) |b| {
            if (b.ref_count > 1) {
                b.ref_count -= 1;
                return;
            }
            const len = b.data.len;
            gpa.free(b.data);
            _ = self.blobs.remove(hash);
            self.total_bytes -= len;
            global_bytes.* -= len;
        }
    }
};

/// Bounded in-RAM backing store for `--private` sessions (protected by `Store.mu`).
pub const MemStore = struct {
    io: ?std.Io = null,
    entries: std.ArrayList(MemSession) = .empty,
    clock: u64 = 0,
    total_private_bytes: usize = 0,
    max_bytes_per_session: usize = default_private_session_bytes,
    max_total_bytes: usize = default_private_total_bytes,

    /// Releases every retained RAM session.
    pub fn deinit(self: *MemStore, gpa: Allocator) void {
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.deinit(gpa);
        self.total_private_bytes = 0;
    }

    fn nowSec(self: *const MemStore) i64 {
        const io = self.io orelse return 0;
        return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).toNanoseconds(), std.time.ns_per_s));
    }

    fn touch(self: *MemStore, entry: *MemSession) void {
        self.clock += 1;
        entry.last_touch = self.clock;
        entry.last_activity_ts = self.nowSec();
    }

    /// Allocates a new RAM-only slot for `sid`. Never silently evicts older private sessions (`#91`).
    pub fn create(self: *MemStore, gpa: Allocator, sid: []const u8) store.Error!void {
        if (self.entries.items.len >= max_private_sessions) {
            return error.ArtifactQuotaExceeded;
        }
        const id_copy = gpa.dupe(u8, sid) catch return error.OutOfMemory;
        errdefer gpa.free(id_copy);
        self.clock += 1;
        self.entries.append(gpa, .{
            .id = id_copy,
            .last_touch = self.clock,
            .last_activity_ts = self.nowSec(),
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
        self.touch(entry);
    }

    /// Replaces the serialized `SessionRefs` JSON payload for `sid` in RAM.
    pub fn writeRefs(self: *MemStore, gpa: Allocator, sid: []const u8, refs: protocol.SessionRefs) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const body = std.json.Stringify.valueAlloc(gpa, refs, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
        defer gpa.free(body);
        entry.refs_json.clearRetainingCapacity();
        entry.refs_json.appendSlice(gpa, body) catch return error.OutOfMemory;
        self.touch(entry);
    }

    /// Parses and returns `OwnedRefs` from `sid`'s RAM buffer.
    pub fn loadRefs(self: *MemStore, gpa: Allocator, sid: []const u8) store.Error!store.OwnedRefs {
        try store_io.validateSessionId(sid);
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        self.touch(entry);
        return store_io.parseRefsJson(gpa, entry.refs_json.items);
    }

    /// Parses and returns all `SessionNode`s from `sid`'s RAM JSONL buffer.
    pub fn loadAllNodes(self: *MemStore, gpa: Allocator, sid: []const u8) store.Error!store.OwnedNodes {
        try store_io.validateSessionId(sid);
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        self.touch(entry);
        return store_io.parseNodesJsonl(gpa, entry.jsonl.items);
    }

    /// Stores a content-addressed media blob strictly in RAM for `--private` session `sid`,
    /// deduplicated with artifacts and bounded by per-session + global budgets (`#91`).
    pub fn putMedia(self: *MemStore, gpa: Allocator, sid: []const u8, filename: []const u8, bytes: []const u8) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        if (entry.media.contains(filename)) {
            self.touch(entry);
            return;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

        try entry.acquireBlob(
            gpa,
            digest,
            bytes,
            &self.total_private_bytes,
            self.max_bytes_per_session,
            self.max_total_bytes,
            null,
        );
        errdefer entry.releaseBlob(gpa, digest, &self.total_private_bytes);

        const k = gpa.dupe(u8, filename) catch return error.OutOfMemory;
        errdefer gpa.free(k);
        entry.media.put(gpa, k, digest) catch return error.OutOfMemory;
        self.touch(entry);
    }

    /// Returns an owned copy of RAM media `filename` for `--private` session `sid`.
    pub fn getMediaAlloc(self: *MemStore, gpa: Allocator, sid: []const u8, filename: []const u8) store.Error![]u8 {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const hash = entry.media.get(filename) orelse return error.NodeNotFound;
        const blob = entry.blobs.get(hash) orelse return error.NodeNotFound;
        self.touch(entry);
        return gpa.dupe(u8, blob.data) catch return error.OutOfMemory;
    }

    /// Stores an artifact blob strictly in RAM for `--private` session `sid`,
    /// sharing deduplicated bytes with media and enforcing per-session + global budgets (`#91`).
    pub fn putArtifact(self: *MemStore, gpa: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) store.Error!void {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

        const old_hash_opt = entry.artifacts.get(rel);
        if (old_hash_opt) |oh| {
            if (std.mem.eql(u8, &oh, &digest)) {
                self.touch(entry);
                return;
            }
        }

        try entry.acquireBlob(
            gpa,
            digest,
            bytes,
            &self.total_private_bytes,
            self.max_bytes_per_session,
            self.max_total_bytes,
            old_hash_opt,
        );
        errdefer entry.releaseBlob(gpa, digest, &self.total_private_bytes);

        if (entry.artifacts.getPtr(rel)) |val_ptr| {
            const old_h = val_ptr.*;
            val_ptr.* = digest;
            entry.releaseBlob(gpa, old_h, &self.total_private_bytes);
        } else {
            const k = gpa.dupe(u8, rel) catch return error.OutOfMemory;
            errdefer gpa.free(k);
            entry.artifacts.put(gpa, k, digest) catch return error.OutOfMemory;
        }
        self.touch(entry);
    }

    /// Returns an owned copy of RAM artifact `rel` for `--private` session `sid` (`#53`).
    pub fn getArtifactAlloc(self: *MemStore, gpa: Allocator, sid: []const u8, rel: []const u8) store.Error![]u8 {
        const entry = self.findMut(sid) orelse return error.SessionNotFound;
        const hash = entry.artifacts.get(rel) orelse return error.NodeNotFound;
        const blob = entry.blobs.get(hash) orelse return error.NodeNotFound;
        self.touch(entry);
        return gpa.dupe(u8, blob.data) catch return error.OutOfMemory;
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

    /// Collects 64-char hex SHA-256 digests of `sid`'s media that are NOT referenced by any
    /// other active `--private` session (`#91`). Caller frees returned slice and each string.
    pub fn collectExclusiveMediaSha256sAlloc(self: *const MemStore, gpa: Allocator, sid: []const u8) Allocator.Error![][]u8 {
        var target: ?*const MemSession = null;
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, sid)) {
                target = e;
                break;
            }
        }
        const sess = target orelse return &.{};
        var seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
        defer seen.deinit(gpa);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| gpa.free(s);
            out.deinit(gpa);
        }

        var it = sess.media.valueIterator();
        while (it.next()) |hptr| {
            const hash = hptr.*;
            if (seen.contains(hash)) continue;
            try seen.put(gpa, hash, {});
            var shared = false;
            for (self.entries.items) |*other| {
                if (std.mem.eql(u8, other.id, sid)) continue;
                if (other.blobs.contains(hash)) {
                    shared = true;
                    break;
                }
            }
            if (!shared) {
                const hex = std.fmt.bytesToHex(hash, .lower);
                try out.append(gpa, try gpa.dupe(u8, &hex));
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Returns owned IDs of `--private` sessions whose `last_activity_ts` is at least `ttl_s` old (`#91`).
    pub fn listIdleSessionsAlloc(self: *const MemStore, gpa: Allocator, now_s: i64, ttl_s: i64) Allocator.Error![][]u8 {
        if (ttl_s <= 0) return &.{};
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| gpa.free(s);
            out.deinit(gpa);
        }
        for (self.entries.items) |e| {
            if (e.last_activity_ts > 0 and now_s - e.last_activity_ts >= ttl_s) {
                try out.append(gpa, try gpa.dupe(u8, e.id));
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Overrides `last_activity_ts` on `sid` (used by deterministic idle-expiration tests, `#91`).
    pub fn setLastActivityForTest(self: *MemStore, sid: []const u8, ts: i64) void {
        if (self.findMut(sid)) |e| e.last_activity_ts = ts;
    }

    /// Returns unique RAM bytes currently held by `sid` (diagnostic/test helper, `#91`).
    pub fn sessionBytes(self: *const MemStore, sid: []const u8) usize {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.id, sid)) return e.total_bytes;
        }
        return 0;
    }

    /// Removes and frees `sid` from RAM. Returns `true` if found and removed.
    pub fn delete(self: *MemStore, gpa: Allocator, sid: []const u8) bool {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.id, sid)) {
                var removed = self.entries.swapRemove(i);
                self.total_private_bytes -= removed.total_bytes;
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

    /// Returns `true` when `--private` session `sid` has any stored media entry (`#104`).
    pub fn hasAnyMedia(self: *const MemStore, sid: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.id, sid)) return e.media.count() > 0;
        }
        return false;
    }

    /// Returns `true` when `--private` session `sid` has any stored artifact entry (`#104`).
    pub fn hasAnyArtifact(self: *const MemStore, sid: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.id, sid)) return e.artifacts.count() > 0;
        }
        return false;
    }

    fn findMut(self: *MemStore, sid: []const u8) ?*MemSession {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, sid)) return e;
        }
        return null;
    }
};

test "Store --private sessions live strictly in RAM with zero disk files, shared dedup, quota errors without silent eviction (#91)" {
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

    // Identical bytes stored as media + iter artifact + final.png are kept & counted ONCE!
    const img_bytes = "FAKE_PNG_BYTES_4MP_SIMULATED_PAYLOAD";
    const mref = try st.putMedia(gpa, sid, "png", img_bytes);
    defer gpa.free(mref);
    try store.artifacts.writeArtifact(&st, sid, "iters/iter_01.png", img_bytes);
    try store.artifacts.writeArtifact(&st, sid, "final.png", img_bytes);
    try std.testing.expectEqual(img_bytes.len, st.mem.sessionBytes(sid));
    try std.testing.expectEqual(img_bytes.len, st.mem.total_private_bytes);

    // Tight quota: exceeding per-session limit returns ArtifactQuotaExceeded and keeps earlier picture readable!
    st.mem.max_bytes_per_session = img_bytes.len + 10;
    try std.testing.expectError(error.ArtifactQuotaExceeded, st.putMedia(gpa, sid, "png", "ANOTHER_TOO_BIG_IMAGE_BYTES"));
    const still_there = try store.artifacts.readArtifact(&st, gpa, sid, "final.png");
    defer gpa.free(still_there);
    try std.testing.expectEqualStrings(img_bytes, still_there);

    // Global quota across sessions: second session cannot silently evict the first!
    st.mem.max_bytes_per_session = 1024;
    st.mem.max_total_bytes = img_bytes.len + 10;
    const sid2 = try st.createSessionOpts(tmp_path, "mock-model", "You are tau.", &.{}, true);
    defer gpa.free(sid2);
    try std.testing.expectError(error.ArtifactQuotaExceeded, store.artifacts.writeArtifact(&st, sid2, "base.png", "TOO_LARGE_FOR_GLOBAL_CAP"));
    try std.testing.expect(st.mem.hasSession(sid)); // first session did NOT vanish!

    try st.deleteSession(sid);
    try st.deleteSession(sid2);
    try std.testing.expectEqual(@as(usize, 0), st.mem.total_private_bytes);
}
