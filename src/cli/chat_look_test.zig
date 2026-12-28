//! Pictures that open: with the mouse, with the keys, while tau draws and while it asks.

const std = @import("std");
const tui = @import("tui");
const png = @import("protocol").png;
const chat_look = @import("chat_look.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_test = @import("chat_tui_test.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Harness = tui.app.TestHarness(Model);
const twice = tui.widgets.lens.twice_ms;

fn arrive(gpa: Allocator, harness: *Harness, call_id: []const u8, index: u32, shade: u8) chat_pictures.Picture.Error!void {
    var px: [24 * 16 * 3]u8 = @splat(shade);
    const file = try png.encodeRgb(gpa, .{ .width = 24, .height = 16, .pixels = &px });
    defer gpa.free(file);
    _ = try harness.send(.{ .custom = .{ .picture = .{
        .call_id = try gpa.dupe(u8, call_id),
        .index = index,
        .src = try gpa.dupe(u8, ""),
        .picture = try chat_pictures.Picture.fromFile(gpa, file),
    } } });
}

fn click(harness: *Harness, col: u16, row: u16) Allocator.Error!void {
    _ = try harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = col, .row = row } });
    _ = try harness.send(.{ .mouse = .{ .kind = .release, .button = .left, .col = col, .row = row } });
}

/// The click that opened it is old, and so is the last one: time does not pass in a test.
fn later(model: *Model) void {
    model.look.lens.born_ms -= twice;
    if (model.look.lens.tapped) |*t| t.ms -= twice;
}

test "a click makes a picture large, a second one puts the page back as it was" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-look");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try Harness.init(gpa, io, &model, 200, 50, true);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("Draw them\r");
    model.streaming = true;
    _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, "c1", "generate_image", "{}", .image) } });
    try arrive(gpa, &harness, "c1", 0, 60);
    try arrive(gpa, &harness, "c1", 1, 90);
    _ = try harness.feedBytes("half a line");

    const small = model.places.items[0].rect;
    // Under the pointer it says that it can be opened.
    _ = try harness.send(.{ .mouse = .{ .kind = .move, .button = .none, .col = small.x + 1, .row = small.y + 1 } });
    try std.testing.expectEqual('┌', harness.screen.frontCellAt(small.x - 1, small.y - 1).glyph);
    // A drag selects, it opens nothing.
    _ = try harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = small.x + 1, .row = small.y + 1 } });
    _ = try harness.send(.{ .mouse = .{ .kind = .drag, .button = .left, .col = small.x + 5, .row = small.y + 2 } });
    _ = try harness.send(.{ .mouse = .{ .kind = .release, .button = .left, .col = small.x + 5, .row = small.y + 2 } });
    try std.testing.expect(!chat_look.isOpen(&model));

    try click(&harness, small.x + 1, small.y + 1);
    try std.testing.expect(chat_look.isOpen(&model));
    try chat_test.expectOnPage(gpa, &harness, &.{ "1 of 2", "still a draft", "esc puts it back" });
    try chat_test.expectNotOnPage(gpa, &harness, "half a line");
    try std.testing.expect(model.look.lens.cols == 200 and model.look.lens.rows == 49);

    // A better preview takes its place, and time alone sends nothing.
    const id = model.entries.items[1].images.items[0].image_id;
    try arrive(gpa, &harness, "c1", 0, 120);
    try std.testing.expect(model.entries.items[1].images.items[0].image_id != id and chat_look.isOpen(&model));
    try std.testing.expectEqual(0, (try harness.send(.{ .tick = 1 })).len);
    _ = try harness.send(.{ .resize = .{ .cols = 100, .rows = 30 } });
    try std.testing.expect(chat_look.isOpen(&model) and model.look.lens.cols == 100);
    _ = try harness.send(.{ .resize = .{ .cols = 200, .rows = 50 } });

    _ = try harness.feedBytes("\x1b[C");
    try chat_test.expectOnPage(gpa, &harness, &.{"2 of 2"});
    _ = try harness.feedBytes("+");
    try chat_test.expectOnPage(gpa, &harness, &.{ "1.5x", "arrows move" });
    // Nearer, the arrows move and do not change the picture.
    _ = try harness.feedBytes("\x1b[D");
    try chat_test.expectOnPage(gpa, &harness, &.{"2 of 2"});
    later(&model);
    try click(&harness, 100, 20);
    try std.testing.expect(chat_look.isOpen(&model) and !model.look.lens.isNear());
    try click(&harness, 100, 20);
    later(&model);
    _ = try harness.send(.{ .tick = 1 });
    try std.testing.expect(!chat_look.isOpen(&model));
    try chat_test.expectOnPage(gpa, &harness, &.{ "half a line", "Draw them" });
    try std.testing.expectEqualStrings("half a line", model.editor.slice());
}

test "the keys reach the pictures, and a question goes before the one that is large" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-look-keys");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try Harness.init(gpa, io, &model, 80, 24, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("\x1bi");
    try std.testing.expectEqual(null, model.look.picked);
    for ([_][]const u8{ "c1", "c2" }) |call| {
        _ = try harness.feedBytes("Draw it\r");
        model.streaming = true;
        _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, call, "generate_image", "{}", .image) } });
        try arrive(gpa, &harness, call, 0, 60);
        _ = try harness.send(.{ .custom = .{ .tool_end = .{ .call_id = try gpa.dupe(u8, call), .output = try gpa.dupe(u8, "ok"), .exit_code = 0 } } });
        _ = try harness.send(.{ .custom = .{ .turn_finished = false } });
    }
    _ = try harness.feedBytes("\x1bi");
    try std.testing.expectEqual(3, model.look.picked.?.entry);
    try chat_test.expectOnPage(gpa, &harness, &.{ "enter makes it large", "┘" });
    _ = try harness.feedBytes("\x1b[A");
    try std.testing.expectEqual(1, model.look.picked.?.entry);
    try std.testing.expect(model.places.len > 0 and model.scroll.scroll_from_bottom > 0);
    _ = try harness.feedBytes("\r");
    try std.testing.expect(chat_look.isOpen(&model));
    // This terminal shows no picture: a worker brings the colors.
    for (0..400) |_| {
        if (try harness.drainQueued() > 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(24, model.look.full.?.pixels.?.width);

    _ = try harness.send(.{ .custom = .{ .approval_required = .{
        .approval_id = try gpa.dupe(u8, "a1"),
        .cmd = try gpa.dupe(u8, "rm notes.txt"),
        .needs = try gpa.dupe(u8, ""),
        .reason = try gpa.dupe(u8, ""),
        .judge_verdict = try gpa.dupe(u8, ""),
        .timeout_ms = 60_000,
    } } });
    try std.testing.expect(!chat_look.isOpen(&model));
    try chat_test.expectOnPage(gpa, &harness, &.{ "Run this?", "rm notes.txt" });
    _ = try harness.feedBytes("4");
    try std.testing.expect(chat_look.isOpen(&model));
    _ = try harness.feedBytes("q");
    try std.testing.expect(!chat_look.isOpen(&model) and model.editor.slice().len == 0);

    // A key that is not for the pictures goes back to the line.
    _ = try harness.feedBytes("\x1bi");
    _ = try harness.feedBytes("w");
    try std.testing.expect(model.look.picked == null);
    try std.testing.expectEqualStrings("w", model.editor.slice());
}
