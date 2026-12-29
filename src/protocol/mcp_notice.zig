//! Structured MCP resource snapshot and change-notice wire types (`#110`).
//! Persisted on initial MCP instruction nodes and open-thread change notices
//! so updates are announced once across restarts and rendered cleanly by UIs.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Structured `SessionNode.notice` / `TurnEvent.notice` value for MCP resource updates (`#110`).
pub const notice_mcp_changed: []const u8 = "mcp_changed";

/// Snapshot of one MCP resource (`uri` + `lastModified` + label) persisted on
/// initial instruction nodes and notice nodes so changes survive daemon restarts (`#110`).
pub const ResourceSnapshot = struct {
    uri: []const u8,
    name: []const u8 = "",
    title: ?[]const u8 = null,
    last_modified: ?[]const u8 = null,
};

/// Resource snapshot group for one MCP server persisted on a session node (`#110`).
pub const ServerResourcesSnapshot = struct {
    server: []const u8,
    resources: []const ResourceSnapshot = &.{},
};

/// One changed or removed MCP entry attached to a structured `mcp_changed` notice (`#110`).
pub const ChangedEntry = struct {
    uri: []const u8,
    name: []const u8 = "",
    title: ?[]const u8 = null,
    /// `"changed"` (updated or newly listed) or `"removed"` (gone / no longer essential).
    status: []const u8 = "changed",
};

/// Structured metadata carried on `notice: "mcp_changed"` session nodes and SSE events (`#110`)
/// so `tau-studio` and `tau chat` render a compact line without parsing free text.
pub const McpChangedMeta = struct {
    server: []const u8,
    entries: []const ChangedEntry = &.{},
};

/// Maximum number of individual entry names displayed before counting the remainder (`#110`).
pub const max_named_entries: usize = 5;

/// Extracts the trailing path segment of a URI as a fallback display name.
pub fn uriTail(uri: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, uri, "/");
    if (std.mem.findScalarLast(u8, trimmed, '/')) |idx| {
        const tail = trimmed[idx + 1 ..];
        if (tail.len > 0) return tail;
    }
    return uri;
}

/// Appends `raw` onto `out` with newlines/control chars flattened to single spaces
/// so notices are strictly single-line.
pub fn appendSingleLine(gpa: Allocator, out: *std.ArrayList(u8), raw: []const u8) Allocator.Error!void {
    var prev_space = false;
    for (raw) |c| {
        if (c == '\n' or c == '\r' or c == '\t' or c < 0x20) {
            if (!prev_space and out.items.len > 0) {
                try out.append(gpa, ' ');
                prev_space = true;
            }
        } else {
            try out.append(gpa, c);
            prev_space = (c == ' ');
        }
    }
}

/// Formats a compact one-line UI label from structured `McpChangedMeta` for `tau chat`
/// without parsing the model-facing notice text (`#110`).
pub fn formatCompactNoticeAlloc(gpa: Allocator, meta: McpChangedMeta) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.append(gpa, '[');
    try appendSingleLine(gpa, &out, meta.server);
    try out.appendSlice(gpa, "] ");

    var changed_count: usize = 0;
    var removed_count: usize = 0;
    for (meta.entries) |e| {
        if (std.mem.eql(u8, e.status, "removed")) {
            removed_count += 1;
        } else {
            changed_count += 1;
        }
    }

    var remaining_slots: usize = max_named_entries;
    if (changed_count > 0) {
        try out.appendSlice(gpa, "updated ");
        try appendCompactGroup(gpa, &out, meta.entries, false, &remaining_slots);
    }
    if (removed_count > 0) {
        if (changed_count > 0) try out.appendSlice(gpa, "; ");
        try out.appendSlice(gpa, "removed ");
        try appendCompactGroup(gpa, &out, meta.entries, true, &remaining_slots);
    }
    if (changed_count == 0 and removed_count == 0) {
        try out.appendSlice(gpa, "updated");
    }
    return out.toOwnedSlice(gpa);
}

fn appendCompactGroup(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    entries: []const ChangedEntry,
    want_removed: bool,
    remaining_slots: *usize,
) Allocator.Error!void {
    var shown: usize = 0;
    var extra: usize = 0;
    for (entries) |e| {
        const is_rem = std.mem.eql(u8, e.status, "removed");
        if (is_rem != want_removed) continue;
        if (remaining_slots.* > 0) {
            if (shown > 0) try out.appendSlice(gpa, ", ");
            try appendCompactName(gpa, out, e);
            shown += 1;
            remaining_slots.* -= 1;
        } else {
            extra += 1;
        }
    }
    if (extra > 0) {
        if (shown > 0) {
            try out.print(gpa, ", and {d} more", .{extra});
        } else if (extra == 1) {
            try out.appendSlice(gpa, "1 entry");
        } else {
            try out.print(gpa, "{d} entries", .{extra});
        }
    }
}

fn appendCompactName(gpa: Allocator, out: *std.ArrayList(u8), e: ChangedEntry) Allocator.Error!void {
    if (e.title) |t| {
        const tr = std.mem.trim(u8, t, " \t\r\n");
        if (tr.len > 0) {
            try out.append(gpa, '"');
            try appendSingleLine(gpa, out, tr);
            try out.append(gpa, '"');
            return;
        }
    }
    const fallback = if (e.name.len > 0) e.name else uriTail(e.uri);
    try appendSingleLine(gpa, out, fallback);
}

test "formatCompactNoticeAlloc formats single, removed, mixed, and >5 overflow cleanly" {
    const gpa = std.testing.allocator;

    const single = try formatCompactNoticeAlloc(gpa, .{
        .server = "kerr",
        .entries = &.{.{
            .uri = "kerr://entry/eng",
            .name = "engineering-principles",
            .title = "Engineering principles",
            .status = "changed",
        }},
    });
    defer gpa.free(single);
    try std.testing.expectEqualStrings("[kerr] updated \"Engineering principles\"", single);

    const mixed = try formatCompactNoticeAlloc(gpa, .{
        .server = "docs",
        .entries = &.{
            .{ .uri = "docs://a", .name = "a", .title = "Alpha", .status = "changed" },
            .{ .uri = "docs://b", .name = "b", .title = "Beta", .status = "removed" },
        },
    });
    defer gpa.free(mixed);
    try std.testing.expectEqualStrings("[docs] updated \"Alpha\"; removed \"Beta\"", mixed);

    const many = try formatCompactNoticeAlloc(gpa, .{
        .server = "kerr",
        .entries = &.{
            .{ .uri = "k://1", .name = "e1", .status = "changed" },
            .{ .uri = "k://2", .name = "e2", .status = "changed" },
            .{ .uri = "k://3", .name = "e3", .status = "changed" },
            .{ .uri = "k://4", .name = "e4", .status = "changed" },
            .{ .uri = "k://5", .name = "e5", .status = "changed" },
            .{ .uri = "k://6", .name = "e6", .status = "changed" },
            .{ .uri = "k://7", .name = "e7", .status = "changed" },
        },
    });
    defer gpa.free(many);
    try std.testing.expectEqualStrings("[kerr] updated e1, e2, e3, e4, e5, and 2 more", many);
}
