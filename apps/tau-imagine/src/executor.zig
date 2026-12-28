//! Unified `client_tools` dispatcher and session creation payload builder for `tau-imagine`.

const std = @import("std");
const protocol = @import("protocol");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");
const v2 = @import("tools_v2.zig");

const Allocator = std.mem.Allocator;

/// Executes any of the 15 `tau-imagine` `client_tools` and returns an owned `ToolOutput`.
pub fn dispatchTool(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    if (std.mem.eql(u8, name, "generate_image") or
        std.mem.eql(u8, name, "edit_image") or
        std.mem.eql(u8, name, "inspect_region") or
        std.mem.eql(u8, name, "compare_images"))
    {
        return v1.execute(gpa, ctx, name, arguments_json);
    }
    if (std.mem.eql(u8, name, "set_plan") or
        std.mem.eql(u8, name, "leave_defect") or
        std.mem.eql(u8, name, "audit_image") or
        std.mem.eql(u8, name, "refine_image") or
        std.mem.eql(u8, name, "search_reference") or
        std.mem.eql(u8, name, "finish_imagine"))
    {
        return director.execute(gpa, ctx, name, arguments_json);
    }
    if (std.mem.eql(u8, name, "compose_layers") or
        std.mem.eql(u8, name, "extract_layout_json") or
        std.mem.eql(u8, name, "merge_candidates") or
        std.mem.eql(u8, name, "lock_asset") or
        std.mem.eql(u8, name, "taste_memory"))
    {
        return v2.execute(gpa, ctx, name, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown tau-imagine tool '{s}'", .{name}), .exit_code = 1 };
}

/// Builds a `POST /sessions` JSON payload registering all 13 `tau-imagine` `client_tools`
/// on `tau daemon` (with `timeout_ms: 0` so long multi-seed generations never expire).
pub fn buildCreateSessionBody(
    gpa: Allocator,
    cwd: []const u8,
    system_prompt: []const u8,
    model: ?[]const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "{\"cwd\":");
    try protocol.appendJsonString(gpa, &out, cwd);
    try out.appendSlice(gpa, ",\"system\":");
    try protocol.appendJsonString(gpa, &out, system_prompt);
    if (model) |m| {
        if (m.len > 0) {
            try out.appendSlice(gpa, ",\"model\":");
            try protocol.appendJsonString(gpa, &out, m);
        }
    }
    try out.appendSlice(gpa, ",\"client_tools\":[");
    for (art.client_tool_defs, 0..) |ct, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"name\":");
        try protocol.appendJsonString(gpa, &out, ct.name);
        try out.appendSlice(gpa, ",\"description\":");
        try protocol.appendJsonString(gpa, &out, ct.description);
        try out.print(gpa, ",\"parameters\":{s},\"timeout_ms\":{d}}}", .{ ct.parameters_json, ct.timeout_ms });
    }
    try out.appendSlice(gpa, "]}");
    return out.toOwnedSlice(gpa);
}

/// Computes the default client-side taste memory directory (`$XDG_DATA_HOME/tau-imagine`
/// or `$HOME/.local/share/tau-imagine`, falling back to `/tmp/tau-imagine`).
pub fn defaultTasteDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_DATA_HOME")) |dh| {
        if (dh.len > 0) return gpa.print("{s}/tau-imagine", .{dh});
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) return gpa.print("{s}/.local/share/tau-imagine", .{home});
    }
    return gpa.dupe(u8, "/tmp/tau-imagine");
}

test "buildCreateSessionBody produces valid JSON with all 15 client_tools" {
    const gpa = std.testing.allocator;
    const body = try buildCreateSessionBody(gpa, "/tmp", "sys prompt", null);
    defer gpa.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const ct = parsed.value.object.get("client_tools").?;
    try std.testing.expectEqual(@as(usize, 15), ct.array.items.len);
}
