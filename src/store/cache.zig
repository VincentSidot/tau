//! Bounded LRU linearization cache and deep node cloning for `store.Store`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Maximum number of active linearized sessions retained in `Store`'s LRU cache.
pub const linear_cache_capacity: usize = 8;

const LinearCacheEntry = struct {
    session_id: []u8,
    head_id: []u8,
    owned: store.OwnedNodes,
    last_used: u64,

    fn deinit(self: *LinearCacheEntry, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.head_id);
        self.owned.deinit();
    }
};

/// Bounded LRU cache mapping `(session_id, head_id)` to cloned linearized `OwnedNodes`.
pub const LinearCache = struct {
    slots: [linear_cache_capacity]?LinearCacheEntry = @splat(null),
    tick: u64 = 0,

    /// Releases all cached entries.
    pub fn deinit(self: *LinearCache, gpa: Allocator) void {
        for (&self.slots) |*slot| {
            if (slot.*) |*entry| {
                entry.deinit(gpa);
                slot.* = null;
            }
        }
    }

    /// Evicts any cached entries belonging to `session_id`.
    pub fn invalidate(self: *LinearCache, gpa: Allocator, session_id: []const u8) void {
        for (&self.slots) |*slot| {
            if (slot.*) |*entry| {
                if (std.mem.eql(u8, entry.session_id, session_id)) {
                    entry.deinit(gpa);
                    slot.* = null;
                }
            }
        }
    }

    /// Looks up cached nodes for `(session_id, head_id)` and refreshes LRU recency.
    pub fn lookup(self: *LinearCache, session_id: []const u8, head_id: []const u8) ?[]const protocol.SessionNode {
        for (&self.slots) |*slot| {
            if (slot.*) |*entry| {
                if (std.mem.eql(u8, entry.session_id, session_id) and std.mem.eql(u8, entry.head_id, head_id)) {
                    self.tick += 1;
                    entry.last_used = self.tick;
                    return entry.owned.nodes;
                }
            }
        }
        return null;
    }

    /// Best-effort insert of `(session_id, head_id, nodes)` into the bounded LRU cache.
    pub fn put(self: *LinearCache, gpa: Allocator, session_id: []const u8, head_id: []const u8, nodes: []const protocol.SessionNode) void {
        var cloned = cloneOwnedNodes(gpa, nodes) catch return;
        const sid_copy = gpa.dupe(u8, session_id) catch {
            cloned.deinit();
            return;
        };
        const head_copy = gpa.dupe(u8, head_id) catch {
            gpa.free(sid_copy);
            cloned.deinit();
            return;
        };

        var target_idx: usize = 0;
        var oldest_tick: u64 = std.math.maxInt(u64);
        for (self.slots, 0..) |slot_opt, i| {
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
        if (self.slots[target_idx]) |*old| {
            old.deinit(gpa);
        }
        self.tick += 1;
        self.slots[target_idx] = .{
            .session_id = sid_copy,
            .head_id = head_copy,
            .owned = cloned,
            .last_used = self.tick,
        };
    }
};

/// Deep-clones a slice of `protocol.SessionNode` into a fresh arena-owned `OwnedNodes`.
pub fn cloneOwnedNodes(gpa: Allocator, src: []const protocol.SessionNode) Allocator.Error!store.OwnedNodes {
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

        var cloned_mcp_changed: ?protocol.mcp_notice.McpChangedMeta = null;
        if (n.mcp_changed) |mc| {
            const entries = try a.alloc(protocol.mcp_notice.ChangedEntry, mc.entries.len);
            for (mc.entries, 0..) |e, j| {
                entries[j] = .{
                    .uri = try a.dupe(u8, e.uri),
                    .name = try a.dupe(u8, e.name),
                    .title = if (e.title) |t| try a.dupe(u8, t) else null,
                    .status = try a.dupe(u8, e.status),
                };
            }
            cloned_mcp_changed = .{
                .server = try a.dupe(u8, mc.server),
                .entries = entries,
            };
        }

        var cloned_mcp_res: ?[]const protocol.mcp_notice.ServerResourcesSnapshot = null;
        if (n.mcp_resources) |srvs| {
            const out_srvs = try a.alloc(protocol.mcp_notice.ServerResourcesSnapshot, srvs.len);
            for (srvs, 0..) |srv, j| {
                const res_list = try a.alloc(protocol.mcp_notice.ResourceSnapshot, srv.resources.len);
                for (srv.resources, 0..) |r, k| {
                    res_list[k] = .{
                        .uri = try a.dupe(u8, r.uri),
                        .name = try a.dupe(u8, r.name),
                        .title = if (r.title) |t| try a.dupe(u8, t) else null,
                        .last_modified = if (r.last_modified) |lm| try a.dupe(u8, lm) else null,
                    };
                }
                out_srvs[j] = .{
                    .server = try a.dupe(u8, srv.server),
                    .resources = res_list,
                };
            }
            cloned_mcp_res = out_srvs;
        }

        out[i] = .{
            .id = try a.dupe(u8, n.id),
            .parent = if (n.parent) |p| try a.dupe(u8, p) else null,
            .ts = n.ts,
            .kind = n.kind,
            .content = if (n.content) |c| try a.dupe(u8, c) else null,
            .source = if (n.source) |s| try a.dupe(u8, s) else null,
            .task_id = if (n.task_id) |t| try a.dupe(u8, t) else null,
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
            .notice = if (n.notice) |nt| try a.dupe(u8, nt) else null,
            .mcp_changed = cloned_mcp_changed,
            .mcp_resources = cloned_mcp_res,
        };
    }
    return .{ .arena = arena, .nodes = out };
}
