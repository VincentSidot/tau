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

const MemSession = struct {
    id: []u8,
    jsonl: std.ArrayList(u8) = .empty,
    refs_json: std.ArrayList(u8) = .empty,
    last_touch: u64 = 0,

    fn deinit(self: *MemSession, gpa: Allocator) void {
        gpa.free(self.id);
        self.jsonl.deinit(gpa);
        self.refs_json.deinit(gpa);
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
