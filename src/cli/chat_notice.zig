//! What tau announces to all its windows (an answer is ready, a permission is asked), when the
//! person is in front of this one: it is told here, and marked as seen, so that no other device
//! rings. When nobody is here nothing is marked, and the others ring.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_sessions = @import("chat_sessions.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const Payload = protocol.notify.NotifyPayload;
const log = std.log.scoped(.chat);

/// How long one is taken to be here after a key, in a terminal that does not tell its focus.
const here_ms = 60_000;

/// What was announced and that nobody saw.
pub const Told = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Payload = &.{},

    /// Keeps a copy of one of them.
    pub fn one(gpa: Allocator, n: Payload) Allocator.Error!Told {
        var out: Told = .{ .arena = .init(gpa) };
        errdefer out.deinit();
        const a = out.arena.allocator();
        const copy = try a.dupe(Payload, &.{n});
        copy[0].id = try a.dupe(u8, n.id);
        copy[0].title = try a.dupe(u8, n.title);
        copy[0].session_id = if (n.session_id) |s| try a.dupe(u8, s) else null;
        copy[0].run_id = null;
        copy[0].private_title = if (n.private_title) |t| try a.dupe(u8, chat_sessions.firstLine(t)) else null;
        out.items = copy;
        return out;
    }

    /// Releases every text.
    pub fn deinit(self: *Told) void {
        self.arena.deinit();
    }
};

/// Someone is in front of this window.
fn isHere(m: *const Model) bool {
    return if (m.focus_told) m.focus else m.last_key_ms > 0 and m.now_ms - m.last_key_ms < here_ms;
}

/// Tells what was announced, but what is on the screen already, and marks it as seen. Takes `told`.
pub fn take(m: *Model, told: Told, ctx: *Ctx) void {
    var own = told;
    if (!isHere(m)) return own.deinit();
    var n: usize = 0;
    var last: Payload = undefined;
    for (own.items) |it| {
        if (it.seen) continue;
        if (it.session_id) |s| if (std.mem.eql(u8, s, m.state.session_id)) continue;
        n += 1;
        last = it;
    }
    var buf: [160]u8 = undefined;
    if (n == 1) {
        const known = nameOf(m, last.session_id orelse "");
        // Without a name, what was asked; tau leaves it out while the vault is locked.
        const name = if (known.len > 0) known else chat_sessions.firstLine(last.private_title orelse "");
        const line = if (name.len > 0) std.mem.print(&buf, "{s}: {s}", .{ last.title, tui.unicode.truncateToWidth(name, 60).slice }) else std.mem.print(&buf, "{s}", .{last.title});
        m.setToast(if (last.severity == .@"error") .err else .info, line catch last.title);
    } else if (n > 1) m.setToast(.info, std.mem.print(&buf, "tau has {d} things to tell, in other threads: F3", .{n}) catch return own.deinit());
    ctx.markDirty();
    if (!m.enable_network) return own.deinit();
    ctx.spawn(seenWorker, .{ m.gpa, ctx.io, m.state.endpoint, own }) catch |err| {
        own.deinit();
        log.debug("not marked as seen: {t}", .{err});
    };
}

/// Asks what was announced while nobody was here.
pub fn catchUp(m: *Model, ctx: *Ctx) void {
    if (!m.enable_network) return;
    ctx.spawn(listWorker, .{ m.gpa, ctx.io, m.state.endpoint, ctx.queue }) catch |err| log.debug("notifications not asked for: {t}", .{err});
}

fn nameOf(m: *const Model, id: []const u8) []const u8 {
    if (m.away) |*a| if (std.mem.eql(u8, id, a.session_id) and a.title_len > 0) return a.title_buf[0..a.title_len];
    return m.sessions.nameOf(id);
}

fn seenWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, told: Told) void {
    var own = told;
    defer own.deinit();
    for (own.items) |it| {
        if (it.seen) continue;
        const path = gpa.print("/notifications/{s}/seen", .{it.id}) catch return;
        defer gpa.free(path);
        var resp = http.requestJson(gpa, io, endpoint, "POST", path, "{}") catch |err| return log.debug("not marked as seen: {t}", .{err});
        resp.deinit(gpa);
    }
}

fn listWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, queue: *Queue) void {
    var out: Told = .{ .arena = .init(gpa) };
    const got = http.getLeaky(protocol.notify.NotificationsListResponse, out.arena.allocator(), io, endpoint, "/notifications") catch |err| {
        log.debug("notifications not read: {t}", .{err});
        return out.deinit();
    };
    out.items = got.notifications;
    queue.putOneUncancelable(io, .{ .custom = .{ .notices = out } }) catch out.deinit();
}

test "what tau announces is told here only when someone is here" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-notice");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    var arena = std.heap.ArenaAllocator.init(gpa);
    const items = try arena.allocator().dupe(chat_sessions.Item, &.{.{ .id = "s-2", .name = "A slow build" }});
    _ = try harness.send(.{ .custom = .{ .sessions = .{ .arena = arena, .items = items } } });

    const other: Payload = .{ .id = "n-1", .kind = .answer_ready, .session_id = "s-2", .title = "tau has finished" };
    const here: Payload = .{ .id = "n-2", .kind = .answer_ready, .session_id = "s-mock-notice", .title = "tau has finished" };
    // Neither a focus nor a key yet: nobody is known to be here.
    _ = try harness.send(.{ .custom = .{ .notices = try .one(gpa, other) } });
    try std.testing.expectEqual(0, model.toast_len);
    _ = try harness.feedBytes("\x1b[O");
    _ = try harness.send(.{ .custom = .{ .notices = try .one(gpa, other) } });
    try std.testing.expectEqual(0, model.toast_len);

    _ = try harness.feedBytes("\x1b[I");
    _ = try harness.send(.{ .custom = .{ .notices = try .one(gpa, here) } });
    try std.testing.expectEqual(0, model.toast_len);
    _ = try harness.send(.{ .custom = .{ .notices = try .one(gpa, other) } });
    try mock.expectOnPage(gpa, &harness, &.{"tau has finished: A slow build"});

    var many: Told = .{ .arena = .init(gpa) };
    many.items = try many.arena.allocator().dupe(Payload, &.{ other, here, .{ .id = "n-3", .kind = .run_failed, .title = "tau run failed" }, .{ .id = "n-4", .kind = .cron_done, .title = "x", .seen = true } });
    _ = try harness.send(.{ .custom = .{ .notices = many } });
    try mock.expectOnPage(gpa, &harness, &.{"tau has 2 things to tell, in other threads: F3"});
}
