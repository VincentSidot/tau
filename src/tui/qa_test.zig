//! QA robustness tests for `tui` (`#9`): ANSI width fuzzing and
//! steady-state zero-allocation verification for `TuiRenderer`.

const std = @import("std");
const ansi = @import("ansi.zig");
const transcript = @import("transcript.zig");

const testing = std.testing;

fn fuzzAnsiVisibleWidth(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    const w = ansi.visibleWidth(input);
    try testing.expect(w <= input.len);
}

test "fuzz ANSI visibleWidth never panics or exceeds byte length" {
    try testing.fuzz({}, fuzzAnsiVisibleWidth, .{
        .corpus = &.{
            "",
            "\x1b[",
            "\x1b[31mhello\x1b[0m",
            "\x1b[1;36mhéllo 🌍\x1b[0m",
            "\x1b[999999",
            "\xff\xfe\x80\x80\x1b[m",
        },
    });
}

test "TuiRenderer.renderFrameToSlice performs zero steady-state heap allocations" {
    const gpa = testing.allocator;
    var item: transcript.TranscriptItem = .{ .role = .assistant };
    defer item.deinit(gpa);
    try item.text.appendSlice(gpa, "Steady-state TUI redraw test with UTF-8 accents: éàü and wrapping text across columns.");
    try item.thoughts.appendSlice(gpa, "internal reasoning trace");
    const items = [_]transcript.TranscriptItem{item};

    var renderer = transcript.TuiRenderer.init(gpa);
    defer renderer.deinit();

    // Warmup frame reserves all backing buffers (`out`, `line_buf`, `line_spans`, `scratch`).
    _ = try renderer.renderFrameToSlice(80, 24, 2, 2, "HDR\r\n", "FTR", &items, true, 0);

    // Swap to a failing allocator with fail_index=0: any steady-state allocation fails immediately.
    var no_alloc = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const saved = renderer.gpa;
    renderer.gpa = no_alloc.allocator();
    defer renderer.gpa = saved;

    for (0..40) |_| {
        const frame = try renderer.renderFrameToSlice(80, 24, 2, 2, "HDR\r\n", "FTR", &items, true, 0);
        try testing.expect(frame.len > 0);
    }
    try testing.expectEqual(@as(usize, 0), no_alloc.allocations);
}
