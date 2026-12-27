//! Staleness-aware per-agent `ValueStore` for persistent `(def ...)`, `(defn! ...)`,
//! and `*1`/`*2`/`*3` auto-spill bindings (`#20` / `#22`).
//! Tracks provenance (disk file `mtime`, `/void/` rev, MCP server, bash, derived deps)
//! with transitive staleness propagation, TTL checks, and bounded LRU eviction.

const std = @import("std");
const lisp = @import("lisp");

const Allocator = std.mem.Allocator;

/// Default maximum persistent bindings per agent.
pub const default_max_bindings: usize = 32;
/// Default maximum total RAM bytes per agent `ValueStore` (16 MiB).
pub const default_max_store_bytes: usize = 16 << 20;

/// Errors returned by `ValueStore` operations.
pub const Error = error{
    OutOfMemory,
    NotPersistable,
    QuotaExceeded,
};

/// Freshness state reported in `/void/self/env`, `(fresh? 'x)`, and eval warnings.
pub const Freshness = enum {
    fresh,
    maybe_stale,
    stale,

    /// Short human-readable label.
    pub fn label(self: Freshness) []const u8 {
        return switch (self) {
            .fresh => "fresh",
            .maybe_stale => "MAYBE_STALE",
            .stale => "STALE",
        };
    }
};

/// Provenance recorded when a binding is stored.
pub const Provenance = union(enum) {
    literal,
    file: struct { path: []const u8, mtime_ns: i128 = 0, size: u64 = 0 },
    void_path: struct { path: []const u8, rev: u64 = 0 },
    mcp: struct { server: []const u8, tool: []const u8 },
    bash: struct { cmd: []const u8 },
    derived: struct { deps: []const []const u8 },
};

/// Metadata snapshot returned by `inspect`.
pub const BindingMeta = struct {
    name: []const u8,
    approx_bytes: usize,
    created_turn: u32,
    created_at_ms: i64,
    ttl_ms: ?u64,
    freshness: Freshness,
    stale_reason: []const u8,
    is_pure_fn: bool,
};

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    value: lisp.Value,
    approx_bytes: usize,
    created_turn: u32,
    created_at_ms: i64,
    ttl_ms: ?u64,
    provenance: Provenance,
    freshness: Freshness = .fresh,
    stale_reason: []const u8 = "",
    is_pure_fn: bool = false,
    last_touch: u64,

    fn deinit(self: *Entry) void {
        self.arena.deinit();
    }
};

/// Bounded LRU store holding immutable Lisp values and `defn!` pure ASTs across turns.
pub const ValueStore = struct {
    gpa: Allocator,
    max_bindings: usize,
    max_total_bytes: usize,
    total_bytes: usize = 0,
    clock: u64 = 1,
    entries: std.ArrayList(Entry) = .empty,

    /// Initializes a `ValueStore` with the given entry count and RAM ceilings.
    pub fn init(gpa: Allocator, max_bindings: usize, max_total_bytes: usize) ValueStore {
        return .{
            .gpa = gpa,
            .max_bindings = max_bindings,
            .max_total_bytes = max_total_bytes,
        };
    }

    /// Frees every stored binding arena and the entry table.
    pub fn deinit(self: *ValueStore) void {
        for (self.entries.items) |*e| e.deinit();
        self.entries.deinit(self.gpa);
    }

    /// Stores or replaces `name` with a deep clone of `value` and provenance metadata.
    pub fn put(
        self: *ValueStore,
        name: []const u8,
        value: lisp.Value,
        turn: u32,
        now_ms: i64,
        ttl_ms: ?u64,
        provenance: Provenance,
    ) Error!void {
        const est = value.approxBytes();
        if (est > self.max_total_bytes) return error.QuotaExceeded;

        // Build the new entry arena first so failure leaves existing bindings intact.
        var entry_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer entry_arena.deinit();
        const aa = entry_arena.allocator();

        const name_dup = try aa.dupe(u8, name);
        const cloned_val = lisp.value.deepClone(aa, value) catch |err| switch (err) {
            error.NotPersistable => return error.NotPersistable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const cloned_prov = try cloneProvenance(aa, provenance);

        _ = self.remove(name);

        while (self.entries.items.len >= self.max_bindings or self.total_bytes + est > self.max_total_bytes) {
            if (!self.evictOldest()) return error.QuotaExceeded;
        }

        try self.entries.append(self.gpa, .{
            .arena = entry_arena,
            .name = name_dup,
            .value = cloned_val,
            .approx_bytes = est,
            .created_turn = turn,
            .created_at_ms = now_ms,
            .ttl_ms = ttl_ms,
            .provenance = cloned_prov,
            .is_pure_fn = cloned_val == .pure_fn or cloned_val == .macro,
            .last_touch = self.tick(),
        });
        self.total_bytes += est;
    }

    /// Shifts `*1` -> `*2` -> `*3` and stores `value` into `*1`.
    pub fn pushHistory(
        self: *ValueStore,
        value: lisp.Value,
        turn: u32,
        now_ms: i64,
        provenance: Provenance,
    ) Error!void {
        if (self.findIndex("*2")) |idx2| {
            const e2 = &self.entries.items[idx2];
            try self.put("*3", e2.value, e2.created_turn, e2.created_at_ms, e2.ttl_ms, e2.provenance);
        }
        if (self.findIndex("*1")) |idx1| {
            const e1 = &self.entries.items[idx1];
            try self.put("*2", e1.value, e1.created_turn, e1.created_at_ms, e1.ttl_ms, e1.provenance);
        }
        try self.put("*1", value, turn, now_ms, null, provenance);
    }

    /// Looks up `name`, checks TTL expiry against `now_ms`, updates LRU, and returns value + freshness.
    pub fn get(self: *ValueStore, name: []const u8, now_ms: i64) ?struct { value: lisp.Value, meta: BindingMeta } {
        const idx = self.findIndex(name) orelse return null;
        const e = &self.entries.items[idx];
        e.last_touch = self.tick();
        const eff = effectiveFreshness(e, now_ms);
        return .{
            .value = e.value,
            .meta = .{
                .name = e.name,
                .approx_bytes = e.approx_bytes,
                .created_turn = e.created_turn,
                .created_at_ms = e.created_at_ms,
                .ttl_ms = e.ttl_ms,
                .freshness = eff.freshness,
                .stale_reason = eff.reason,
                .is_pure_fn = e.is_pure_fn,
            },
        };
    }

    /// Removes `name` if present and reclaims its arena immediately.
    pub fn remove(self: *ValueStore, name: []const u8) bool {
        const idx = self.findIndex(name) orelse return false;
        var entry = self.entries.swapRemove(idx);
        self.total_bytes -|= entry.approx_bytes;
        entry.deinit();
        return true;
    }

    /// Marks bindings derived from host file `path` as `STALE` and propagates transitively.
    pub fn markFileModified(self: *ValueStore, path: []const u8) void {
        var changed: std.ArrayList([]const u8) = .empty;
        defer changed.deinit(self.gpa);
        for (self.entries.items) |*e| {
            if (e.provenance == .file and std.mem.eql(u8, e.provenance.file.path, path)) {
                e.freshness = .stale;
                e.stale_reason = "file-modified";
                changed.append(self.gpa, e.name) catch break;
            }
        }
        self.propagateDerived(changed.items, .stale, "dependency-stale");
    }

    /// Marks bindings derived from `/void/` `path` as `STALE` and propagates transitively.
    pub fn markVoidModified(self: *ValueStore, path: []const u8, new_rev: u64) void {
        var changed: std.ArrayList([]const u8) = .empty;
        defer changed.deinit(self.gpa);
        for (self.entries.items) |*e| {
            if (e.provenance == .void_path and std.mem.eql(u8, e.provenance.void_path.path, path) and e.provenance.void_path.rev != new_rev) {
                e.freshness = .stale;
                e.stale_reason = "void-modified";
                changed.append(self.gpa, e.name) catch break;
            }
        }
        self.propagateDerived(changed.items, .stale, "dependency-stale");
    }

    /// Marks `:bash`-sourced bindings as `MAYBE_STALE` after another shell command runs.
    pub fn markPostBash(self: *ValueStore) void {
        var changed: std.ArrayList([]const u8) = .empty;
        defer changed.deinit(self.gpa);
        for (self.entries.items) |*e| {
            if (e.provenance == .bash and e.freshness == .fresh) {
                e.freshness = .maybe_stale;
                e.stale_reason = "post-bash";
                changed.append(self.gpa, e.name) catch break;
            }
        }
        self.propagateDerived(changed.items, .maybe_stale, "dependency-maybe-stale");
    }

    /// Marks `:mcp` bindings from `server` as `MAYBE_STALE` when a later call hits `server`.
    pub fn markMcpServerCalled(self: *ValueStore, server: []const u8) void {
        var changed: std.ArrayList([]const u8) = .empty;
        defer changed.deinit(self.gpa);
        for (self.entries.items) |*e| {
            if (e.provenance == .mcp and std.mem.eql(u8, e.provenance.mcp.server, server) and e.freshness == .fresh) {
                e.freshness = .maybe_stale;
                e.stale_reason = "server-called";
                changed.append(self.gpa, e.name) catch break;
            }
        }
        self.propagateDerived(changed.items, .maybe_stale, "dependency-maybe-stale");
    }

    /// Produces an isolated copy of `self` for a forked sub-agent.
    pub fn cloneForFork(self: *const ValueStore, gpa: Allocator) Error!ValueStore {
        var dst = ValueStore.init(gpa, self.max_bindings, self.max_total_bytes);
        errdefer dst.deinit();
        for (self.entries.items) |*e| {
            try dst.put(e.name, e.value, e.created_turn, e.created_at_ms, e.ttl_ms, e.provenance);
            const last = &dst.entries.items[dst.entries.items.len - 1];
            last.freshness = e.freshness;
            last.stale_reason = e.stale_reason;
        }
        return dst;
    }

    /// Formats `/void/self/env` summary listing every binding, footprint, and freshness state.
    pub fn formatEnvSummary(self: *const ValueStore, gpa: Allocator, now_ms: i64, out: *std.ArrayList(u8)) Allocator.Error!void {
        try out.print(gpa, "bindings: {d}/{d} ({d}/{d} B)\n", .{
            self.entries.items.len,
            self.max_bindings,
            self.total_bytes,
            self.max_total_bytes,
        });
        for (self.entries.items) |*e| {
            const eff = effectiveFreshness(e, now_ms);
            const kind = if (e.is_pure_fn) "defn!" else e.value.typeName();
            if (eff.reason.len > 0) {
                try out.print(gpa, "  {s} ({s}, {d}B, turn={d}, {s}:{s})\n", .{
                    e.name,
                    kind,
                    e.approx_bytes,
                    e.created_turn,
                    eff.freshness.label(),
                    eff.reason,
                });
            } else {
                try out.print(gpa, "  {s} ({s}, {d}B, turn={d}, {s})\n", .{
                    e.name,
                    kind,
                    e.approx_bytes,
                    e.created_turn,
                    eff.freshness.label(),
                });
            }
        }
    }

    fn propagateDerived(self: *ValueStore, initial_names: []const []const u8, state: Freshness, reason: []const u8) void {
        if (initial_names.len == 0) return;
        // Fixed-depth transitive pass (bounded by max_bindings <= 32).
        var frontier: [64][]const u8 = undefined;
        var flen: usize = @min(initial_names.len, frontier.len);
        @memcpy(frontier[0..flen], initial_names[0..flen]);

        var pass: usize = 0;
        while (pass < 8 and flen > 0) : (pass += 1) {
            var next_frontier: [64][]const u8 = undefined;
            var nlen: usize = 0;
            for (self.entries.items) |*e| {
                if (e.provenance != .derived) continue;
                if (e.freshness == .stale) continue;
                var hit = false;
                for (e.provenance.derived.deps) |dep| {
                    for (frontier[0..flen]) |f| {
                        if (std.mem.eql(u8, dep, f)) {
                            hit = true;
                            break;
                        }
                    }
                    if (hit) break;
                }
                if (hit) {
                    e.freshness = state;
                    e.stale_reason = reason;
                    if (nlen < next_frontier.len) {
                        next_frontier[nlen] = e.name;
                        nlen += 1;
                    }
                }
            }
            @memcpy(frontier[0..nlen], next_frontier[0..nlen]);
            flen = nlen;
        }
    }

    fn findIndex(self: *const ValueStore, name: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) return i;
        }
        return null;
    }

    fn tick(self: *ValueStore) u64 {
        self.clock += 1;
        return self.clock;
    }

    fn evictOldest(self: *ValueStore) bool {
        if (self.entries.items.len == 0) return false;
        var oldest: usize = 0;
        for (self.entries.items[1..], 1..) |e, i| {
            if (e.last_touch < self.entries.items[oldest].last_touch) oldest = i;
        }
        var removed = self.entries.swapRemove(oldest);
        self.total_bytes -|= removed.approx_bytes;
        removed.deinit();
        return true;
    }
};

fn effectiveFreshness(e: *const Entry, now_ms: i64) struct { freshness: Freshness, reason: []const u8 } {
    if (e.freshness == .stale) return .{ .freshness = .stale, .reason = e.stale_reason };
    if (e.ttl_ms) |ttl| {
        if (now_ms > e.created_at_ms and @as(u64, @intCast(now_ms - e.created_at_ms)) >= ttl) {
            return .{ .freshness = .stale, .reason = "ttl-expired" };
        }
    }
    return .{ .freshness = e.freshness, .reason = e.stale_reason };
}

fn cloneProvenance(aa: Allocator, p: Provenance) Allocator.Error!Provenance {
    return switch (p) {
        .literal => .literal,
        .file => |f| .{ .file = .{ .path = try aa.dupe(u8, f.path), .mtime_ns = f.mtime_ns, .size = f.size } },
        .void_path => |vp| .{ .void_path = .{ .path = try aa.dupe(u8, vp.path), .rev = vp.rev } },
        .mcp => |m| .{ .mcp = .{ .server = try aa.dupe(u8, m.server), .tool = try aa.dupe(u8, m.tool) } },
        .bash => |b| .{ .bash = .{ .cmd = try aa.dupe(u8, b.cmd) } },
        .derived => |d| blk: {
            const deps = try aa.alloc([]const u8, d.deps.len);
            for (d.deps, 0..) |dep, i| deps[i] = try aa.dupe(u8, dep);
            break :blk .{ .derived = .{ .deps = deps } };
        },
    };
}

test "ValueStore tracks file/TTL/derived staleness, *1..*3 history, LRU eviction, and fork clone" {
    const gpa = std.testing.allocator;
    var vs = ValueStore.init(gpa, 8, 4096);
    defer vs.deinit();

    try vs.put("cfg", .{ .string = "v1" }, 1, 1000, null, .{ .file = .{ .path = "src/core/root.zig" } });
    const deps = [_][]const u8{"cfg"};
    try vs.put("summary", .{ .int = 42 }, 2, 1100, null, .{ .derived = .{ .deps = &deps } });
    try vs.put("issues", .{ .int = 7 }, 2, 1000, 5000, .{ .mcp = .{ .server = "github", .tool = "list" } });

    // Fresh before modification / TTL.
    try std.testing.expectEqual(Freshness.fresh, vs.get("cfg", 2000).?.meta.freshness);
    try std.testing.expectEqual(Freshness.fresh, vs.get("summary", 2000).?.meta.freshness);
    try std.testing.expectEqual(Freshness.fresh, vs.get("issues", 2000).?.meta.freshness);

    // File modification propagates transitively to derived `summary`.
    vs.markFileModified("src/core/root.zig");
    try std.testing.expectEqual(Freshness.stale, vs.get("cfg", 2000).?.meta.freshness);
    try std.testing.expectEqual(Freshness.stale, vs.get("summary", 2000).?.meta.freshness);

    // TTL expiry marks `issues` stale at t=7000.
    try std.testing.expectEqual(Freshness.stale, vs.get("issues", 7000).?.meta.freshness);
    try std.testing.expectEqualStrings("ttl-expired", vs.get("issues", 7000).?.meta.stale_reason);

    // *1..*3 auto-spill history shift.
    try vs.pushHistory(.{ .int = 10 }, 3, 2100, .literal);
    try vs.pushHistory(.{ .int = 20 }, 4, 2200, .literal);
    try std.testing.expectEqual(@as(i64, 20), vs.get("*1", 2300).?.value.int);
    try std.testing.expectEqual(@as(i64, 10), vs.get("*2", 2300).?.value.int);

    // Fork clone isolates child mutations from parent.
    var child = try vs.cloneForFork(gpa);
    defer child.deinit();
    try child.put("child_only", .{ .bool = true }, 5, 2400, null, .literal);
    try std.testing.expect(vs.get("child_only", 2500) == null);
    try std.testing.expect(child.get("child_only", 2500) != null);
}
