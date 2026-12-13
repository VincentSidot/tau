//! Core atomic tools (`read`, `edit`, `bash`, `fork_distill`), `.zon` custom
//! tool loader, and lifecycle hooks (`M1`–`M3`).

const std = @import("std");
const protocol = @import("protocol");

/// Built-in core tool registry summaries advertised by `GET /tools`.
pub const core_tools = [_]protocol.ToolSummary{
    .{
        .name = "read",
        .description = "Read a bounded slice of lines from a local file.",
        .source = "core",
    },
    .{
        .name = "edit",
        .description = "Apply an exact text replacement or create a file.",
        .source = "core",
    },
    .{
        .name = "bash",
        .description = "Run a shell command with timeout and bounded output.",
        .source = "core",
    },
    .{
        .name = "fork_distill",
        .description = "Explore noisy context on a disposable CoW branch and return a clean summary.",
        .source = "core",
    },
};

test "core_tools exposes the four atomic primitives" {
    try std.testing.expectEqual(@as(usize, 4), core_tools.len);
    try std.testing.expectEqualStrings("read", core_tools[0].name);
}
