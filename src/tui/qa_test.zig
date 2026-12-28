//! QA robustness tests for `src/tui/` (`#9`, `#18`): fuzzing of `ansi.visibleWidth`,
//! `unicode.displayWidth`, `input.Parser`, and `graphics.parsePngInfo`, plus
//! steady-state zero-allocation proof for `Screen` + `ScrollView` + `Editor` + `StackedBar`.

const std = @import("std");
const ansi = @import("ansi.zig");
const unicode = @import("unicode.zig");
const input = @import("input.zig");
const graphics = @import("graphics.zig");
const style = @import("style.zig");
const buffer = @import("buffer.zig");
const layout = @import("layout.zig");
const widgets = @import("widgets/root.zig");

const testing = std.testing;

fn fuzzAnsiVisibleWidth(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const data = buf[0..smith.slice(&buf)];

    const w = ansi.visibleWidth(data);
    try testing.expect(w <= data.len);
}

fn fuzzInputAndUnicode(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const data = buf[0..smith.slice(&buf)];

    // 1. Unicode displayWidth & truncation never panic on arbitrary bytes.
    const dw = unicode.displayWidth(data);
    try testing.expect(dw <= data.len * 2);
    const trunc = unicode.truncateToWidth(data, 16);
    try testing.expect(trunc.cols <= 16);

    // 2. Incremental input parser never panics or hangs on malformed escapes.
    var parser: input.Parser = .{};
    var it = parser.feed(data);
    var count: usize = 0;
    while (it.next()) |_| {
        count += 1;
        try testing.expect(count <= data.len + 4);
    }
    _ = parser.flushPendingEscape();

    // 3. PNG IHDR parser never panics and returns strictly valid dims or InvalidPng.
    if (graphics.parsePngInfo(data)) |info| {
        try testing.expect(info.width > 0 and info.height > 0);
    } else |err| {
        try testing.expectEqual(error.InvalidPng, err);
    }

    // 4. LaTeX inline, 2D Unicode display, and pure-Zig PNG math renderers never panic or leak.
    const inl = try widgets.math.renderInlineAlloc(testing.allocator, data);
    testing.allocator.free(inl);
    var blk = try widgets.math.renderDisplayAlloc(testing.allocator, data);
    blk.deinit(testing.allocator);
    if (widgets.math_png.renderPureZigPngAlloc(testing.allocator, data[0..@min(data.len, 96)], .{})) |png| {
        defer testing.allocator.free(png.png_bytes);
        _ = try graphics.parsePngInfo(png.png_bytes);
    } else |err| {
        try testing.expectEqual(error.InvalidDimensions, err);
    }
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

test "fuzz unicode displayWidth, input.Parser, and graphics.parsePngInfo never panic" {
    try testing.fuzz({}, fuzzInputAndUnicode, .{
        .corpus = &.{
            "",
            "\x1b[32;1:3u\x1b[<64;10;20M",
            "\x1b[200~pasted\x1b[201~",
            "\x1b_Gi=31;OK\x1b\\\x1b[?62;c",
            "héllo 中文 🚀 \u{1F469}\u{200D}\u{1F4BB} \u{1F1EB}\u{1F1F7}",
            "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x10\x00\x00\x00\x10",
            "\\frac{QK^T}{\\sqrt{d_k}} + \\int_0^\\infty e^{-x} dx",
            "\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}",
            "\xff\xfe\x80\x80\x1b[\x1b_G",
        },
    });
}

test "Screen + 2-pass layout + ScrollView + Editor + StackedBar perform zero steady-state allocations" {
    const gpa = testing.allocator;

    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(100, 30);

    var sv: widgets.ScrollView = .{};
    defer sv.deinit(gpa);
    try sv.pushLine(gpa, "tau", style.Theme.dark.assistant_label);
    try widgets.markdown.appendMarkdown(
        gpa,
        &sv,
        "# Heading\n- Steady-state **zero-alloc** TUI redraw with `UTF-8` accents: éàü 中文",
        94,
        "  ",
        style.Theme.dark,
    );

    var ed: widgets.Editor = .{};
    defer ed.deinit(gpa);
    try ed.setText(gpa, "draft multiline\nmessage");

    const segs = [_]widgets.bars.Segment{
        .{ .color = .cyan, .value = 14_000 },
        .{ .color = .green, .value = 280 },
    };
    const bar: widgets.StackedBar = .{ .label = "VRAM", .segments = &segs, .total = 24_576, .ceiling = 23_200 };
    const status: widgets.StatusBar = .{ .left = "tau", .right = "ready" };

    // Warmup frame reserves all backing buffers.
    {
        const full: buffer.Rect = .{ .w = 100, .h = 30 };
        const avail = layout.SizeLimits.fromRect(full);
        const r = layout.solveVertical(full, .{
            .bar = bar.measure(avail),
            .body = sv.measure(avail),
            .input = ed.measure(avail),
            .status = status.measure(avail),
        });
        screen.beginFrame();
        bar.render(screen.surface().sub(r.bar), style.Theme.dark);
        sv.render(screen.surface().sub(r.body), style.Theme.dark);
        ed.render(screen.surface().sub(r.input), style.Theme.dark);
        status.render(screen.surface().sub(r.status), style.Theme.dark);
        _ = try screen.diffToSlice();
    }

    // Swap Screen allocator to FailingAllocator(fail_index=0): ANY heap alloc fails immediately.
    var no_alloc = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const saved = screen.gpa;
    screen.gpa = no_alloc.allocator();
    defer screen.gpa = saved;

    for (0..40) |tick| {
        sv.scroll_from_bottom = tick % 2;
        const full: buffer.Rect = .{ .w = 100, .h = 30 };
        const avail = layout.SizeLimits.fromRect(full);
        const r = layout.solveVertical(full, .{
            .bar = bar.measure(avail),
            .body = sv.measure(avail),
            .input = ed.measure(avail),
            .status = status.measure(avail),
        });
        screen.beginFrame();
        bar.render(screen.surface().sub(r.bar), style.Theme.dark);
        sv.render(screen.surface().sub(r.body), style.Theme.dark);
        ed.render(screen.surface().sub(r.input), style.Theme.dark);
        status.render(screen.surface().sub(r.status), style.Theme.dark);
        const frame = try screen.diffToSlice();
        // The document is shorter than the window, so nothing moves: not one byte is sent.
        try testing.expectEqual(@as(usize, 0), frame.len);
    }
    try testing.expectEqual(@as(usize, 0), no_alloc.allocations);
}
