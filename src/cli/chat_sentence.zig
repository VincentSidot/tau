//! The sentence of the start screen: how tau will behave in a thread, or how it will draw. Each
//! of its parts opens the list of what it can be; the setting is changed as the command would.

const std = @import("std");
const tui = @import("tui");
const chat_agents = @import("chat_agents.zig");
const chat_folder = @import("chat_folder.zig");
const chat_kit = @import("chat_kit.zig");
const chat_imagine = @import("chat_imagine.zig");
const chat_size = @import("chat_size.zig");
const chat_start = @import("chat_start.zig");
const chat_stream = @import("chat_stream.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tools = @import("chat_tools.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const dropdown = tui.widgets.dropdown;
const Option = dropdown.Option;

/// What one part of a sentence is about.
pub const Topic = enum { voice, tongue, pace, hands, sight, tools, guard, effort, effect, folder, memory, drafts, shape, size, painter, steps, check, rounds, keeps };

/// Most parts a sentence has.
pub const max_parts = 9;

/// A value of a setting: what the command takes, the words of the sentence, and the list.
const Way = struct { value: []const u8, words: []const u8, hint: []const u8 = "" };

const tools = [_]Way{
    .{ .value = "all", .words = "uses every tool", .hint = "files, commands, the web" },
    .{ .value = "read", .words = "only reads files", .hint = "changes nothing" },
    .{ .value = "none", .words = "just talks", .hint = "no tool at all" },
};
const guards = [_]Way{
    .{ .value = "ask", .words = "asks first", .hint = "when it wants more than it may" },
    .{ .value = "auto", .words = "lets a judge decide", .hint = "and asks when the judge doubts" },
    .{ .value = "strict", .words = "stays in its folder", .hint = "all the rest is refused" },
    .{ .value = "disabled", .words = "never asks", .hint = "nothing holds it back" },
};
const efforts = [_]Way{
    .{ .value = "default", .words = "as much as needed", .hint = "the model decides" },
    .{ .value = "off", .words = "not at all", .hint = "the fastest" },
    .{ .value = "low", .words = "a little" },
    .{ .value = "medium", .words = "for a while" },
    .{ .value = "high", .words = "for a long time", .hint = "the slowest, for hard questions" },
};
const hearings = [_]Way{
    .{ .value = "free", .words = "listens all the time", .hint = "it knows when you are done" },
    .{ .value = "hold", .words = "listens while you hold space", .hint = "in a noisy room" },
};
const sights = [_]Way{
    .{ .value = "blind", .words = "does not see your screen" },
    .{ .value = "sees", .words = "sees your screen", .hint = "each time you speak, until the end of this conversation" },
};
const tongues = [_]Way{
    .{ .value = "", .words = "in the usual language", .hint = "does not follow the voice" },
    .{ .value = "en", .words = "in English" },
    .{ .value = "fr", .words = "in French" },
    .{ .value = "de", .words = "in German" },
    .{ .value = "es", .words = "in Spanish" },
    .{ .value = "it", .words = "in Italian" },
    .{ .value = "pt", .words = "in Portuguese" },
};
const effects = [_]Way{
    .{ .value = "none", .words = "naturally", .hint = "no effect" },
    .{ .value = "robot", .words = "like a robot", .hint = "metallic voice" },
};
const memories = [_]Way{
    .{ .value = "keep", .words = "keeps this thread" },
    .{ .value = "private", .words = "keeps nothing", .hint = "gone when you leave it" },
};

const pictures = [_]Way{
    .{ .value = "keep", .words = "keeps the picture" },
    .{ .value = "private", .words = "forgets the picture", .hint = "written nowhere, gone when you leave it" },
};

/// Room for the texts of a sentence and of a list.
pub const Room = struct {
    text: [8192]u8 = undefined,
    options: [@max(chat_kit.max_rows, chat_tools.max_servers + tools.len, chat_folder.max_rows)]Option = undefined,
};

/// The parts of the sentence as it is now.
pub fn topics(m: *const Model) []const Topic {
    if (m.talking.isOn()) return &.{ .voice, .tongue, .pace, .hands, .sight, .tools, .guard, .effort, .effect };
    if (!m.imagine.on) {
        const files = chat_tools.reachesFiles(m);
        // A thread that began keeps its kind.
        if (!chat_start.isShown(m)) return if (files) &.{ .tools, .guard, .effort, .folder } else &.{ .tools, .guard, .effort };
        return if (files) &.{ .tools, .guard, .effort, .folder, .memory } else &.{ .tools, .guard, .effort, .memory };
    }
    const ui = &m.imagine;
    return of_picture[@intFromBool(chat_size.isOffered(ui))][@intFromBool(ui.kit.reach(.steps) != null)][@intFromBool(ui.check)];
}

/// The parts of a picture, with or without its size, its steps, and how often it retouches.
const of_picture = blk: {
    var out: [2][2][2][]const Topic = undefined;
    for (0..2) |size| for (0..2) |steps| for (0..2) |rounds| {
        const all: []const Topic = &.{ .drafts, .shape };
        out[size][steps][rounds] = all ++ (if (size == 1) &[_]Topic{.size} else &[_]Topic{}) ++ [_]Topic{.painter} ++ (if (steps == 1) &[_]Topic{.steps} else &[_]Topic{}) ++ [_]Topic{.check} ++ (if (rounds == 1) &[_]Topic{.rounds} else &[_]Topic{}) ++ [_]Topic{.keeps};
    };
    break :blk out;
};

/// What is written before a part, `first` of its sentence or not.
pub fn lead(t: Topic, first: bool) []const u8 {
    return switch (t) {
        .tools => if (first) "tau " else ", ",
        .voice => "tau speaks as ",
        .pace, .hands, .sight, .effect => ", ",
        .drafts => "tau draws ",
        .guard, .check, .steps => ", ",
        .keeps => ", then ",
        .effort => ", thinks ",
        .folder => ", works in ",
        .shape, .size, .tongue => " ",
        .painter => " with ",
        .memory, .rounds => " and ",
    };
}

/// The words of a part.
pub fn wordsOf(m: *const Model, t: Topic, room: *Room) []const u8 {
    if (waysOf(t)) |ways| {
        if (t == .tools) if (chat_tools.words(m, &room.text)) |w| return w;
        const now = current(m, t);
        for (ways) |w| if (std.mem.eql(u8, w.value, now)) return w.words;
        return if (t == .tools) "uses some tools" else now;
    }
    const ui = &m.imagine;
    return switch (t) {
        .voice => if (m.talking.voices.len == 0) "it likes" else m.talking.voices.list[m.talking.voices.now].label.slice(),
        .pace => for (paces) |w| {
            if (w.n == m.talking.pace) break w.name;
        } else std.mem.print(&room.text, "at {d} % of its pace", .{m.talking.pace}) catch "at a pace",
        .drafts => if (ui.drafts == 1) "one picture" else std.mem.print(&room.text, "{d} drafts", .{ui.drafts}) catch "drafts",
        .shape => if (ui.shape == 0) "in the format that fits" else std.mem.print(&room.text, "in {s}", .{ui.aspect()}) catch "in a format",
        .size => chat_size.words(ui, &room.text),
        .painter => ui.kit.words(&room.text),
        .steps => ui.kit.pace(&room.text),
        .check => if (ui.check) "checks them itself" else "lets you choose",
        .rounds => if (ui.rounds) |n| switch (n) {
            0 => "never retouches",
            1 => "retouches once",
            else => std.mem.print(&room.text, "retouches up to {d} times", .{n}) catch "retouches",
        } else "retouches as many times as it wants",
        .folder => chat_folder.word(m, &room.text),
        .tongue, .hands, .sight, .tools, .guard, .effort, .effect, .memory, .keeps => "",
    };
}

/// All that a part can be.
pub fn choices(m: *const Model, t: Topic, room: *Room) dropdown.Choices {
    const o = &room.options;
    if (waysOf(t)) |ways| {
        const now = current(m, t);
        for (ways, 0..) |w, i| o[i] = .{ .name = w.words, .hint = w.hint, .on = std.mem.eql(u8, w.value, now) };
        const more = if (t == .tools) chat_tools.options(m, o[ways.len..]) else 0;
        return .{ .options = o[0 .. ways.len + more] };
    }
    const ui = &m.imagine;
    switch (t) {
        .voice => {
            for (m.talking.voices.slice(), 0..) |*v, i| o[i] = .{ .name = v.label.slice(), .hint = v.lang.slice(), .on = i == m.talking.voices.now };
            return .{ .options = o[0..m.talking.voices.len], .empty = "tau did not say yet" };
        },
        .pace => {
            for (paces, 0..) |w, i| o[i] = .{ .name = w.name, .hint = w.hint, .on = w.n == m.talking.pace };
            return .{ .options = o[0..paces.len], .number = .{ .min = 50, .max = 150 } };
        },
        .drafts => {
            for (draft_ways, 0..) |w, i| o[i] = .{ .name = w.name, .hint = w.hint, .on = w.n == ui.drafts };
            return .{ .options = o[0..draft_ways.len], .number = .{ .min = 1, .max = chat_imagine.max_drafts } };
        },
        .rounds => {
            for (round_ways, 0..) |w, i| o[i] = .{ .name = w.name, .hint = w.hint, .on = std.meta.eql(w.n, ui.rounds) };
            return .{ .options = o[0..round_ways.len], .number = .{ .min = 0, .max = chat_imagine.max_rounds } };
        },
        .shape => {
            for (chat_imagine.shapes, 0..) |s, i| o[i] = .{ .name = s.name, .hint = s.hint, .on = i == ui.shape };
            return .{ .options = o[0..chat_imagine.shapes.len] };
        },
        .size => return .{ .options = chat_size.choices(ui, &room.text, o) },
        .painter => {
            return ui.kit.choices(m.menu.typed.len > 0, &room.text, o);
        },
        .steps => return ui.kit.paceChoices(&room.text, o),
        .check => {
            o[0] = .{ .name = "tau checks", .hint = "it looks at each one and says what is wrong", .on = ui.check };
            o[1] = .{ .name = "you choose", .hint = "it shows the drafts and stops there", .on = !ui.check };
            return .{ .options = o[0..2] };
        },
        .folder => return chat_folder.choices(m, o),
        .tongue, .hands, .sight, .tools, .guard, .effort, .effect, .memory, .keeps => return .{ .options = &.{} },
    }
}

/// Does what was chosen in the list of `t`.
pub fn take(m: *Model, t: Topic, out: dropdown.Outcome, ctx: *Ctx) Allocator.Error!void {
    const ui = &m.imagine;
    if (t == .painter) return ui.kit.take(m, out, ctx);
    if (t == .steps) return ui.kit.takePace(out);
    switch (out) {
        .none, .closed, .turn => {},
        .typed => if (t == .folder) return chat_folder.typedIn(m),
        .into => |i| return chat_folder.into(m, i),
        .number => |n| switch (t) {
            .pace => m.talking.pace = @intCast(n),
            .drafts => ui.drafts = @intCast(n),
            .rounds => ui.rounds = @intCast(n),
            .voice, .tongue, .hands, .sight, .tools, .guard, .effort, .effect, .folder, .memory, .shape, .size, .painter, .steps, .check, .keeps => {},
        },
        .take => |i| switch (t) {
            .voice => {
                m.talking.voices.now = i;
                m.talking.voice = m.talking.voices.list[i].id;
            },
            .pace => m.talking.pace = paces[i].n,
            .hands => m.talking.hands = i == 0,
            .sight => chat_talk.see(m, i == 1),
            .tongue => m.talking.lang = .of(tongues[i].value),
            .tools => if (i < tools.len) try chat_agents.handleSlashTui(m, .{ .allow = tools[i].value }, ctx) else try chat_tools.toggle(m, i - tools.len),
            .guard => try chat_agents.handleSlashTui(m, .{ .guard = guards[i].value }, ctx),
            .effort => try chat_agents.handleSlashTui(m, .{ .reasoning = efforts[i].value }, ctx),
            .effect => m.talking.effect = .of(effects[i].value),
            .folder => try chat_folder.choose(m, i, ctx.io),
            .memory => if ((i == 1) != m.state.private) {
                _ = try chat_start.renew(m, i == 1, ctx.io);
            },
            .drafts => ui.drafts = draft_ways[i].n,
            .rounds => ui.rounds = round_ways[i].n,
            .shape => ui.shape = @intCast(i),
            .size => ui.size = @intCast(i),
            .painter, .steps => {},
            .keeps => ui.forgets = i == 1,
            .check => ui.check = i == 0,
        },
    }
    // The sentence says it already.
    if (m.toast_level != .err) m.toast_len = 0;
}

const paces = [_]struct { n: u8, name: []const u8, hint: []const u8 = "" }{
    .{ .n = 80, .name = "slowly", .hint = "80 %" },
    .{ .n = 100, .name = "at its own pace", .hint = "100 %" },
    .{ .n = 115, .name = "a little faster", .hint = "115 %" },
    .{ .n = 130, .name = "fast", .hint = "130 %" },
};
const draft_ways = [_]struct { n: u8, name: []const u8, hint: []const u8 = "" }{
    .{ .n = 1, .name = "one picture", .hint = "the fastest" },
    .{ .n = 2, .name = "2 drafts" },
    .{ .n = 4, .name = "4 drafts", .hint = "tau keeps the best one" },
    .{ .n = 8, .name = "8 drafts", .hint = "for a hard idea" },
};
const round_ways = [_]struct { n: ?u8, name: []const u8, hint: []const u8 = "" }{
    .{ .n = null, .name = "as many as it wants", .hint = "until it is right, or you stop it" },
    .{ .n = 0, .name = "never", .hint = "it says what is wrong and waits" },
    .{ .n = 1, .name = "once" },
    .{ .n = 3, .name = "up to 3 times" },
};

fn waysOf(t: Topic) ?[]const Way {
    return switch (t) {
        .hands => &hearings,
        .sight => &sights,
        .tongue => &tongues,
        .tools => &tools,
        .guard => &guards,
        .effort => &efforts,
        .effect => &effects,
        .memory => &memories,
        .keeps => &pictures,
        .voice, .pace, .folder, .drafts, .shape, .size, .painter, .steps, .check, .rounds => null,
    };
}

fn current(m: *const Model, t: Topic) []const u8 {
    return switch (t) {
        .hands => if (m.talking.hands) "free" else "hold",
        .sight => if (m.talking.sees) "sees" else "blind",
        .tongue => m.talking.lang.slice(),
        .tools => @tagName(chat_tools.base(m)),
        .guard => m.sandbox_badge.guardSlice(),
        .effort => m.state.reasoning orelse "default",
        .effect => if (std.ascii.eqlIgnoreCase(m.talking.effect.slice(), "robot")) "robot" else "none",
        .memory => if (m.state.private) "private" else "keep",
        .keeps => if (m.imagine.forgets) "private" else "keep",
        .voice, .pace, .folder, .drafts, .shape, .size, .painter, .steps, .check, .rounds => "",
    };
}

test "a thread starts with a sentence that is changed in place" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-start");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.render();
    try mock.expectOnPage(gpa, &harness, &.{ "Start a thread", "uses every tool, asks first, thinks as much as needed", "keeps this thread.", "Write the first line" });

    // Tab goes from one to the next; enter, space or down show all it can be.
    _ = try harness.feedBytes("\t\r");
    try mock.expectOnPage(gpa, &harness, &.{ "[uses every tool]", "■ uses every tool", "only reads files  changes nothing", "just talks" });
    _ = try harness.feedBytes("\x1b[B");
    _ = try harness.feedBytes("\x1b");
    try mock.expectNotOnPage(gpa, &harness, "just talks");
    try std.testing.expectEqual(null, state.allowed_tools_csv);
    _ = try harness.feedBytes("\x1b[B\x1b[B\r");
    try mock.expectOnPage(gpa, &harness, &.{"[only reads files]"});
    try std.testing.expectEqualStrings("read", state.allowed_tools_csv.?);
    _ = try harness.feedBytes("\t \x1b[A\r\x1b[C\r\x1b[B\r\t\t\x1b[B\x1b[B\r");
    try std.testing.expectEqualStrings("disabled", model.sandbox_badge.guardSlice());
    try std.testing.expectEqualStrings("off", state.reasoning.?);
    try std.testing.expect(state.private);
    try mock.expectOnPage(gpa, &harness, &.{ "never asks", "thinks not at all", "keeps nothing" });

    // The lists open under the line; the first words go to the page.
    _ = try harness.feedBytes("\x10");
    try mock.expectOnPage(gpa, &harness, &.{ "Any command", "Start a thread", "Everything" });
    _ = try harness.feedBytes("\x1b");
    _ = try harness.feedBytes("hello\r");
    try mock.expectNotOnPage(gpa, &harness, "Start a thread");
    try mock.expectOnPage(gpa, &harness, &.{ "hello", "no guard" });
}

test "a number of a sentence is typed within its limits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-number");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 80, 24, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("\x18i\t\r");
    try mock.expectOnPage(gpa, &harness, &.{ "■ 4 drafts", "tau keeps the best one", "or type a number, 1 to 8" });
    _ = try harness.feedBytes("9\r");
    try mock.expectOnPage(gpa, &harness, &.{"only 1 to 8"});
    _ = try harness.feedBytes("\x7f5\r");
    try mock.expectOnPage(gpa, &harness, &.{"5 drafts"});
    try std.testing.expectEqual(5, model.imagine.drafts);
}
