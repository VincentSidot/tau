//! Inline `!cmd` local shell escape worker and transcript formatting for `tau chat` (`#38`).

const std = @import("std");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;

/// Maximum stdout/stderr bytes captured per `!cmd` local shell escape (128 KiB each).
pub const max_shell_output_bytes: usize = 128 * 1024;
/// Default timeout for `!cmd` local shell commands (60 seconds).
pub const default_shell_timeout_ms: i64 = 60_000;

/// Result returned asynchronously by an inline `!cmd` local shell escape (`#38`).
pub const ShellResultEvent = struct {
    cmd: []u8,
    output: []u8,
    exit_code: i32,
    cancelled: bool = false,

    /// Releases owned command and output buffers.
    pub fn deinit(self: *ShellResultEvent, gpa: Allocator) void {
        gpa.free(self.cmd);
        gpa.free(self.output);
    }
};

/// Returns the trimmed shell command when `raw` starts with `!`, or `null` otherwise.
pub fn parseBangCommand(raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0 or t[0] != '!') return null;
    return std.mem.trim(u8, t[1..], " \t\r\n");
}

/// Executes `/bin/sh -c <cmd>` locally inside `cwd` and returns combined stdout/stderr + exit code.
pub fn runLocalShellSync(
    gpa: Allocator,
    io: std.Io,
    cwd: []const u8,
    cmd: []const u8,
) Allocator.Error!ShellResultEvent {
    const cmd_dup = try gpa.dupe(u8, cmd);
    errdefer gpa.free(cmd_dup);

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdout_limit = .limited(max_shell_output_bytes),
        .stderr_limit = .limited(max_shell_output_bytes),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(default_shell_timeout_ms), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return .{
            .cmd = cmd_dup,
            .output = try gpa.dupe(u8, "[cancelled]"),
            .exit_code = 130,
            .cancelled = true,
        },
        error.Timeout => return .{
            .cmd = cmd_dup,
            .output = try gpa.print("error: command timed out after {d} ms", .{default_shell_timeout_ms}),
            .exit_code = 124,
        },
        else => return .{
            .cmd = cmd_dup,
            .output = try gpa.print("error: failed to run shell command: {t}", .{err}),
            .exit_code = 1,
        },
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const code: i32 = switch (res.term) {
        .exited => |c| @intCast(c),
        .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
        else => 1,
    };

    var combined: std.ArrayList(u8) = .empty;
    errdefer combined.deinit(gpa);
    if (res.stdout.len > 0) {
        try combined.appendSlice(gpa, std.mem.trimEnd(u8, res.stdout, "\r\n"));
    }
    if (res.stderr.len > 0) {
        if (combined.items.len > 0) try combined.appendSlice(gpa, "\n[stderr]\n");
        try combined.appendSlice(gpa, std.mem.trimEnd(u8, res.stderr, "\r\n"));
    }
    return .{
        .cmd = cmd_dup,
        .output = try combined.toOwnedSlice(gpa),
        .exit_code = code,
    };
}

/// Background `std.Io.concurrent` worker running `!cmd` locally and posting `.shell_done` onto `queue`.
/// Takes ownership of `cwd` and `cmd` and releases them on completion or cancellation.
pub fn runLocalShellWorker(
    gpa: Allocator,
    io: std.Io,
    cwd: []u8,
    cmd: []u8,
    cancel_flag: *std.atomic.Value(bool),
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    defer gpa.free(cwd);
    defer gpa.free(cmd);

    var res = runLocalShellSync(gpa, io, cwd, cmd) catch return;
    if (cancel_flag.load(.acquire)) {
        res.cancelled = true;
    }
    queue.putOne(io, .{ .custom = .{ .shell_done = res } }) catch {
        res.deinit(gpa);
    };
}

/// Builds a styled `.shell` `ChatEntry` with header in `meta` and fenced copyable output in `text`.
pub fn buildShellEntry(
    gpa: Allocator,
    cmd: []const u8,
    output: []const u8,
    exit_code: i32,
    cancelled: bool,
) Allocator.Error!chat_stream.ChatEntry {
    var entry: chat_stream.ChatEntry = .{ .role = .shell };
    errdefer entry.deinit(gpa);
    if (cancelled) {
        try entry.meta.print(gpa, "$ {s}  [cancelled]", .{cmd});
    } else {
        try entry.meta.print(gpa, "$ {s}  (exit={d})", .{ cmd, exit_code });
    }
    if (output.len > 0) {
        // Choose a fence longer than any backtick run in output so Markdown never breaks.
        const fence: []const u8 = if (std.mem.find(u8, output, "```") != null) "~~~~" else "```";
        try entry.text.print(gpa, "{s}sh\n{s}\n{s}", .{ fence, output, fence });
    }
    return entry;
}

test "parseBangCommand and runLocalShellSync handle success and non-zero exits (#38)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(parseBangCommand("hello") == null);
    try std.testing.expect(parseBangCommand("/help") == null);
    try std.testing.expectEqualStrings("", parseBangCommand("!   ").?);
    try std.testing.expectEqualStrings("echo hi", parseBangCommand("! echo hi").?);

    var r_ok = try runLocalShellSync(gpa, io, "", "echo hello_bang && echo err_note >&2");
    defer r_ok.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ok.exit_code);
    try std.testing.expect(std.mem.find(u8, r_ok.output, "hello_bang") != null);
    try std.testing.expect(std.mem.find(u8, r_ok.output, "err_note") != null);

    var r_fail = try runLocalShellSync(gpa, io, "", "exit 7");
    defer r_fail.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 7), r_fail.exit_code);

    var ent = try buildShellEntry(gpa, r_ok.cmd, r_ok.output, r_ok.exit_code, false);
    defer ent.deinit(gpa);
    try std.testing.expectEqual(chat_stream.ChatEntry.Role.shell, ent.role);
    try std.testing.expect(std.mem.find(u8, ent.meta.items, "(exit=0)") != null);
    try std.testing.expect(std.mem.find(u8, ent.text.items, "```sh") != null);
}
