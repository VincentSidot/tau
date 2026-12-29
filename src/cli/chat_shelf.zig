//! What one does to a session from the list: rename it, pin it, put it away, delete it for good.
//! tau does it, so that every other window of it sees the same.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_kit = @import("chat_kit.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_start = @import("chat_start.zig");
const chat_stream = @import("chat_stream.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));

/// The keys, on a wide window and on a narrow one, for a session that is pinned or not.
const keys = [2][2][]const u8{
    .{ "enter opens it   ctrl+f pins   ctrl+r renames   ctrl+a archives   ctrl+d deletes   esc", "enter opens it   ctrl+f unpins   ctrl+r renames   ctrl+a archives   ctrl+d deletes   esc" },
    .{ "enter opens  ctrl+f pins  +r renames  +a archives  +d deletes", "enter opens  ctrl+f unpins  +r renames  +a archives  +d deletes" },
};

const keys_archived = [2][]const u8{
    "enter opens it   ctrl+a takes it out of the archive   ctrl+r renames   ctrl+d deletes   esc",
    "enter opens  ctrl+a takes it out  +r renames  +d deletes",
};

/// The keys for the chosen session.
pub fn keysFor(archived: bool, pinned: bool, wide: bool) []const u8 {
    return if (archived) keys_archived[@intFromBool(!wide)] else keys[@intFromBool(!wide)][@intFromBool(pinned)];
}

/// What can be done.
pub const Act = enum { rename, pin, unpin, archive, restore, look, delete };

/// Something tau did, or refused.
pub const Done = struct {
    act: Act,
    id: []u8,
    /// The new name, or the reason of a refusal.
    text: []u8 = &.{},
    ok: bool = true,
    /// The session is at work.
    works: bool = false,

    /// Keeps copies of the texts.
    pub fn init(gpa: Allocator, act: Act, id: []const u8, text: []const u8) Allocator.Error!Done {
        const own = try gpa.dupe(u8, id);
        errdefer gpa.free(own);
        return .{ .act = act, .id = own, .text = try gpa.dupe(u8, text) };
    }

    /// Releases both texts.
    pub fn deinit(self: *Done, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.text);
    }
};

/// What is being done to one row.
pub const Hand = struct {
    on: enum { nothing, asked, sure, naming } = .nothing,
    id: Id = .{},
    /// It has to be stopped first.
    works: bool = false,
    name: tui.widgets.drawer.Query = .{},
    /// The last one put away, for ctrl+z.
    away: Id = .{},

    /// Lets the row go, and keeps what can be undone.
    pub fn drop(self: *Hand) void {
        const away = self.away;
        self.* = .{ .away = away };
    }
};

/// A copy of the id of a session.
pub const Id = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    /// Keeps `id`; one that is too long is no id.
    pub fn of(id: []const u8) Id {
        var out: Id = .{};
        if (id.len > out.buf.len) return out;
        @memcpy(out.buf[0..id.len], id);
        out.len = id.len;
        return out;
    }

    /// The id, empty when there is none.
    pub fn slice(self: *const Id) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Keys of the list that are not for its search. Returns whether `k` was one.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    const ui = &m.sessions;
    const hand = &ui.hand;
    const back = k.isCtrlC() or k.code == .escape;
    switch (hand.on) {
        .nothing => {},
        .asked => {
            if (back) hand.drop();
            return true;
        },
        .sure => {
            if (back) hand.drop();
            if (k.code == .enter) {
                const id = hand.id;
                hand.drop();
                try send(m, .delete, id.slice(), "", ctx);
            }
            return true;
        },
        .naming => {
            if (back) hand.drop() else if (k.code == .enter) {
                const name = std.mem.trim(u8, hand.name.text(), " \t");
                if (name.len > 0) try send(m, .rename, hand.id.slice(), name, ctx);
                hand.drop();
            } else _ = hand.name.handleKey(k);
            return true;
        },
    }
    if (k.code != .char or !k.mods.ctrl or k.mods.alt) return false;
    const act: enum { delete, name, pin, away, undo } = switch (k.code.char) {
        'd', 'D' => .delete,
        'r', 'R' => .name,
        'f', 'F' => .pin,
        'a', 'A' => .away,
        'z', 'Z' => .undo,
        else => return false,
    };
    if (act == .undo) {
        const id = hand.away;
        hand.away = .{};
        if (id.len > 0) try send(m, .restore, id.slice(), "", ctx);
        return true;
    }
    const it = ui.at(ui.selected) orelse return true;
    hand.id = .of(it.id);
    if (hand.id.len == 0) return true;
    switch (act) {
        .delete => {
            const here = std.mem.eql(u8, it.id, m.state.session_id);
            if (here and m.shell_running) {
                m.setToast(.info, "A command runs here, esc stops it");
                return true;
            }
            hand.on = .asked;
            try send(m, .look, it.id, "", ctx);
        },
        .name => {
            hand.on = .naming;
            hand.name = .{};
            const was = if (it.named) protocol.truncateUtf8(it.name, hand.name.buf.len) else "";
            @memcpy(hand.name.buf[0..was.len], was);
            hand.name.len = was.len;
        },
        .pin => try send(m, if (it.pinned) .unpin else .pin, it.id, "", ctx),
        .away => try send(m, if (it.archived) .restore else .archive, it.id, "", ctx),
        .undo => {},
    }
    return true;
}

/// Opens the list on the archived ones.
pub fn openArchive(m: *Model, ctx: *Ctx) Allocator.Error!void {
    if (!m.sessions.open) try @import("chat_spaces.zig").open(m, .sessions, ctx);
    m.sessions.turn(true);
    chat_sessions.refresh(m, ctx);
}

/// The key a command of ctrl+p stands for.
pub fn command(m: *Model, letter: u21, ctx: *Ctx) Allocator.Error!void {
    if (m.sessions.open) _ = try handleKey(m, .{ .code = .{ .char = letter }, .mods = .{ .ctrl = true } }, ctx) else {
        try @import("chat_spaces.zig").open(m, .sessions, ctx);
        m.setToast(.info, "Choose which one first");
    }
}

fn send(m: *Model, act: Act, id: []const u8, text: []const u8, ctx: *Ctx) Allocator.Error!void {
    if (!m.enable_network) return;
    var job = try Done.init(m.gpa, act, id, text);
    ctx.spawn(worker, .{ m.gpa, ctx.io, m.state.endpoint, job, ctx.queue }) catch {
        job.deinit(m.gpa);
        m.setToast(.err, "The daemon does not answer");
    };
}

fn worker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, job: Done, queue: *Queue) void {
    var out = job;
    ask(gpa, io, endpoint, &out) catch |err| {
        out.ok = false;
        gpa.free(out.text);
        out.text = gpa.dupe(u8, if (err == error.OutOfMemory) "No memory left" else "The daemon does not answer") catch &.{};
    };
    queue.putOneUncancelable(io, .{ .custom = .{ .session_done = out } }) catch out.deinit(gpa);
}

fn ask(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, job: *Done) !void {
    const path = try gpa.print("/sessions/{s}{s}", .{ job.id, if (job.act == .look) "/run" else "" });
    defer gpa.free(path);
    const body: ?[]u8 = switch (job.act) {
        .rename => try std.json.Stringify.valueAlloc(gpa, .{ .title = job.text }, .{}),
        .pin, .unpin => try std.json.Stringify.valueAlloc(gpa, .{ .pinned = job.act == .pin }, .{}),
        .archive, .restore => try std.json.Stringify.valueAlloc(gpa, .{ .archived = job.act == .archive }, .{}),
        .look, .delete => null,
    };
    defer if (body) |b| gpa.free(b);
    const method = switch (job.act) {
        .look => "GET",
        .delete => "DELETE",
        .rename, .pin, .unpin, .archive, .restore => "PATCH",
    };
    var resp = try http.requestJson(gpa, io, endpoint, method, path, body);
    defer resp.deinit(gpa);
    if (job.act == .look) {
        // One that never ran has no run to tell of.
        if (resp.status != 200) return;
        const p = std.json.parseFromSlice(protocol.RunInfo, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
        defer p.deinit();
        job.works = p.value.status == .running;
        return;
    }
    if (resp.status == 200) return;
    job.ok = false;
    const why = try gpa.dupe(u8, chat_kit.refusal(gpa, resp.body, "tau refused it"));
    gpa.free(job.text);
    job.text = why;
}

/// Shows what tau did.
pub fn take(m: *Model, told: Done, ctx: *Ctx) Allocator.Error!void {
    var done = told;
    defer done.deinit(m.gpa);
    const ui = &m.sessions;
    const hand = &ui.hand;
    if (!done.ok) {
        if (done.act == .look) hand.drop();
        return m.setToast(.err, done.text);
    }
    switch (done.act) {
        .look => if (hand.on == .asked and std.mem.eql(u8, hand.id.slice(), done.id)) {
            hand.on = .sure;
            hand.works = done.works;
        },
        .rename => try chat_sessions.renamed(m, done.id, done.text),
        .pin, .unpin => ui.pin(done.id, done.act == .pin),
        .archive => {
            hand.away = .of(done.id);
            ui.remove(done.id);
            m.setToast(.info, "Archived, ctrl+z brings it back");
        },
        .restore => {
            if (ui.archived) ui.remove(done.id);
            m.setToast(.info, "Back in the list");
        },
        .delete => {
            ui.remove(done.id);
            try gone(m, done.id, ctx.io);
        },
    }
    if (done.act != .look) ui.asked_ms = null;
}

/// A session is no more: the page that showed it starts another one.
pub fn gone(m: *Model, id: []const u8, io: std.Io) Allocator.Error!void {
    if (m.away) |*a| if (std.mem.eql(u8, id, a.session_id)) {
        a.deinit(m, io);
        m.away = null;
    };
    if (!std.mem.eql(u8, id, m.state.session_id)) return m.setToast(.info, "Deleted");
    if (m.talking.isOn()) chat_talk.end(m);
    const picture = m.imagine.on or m.state.draws;
    if (!try chat_start.renew(m, false, io)) return;
    m.imagine.on = picture;
    m.setToast(.info, "Deleted, this one is new");
}

test "a row is renamed in its place, and deleted only after a yes" {
    const chat_test = @import("chat_tui_test.zig");
    const gpa = std.testing.allocator;
    var state = try chat_test.makeMockState(gpa, std.testing.io, "s-9");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(std.testing.io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, std.testing.io, &model, 90, 30, false);
    defer harness.deinit();
    harness.start();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const items = try arena.allocator().dupe(chat_sessions.Item, &.{ .{ .id = "s-1", .name = "Tides" }, .{ .id = "s-2", .name = "Bread" }, .{ .id = "s-3", .name = "Fans" } });
    _ = try harness.send(.{ .custom = .{ .sessions = .{ .arena = arena, .items = items } } });
    _ = try harness.feedBytes("\x1bOR\x1b[B");
    try chat_test.expectOnPage(gpa, &harness, &.{ "Bread", "ctrl+f pins", "+d deletes" });

    // A pinned one goes first, and stays the chosen one.
    _ = try harness.send(.{ .custom = .{ .session_done = try .init(gpa, .pin, "s-2", "") } });
    try std.testing.expectEqual(0, model.sessions.selected);
    try std.testing.expectEqualStrings("s-2", model.sessions.at(0).?.id);
    try chat_test.expectOnPage(gpa, &harness, &.{ "Pinned", "◆", "The others", "ctrl+f unpins" });

    _ = try harness.feedBytes("\x12\x15Rye bread");
    try std.testing.expectEqualStrings("Rye bread", model.sessions.hand.name.text());
    try std.testing.expectEqualStrings("", model.sessions.query.text());
    try chat_test.expectOnPage(gpa, &harness, &.{ "Rye bread", "enter keeps it" });
    _ = try harness.feedBytes("\x1b[27u");
    _ = try harness.send(.{ .custom = .{ .session_done = try .init(gpa, .rename, "s-2", "Rye bread") } });
    try chat_test.expectOnPage(gpa, &harness, &.{"Rye bread"});

    // ctrl+d twice is not a yes.
    _ = try harness.feedBytes("\x04");
    var looked = try Done.init(gpa, .look, "s-2", "");
    looked.works = true;
    _ = try harness.send(.{ .custom = .{ .session_done = looked } });
    _ = try harness.feedBytes("\x04");
    try std.testing.expect(model.sessions.hand.on == .sure);
    try chat_test.expectOnPage(gpa, &harness, &.{ "At work: stop it and delete for good?", "enter yes" });
    _ = try harness.feedBytes("\x1b[27u");
    try std.testing.expect(model.sessions.open and model.sessions.hand.on == .nothing);
    _ = try harness.send(.{ .custom = .{ .session_done = try .init(gpa, .delete, "s-2", "") } });
    try chat_test.expectNotOnPage(gpa, &harness, "Rye bread");
    try std.testing.expectEqual(2, model.sessions.count());

    // Tab goes to the archived ones; one that is taken out leaves that list.
    _ = try harness.feedBytes("\t");
    try chat_test.expectOnPage(gpa, &harness, &.{ "Archived sessions", "Asking the daemon", "tab: back" });
    var old = std.heap.ArenaAllocator.init(gpa);
    const put_away = try old.allocator().dupe(chat_sessions.Item, &.{ .{ .id = "s-7", .name = "Old lamps", .archived = true, .ts = 5 }, .{ .id = "s-8", .name = "Moss", .archived = true, .ts = 4 } });
    _ = try harness.send(.{ .custom = .{ .sessions = .{ .arena = old, .archived = true, .items = put_away } } });
    try chat_test.expectOnPage(gpa, &harness, &.{ "Old lamps", "Moss", "2 of 2", "ctrl+a takes it out" });
    try chat_test.expectNotOnPage(gpa, &harness, "Tides");
    _ = try harness.send(.{ .custom = .{ .session_done = try .init(gpa, .restore, "s-7", "") } });
    try chat_test.expectNotOnPage(gpa, &harness, "Old lamps");
    _ = try harness.send(.{ .custom = .{ .session_done = try .init(gpa, .delete, "s-8", "") } });
    try chat_test.expectOnPage(gpa, &harness, &.{"Nothing is archived"});
    _ = try harness.feedBytes("\t");
    try chat_test.expectOnPage(gpa, &harness, &.{ "Tides", "tab: archived" });

    // What tau refuses is said, and changes nothing.
    var no = try Done.init(gpa, .archive, "s-1", "the vault is locked");
    no.ok = false;
    _ = try harness.send(.{ .custom = .{ .session_done = no } });
    try chat_test.expectOnPage(gpa, &harness, &.{ "the vault is locked", "Tides" });
}
