//! The panel of a wide window: what it shows, and that nothing is lost without it.

const std = @import("std");
const tui = @import("tui");
const png = @import("protocol").png;
const chat_pictures = @import("chat_pictures.zig");
const chat_test = @import("chat_tui_test.zig");
const chat_tui = @import("chat_tui.zig");

const Model = chat_tui.ChatTuiModel;

/// Column of the line between the page and the panel, when there is one.
fn borderAt(harness: anytype, y: u16) ?u16 {
    const from = tui.layout.pageCols(harness.screen.cols);
    if (from >= harness.screen.cols) return null;
    return if (harness.screen.frontCellAt(from, y).glyph == '│') from else null;
}

test "a wide window shows the step, then the drawing, beside the thread" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-side");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 200, 50, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("Rename it\r");
    try std.testing.expectEqual(116, borderAt(&harness, 10).?);

    model.streaming = true;
    _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, "c1", "edit", "{\"path\":\"a.zig\",\"old_text\":\"const a = 1;\",\"new_text\":\"const b = 1;\"}", .edit) } });
    try chat_test.expectOnPage(gpa, &harness, &.{ "- const a = 1;", "+ const b = 1;" });
    // The same step under 150 columns: only its sentence.
    _ = try harness.send(.{ .resize = .{ .cols = 149, .rows = 50 } });
    try std.testing.expectEqual(null, borderAt(&harness, 10));
    try chat_test.expectNotOnPage(gpa, &harness, "+ const b = 1;");
    _ = try harness.send(.{ .resize = .{ .cols = 280, .rows = 70 } });
    try std.testing.expectEqual(122, borderAt(&harness, 10).?);
    try chat_test.expectOnPage(gpa, &harness, &.{"+ const b = 1;"});
    _ = try harness.send(.{ .custom = .{ .tool_end = .{ .call_id = try gpa.dupe(u8, "c1"), .output = try gpa.dupe(u8, "ok"), .exit_code = 0 } } });

    var px: [16 * 8 * 3]u8 = @splat(120);
    const file = try png.encodeRgb(gpa, .{ .width = 16, .height = 8, .pixels = &px });
    defer gpa.free(file);
    _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, "c2", "generate_image", "{}", .image) } });
    _ = try harness.send(.{ .custom = .{ .drawing = .{ .step = 3, .steps = 8 } } });
    _ = try harness.send(.{ .custom = .{ .picture = .{
        .call_id = try gpa.dupe(u8, "c2"),
        .src = try gpa.dupe(u8, ""),
        .picture = try chat_pictures.Picture.fromFile(gpa, file),
    } } });
    // Once in the thread, once in the panel and larger there.
    try std.testing.expectEqual(2, model.places.len);
    const small, const large = .{ model.places.items[0].rect, model.places.items[1].rect };
    try std.testing.expect(small.x + small.w <= 122 and large.x > 122 and large.w > 2 * small.w);
    try std.testing.expectEqual(model.places.items[0].image_id, model.places.at(large.x + 3, large.y + 3).?);

    _ = try harness.send(.{ .resize = .{ .cols = 80, .rows = 24 } });
    try std.testing.expectEqual(1, model.places.len);
    try chat_test.expectOnPage(gpa, &harness, &.{ "Drawing a picture", "Steer it, or wait" });
}
