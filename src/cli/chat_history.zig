//! Session transcript history loading & branch linearization for `tau chat`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const chat_imagine = @import("chat_imagine.zig");
const chat_entry = @import("chat_entry.zig");
const chat_stream = @import("chat_stream.zig");
const chat_render = @import("chat_render.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;

/// What a session is, besides its words.
pub const About = struct {
    title_buf: [160]u8 = undefined,
    title_len: usize = 0,
    cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    cwd_len: usize = 0,
    /// tau-imagine works in it.
    draws: bool = false,

    /// Its name.
    pub fn title(self: *const About) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    /// The folder tau works in there, when the daemon says it.
    pub fn cwd(self: *const About) ?[]const u8 {
        return if (self.cwd_len > 0) self.cwd_buf[0..self.cwd_len] else null;
    }

    fn setTitle(self: *About, text: []const u8) void {
        const cut = protocol.truncateUtf8(text, self.title_buf.len);
        @memcpy(self.title_buf[0..cut.len], cut);
        self.title_len = cut.len;
    }
};

/// Fetches `GET /sessions/<sid>` and populates `entries` with the linearized history of `branch`
/// (used when resuming `tau chat -s <id>`, switching branches, or rolling back).
pub fn loadSessionHistory(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []const u8,
    branch: []const u8,
    entries: *std.ArrayList(chat_stream.ChatEntry),
    about: *About,
) Allocator.Error!bool {
    const path = try gpa.print("/sessions/{s}", .{session_id});
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch return false;
    defer resp.deinit(gpa);
    if (resp.status != 200) return false;
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    try populateHistoryFromDetail(gpa, parsed.value, branch, entries);
    about.setTitle(parsed.value.summary.title orelse "");
    const cwd = parsed.value.summary.cwd;
    about.cwd_len = if (cwd.len <= about.cwd_buf.len) cwd.len else 0;
    @memcpy(about.cwd_buf[0..about.cwd_len], cwd[0..about.cwd_len]);
    about.draws = std.mem.eql(u8, parsed.value.summary.kind orelse "", "imagine") or chat_imagine.isIn(entries.items);
    return true;
}

/// Linearizes `branch` from `detail.nodes` (walking `parent` pointers from branch head to root)
/// and appends reconstructed user/assistant/thought/tool entries into `entries`.
pub fn populateHistoryFromDetail(
    gpa: Allocator,
    detail: protocol.SessionDetailResponse,
    branch: []const u8,
    entries: *std.ArrayList(chat_stream.ChatEntry),
) Allocator.Error!void {
    if (detail.nodes.len == 0) return;

    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_id.deinit(gpa);
    try by_id.ensureTotalCapacity(gpa, @intCast(detail.nodes.len));
    for (detail.nodes, 0..) |node, idx| {
        by_id.putAssumeCapacity(node.id, idx);
    }

    var head_id: []const u8 = detail.summary.head;
    for (detail.branches) |br| {
        if (std.mem.eql(u8, br.name, branch)) {
            head_id = br.head;
            break;
        }
    }

    var chain: std.ArrayList(usize) = .empty;
    defer chain.deinit(gpa);
    var cur_opt: ?[]const u8 = head_id;
    var guard: usize = 0;
    while (cur_opt) |cid| : (guard += 1) {
        if (guard > detail.nodes.len) break;
        const idx = by_id.get(cid) orelse break;
        try chain.append(gpa, idx);
        const node = detail.nodes[idx];
        if (node.kind == .compact) break;
        cur_opt = node.parent;
    }
    std.mem.reverse(usize, chain.items);

    var prev_was_asst_turn = false;
    for (chain.items) |idx| {
        const node = detail.nodes[idx];
        switch (node.kind) {
            .meta, .heard => {},
            .system => {
                if (node.notice) |kind| {
                    if (std.mem.eql(u8, kind, protocol.mcp_notice.notice_mcp_changed)) {
                        if (node.mcp_changed) |mc| {
                            prev_was_asst_turn = false;
                            const line = try protocol.mcp_notice.formatCompactNoticeAlloc(gpa, mc);
                            defer gpa.free(line);
                            var e: chat_stream.ChatEntry = .{ .role = .system };
                            errdefer e.deinit(gpa);
                            try e.text.appendSlice(gpa, line);
                            try entries.append(gpa, e);
                        }
                    }
                }
            },
            .compact => {
                prev_was_asst_turn = false;
                if (node.content) |txt| {
                    var e: chat_stream.ChatEntry = .{ .role = .system };
                    errdefer e.deinit(gpa);
                    try e.text.print(gpa, "[compacted context]\n{s}", .{txt});
                    try entries.append(gpa, e);
                }
            },
            .user => {
                prev_was_asst_turn = false;
                var e: chat_stream.ChatEntry = try .fromSaid(gpa, node.content orelse "", if (node.source) |s| std.mem.eql(u8, s, "task") else chat_entry.agentReport(node.content orelse "") != null);
                errdefer e.deinit(gpa);
                for (node.images) |src| try e.awaitImage(gpa, src);
                if (e.text.items.len + e.images.items.len > 0) {
                    try entries.append(gpa, e);
                } else {
                    e.deinit(gpa);
                }
            },
            .assistant => {
                const entry = if (prev_was_asst_turn and entries.items.len > 0 and entries.items[entries.items.len - 1].role == .assistant)
                    &entries.items[entries.items.len - 1]
                else blk: {
                    try entries.append(gpa, .{ .role = .assistant });
                    break :blk &entries.items[entries.items.len - 1];
                };
                prev_was_asst_turn = true;
                if (node.reasoning) |r| {
                    if (r.len > 0) {
                        if (entry.blocks.items.len > 0 and entry.blocks.items[entry.blocks.items.len - 1].kind == .thought) {
                            try entry.appendThought(gpa, "\n", 0);
                        }
                        try entry.appendThought(gpa, r, 0);
                        entry.settle(0);
                        entry.lastBlock().?.ms += node.thinking_ms orelse 0;
                    }
                }
                if (node.content) |c| {
                    if (std.mem.trim(u8, c, " \t\r\n").len > 0) {
                        if (entry.blocks.items.len > 0 and entry.blocks.items[entry.blocks.items.len - 1].kind == .text) {
                            try entry.appendText(gpa, "\n\n", 0);
                        }
                        try entry.appendText(gpa, c, 0);
                        entry.settle(0);
                        entry.lastBlock().?.ms += (node.duration_ms orelse 0) -| (node.thinking_ms orelse 0);
                    }
                }
                for (node.tool_calls) |tc| {
                    try entry.startTool(gpa, try .init(gpa, tc.id, tc.name, tc.arguments, .other), 0);
                }
                if (node.thinking_budget_hit orelse false) entry.thinking_budget_hit = true;
                if (try chat_render.formatStopWarningAlloc(gpa, node.stop_reason, node.loop_metrics, false, 0)) |wmsg| {
                    defer gpa.free(wmsg);
                    entry.stop_warning.clearRetainingCapacity();
                    try entry.stop_warning.appendSlice(gpa, wmsg);
                }
            },
            .tool => {
                if (entries.items.len > 0 and entries.items[entries.items.len - 1].role == .assistant) {
                    const entry = &entries.items[entries.items.len - 1];
                    try entry.endTool(gpa, node.call_id orelse "", node.content orelse "", node.exit_code orelse 0, 0);
                    if (entry.findCall(node.call_id orelse "")) |blk| {
                        blk.ms = node.duration_ms orelse 0;
                        blk.call.?.setStep(node.step orelse .other);
                        var buf: [64]u8 = undefined;
                        if (blk.call.?.act == .keep and (node.exit_code orelse 0) == 0) try entry.awaitImage(gpa, chat_imagine.keptPicture(node.content orelse "", &buf));
                        if (blk.call.?.act.draws()) try entry.awaitDrawn(gpa, node.call_id orelse "", node.images);
                    }
                }
                prev_was_asst_turn = true;
            },
        }
    }
    // An action without a result was cut short: it does not go on.
    for (entries.items) |*e| e.settle(0);
}

/// Reloads the active session branch history into `model.entries` in-place.
pub fn reloadSessionHistory(model: *chat_tui.ChatTuiModel) void {
    var fresh: std.ArrayList(chat_stream.ChatEntry) = .empty;
    var about: About = .{};
    const ok = loadSessionHistory(model.gpa, model.state.io, model.state.endpoint, model.state.session_id, model.state.branch, &fresh, &about) catch false;
    if (!ok) {
        for (fresh.items) |*e| e.deinit(model.gpa);
        fresh.deinit(model.gpa);
        return;
    }
    for (model.entries.items) |*e| e.deinit(model.gpa);
    model.entries.deinit(model.gpa);
    model.entries = fresh;
    model.setTitle(about.title());
    model.state.draws = about.draws;
    model.scroll.scrollToBottom();
    model.doc_version +%= 1;
    model.pictures_wanted = true;
    model.join_wanted = true;
}

test "#110: populateHistoryFromDetail renders structured mcp_changed notice as compact system line" {
    const gpa = std.testing.allocator;
    const entries_meta = [_]protocol.mcp_notice.ChangedEntry{.{
        .uri = "kerr://entry/eng",
        .name = "engineering-principles",
        .title = "Engineering principles",
        .status = "changed",
    }};
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n0", .kind = .meta },
        .{ .id = "n1", .parent = "n0", .kind = .system, .content = "System prompt" },
        .{ .id = "n2", .parent = "n1", .kind = .system, .content = "[MCP:kerr instructions]\nold" },
        .{ .id = "n3", .parent = "n2", .kind = .user, .content = "Hello" },
        .{ .id = "n4", .parent = "n3", .kind = .assistant, .content = "Hi" },
        .{
            .id = "n5",
            .parent = "n4",
            .kind = .system,
            .content = "Free text ignored by UI",
            .notice = protocol.mcp_notice.notice_mcp_changed,
            .mcp_changed = .{ .server = "kerr", .entries = &entries_meta },
        },
        .{ .id = "n6", .parent = "n5", .kind = .user, .content = "Next" },
    };
    const detail: protocol.SessionDetailResponse = .{
        .summary = .{ .id = "s-1", .cwd = "/tmp", .model = "m", .head = "n6", .node_count = 7, .created_ts = 1 },
        .nodes = &nodes,
    };

    var out: std.ArrayList(chat_stream.ChatEntry) = .empty;
    defer {
        for (out.items) |*e| e.deinit(gpa);
        out.deinit(gpa);
    }
    try populateHistoryFromDetail(gpa, detail, "main", &out);
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expect(out.items[0].role == .user);
    try std.testing.expect(out.items[1].role == .assistant);
    try std.testing.expect(out.items[2].role == .system);
    try std.testing.expectEqualStrings("[kerr] updated \"Engineering principles\"", out.items[2].text.items);
    try std.testing.expect(out.items[3].role == .user);
}
