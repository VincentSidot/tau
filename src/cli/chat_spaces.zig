//! The spaces of `tau chat` and the names at the top, where the one on the screen is marked.

const std = @import("std");
const tui = @import("tui");
const chat_agents = @import("chat_agents.zig");
const chat_imagine = @import("chat_imagine.zig");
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

    fn name(self: Space) []const u8 {
        return switch (self) {
            .chat => "CHAT",
            .imagine => "IMAGINE",
            .sessions => "SESSIONS",
            .models => "MODELS",
            .usage => "USAGE",
        };
    }
};

/// The space that is on the screen.
pub fn current(m: *const Model) Space {
    if (m.sessions.open) return .sessions;
    if (m.model_ui.modal.open) return .models;
    if (m.usage_modal_open) return .usage;
    return if (m.imagine.on or m.state.draws) .imagine else .chat;
}

/// A space is open over the page.
pub fn isOver(m: *const Model) bool {
    return switch (current(m)) {
        .sessions, .models, .usage => true,
        .chat, .imagine => false,
    };
}

/// Goes back to the page.
pub fn close(m: *Model) void {
    m.sessions.open = false;
    m.model_ui.modal.open = false;
    m.usage_modal_open = false;
    m.menu.open = false;
}

/// Goes to `space`, from wherever one is.
pub fn open(m: *Model, space: Space, ctx: *Ctx) Allocator.Error!void {
    close(m);
    m.hear(.space);
    switch (space) {
        .chat => try chat_start.go(m, false, ctx.io),
        .imagine => {
            try chat_start.go(m, true, ctx.io);
            chat_imagine.refresh(m, ctx);
        },
        .sessions => {
            m.sessions.show();
            chat_sessions.refresh(m, ctx);
        },
        .models => try chat_agents.handleSlashTui(m, .{ .model = null }, ctx),
        .usage => try chat_agents.handleSlashTui(m, .{ .usage = {} }, ctx),
    }
}

/// Goes where a press on the name at `col` leads.
pub fn press(m: *Model, col: u16, ctx: *Ctx) Allocator.Error!void {
    var it: Names = .init(m.names_end, current(m));
    while (it.next()) |n| if (col >= n.x and col < n.x + n.space.name().len) {
        // The page is still there, under what covers it.
        if (n.space == .chat and isOver(m) and !m.imagine.on and !m.state.draws) return close(m);
        if (n.space == .imagine and isOver(m) and (m.imagine.on or m.state.draws)) return close(m);
        if (!n.on) try open(m, n.space, ctx);
        return;
    };
}

/// Draws the names on the first row, up to `end`.
pub fn render(m: *Model, surf: tui.buffer.Surface, theme: tui.style.Theme, end: u16) void {
    m.names_end = end;
    var it: Names = .init(end, current(m));
    while (it.next()) |n| {
        const word = n.space.name();
        if (n.on) surf.fill(.{ .x = n.x - 1, .y = 0, .w = @intCast(word.len + 2), .h = 1 }, ' ', theme.selection);
        _ = surf.putText(n.x, 0, word, if (n.on) theme.selection else theme.muted);
    }
}

/// Places of the names. When there is no room for all, those after the marked one leave first,
/// then those before it: it is always there.
const Names = struct {
    end: u16,
    here: Space,
    i: usize,
    x: u16 = tui.layout.margin_x,

    const all = std.enums.values(Space);

    fn init(room: u16, here: Space) Names {
        var from: usize = 0;
        while (from < @backingInt(here)) : (from += 1) {
            var x: usize = tui.layout.margin_x;
            for (all[from .. @backingInt(here) + 1]) |s| x += s.name().len + 2;
            if (x <= room) break;
        }
        return .{ .end = room, .here = here, .i = from };
    }

    fn next(self: *Names) ?struct { space: Space, x: u16, on: bool } {
        if (self.i == all.len) return null;
        const space = all[self.i];
        const on = space == self.here;
        // The marked one stands in a block.
        const at = self.x + @intFromBool(on);
        const end = at + @as(u16, @intCast(space.name().len)) + @intFromBool(on);
        if (!on and end > self.end) return null;
        self.i += 1;
        self.x = end + 2;
        return .{ .space = space, .x = at, .on = on };
    }
};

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
