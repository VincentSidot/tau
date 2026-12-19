//! Bounded per-session `VoidFS` workspace pool owned by `core.Engine` (`#20` / `#22`).
//! Keeps up to `max_sessions` active in-RAM `/void/` workspaces with LRU eviction
//! and deterministic cleanup on `Engine.deinit()` or session deletion.

const std = @import("std");
const voidfs = @import("voidfs");

const Allocator = std.mem.Allocator;

/// Default maximum concurrent session workspaces retained in RAM.
pub const default_max_sessions: usize = 32;

const Entry = struct {
    session_id: []u8,
    vfs: *voidfs.VoidFS,
    turn_counter: u32 = 1,
    last_touch: u64 = 1,

    fn deinit(self: *Entry, gpa: Allocator) void {
        self.vfs.deinit();
        gpa.destroy(self.vfs);
        gpa.free(self.session_id);
    }
};

/// Thread-safe bounded pool mapping `session_id` to its live in-RAM `*voidfs.VoidFS`.
pub const WorkspacePool = struct {
    gpa: Allocator,
    io: std.Io,
    sessions_dir: []u8,
    max_sessions: usize = default_max_sessions,
    clock: u64 = 1,
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,

    /// Initializes the workspace pool anchored at `sessions_dir` (for `/void/self/history/`).
    pub fn init(gpa: Allocator, io: std.Io, sessions_dir: []const u8) Allocator.Error!WorkspacePool {
        return .{
            .gpa = gpa,
            .io = io,
            .sessions_dir = try gpa.dupe(u8, sessions_dir),
        };
    }

    /// Destroys every cached `VoidFS` workspace cleanly.
    pub fn deinit(self: *WorkspacePool) void {
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.gpa.free(self.sessions_dir);
    }

    /// Returns the existing `*voidfs.VoidFS` for `session_id` without allocating, or `null`.
    pub fn getExisting(self: *WorkspacePool, session_id: []const u8) ?*voidfs.VoidFS {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.session_id, session_id)) return e.vfs;
        }
        return null;
    }

    /// Returns the live `*voidfs.VoidFS` for `session_id`, creating one lazily if needed.
    pub fn getOrCreate(self: *WorkspacePool, session_id: []const u8) Allocator.Error!*voidfs.VoidFS {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                self.clock += 1;
                e.last_touch = self.clock;
                return e.vfs;
            }
        }

        while (self.entries.items.len >= self.max_sessions) {
            self.evictOldestLocked();
        }

        const jpath = try self.gpa.print("{s}/{s}.jsonl", .{ self.sessions_dir, session_id });
        defer self.gpa.free(jpath);

        const vfs = try self.gpa.create(voidfs.VoidFS);
        errdefer self.gpa.destroy(vfs);
        vfs.* = try voidfs.VoidFS.init(self.gpa, self.io, jpath);
        errdefer vfs.deinit();

        const sid_dup = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid_dup);

        self.clock += 1;
        try self.entries.append(self.gpa, .{
            .session_id = sid_dup,
            .vfs = vfs,
            .last_touch = self.clock,
        });
        return vfs;
    }

    /// Advances and returns the logical turn counter for `session_id` (used for staleness tracking).
    pub fn bumpTurn(self: *WorkspacePool, session_id: []const u8) u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                e.turn_counter += 1;
                return e.turn_counter;
            }
        }
        return 1;
    }

    /// Returns the current logical turn number for `session_id`.
    pub fn currentTurn(self: *WorkspacePool, session_id: []const u8) u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.session_id, session_id)) return e.turn_counter;
        }
        return 1;
    }

    /// Removes and destroys the workspace for `session_id` (e.g. on `DELETE /sessions/:id`).
    pub fn remove(self: *WorkspacePool, session_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                var removed = self.entries.swapRemove(i);
                removed.deinit(self.gpa);
                return;
            }
        }
    }

    fn evictOldestLocked(self: *WorkspacePool) void {
        if (self.entries.items.len == 0) return;
        var oldest: usize = 0;
        for (self.entries.items[1..], 1..) |e, i| {
            if (e.last_touch < self.entries.items[oldest].last_touch) oldest = i;
        }
        var removed = self.entries.swapRemove(oldest);
        removed.deinit(self.gpa);
    }
};
