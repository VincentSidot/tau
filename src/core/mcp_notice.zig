//! Open-thread MCP resource change detection and one-line notice formatting (`#110`).
//! Generic for any MCP server that declares `capabilities.resources.subscribe`:
//! compares persisted `{uri, lastModified}` snapshots against the server's current
//! resource list and appends at most one single-line `.system` notice per change.

const std = @import("std");
const protocol = @import("protocol");
const core = @import("root.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const McpBridge = core.mcp_bridge_mod.McpBridge;

const Allocator = std.mem.Allocator;
const mcp_notice = protocol.mcp_notice;

/// Checks every subscribing MCP server in `mcp_bridge` against the active branch's
/// persisted `mcp_resources` snapshots and appends one `.system` notice node (plus
/// a `.notice` `TurnEvent`) for each server whose essential resources changed (`#110`).
///
/// Emits nothing when:
/// - the thread has none of a server's instructions (no persisted snapshot on the branch),
/// - the thread is not allowed to use any tool of that server, or
/// - every resource's `uri` and `last_modified` matches the latest persisted snapshot.
pub fn emitOpenThreadNotices(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    target_branch: []const u8,
    mcp_bridge: *const McpBridge,
    tool_mode: ?[]const u8,
    allowed_tools: ?[]const []const u8,
    is_private: bool,
    sink: ?core.EventSink,
) core.Error!void {
    if (mcp_bridge.server_resources.len == 0) return;

    var branch = try engine.store.linearizeBranch(session_id, target_branch);
    defer branch.deinit();

    var latest_known: std.StringHashMapUnmanaged([]const mcp_notice.ResourceSnapshot) = .empty;
    defer latest_known.deinit(gpa);
    for (branch.nodes) |node| {
        if (node.kind != .system) continue;
        const snaps = node.mcp_resources orelse continue;
        for (snaps) |s| {
            try latest_known.put(gpa, s.server, s.resources);
        }
    }
    if (latest_known.count() == 0) return;

    for (mcp_bridge.server_resources) |cur_srv| {
        const prev_res = latest_known.get(cur_srv.server) orelse continue;
        if (!serverHasAllowedTool(mcp_bridge, cur_srv.server, tool_mode, allowed_tools, is_private)) continue;

        var changed: std.ArrayList(mcp_notice.ChangedEntry) = .empty;
        defer changed.deinit(gpa);
        var removed: std.ArrayList(mcp_notice.ChangedEntry) = .empty;
        defer removed.deinit(gpa);

        try diffResourceLists(gpa, prev_res, cur_srv.resources, &changed, &removed);
        if (changed.items.len == 0 and removed.items.len == 0) continue;

        const notice_text = try formatNoticeLineAlloc(gpa, cur_srv.server, changed.items, removed.items);
        defer gpa.free(notice_text);

        var all_entries: std.ArrayList(mcp_notice.ChangedEntry) = .empty;
        defer all_entries.deinit(gpa);
        try all_entries.ensureTotalCapacity(gpa, changed.items.len + removed.items.len);
        all_entries.appendSliceAssumeCapacity(changed.items);
        all_entries.appendSliceAssumeCapacity(removed.items);

        const srv_snaps = [_]mcp_notice.ServerResourcesSnapshot{cur_srv};
        const meta: mcp_notice.McpChangedMeta = .{
            .server = cur_srv.server,
            .entries = all_entries.items,
        };
        const nid = try engine.store.appendNodeOnBranch(session_id, target_branch, null, .{
            .id = "",
            .kind = .system,
            .content = notice_text,
            .notice = mcp_notice.notice_mcp_changed,
            .mcp_changed = meta,
            .mcp_resources = &srv_snaps,
        });
        gpa.free(nid);

        if (sink) |s| {
            s.emit(.{
                .type = .notice,
                .notice = mcp_notice.notice_mcp_changed,
                .text = notice_text,
                .mcp_changed = meta,
            });
        }
    }
}

/// Returns `true` iff this turn may invoke at least one tool provided by `server_name`.
pub fn serverHasAllowedTool(
    mcp_bridge: *const McpBridge,
    server_name: []const u8,
    tool_mode: ?[]const u8,
    allowed_tools: ?[]const []const u8,
    is_private: bool,
) bool {
    if (tool_mode) |tm| {
        if (std.ascii.eqlIgnoreCase(tm, "none")) return false;
    }
    for (mcp_bridge.entries.items) |e| {
        if (!std.mem.eql(u8, e.server_name, server_name)) continue;
        if (is_private and tool_dispatch.isPrivateBlockedTool(e.exposed_name)) continue;
        if (!tool_dispatch.isToolAllowed(tool_mode, allowed_tools, e.exposed_name)) continue;
        if (e.mode == .eval and !tool_dispatch.isToolAllowed(tool_mode, allowed_tools, "eval")) continue;
        return true;
    }
    return false;
}

/// Computes `changed` (updated or newly listed) and `removed` (gone or no longer listed)
/// entries between `prev` and `cur` resource snapshots.
pub fn diffResourceLists(
    gpa: Allocator,
    prev: []const mcp_notice.ResourceSnapshot,
    cur: []const mcp_notice.ResourceSnapshot,
    changed: *std.ArrayList(mcp_notice.ChangedEntry),
    removed: *std.ArrayList(mcp_notice.ChangedEntry),
) Allocator.Error!void {
    for (cur) |c| {
        const old_opt = findResourceByUri(prev, c.uri);
        const is_changed = if (old_opt) |old|
            !optStrEql(old.last_modified, c.last_modified)
        else
            true;
        if (is_changed) {
            try changed.append(gpa, .{
                .uri = c.uri,
                .name = c.name,
                .title = c.title,
                .status = "changed",
            });
        }
    }
    for (prev) |p| {
        if (findResourceByUri(cur, p.uri) == null) {
            try removed.append(gpa, .{
                .uri = p.uri,
                .name = p.name,
                .title = p.title,
                .status = "removed",
            });
        }
    }
}

/// Formats a single-line model-facing notice naming up to 5 entries and counting
/// any remainder, without ever including entry content (`#110`).
pub fn formatNoticeLineAlloc(
    gpa: Allocator,
    server: []const u8,
    changed: []const mcp_notice.ChangedEntry,
    removed: []const mcp_notice.ChangedEntry,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "[MCP:");
    try mcp_notice.appendSingleLine(gpa, &out, server);
    try out.appendSlice(gpa, "] ");

    var remaining_slots: usize = mcp_notice.max_named_entries;
    if (changed.len > 0 and removed.len == 0) {
        try out.appendSlice(gpa, "Changed since this conversation began: ");
        try appendFormattedEntries(gpa, &out, changed, &remaining_slots);
        try out.appendSlice(gpa, ". The version above is the old one; read it again only if it matters here.");
    } else if (changed.len == 0 and removed.len > 0) {
        try out.appendSlice(gpa, "Removed or no longer essential since this conversation began: ");
        try appendFormattedEntries(gpa, &out, removed, &remaining_slots);
        try out.appendSlice(gpa, ". The version above is the old one; do not rely on it without checking.");
    } else {
        try out.appendSlice(gpa, "Changed since this conversation began: ");
        try appendFormattedEntries(gpa, &out, changed, &remaining_slots);
        try out.appendSlice(gpa, "; removed or no longer essential: ");
        try appendFormattedEntries(gpa, &out, removed, &remaining_slots);
        try out.appendSlice(gpa, ". The version above is the old one; read it again only if it matters here.");
    }
    return out.toOwnedSlice(gpa);
}

fn appendFormattedEntries(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    entries: []const mcp_notice.ChangedEntry,
    remaining_slots: *usize,
) Allocator.Error!void {
    const show = @min(entries.len, remaining_slots.*);
    remaining_slots.* -= show;
    const extra = entries.len - show;

    for (entries[0..show], 0..) |e, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        try appendEntryLabel(gpa, out, e);
    }
    if (extra > 0) {
        if (show > 0) {
            try out.print(gpa, ", and {d} more", .{extra});
        } else if (extra == 1) {
            try out.appendSlice(gpa, "1 entry");
        } else {
            try out.print(gpa, "{d} entries", .{extra});
        }
    }
}

fn appendEntryLabel(gpa: Allocator, out: *std.ArrayList(u8), e: mcp_notice.ChangedEntry) Allocator.Error!void {
    const slug = if (e.name.len > 0) e.name else mcp_notice.uriTail(e.uri);
    if (e.title) |t| {
        const tr = std.mem.trim(u8, t, " \t\r\n");
        if (tr.len > 0) {
            try out.append(gpa, '"');
            try mcp_notice.appendSingleLine(gpa, out, tr);
            try out.append(gpa, '"');
            if (slug.len > 0 and !std.mem.eql(u8, tr, slug)) {
                try out.appendSlice(gpa, " (");
                try mcp_notice.appendSingleLine(gpa, out, slug);
                try out.append(gpa, ')');
            }
            return;
        }
    }
    try mcp_notice.appendSingleLine(gpa, out, if (slug.len > 0) slug else e.uri);
}

fn findResourceByUri(list: []const mcp_notice.ResourceSnapshot, uri: []const u8) ?mcp_notice.ResourceSnapshot {
    for (list) |r| {
        if (std.mem.eql(u8, r.uri, uri)) return r;
    }
    return null;
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

test "formatNoticeLineAlloc matches exact #110 format for single, removed, mixed, and >5 overflow" {
    const gpa = std.testing.allocator;

    const one = try formatNoticeLineAlloc(gpa, "kerr", &.{.{
        .uri = "kerr://entry/engineering-principles",
        .name = "engineering-principles",
        .title = "Engineering principles",
        .status = "changed",
    }}, &.{});
    defer gpa.free(one);
    try std.testing.expectEqualStrings(
        "[MCP:kerr] Changed since this conversation began: \"Engineering principles\" (engineering-principles). The version above is the old one; read it again only if it matters here.",
        one,
    );

    const rem = try formatNoticeLineAlloc(gpa, "docs", &.{}, &.{.{
        .uri = "docs://old",
        .name = "old-guide",
        .title = "Old guide",
        .status = "removed",
    }});
    defer gpa.free(rem);
    try std.testing.expectEqualStrings(
        "[MCP:docs] Removed or no longer essential since this conversation began: \"Old guide\" (old-guide). The version above is the old one; do not rely on it without checking.",
        rem,
    );

    const seven = [_]mcp_notice.ChangedEntry{
        .{ .uri = "k://1", .name = "s1", .title = "One" },
        .{ .uri = "k://2", .name = "s2", .title = "Two" },
        .{ .uri = "k://3", .name = "s3", .title = "Three" },
        .{ .uri = "k://4", .name = "s4", .title = "Four" },
        .{ .uri = "k://5", .name = "s5", .title = "Five" },
        .{ .uri = "k://6", .name = "s6", .title = "Six" },
        .{ .uri = "k://7", .name = "s7", .title = "Seven" },
    };
    const overflow = try formatNoticeLineAlloc(gpa, "kerr", &seven, &.{});
    defer gpa.free(overflow);
    try std.testing.expect(std.mem.findScalar(u8, overflow, '\n') == null);
    try std.testing.expect(std.mem.find(u8, overflow, "\"Five\" (s5), and 2 more.") != null);
    try std.testing.expect(std.mem.find(u8, overflow, "Six") == null);
}
