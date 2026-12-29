//! The knowledge space of `tau chat`, without kerr: what it answers is given to the model.

const std = @import("std");
const tui = @import("tui");
const chat_know = @import("chat_know.zig");
const chat_tui = @import("chat_tui.zig");
const mock = @import("chat_tui_test.zig");

const Model = chat_tui.ChatTuiModel;

fn told(what: @FieldType(chat_know.Told, "what")) tui.app.AppEvent(chat_tui.ChatAsyncEvent) {
    return .{ .custom = .{ .know = .{ .arena = .init(std.testing.allocator), .what = what } } };
}

test "what waits comes first, is read with what it changes, and gets a yes or a no" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try mock.makeMockState(gpa, io, "s-mock-know");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("\x1b[17~");
    try mock.expectOnPage(gpa, &harness, &.{ "Knowledge", "waits for your yes", "Asking kerr" });
    _ = try harness.send(told(.lost));
    try mock.expectOnPage(gpa, &harness, &.{"kerr is not running"});

    const waiting = [_]chat_know.Proposal{
        .{ .id = "p1", .subject = "Asked twice", .entries = &.{.{ .title = "The rain barrel", .op = "create" }} },
        .{ .id = "p2", .subject = "It was hot", .entries = &.{.{ .title = "Watering", .op = "update" }} },
    };
    const entries = [_]chat_know.Listed{ .{ .id = "e1", .title = "Descaling", .description = "White vinegar", .category = "home" }, .{ .id = "e2", .title = "Bread", .category = "kitchen" } };
    _ = try harness.send(told(.{ .list = .{ .waiting = &waiting, .entries = &entries } }));
    try mock.expectOnPage(gpa, &harness, &.{ "2 wait for you, 2 known", "The rain barrel", "a change", "Descaling", "White vinegar" });

    // The words of the texts are kerr's to find.
    _ = try harness.feedBytes("yeast");
    try mock.expectOnPage(gpa, &harness, &.{"Nothing with these words"});
    _ = try harness.send(told(.{ .found = .{ .query = "yeast", .hits = &.{.{ .id = "e2", .title = "Bread", .snippet = "the yeast foams" }} } }));
    try mock.expectOnPage(gpa, &harness, &.{ "Bread", "the yeast foams" });
    _ = try harness.feedBytes("\r");
    _ = try harness.send(told(.{ .page = .{ .at = .{ .kind = .entry, .id = "e9" }, .page = .{ .entry = .{ .entry = .{ .body = "late" } } } } }));
    try std.testing.expect(model.know.reading() == null);
    _ = try harness.send(told(.{ .page = .{ .at = .{ .kind = .entry, .id = "e2" }, .page = .{ .entry = .{
        .entry = .{ .frontmatter = .{ .title = "Bread", .category = "kitchen", .verified_at = "2026-01-02" }, .body = "It **foams**.", .layer = "mine" },
        .neighborhood = .{ .related = &.{.{ .id = "e1", .title = "Descaling" }} },
    } } } }));
    try mock.expectOnPage(gpa, &harness, &.{ "kitchen, in mine, checked 2026-01-02", "It foams.", "Goes with", "1  Descaling" });
    _ = try harness.feedBytes("1");
    try std.testing.expectEqualStrings("e1", model.know.trail.getLast().id);
    _ = try harness.feedBytes("\x1b");
    _ = try harness.feedBytes("\x1b");
    try std.testing.expect(!model.know.isReading() and model.know.open);

    _ = try harness.feedBytes("\x15\x1b[B\r");
    const plan: chat_know.Plan = .{ .summary = waiting[1], .changes = &.{.{
        .op = "patch",
        .before = .{ .frontmatter = .{ .title = "Watering" }, .body = "Two litres.\nEvery third day." },
        .after = .{ .frontmatter = .{ .title = "Watering", .aliases = &.{"tomatoes"} }, .body = "Two litres.\nEvery second day." },
    }} };
    _ = try harness.send(told(.{ .page = .{ .at = .{ .kind = .plan, .id = "p2" }, .page = .{ .plan = plan } } }));
    try mock.expectOnPage(gpa, &harness, &.{ "Also called", "+ tomatoes", "Two litres.", "- Every third day.", "+ Every second day.", " y  keeps it", " n  refuses it" });
    _ = try harness.feedBytes("nnot now");
    try mock.expectOnPage(gpa, &harness, &.{ "not now", "enter refuses it" });
    _ = try harness.feedBytes("\r");
    try std.testing.expect(model.know.deciding);
    // The other one comes by itself; one that moved is read again.
    _ = try harness.send(told(.{ .decided = .{ .id = "p2", .yes = false } }));
    try mock.expectOnPage(gpa, &harness, &.{"Refused"});
    try std.testing.expectEqualStrings("p1", model.know.trail.getLast().id);
    _ = try harness.send(told(.{ .decided = .{ .id = "p1", .yes = true, .why = "It changed" } }));
    try std.testing.expect(model.know.isReading());
    _ = try harness.feedBytes("\x03");
    try mock.expectOnPage(gpa, &harness, &.{"Start a thread"});
}
