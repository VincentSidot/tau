//! The spaces of `tau chat` and the names at the top, where the one on the screen is marked.

const std = @import("std");
const tui = @import("tui");
const chat_agents = @import("chat_agents.zig");
const chat_away = @import("chat_away.zig");
const chat_imagine = @import("chat_imagine.zig");
const chat_know = @import("chat_know.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_start = @import("chat_start.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);

/// What one can go to. Each of them opens.
pub const Space = enum {
    chat,
    imagine,
    sessions,
    models,
    usage,
    knowledge,

    fn name(self: Space) []const u8 {
        return switch (self) {
            .chat => "CHAT",
            .imagine => "IMAGINE",
            .sessions => "SESSIONS",
            .models => "MODELS",
            .usage => "USAGE",
            .knowledge => "KNOWLEDGE",
        };
    }
};

/// The keys of the bar in a few words, for the pages where it is not shown.
pub const keys_hint = std.fmt.comptimePrint("F1 to F{d} change view", .{std.enums.values(Space).len});

/// The space that is on the screen.
pub fn current(m: *const Model) Space {
    if (m.sessions.open) return .sessions;
    if (m.model_ui.list.open) return .models;
    if (m.usage_modal_open) return .usage;
    if (m.know.open) return .knowledge;
    return if (chat_away.isPicture(m)) .imagine else .chat;
}

/// A space is open over the page.
pub fn isOver(m: *const Model) bool {
    return switch (current(m)) {
        .sessions, .models, .usage, .knowledge => true,
        .chat, .imagine => false,
    };
}

/// Goes back to the page.
pub fn close(m: *Model) void {
    m.sessions.open = false;
    m.model_ui.list.open = false;
    m.usage_modal_open = false;
    chat_know.close(m);
    m.menu.open = false;
}

/// Goes to `space`, from wherever one is.
pub fn open(m: *Model, space: Space, ctx: *Ctx) Allocator.Error!void {
    const covered = isOver(m);
    close(m);
    m.hear(.space);
    switch (space) {
        .chat, .imagine => {
            const picture = space == .imagine;
            // Asked for where one is already, it starts another one.
            if (chat_away.isPicture(m) != picture) try chat_away.turnTo(m, picture, ctx.io) else if (!covered) try chat_start.go(m, picture, ctx.io);
            if (picture) chat_imagine.refresh(m, ctx);
        },
        .sessions => {
            m.sessions.show();
            chat_sessions.refresh(m, ctx);
        },
        .models => try chat_agents.handleSlashTui(m, .{ .model = null }, ctx),
        .usage => try chat_agents.handleSlashTui(m, .{ .usage = {} }, ctx),
        .knowledge => chat_know.show(m, ctx),
    }
}

/// F1 is the first name of the bar, F2 the second one, from anywhere. Returns `false` for another key.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    if (k.code != .f or k.mods.ctrl or k.mods.alt or k.mods.shift) return false;
    const all = std.enums.values(Space);
    if (k.code.f == 0 or k.code.f > all.len) return false;
    const space = all[k.code.f - 1];
    m.views_new = false;
    ctx.markDirty();
    // A question keeps the page, but not the person: the other page can be seen before the answer.
    if (m.approval_modal.open and space != .chat and space != .imagine) {
        m.setToast(.info, "It asks you something first");
        return true;
    }
    m.palette.close();
    m.leader_pending = false;
    if (space != current(m)) try open(m, space, ctx);
    return true;
}

/// Goes where a press on the name at `col` leads.
pub fn press(m: *Model, col: u16, ctx: *Ctx) Allocator.Error!void {
    var it: Names = .init(m.names_end, current(m));
    while (it.next()) |n| if (col >= n.key_x and col < n.x + n.space.name().len) {
        if (!n.on) try open(m, n.space, ctx);
        return;
    };
}

/// Whether every name has room for its key before `end`.
pub fn fitsKeys(m: *const Model, end: u16) bool {
    return Names.init(end, current(m)).keys;
}

/// Draws the names on the first row, up to `end`.
pub fn render(m: *Model, surf: tui.buffer.Surface, theme: tui.style.Theme, end: u16) void {
    m.names_end = end;
    var it: Names = .init(end, current(m));
    while (it.next()) |n| {
        const word = n.space.name();
        if (n.on) surf.fill(.{ .x = n.x - 1, .y = 0, .w = @intCast(word.len + 2), .h = 1 }, ' ', theme.selection);
        _ = surf.putText(n.x, 0, word, if (n.on) theme.selection else theme.soft);
        if (it.keys) _ = surf.putText(n.key_x, 0, &.{ 'F', '1' + @as(u8, @backingInt(n.space)) }, theme.muted);
    }
}

/// Places of the names, each after its key. When there is no room for all, the keys leave first,
/// then the names after the marked one, then those before it: it is always there.
const Names = struct {
    end: u16,
    here: Space,
    i: usize,
    x: u16 = tui.layout.margin_x,
    keys: bool = false,

    const key_cols = 3;
    const all = std.enums.values(Space);

    fn init(room: u16, here: Space) Names {
        var whole: usize = tui.layout.margin_x + 2;
        for (all) |s| whole += s.name().len + 2 + key_cols;
        if (whole - 2 <= room) return .{ .end = room, .here = here, .i = 0, .keys = true };
        var from: usize = 0;
        while (from < @backingInt(here)) : (from += 1) {
            var x: usize = tui.layout.margin_x;
            for (all[from .. @backingInt(here) + 1]) |s| x += s.name().len + 2;
            if (x <= room) break;
        }
        return .{ .end = room, .here = here, .i = from };
    }

    fn next(self: *Names) ?struct { space: Space, key_x: u16, x: u16, on: bool } {
        if (self.i == all.len) return null;
        const space = all[self.i];
        const on = space == self.here;
        // The marked one stands in a block.
        const at = self.x + @intFromBool(on) + @as(u16, if (self.keys) key_cols else 0);
        const end = at + @as(u16, @intCast(space.name().len)) + @intFromBool(on);
        if (!on and end > self.end) return null;
        self.i += 1;
        defer self.x = end + 2;
        return .{ .space = space, .key_x = self.x, .x = at, .on = on };
    }
};

test "F1 to F6 open the names in their order, from a thread, a list and a picked word" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-keys");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.render();
    try mock.expectOnPage(gpa, &harness, &.{ "F1 ", "F2 IMAGINE  F3 SESSIONS  F4 MODELS  F5 USAGE  F6 KNOWLEDGE", "ctrl+p everything" });
    // As xterm, tmux and Kitty send them.
    const sent = [_][3][]const u8{
        .{ "\x1bOP", "\x1b[11~", "\x1b[P" },
        .{ "\x1bOQ", "\x1b[12~", "\x1b[Q" },
        .{ "\x1bOR", "\x1b[13~", "\x1b[57366u" },
        .{ "\x1bOS", "\x1b[14~", "\x1b[S" },
        .{ "\x1b[15~", "\x1b[15;1~", "\x1b[57368u" },
        .{ "\x1b[17~", "\x1b[17;1~", "\x1b[57369u" },
    };
    // From a picked word, from an open list, from the list of everything, then from a thread.
    for ([_][]const u8{ "\t", "\t\r", "\x10", "" }) |before| {
        if (before.len == 0) try model.pushSystem("said");
        for (sent, std.enums.values(Space)) |forms, space| for (forms) |bytes| {
            _ = try harness.feedBytes(sent[0][0]);
            try std.testing.expectEqual(.chat, current(&model));
            _ = try harness.feedBytes(before);
            _ = try harness.feedBytes(bytes);
            _ = try harness.render();
            try std.testing.expectEqual(space, current(&model));
            try std.testing.expect(!model.palette.open and (before.len < 2 or space == .chat or !model.menu.open));
            _ = try harness.feedBytes("\x1b");
        };
    }
    _ = try harness.feedBytes(sent[0][0]);
    try mock.expectOnPage(gpa, &harness, &.{"said"});
    // One that is not in the bar does nothing.
    _ = try harness.feedBytes("\x1b[24~");
    try std.testing.expectEqual(.chat, current(&model));
}

test "the marked name is there at every width, and names never touch" {
    for (std.enums.values(Space)) |here| for ([_]u16{ 20, 40, 60, 100 }) |room| {
        var it: Names = .init(room, here);
        var marked = false;
        var end: u16 = 0;
        while (it.next()) |n| {
            try std.testing.expect(n.x > end);
            marked = marked or n.on;
            end = n.x + @as(u16, @intCast(n.space.name().len));
        }
        try std.testing.expect(marked and end <= room);
    };
}

test "the name of the space one is in is the marked one, however it was opened or closed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-names");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const marked = struct {
        /// Checks that `word`, and it alone, stands in a block on the first row.
        fn is(h: anytype, word: []const u8) !void {
            _ = try h.render();
            const row = try h.screen.frontRowTextAlloc(std.testing.allocator, 0);
            defer std.testing.allocator.free(row);
            var seen: usize = 0;
            for ([_][]const u8{ "CHAT", "IMAGINE", "SESSIONS", "MODELS", "USAGE" }) |name| {
                const at = std.mem.find(u8, row, name) orelse return error.NameMissing;
                const on = h.screen.frontCellAt(@intCast(at), 0).style.bg.eql(tui.style.Theme.dark.selection.bg);
                try std.testing.expectEqual(std.mem.eql(u8, name, word), on);
                seen += 1;
            }
            try std.testing.expectEqual(5, seen);
        }
    };
    try marked.is(&harness, "CHAT");
    // A shortcut works from a list too, and only one of them is open.
    for ([_]struct { []const u8, []const u8 }{ .{ "\x18o", "SESSIONS" }, .{ "\x18l", "MODELS" }, .{ "\x18u", "USAGE" }, .{ "\x18o", "SESSIONS" }, .{ "\x1b", "CHAT" }, .{ "\x18i", "IMAGINE" }, .{ "\x18l", "MODELS" }, .{ "\x03", "IMAGINE" } }) |step| {
        _ = try harness.feedBytes(step[0]);
        try marked.is(&harness, step[1]);
    }
    try mock.expectOnPage(gpa, &harness, &.{ "Start a picture", "tau draws 4 drafts in the format that fits" });
    // A press on a name goes there.
    _ = try harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = 3, .row = 0 } });
    try marked.is(&harness, "CHAT");
    // Over a thread the names take the place of its title, then give it back.
    try model.pushSystem("said");
    _ = try harness.feedBytes("\x18o");
    try marked.is(&harness, "SESSIONS");
    _ = try harness.feedBytes("\x1b");
    try mock.expectNotOnPage(gpa, &harness, "SESSIONS");
}
