//! A conversation without a sound: what comes from the daemon is given by hand.

const std = @import("std");
const tui = @import("tui");
const chat_talk = @import("chat_talk.zig");
const chat_test = @import("chat_tui_test.zig");
const chat_tui = @import("chat_tui.zig");
const talk = @import("talk.zig");

const Model = chat_tui.ChatTuiModel;

const Line = struct {
    model: *Model,
    harness: *tui.app.TestHarness(Model),

    fn tells(self: Line, what: talk.Told.What) !void {
        _ = try self.harness.send(.{ .custom = .{ .talk = .{ .id = self.model.talking.id, .what = what } } });
    }

    fn says(self: Line, text: []const u8) !void {
        _ = try self.harness.send(.{ .custom = .{ .text_delta = try self.model.gpa.dupe(u8, text) } });
    }
};

test "a conversation goes in the thread, and its keys never reach the line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][2]u16{ .{ 100, 30 }, .{ 80, 24 }, .{ 44, 12 } }) |size| {
        var state = try chat_test.makeMockState(gpa, io, "s-talk");
        defer state.deinit();
        var model = Model.init(gpa, &state);
        defer model.deinit(io);
        model.enable_network = false;
        var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, size[0], size[1], false);
        defer harness.deinit();
        harness.start();
        const line: Line = .{ .model = &model, .harness = &harness };

        _ = try harness.feedBytes("\x1b[111;5u");
        try std.testing.expectEqual(chat_talk.Scene.wake, chat_talk.sceneOf(&model));
        try chat_test.expectOnPage(gpa, &harness, &.{" WAKE "});
        // The finger is still on the key.
        _ = try harness.feedBytes("\x1b[111;5u\x1b[111;5:3u");
        try std.testing.expect(model.talking.isOn());

        var voices: talk.Voices = .{ .len = 2 };
        voices.list[0] = .{ .id = .of("one"), .lang = .of("fr"), .label = .of("One") };
        voices.list[1] = .{ .id = .of("two"), .lang = .of("en"), .label = .of("Two") };
        try line.tells(.{ .ready = voices });
        try chat_test.expectOnPage(gpa, &harness, &.{ " LISTEN ", "Speak, tau listens" });

        try line.tells(.{ .phase = .transcribing });
        try line.tells(.{ .heard = .{ .text = try gpa.dupe(u8, " open the counter file ") } });
        try line.tells(.turn);
        try chat_test.expectOnPage(gpa, &harness, &.{ " Reading what you said", "open the counter file" });
        {
            const seen = try chat_test.page(gpa, &harness);
            defer gpa.free(seen);
            // Once: the line over the field is not there too.
            try std.testing.expectEqual(1, std.mem.count(u8, seen, "Reading what you said"));
        }
        try std.testing.expectEqual(2, model.entries.items.len);
        try std.testing.expectEqualStrings("open the counter file", model.entries.items[0].text.items);
        try line.says("It **resets** at each start.");
        model.talking.at = 6;
        model.talking.speaking = true;
        _ = try harness.feedBytes("x");
        try chat_test.expectOnPage(gpa, &harness, &.{ " SPEAK ", "It resets at each start." });

        // Quiet first, then it ends.
        _ = try harness.feedBytes("\x1b[27u");
        try std.testing.expect(model.talking.isOn());
        try std.testing.expect(!model.talking.speaking);
        _ = try harness.feedBytes("m");
        try chat_test.expectOnPage(gpa, &harness, &.{" MUTED "});
        _ = try harness.feedBytes("m \x1b[32;1:3u");

        // The settings: space and esc belong to the list while it is open.
        _ = try harness.feedBytes("\t");
        try chat_test.expectOnPage(gpa, &harness, &.{"[One]"});
        _ = try harness.feedBytes(" \x1b[B\r");
        try std.testing.expectEqual(1, model.talking.voices.now);
        _ = try harness.feedBytes("\t\r\x1b[B\r");
        try std.testing.expectEqualStrings("en", model.talking.lang.slice());
        if (size[0] > 44) try chat_test.expectOnPage(gpa, &harness, &.{"in English"});
        _ = try harness.feedBytes("\t \x1b[27u");
        try std.testing.expect(model.talking.isOn());
        _ = try harness.feedBytes("\t\r\x1b[B\r\x1b[27u");
        try std.testing.expect(!model.talking.hands);

        try std.testing.expectEqual(chat_talk.Scene.rest, chat_talk.sceneOf(&model));

        // A microphone that gives nothing only matters while one speaks.
        try line.tells(.{ .silent = try gpa.dupe(u8, "Desk") });
        try chat_test.expectNotOnPage(gpa, &harness, "No sound");
        // Hold to talk, with the presses that Ghostty repeats.
        _ = try harness.feedBytes("\x1b[32;;32u\x1b[32;;32u\x1b[32;;32u");
        try std.testing.expect(model.talking.holding);
        if (size[0] > 44) try chat_test.expectOnPage(gpa, &harness, &.{ "No sound from Desk", "ctrl+o ends" });
        _ = try harness.feedBytes("\x1b[32;1:3u");
        try std.testing.expect(!model.talking.holding);

        try std.testing.expectEqualStrings("", model.editor.slice());
        _ = try harness.feedBytes("\x1b[27u");
        try std.testing.expect(!model.talking.isOn());
        try chat_test.expectOnPage(gpa, &harness, &.{"resets"});
    }
}

test "a line that ends says why, and what comes late is dropped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-talk-over");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 90, 24, false);
    defer harness.deinit();
    harness.start();
    const line: Line = .{ .model = &model, .harness = &harness };
    _ = try harness.feedBytes("\x0f");
    try line.tells(.{ .over = .no_memory });
    try std.testing.expect(!model.talking.isOn());
    try chat_test.expectOnPage(gpa, &harness, &.{"Not enough room on the card"});
    try line.tells(.{ .heard = .{ .text = try gpa.dupe(u8, "late") } });
    try std.testing.expectEqual(0, model.talking.heard.items.len);
}

test "asked for on the command line, it starts by itself, and leaves after one answer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-talk-once");
    defer state.deinit();
    state.talk = .{ .voice = "two", .pace = 80, .once = true };
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const line: Line = .{ .model = &model, .harness = &harness };
    _ = try harness.send(.{ .tick = 1 });
    try std.testing.expect(model.talking.isOn() and model.talking.pace == 80);

    var voices: talk.Voices = .{ .len = 2 };
    voices.list[0] = .{ .id = .of("one"), .lang = .of("fr"), .label = .of("One") };
    voices.list[1] = .{ .id = .of("two"), .lang = .of("fr"), .label = .of("Two") };
    try line.tells(.{ .ready = voices });
    try std.testing.expectEqual(1, model.talking.voices.now);
    try line.tells(.{ .heard = .{ .text = try gpa.dupe(u8, "why") } });
    try line.tells(.turn);
    try line.says("Because.");
    try line.tells(.{ .phase = .speaking });
    model.streaming = false;
    _ = try harness.send(.{ .tick = 2 });
    try std.testing.expect(model.talking.done_ms == null);
    try line.tells(.{ .phase = .listening });
    _ = try harness.send(.{ .tick = 3 });
    try std.testing.expect(!harness.should_quit);
    model.talking.done_ms.? -= 2000;
    _ = try harness.send(.{ .tick = 4 });
    try std.testing.expect(harness.should_quit);
    try std.testing.expectEqualStrings("Because.", model.talking.answer.items);

    // A voice that is not there any more leaves its place to another one.
    model.talking.voice = .of("three");
    try line.tells(.{ .ready = voices });
    try std.testing.expectEqual(0, model.talking.voice.len);
    try chat_test.expectOnPage(gpa, &harness, &.{"The voice you had is gone"});
}

test "the screen is only seen when asked, and an agent that comes back is not you" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-talk-sees");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const line: Line = .{ .model = &model, .harness = &harness };
    _ = try harness.feedBytes("\x1b[111;5u\x1b[111;5:3u");
    try line.tells(.{ .ready = .{} });
    try std.testing.expect(!model.talking.sees);
    _ = try harness.feedBytes("\t\t\t\t\t\r\x1b[B\r\x1b[27u");
    try chat_test.expectOnPage(gpa, &harness, &.{" SEES YOUR SCREEN "});
    try line.tells(.{ .heard = .{ .text = try gpa.dupe(u8, "what is this") } });
    try line.tells(.saw);
    try line.tells(.turn);
    try line.says("A garden.");
    try line.tells(.{ .heard = .{ .text = try gpa.dupe(u8, "[async task t-1 (done) completed — tell it]\nSow in March.\nMore."), .agent = true } });
    try chat_test.expectOnPage(gpa, &harness, &.{"An agent came back"});
    try line.tells(.turn);
    try std.testing.expectEqual(.system, model.entries.items[2].role);
    try std.testing.expectEqualStrings("An agent came back\nSow in March.", model.entries.items[2].text.items);
    model.streaming = false;
    // The last answer is the one of the thread, not what the agent brought.
    _ = try harness.feedBytes("rt");
    try std.testing.expectEqualStrings("A garden.", model.talking.answer.items);
    try chat_test.expectOnPage(gpa, &harness, &.{ "with your screen", "Sow in March." });
    try line.tells(.blind);
    try std.testing.expect(!model.talking.sees);
    // The next conversation does not see it by itself.
    model.talking.sees = true;
    model.talking.key_ms = -5000;
    _ = try harness.feedBytes("\x1b[111;5u\x1b[111;5:3u\x1b[111;5u\x1b[111;5:3u");
    try std.testing.expect(model.talking.isOn() and !model.talking.sees);
}

test "what could not be loaded is said, and another voice speaks when there is one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-talk-failed");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const line: Line = .{ .model = &model, .harness = &harness };
    _ = try harness.feedBytes("\x1b[111;5u\x1b[111;5:3u");
    try line.tells(.{ .failed = .tts });
    try chat_test.expectOnPage(gpa, &harness, &.{"No voice could be loaded"});
    try std.testing.expect(!model.talking.isOn());
    _ = try harness.feedBytes("\x1b[111;5u\x1b[111;5:3u");
    // The one that was chosen is damaged, that of the daemon is not.
    model.talking.voice = .of("amy");
    try line.tells(.{ .failed = .tts });
    try chat_test.expectOnPage(gpa, &harness, &.{ " WAKE ", "The voice amy could not be loaded, this is another one" });
    try line.tells(.{ .ready = .{} });
    try chat_test.expectOnPage(gpa, &harness, &.{" LISTEN "});
    try std.testing.expectEqualStrings("", model.talking.voice.slice());
    try line.tells(.{ .failed = .stt });
    try chat_test.expectOnPage(gpa, &harness, &.{"What understands your voice could not be loaded"});
    try std.testing.expect(!model.talking.isOn());
}
