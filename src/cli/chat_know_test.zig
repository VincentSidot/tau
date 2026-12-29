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

test "a proposal is edited in the editor of the person, and nothing they wrote is lost" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const at = room[0..try tmp.dir.realPath(io, &room)];
    const Fake = struct {
        dir: std.Io.Dir,
        at: []const u8,
        buf: [std.Io.Dir.max_path_bytes]u8 = undefined,

        /// An editor that does this to the file, `$1`.
        fn does(self: *@This(), name: []const u8, script: []const u8) ![]const u8 {
            var text: [400]u8 = undefined;
            try self.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = try std.mem.print(&text, "#!/bin/sh\n{s}\n", .{script}), .flags = .{ .permissions = .fromMode(0o700) } });
            return std.mem.print(&self.buf, "{s}/{s}", .{ self.at, name });
        }
    };
    var fake: Fake = .{ .dir = tmp.dir, .at = at };
    var state = try mock.makeMockState(gpa, io, "s-mock-edit");
    defer state.deinit();
    state.lend = .{ .path = "/usr/bin:/bin", .run = at };
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("\x1b[17~");
    const waiting = [_]chat_know.Proposal{.{ .id = "p1", .commit_sha = "aaa", .entries = &.{.{ .title = "Watering", .op = "update" }} }};
    _ = try harness.send(told(.{ .list = .{ .waiting = &waiting, .entries = &.{} } }));
    _ = try harness.feedBytes("\r");
    const head: @FieldType(chat_know.Text, "frontmatter") = .{ .id = "water", .title = "Watering", .category = "garden", .description = "Rarely" };
    const plan: chat_know.Plan = .{ .summary = waiting[0], .changes = &.{.{ .id = "water", .op = "patch", .before = .{ .frontmatter = head, .body = "Two litres." }, .after = .{ .frontmatter = head, .body = "Six litres." } }} };
    const page = told(.{ .page = .{ .at = .{ .kind = .plan, .id = "p1" }, .page = .{ .plan = plan } } });
    _ = try harness.send(page);
    try mock.expectOnPage(gpa, &harness, &.{ " y  keeps it", " e  edits it" });

    // One that gives up, one that does nothing: nothing is kept.
    state.lend.editor = try fake.does("cq", "echo lost >> \"$1\"; exit 1");
    _ = try harness.feedBytes("e");
    try mock.expectOnPage(gpa, &harness, &.{"The editor gave up"});
    state.lend.editor = try fake.does("nothing", "test \"$(stat -c %a \"$1\" 2>/dev/null || stat -f %Lp \"$1\")\" = 600");
    _ = try harness.feedBytes("e");
    try mock.expectOnPage(gpa, &harness, &.{"Nothing changed"});
    try std.testing.expect(model.know.draft() == null);

    // A head that cannot be read stays with the person, and comes back with what they wrote.
    state.lend.editor = try fake.does("broken", "sed -i.bak -e 's/Six/Ten/' -e 's/^title/titel/' \"$1\"");
    _ = try harness.feedBytes("e");
    try mock.expectOnPage(gpa, &harness, &.{ "Your text is not in: Line 3 has a key", "opens your text again" });
    state.lend.editor = try fake.does("mended", "grep -q 'Ten litres' \"$1\" && sed -i.bak 's/^titel/title/' \"$1\"");
    // With a click on the word this time.
    const r = model.know.places[2];
    _ = try harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = r.x + 1, .row = r.y } });
    try std.testing.expectEqualStrings("", model.know.draft().?.why);
    try std.testing.expect(std.mem.find(u8, model.know.draft().?.text, "title: Watering\ncategory") != null);

    // kerr has another version: the text waits, and a yes first says that it is left out.
    _ = try harness.send(told(.{ .written = .{ .at = .{ .kind = .plan, .id = "p1" }, .entry = "water", .why = "It changed meanwhile" } }));
    _ = try harness.send(page);
    try mock.expectOnPage(gpa, &harness, &.{ "Your text is not in: It changed meanwhile", "opens your text again" });
    _ = try harness.feedBytes("y");
    try std.testing.expect(!model.know.deciding and model.know.draft() != null);

    // The same words written once more go again, and are forgotten once kerr has them.
    state.lend.editor = try fake.does("again", "touch -d '2030-01-01' \"$1\" 2>/dev/null || touch -t 203001010000 \"$1\"");
    _ = try harness.feedBytes("e");
    try std.testing.expectEqualStrings("", model.know.draft().?.why);
    _ = try harness.send(told(.{ .written = .{ .at = .{ .kind = .plan, .id = "p1" }, .entry = "water" } }));
    try mock.expectOnPage(gpa, &harness, &.{"still waits for your yes"});
    try std.testing.expect(model.know.draft() == null and !model.know.deciding);

    // No file is left, and the line goes through the same door.
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.startsWith(u8, e.name, "tau-edit-"));
    _ = try harness.feedBytes("\x03open the ");
    try model.editor.insertSlice(gpa, "big file");
    try model.editor.spoken.add(gpa, 9, 17);
    state.lend.visual = try fake.does("line", "sed -i.bak 's/open/Please open/' \"$1\"");
    _ = try harness.feedBytes("\x18v");
    try std.testing.expectEqualStrings("Please open the big file", model.editor.slice());
    try std.testing.expectEqualDeep(tui.widgets.passages.Passage{ .start = 16, .end = 24 }, model.editor.spoken.list.items[0]);
}
