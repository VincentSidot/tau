//! The spaces of `tau chat` and the names at the top, where the one on the screen is marked.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_agents = @import("chat_agents.zig");
const chat_away = @import("chat_away.zig");
const chat_kit = @import("chat_kit.zig");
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

/// The space that is on the screen.
pub fn current(m: *const Model) Space {
    if (m.sessions.open) return .sessions;
    if (m.models.open) return .models;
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

/// It has the whole window, without the thread or the line where one writes.
pub fn isWhole(m: *const Model) bool {
    return m.know.isReading() or (current(m) == .models and !m.approval_modal.open);
}

/// Goes back to the page.
pub fn close(m: *Model) void {
    m.sessions.open = false;
    m.models.open = false;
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
            if (chat_away.isPicture(m) != picture) try chat_away.turnTo(m, picture, ctx.io) else if (!covered) return startNew(m, ctx);
            if (picture) chat_kit.refresh(m, ctx);
            // `#122`, `#125`: Ask daemon/studio to warm the space's mode rules ahead of time (non-blocking),
            // forwarding `private` so the warmed prefix matches the thread's exact tool/cache settings.
            const warm_ep = if (picture) m.state.doors.imagine else m.state.endpoint;
            const warm_path: []const u8 = if (picture) "/modes/imagine/warm" else "/modes/chat/warm";
            const warm_priv = if (picture) m.imagine.forgets else m.state.private;
            ctx.spawn(warmSpaceWorker, .{ m.gpa, ctx.io, warm_ep, warm_path, warm_priv }) catch |err| {
                std.log.scoped(.chat).debug("mode warm spawn skipped: {t}", .{err});
            };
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

/// F1 is the first name of the bar, F2 the second one, and the key after the last starts another
/// thread, from anywhere. Returns `false` for another key.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    if (k.code != .f or k.mods.ctrl or k.mods.alt or k.mods.shift) return false;
    const all = std.enums.values(Space);
    if (k.code.f == 0 or k.code.f > all.len + 1) return false;
    // A finger that stays on the key does not start one thread after the other.
    if (k.kind == .repeat) return true;
    ctx.markDirty();
    m.palette.close();
    m.leader_pending = false;
    if (k.code.f > all.len) try startNew(m, ctx) else if (all[k.code.f - 1] != current(m)) try go(m, all[k.code.f - 1], ctx);
    return true;
}

/// Goes to another space than the current one, unless tau waits for an answer.
fn go(m: *Model, space: Space, ctx: *Ctx) Allocator.Error!void {
    // A question keeps the page, but not the person: the other page can be seen before the answer.
    const page = space == .chat or space == .imagine;
    if ((!page or m.talking.isOn()) and isAsked(m)) return;
    try open(m, space, ctx);
}

fn warmSpaceWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, path: []const u8, private: bool) void {
    const body: []const u8 = if (private) "{\"private\":true}" else "{}";
    var resp = http.requestJson(gpa, io, endpoint, "POST", path, body) catch return;
    resp.deinit(gpa);
}

fn isAsked(m: *Model) bool {
    if (m.approval_modal.open) m.setToast(.info, "It asks you something first");
    return m.approval_modal.open;
}

/// Goes where a press at `col` of the bar leads.
pub fn press(m: *Model, col: u16, ctx: *Ctx) Allocator.Error!void {
    if (col >= m.new_from) return startNew(m, ctx);
    var it: Names = .init(m.names_end, current(m));
    while (it.next()) |n| if (col >= n.key_x and col < n.x + n.word.len) {
        if (!n.on) try go(m, n.space, ctx);
        return;
    };
}

/// F7, ctrl+x n and `/new`: an empty thread, or an empty picture in Imagine. From a view over the
/// page it is always a thread. What is on the line comes along; what tau does goes on without this window.
pub fn startNew(m: *Model, ctx: *Ctx) Allocator.Error!void {
    if (isAsked(m)) return;
    if (m.shell_running) return m.setToast(.info, "A command runs here, esc stops it");
    const waits = m.queued_messages.items.len + @intFromBool(m.pending_immediate != null);
    if (waits > 0) return m.setToast(.info, "Words wait here for their moment, ctrl+x q drops them");
    const covered = isOver(m);
    const picture = chat_away.isPicture(m) and !covered;
    close(m);
    m.hear(.space);
    if (chat_away.isPicture(m) != picture) try chat_away.turnTo(m, picture, ctx.io);
    if (chat_start.isShown(m) and !m.state.draws and !m.talking.isOn()) {
        if (!covered) m.setToast(.info, if (picture) "This picture is new" else "This thread is new");
        return;
    }
    const left: ?[]const u8 = if (m.talking.isOn())
        "The conversation is over"
    else if (!m.streaming)
        null
    else if (m.state.private)
        "The private one stopped, and is forgotten"
    else if (m.state.desktop_socket != null)
        "The other one stopped: it needs this window"
    else
        "The other one goes on, F3 finds it";
    // tau has these words already, and hears them there.
    if (m.streaming) if (m.pending_steer) |*q| {
        q.deinit(m.gpa);
        m.pending_steer = null;
    };
    if (!try chat_start.renew(m, m.state.private and !picture, ctx.io)) return;
    m.imagine.on = picture;
    if (picture) chat_kit.refresh(m, ctx);
    if (left) |words| m.setToast(.info, words);
}

/// The key after the last name, and what it does.
const action = [_][]const u8{ "F7 + NEW", "F7 +" };

/// Draws the bar on the first row, up to `edge`: the names, the one on the screen marked, and apart
/// from them the key that starts another thread. `keep` columns are left free between the two, if
/// the names can be made short enough. Returns the first free column and the one after the last.
pub fn render(m: *Model, surf: tui.buffer.Surface, theme: tui.style.Theme, edge: u16, keep: u16) struct { u16, u16 } {
    const here = current(m);
    const room = edge -| @as(u16, action[1].len + 2);
    var it: Names = .init(room -| keep, here);
    if (it.form == .bare and keep > 0) it = .init(room, here);
    const word = for (action) |a| {
        if (Names.cols(it.form, here) + keep + a.len + 2 <= edge) break a;
    } else action[1];
    m.names_end = it.end;
    m.new_from = edge -| @as(u16, @intCast(word.len));
    var x: u16 = tui.layout.margin_x;
    while (it.next()) |n| {
        if (n.on) surf.fill(.{ .x = n.x - 1, .y = 0, .w = @intCast(n.word.len + 2), .h = 1 }, ' ', theme.selection);
        _ = surf.putText(n.x, 0, n.word, if (n.on) theme.selection else theme.soft);
        if (it.form != .bare) _ = surf.putText(n.key_x, 0, &.{ 'F', '1' + @as(u8, @backingInt(n.space)) }, theme.muted);
        x = it.x - 2;
    }
    _ = surf.putText(m.new_from, 0, word[0..2], theme.muted);
    _ = surf.putText(m.new_from + 2, 0, word[2..], theme.soft);
    return .{ x + 2, m.new_from -| 2 };
}

/// Places of the names, each after its key. When there is no room for all, they get shorter, then
/// only the keys are left beside the marked one. In the smallest windows the keys leave too, then the
/// names after the marked one, then those before it: it is always there.
const Names = struct {
    end: u16,
    here: Space,
    form: Form,
    i: usize = 0,
    x: u16 = tui.layout.margin_x,

    const Form = enum { whole, short, keys, bare };
    const key_cols = 3;
    const all = std.enums.values(Space);

    fn init(room: u16, here: Space) Names {
        for ([_]Form{ .whole, .short, .keys }) |form| {
            if (cols(form, here) <= room) return .{ .end = room, .here = here, .form = form };
        }
        var from: usize = 0;
        while (from < @backingInt(here)) : (from += 1) {
            var x: usize = tui.layout.margin_x;
            for (all[from .. @backingInt(here) + 1]) |s| x += s.name().len + 2;
            if (x <= room) break;
        }
        return .{ .end = room, .here = here, .form = .bare, .i = from };
    }

    /// Columns up to the end of the last name.
    fn cols(form: Form, here: Space) u16 {
        var it: Names = .{ .end = std.math.maxInt(u16), .here = here, .form = form };
        while (it.next()) |_| {}
        return it.x - 2;
    }

    fn next(self: *Names) ?struct { space: Space, word: []const u8, key_x: u16, x: u16, on: bool } {
        if (self.i == all.len) return null;
        const space = all[self.i];
        const on = space == self.here;
        const name = space.name();
        const word = if (on) name else switch (self.form) {
            .whole, .bare => name,
            .short => name[0..@min(4, name.len)],
            .keys => "",
        };
        // The marked one stands in a block.
        const key: u16 = if (self.form == .bare) 0 else if (word.len == 0) key_cols - 1 else key_cols;
        const at = self.x + @intFromBool(on) + key;
        const end = at + @as(u16, @intCast(word.len)) + @intFromBool(on);
        if (!on and end > self.end) return null;
        self.i += 1;
        defer self.x = end + 2;
        return .{ .space = space, .word = word, .key_x = self.x, .x = at, .on = on };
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
    try mock.expectOnPage(gpa, &harness, &.{ "F1 ", "F2 IMAGINE  F3 SESSIONS  F4 MODELS  F5 USAGE  F6 KNOWLEDGE", "F7 + NEW" });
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

test "the marked name and the key of a new thread are there at every width, and nothing touches" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-widths");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var screen: tui.buffer.Screen = .init(gpa);
    defer screen.deinit();
    try screen.resize(200, 3);
    screen.beginFrame();
    for (std.enums.values(Space)) |here| for ([_]u16{ 26, 40, 58, 78, 98, 198 }) |edge| for ([_]u16{ 0, 9 }) |keep| {
        close(&model);
        model.imagine.on = here == .imagine;
        switch (here) {
            .chat, .imagine => {},
            .sessions => model.sessions.open = true,
            .models => model.models.open = true,
            .usage => model.usage_modal_open = true,
            .knowledge => model.know.open = true,
        }
        const from, const to = render(&model, screen.surface(), tui.style.Theme.dark, edge, keep);
        var it: Names = .init(model.names_end, here);
        var marked = false;
        var keys: usize = 0;
        var end: u16 = 0;
        while (it.next()) |n| {
            try std.testing.expect(n.key_x >= end and n.x >= n.key_x);
            marked = marked or n.on;
            keys += 1;
            end = n.x + @as(u16, @intCast(n.word.len));
        }
        try std.testing.expect(marked and end + 2 <= model.new_from);
        if (edge >= 58) try std.testing.expectEqual(6, keys);
        if (edge >= 58) try std.testing.expect(to + 2 - from >= keep);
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
    // Over a thread they stay where they are, and so does its title.
    try model.pushSystem("said");
    model.setTitle("Notes on tides");
    try marked.is(&harness, "CHAT");
    try mock.expectOnPage(gpa, &harness, &.{ "Notes on tides", "F7 + NEW" });
    _ = try harness.feedBytes("\x18o");
    try marked.is(&harness, "SESSIONS");
    try mock.expectOnPage(gpa, &harness, &.{"Notes on tides"});
    _ = try harness.feedBytes("\x1b");
    try marked.is(&harness, "CHAT");
    // A picture that is drawn has the same bar, and a name of the bar can be pressed there.
    state.draws = true;
    try marked.is(&harness, "IMAGINE");
    _ = try harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = 30, .row = 0 } });
    try marked.is(&harness, "SESSIONS");
}

test "F7 starts another thread, and nothing that was written or runs is lost without a word" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-new");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const forms = [_][]const u8{ "\x1b[18~", "\x1b[18;1~", "\x1b[57370u", "\x18n" };
    for (forms) |bytes| {
        try model.pushSystem("said");
        _ = try harness.feedBytes("a line");
        _ = try harness.feedBytes(bytes);
        try mock.expectOnPage(gpa, &harness, &.{ "Start a thread", "a line" });
        model.editor.clear(gpa);
    }
    _ = try harness.feedBytes(forms[0]);
    try mock.expectOnPage(gpa, &harness, &.{"This thread is new"});

    // The turn goes on in tau: that is said. In Imagine it is another picture.
    try model.pushSystem("said");
    model.streaming = true;
    _ = try harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = 97, .row = 0 } });
    try mock.expectOnPage(gpa, &harness, &.{ "Start a thread", "The other one goes on, F3 finds it" });
    try model.pushSystem("said");
    state.draws = true;
    _ = try harness.feedBytes(forms[0]);
    try mock.expectOnPage(gpa, &harness, &.{"Start a picture"});
    // From another view it is a thread.
    _ = try harness.feedBytes("\x1bOR");
    _ = try harness.feedBytes(forms[0]);
    try mock.expectOnPage(gpa, &harness, &.{"Start a thread"});

    // What waits for the end of the answer keeps the thread.
    try model.pushSystem("said");
    try model.queued_messages.append(gpa, .{ .text = try gpa.dupe(u8, "later") });
    _ = try harness.feedBytes(forms[0]);
    try mock.expectOnPage(gpa, &harness, &.{ "said", "later", "Words wait here" });
}

test "a name tau gives shows in the open thread and in the list, wherever it comes from" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-title");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    try model.pushSystem("said");
    _ = try harness.render();
    try mock.expectOnPage(gpa, &harness, &.{"New thread"});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const items = try arena.allocator().dupe(chat_sessions.Item, &.{ .{ .id = "s-mock-title", .name = "Without a name", .named = false }, .{ .id = "s-2", .name = "A slow build" } });
    _ = try harness.send(.{ .custom = .{ .sessions = .{ .arena = arena, .items = items } } });
    const named = struct {
        fn send(h: anytype, id: []const u8, title: []const u8) !void {
            const a = std.testing.allocator;
            const own = try a.dupe(u8, id);
            errdefer a.free(own);
            _ = try h.send(.{ .custom = .{ .renamed = .{ .id = own, .title = try a.dupe(u8, title) } } });
        }
    };
    try named.send(&harness, "s-mock-title", "Notes on tides\nand more");
    try mock.expectOnPage(gpa, &harness, &.{"Notes on tides"});
    try mock.expectNotOnPage(gpa, &harness, "and more");
    // The open list changes under the eyes.
    _ = try harness.feedBytes("\x1bOR");
    try named.send(&harness, "s-2", "A quick build");
    try mock.expectOnPage(gpa, &harness, &.{ "A quick build", "Notes on tides" });
    try mock.expectNotOnPage(gpa, &harness, "A slow build");
    // An empty name changes nothing.
    try named.send(&harness, "s-mock-title", " ");
    try std.testing.expectEqualStrings("Notes on tides", model.title());
}
