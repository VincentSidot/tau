//! Pure step classifier, compact session timeline builder, and short task-name
//! helper (`#50`). Zero I/O and zero upstream prompt mutation.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");

const Allocator = std.mem.Allocator;
const StepKind = protocol.StepKind;
const TimelinePoint = protocol.timeline.TimelinePoint;

/// Maximum compact timeline points returned per session on `GET /sessions?timeline=1`.
pub const max_timeline_points: usize = 24;

/// Pure deterministic classifier mapping `(tool_name, arguments_json, custom_step_opt)` -> `StepKind`.
pub fn classifyTool(tool_name: []const u8, args_json: []const u8, custom_step_opt: ?[]const u8) StepKind {
    if (custom_step_opt) |cs| {
        if (StepKind.parse(cs)) |k| return k;
    }
    if (std.mem.eql(u8, tool_name, "read")) return .read;
    if (std.mem.eql(u8, tool_name, "edit") or std.mem.eql(u8, tool_name, "write")) return .edit;
    if (std.mem.eql(u8, tool_name, "fork_distill") or
        std.mem.eql(u8, tool_name, "delegate_async") or
        std.mem.eql(u8, tool_name, "task_status") or
        std.mem.eql(u8, tool_name, "message_task") or
        std.mem.eql(u8, tool_name, "cancel_task") or
        std.mem.eql(u8, tool_name, "report_progress")) return .agent;
    if (std.mem.eql(u8, tool_name, "generate_image") or
        std.mem.eql(u8, tool_name, "edit_image") or
        std.mem.eql(u8, tool_name, "audit_image") or
        std.mem.eql(u8, tool_name, "crop_image") or
        std.mem.eql(u8, tool_name, "merge_images") or
        std.mem.eql(u8, tool_name, "set_plan") or
        std.mem.eql(u8, tool_name, "save_final") or
        std.mem.eql(u8, tool_name, "inspect_image")) return .image;
    if (std.mem.eql(u8, tool_name, "ask_user") or std.mem.eql(u8, tool_name, "ask_question")) return .ask;

    if (std.mem.eql(u8, tool_name, "bash")) {
        if (containsSearchCmd(args_json)) return .search;
        return .run;
    }
    if (std.mem.eql(u8, tool_name, "eval")) {
        if (std.mem.find(u8, args_json, "img/") != null) return .image;
        if (std.mem.find(u8, args_json, "agent/") != null) return .agent;
        if (std.mem.find(u8, args_json, "fs/edit") != null) return .edit;
        if (std.mem.find(u8, args_json, "fs/search") != null or std.mem.find(u8, args_json, "history/search") != null) return .search;
        if (std.mem.find(u8, args_json, "fs/read") != null or std.mem.find(u8, args_json, "void/read") != null) return .read;
        return .run;
    }
    if (std.ascii.findIgnoreCase(tool_name, "web") != null or
        std.ascii.findIgnoreCase(tool_name, "fetch") != null or
        std.ascii.findIgnoreCase(tool_name, "searx") != null or
        std.ascii.findIgnoreCase(tool_name, "http") != null) return .web;
    if (std.ascii.findIgnoreCase(tool_name, "search") != null or
        std.ascii.findIgnoreCase(tool_name, "grep") != null or
        std.ascii.findIgnoreCase(tool_name, "find") != null or
        std.ascii.findIgnoreCase(tool_name, "knowledge") != null) return .search;
    if (std.ascii.findIgnoreCase(tool_name, "image") != null or
        std.ascii.findIgnoreCase(tool_name, "render") != null or
        std.ascii.findIgnoreCase(tool_name, "screenshot") != null) return .image;
    return .other;
}

/// Derives a short 2-to-3 word label from `goal` for `TaskInfo.name` (`#50`).
pub fn deriveShortTaskName(gpa: Allocator, goal: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, goal, " \t\r\n,.;:!?()[]{}\"'");
    var words: usize = 0;
    while (it.next()) |w| {
        if (w.len == 0) continue;
        if (words > 0) try out.append(gpa, ' ');
        const clip = protocol.truncateUtf8(w, 18);
        try out.appendSlice(gpa, clip);
        words += 1;
        if (words >= 3 or out.items.len >= 32) break;
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "task");
    return out.toOwnedSlice(gpa);
}

/// Builds a compact strip of at most 24 `[kind, ms]` points from a session's linearized nodes (`#50`).
pub fn buildSessionTimeline(a: Allocator, nodes: []const protocol.SessionNode) Allocator.Error![]TimelinePoint {
    var pts: std.ArrayList(TimelinePoint) = .empty;
    errdefer pts.deinit(a);
    for (nodes) |n| {
        if (n.kind != .assistant and n.kind != .tool) continue;
        const kind: StepKind = n.step orelse blk: {
            if (n.kind == .assistant) {
                break :blk if (n.tool_calls.len == 0) .answer else if (n.reasoning != null) .think else .other;
            }
            break :blk classifyTool(n.tool_name orelse "", "", null);
        };
        const ms: u64 = n.duration_ms orelse 0;
        if (pts.items.len > 0 and pts.items[pts.items.len - 1].kind == kind) {
            pts.items[pts.items.len - 1].ms += ms;
            continue;
        }
        try pts.append(a, .{ .kind = kind, .ms = ms });
    }
    if (pts.items.len > max_timeline_points) {
        const drop = pts.items.len - max_timeline_points;
        std.mem.copyForwards(TimelinePoint, pts.items[0..max_timeline_points], pts.items[drop..]);
        pts.items.len = max_timeline_points;
    }
    return pts.toOwnedSlice(a);
}

fn containsSearchCmd(args_json: []const u8) bool {
    const needles = [_][]const u8{ "rg ", "grep ", "git grep", "find ", "fd ", "ls " };
    for (needles) |needle| {
        if (std.mem.find(u8, args_json, needle) != null) return true;
    }
    return false;
}

test "classifyTool table covers builtins, bash search/run, eval forms, image, web, and custom .zon override (#50)" {
    const Case = struct { tool: []const u8, args: []const u8, custom: ?[]const u8 = null, want: StepKind };
    const cases = [_]Case{
        .{ .tool = "read", .args = "{\"path\":\"a.zig\"}", .want = .read },
        .{ .tool = "edit", .args = "{\"path\":\"a.zig\"}", .want = .edit },
        .{ .tool = "bash", .args = "{\"command\":\"rg TODO src/\"}", .want = .search },
        .{ .tool = "bash", .args = "{\"command\":\"zig build test\"}", .want = .run },
        .{ .tool = "eval", .args = "{\"code\":\"(img/generate {:prompt \\\"cat\\\"})\"}", .want = .image },
        .{ .tool = "eval", .args = "{\"code\":\"(agent/fork {:goal \\\"check\\\"})\"}", .want = .agent },
        .{ .tool = "eval", .args = "{\"code\":\"(fs/search \\\"foo\\\")\"}", .want = .search },
        .{ .tool = "delegate_async", .args = "{}", .want = .agent },
        .{ .tool = "generate_image", .args = "{}", .want = .image },
        .{ .tool = "web_search", .args = "{}", .want = .web },
        .{ .tool = "ask_user", .args = "{}", .want = .ask },
        .{ .tool = "my_custom_tool", .args = "{}", .custom = "web", .want = .web },
        .{ .tool = "unknown_xyz", .args = "{}", .want = .other },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.want, classifyTool(c.tool, c.args, c.custom));
    }
}

test "SessionNode step/duration fields never alter upstream LLM chat request bytes (#50 KV golden)" {
    const gpa = std.testing.allocator;
    const tc = [_]protocol.ToolCall{.{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" }};

    const plain_nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "You are tau." },
        .{ .id = "n2", .kind = .user, .content = "Check a.zig" },
        .{ .id = "n3", .kind = .assistant, .content = "Reading.", .reasoning = "Let me check", .tool_calls = &tc },
        .{ .id = "n4", .kind = .tool, .call_id = "c1", .tool_name = "read", .content = "const x = 1;", .exit_code = 0 },
    };
    const timed_nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "You are tau." },
        .{ .id = "n2", .kind = .user, .content = "Check a.zig" },
        .{
            .id = "n3",
            .kind = .assistant,
            .content = "Reading.",
            .reasoning = "Let me check",
            .tool_calls = &tc,
            .started_ms = 1700000000100,
            .duration_ms = 1420,
            .thinking_ms = 850,
            .step = .think,
        },
        .{
            .id = "n4",
            .kind = .tool,
            .call_id = "c1",
            .tool_name = "read",
            .content = "const x = 1;",
            .exit_code = 0,
            .started_ms = 1700000001600,
            .duration_ms = 42,
            .step = .read,
        },
    };

    var body_plain: std.ArrayList(u8) = .empty;
    defer body_plain.deinit(gpa);
    try llm.encodeChatRequestBody(gpa, &body_plain, .{ .model = "qwen4", .nodes = &plain_nodes });
    var body_timed: std.ArrayList(u8) = .empty;
    defer body_timed.deinit(gpa);
    try llm.encodeChatRequestBody(gpa, &body_timed, .{ .model = "qwen4", .nodes = &timed_nodes });
    try std.testing.expectEqualStrings(body_plain.items, body_timed.items);
}
