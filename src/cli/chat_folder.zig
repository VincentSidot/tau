//! The folder tau works in, in `tau chat`: the list under its word, found by a name or by a path,
//! and moving the thread there. The daemon knows the folders, and refuses those it cannot read.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_perms = @import("chat_perms.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const Query = tui.widgets.drawer.Query;
const dropdown = tui.widgets.dropdown;
const width = tui.unicode.displayWidth;

/// Columns of a folder in the sentence and in the list.
const short_cols = 36;
/// Rows of the list, at most: the others are found by typing.
pub const max_rows = 40;
/// Quiet time after a letter before the daemon is asked.
const pause_ms = 150;

const Row = struct { path: []const u8, name: []const u8, hint: []const u8 };
const Place = struct { path: []const u8, name: []const u8 = "", git: bool = false, last_used: i64 = 0 };

/// What the daemon answered: the folders used before, or those it found.
pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    /// What it was asked, see `question`; nothing for the folders used before.
    asked: []const u8 = "",
    home: []const u8 = "",
    by_default: []const u8 = "",
    /// The folder of a path.
    here: []const u8 = "",
    found: []const Place = &.{},
    /// Why there is nothing.
    trouble: []const u8 = "",

    /// Releases every text.
    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
    }
};

/// The list of the folders.
pub const Ui = struct {
    known: ?Listing = null,
    found: ?Listing = null,
    asked_known: bool = false,
    asked: Query = .{},
    typed_ms: i64 = 0,
    /// The rows, and the texts they are made of.
    arena: ?std.heap.ArenaAllocator = null,
    rows: []const Row = &.{},

    /// Releases the lists.
    pub fn deinit(self: *Ui) void {
        if (self.known) |*l| l.deinit();
        if (self.found) |*l| l.deinit();
        if (self.arena) |*a| a.deinit();
    }

    fn home(self: *const Ui) []const u8 {
        return if (self.known) |k| k.home else "";
    }

    fn answerTo(self: *const Ui, typed: []const u8) ?*const Listing {
        const f = if (self.found) |*f| f else return null;
        return if (std.mem.eql(u8, f.asked, question(typed).text())) f else null;
    }
};

/// The folder of the thread as the sentence says it, written in `buf`.
pub fn word(m: *const Model, buf: []u8) []const u8 {
    return short(buf, m.state.folder(), m.folders.home());
}

/// `~/dev/x`, or its end when it is long.
fn short(buf: []u8, path: []const u8, home: []const u8) []const u8 {
    const under = inHome(path, home);
    const rest = under orelse path;
    if (width(rest) < short_cols) return std.mem.print(buf, "{s}{s}", .{ if (under == null) "" else "~", rest }) catch rest;
    var from = rest.len;
    while (std.mem.findScalarLast(u8, rest[0..from], '/')) |i| {
        if (width(rest[i..]) >= short_cols) break;
        from = i;
    }
    if (from == rest.len) from = if (std.mem.findScalarLast(u8, rest, '/')) |i| i + 1 else 0;
    return std.mem.print(buf, "…{s}", .{tui.unicode.truncateToWidth(rest[from..], short_cols - 1).slice}) catch rest;
}

/// What follows the home folder in `path`, when it is in it.
fn inHome(path: []const u8, home: []const u8) ?[]const u8 {
    if (home.len < 2 or !std.mem.startsWith(u8, path, home)) return null;
    const rest = path[home.len..];
    return if (rest.len == 0 or rest[0] == '/') rest else null;
}

fn isPath(typed: []const u8) bool {
    return typed.len > 0 and (typed[0] == '/' or typed[0] == '~');
}

/// Where the last name of a path begins.
fn leafAt(typed: []const u8) usize {
    return if (std.mem.findScalarLast(u8, typed, '/')) |i| i + 1 else typed.len;
}

/// What the daemon is asked for `typed`: the folder of a path, with a dot when the hidden ones are
/// wanted, or a name to look for.
fn question(typed: []const u8) Query {
    var q: Query = .{};
    const leaf = if (isPath(typed)) leafAt(typed) else typed.len;
    const n = leaf + @intFromBool(leaf < typed.len and typed[leaf] == '.');
    @memcpy(q.buf[0..n], typed[0..n]);
    q.len = n;
    return q;
}

/// All it can be, for what is typed.
pub fn choices(m: *const Model, out: []dropdown.Option) dropdown.Choices {
    const ui = &m.folders;
    const rows = ui.rows[0..@min(ui.rows.len, out.len)];
    for (rows, out[0..rows.len]) |r, *o| o.* = .{ .name = r.name, .hint = r.hint, .on = std.mem.eql(u8, r.path, m.state.folder()) };
    const none: []const u8 = "No folder by that name";
    return .{
        .options = out[0..rows.len],
        .free = "a name, or a path like ~/",
        .empty = if (ui.answerTo(m.menu.typed.text())) |f| (if (f.trouble.len > 0) f.trouble else none) else "Looking",
    };
}

/// Makes the rows for what is typed now.
pub fn rebuild(m: *Model) Allocator.Error!void {
    const ui = &m.folders;
    if (ui.arena) |*a| a.deinit();
    ui.rows = &.{};
    ui.arena = .init(m.gpa);
    const a = ui.arena.?.allocator();
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(a);
    const typed = m.menu.typed.text();
    const st = m.state;
    if (!isPath(typed)) {
        try known(m, a, &rows, st.folder(), "the one in use");
        try known(m, a, &rows, st.cwd, "where tau chat started");
        if (ui.known) |k| {
            for (k.found) |p| {
                var buf: [32]u8 = undefined;
                try known(m, a, &rows, p.path, try a.dupe(u8, chat_sessions.ago(&buf, p.last_used, m.sessions.now_s)));
            }
            try known(m, a, &rows, k.by_default, "the usual one");
            try known(m, a, &rows, k.home, "your home");
        }
    }
    if (typed.len > 0) if (ui.answerTo(typed)) |f| {
        const leaf = if (isPath(typed)) typed[leafAt(typed)..] else "";
        if (leaf.len == 0) try add(m, a, &rows, f.here, "this one");
        for (f.found) |p| if (std.ascii.startsWithIgnoreCase(p.name, leaf)) try add(m, a, &rows, p.path, if (p.git) "git" else "");
    };
    ui.rows = rows.items;
}

/// One that is there without asking, when it has the name that is typed.
fn known(m: *const Model, a: Allocator, rows: *std.ArrayList(Row), path: []const u8, hint: []const u8) Allocator.Error!void {
    if (std.ascii.findIgnoreCase(path, m.menu.typed.text()) != null) try add(m, a, rows, path, hint);
}

fn add(m: *const Model, a: Allocator, rows: *std.ArrayList(Row), path: []const u8, hint: []const u8) Allocator.Error!void {
    if (path.len == 0 or rows.items.len >= max_rows) return;
    for (rows.items) |r| if (std.mem.eql(u8, r.path, path)) return;
    const own = try a.dupe(u8, path);
    try rows.append(a, .{ .path = own, .name = short(try a.alloc(u8, own.len + 8), own, m.folders.home()), .hint = hint });
}

/// The list opens, or something was typed in it.
pub fn typedIn(m: *Model) Allocator.Error!void {
    m.folders.typed_ms = m.now_ms;
    try rebuild(m);
}

/// Goes into the folder of the row `i`: what it holds is shown.
pub fn into(m: *Model, i: usize) Allocator.Error!void {
    const path = m.folders.rows[i].path;
    const q = &m.menu.typed;
    const rest = inHome(path, m.folders.home());
    const end: []const u8 = if (std.mem.endsWith(u8, path, "/")) "" else "/";
    q.len = (std.mem.print(&q.buf, "{s}{s}{s}", .{ if (rest == null) "" else "~", rest orelse path, end }) catch return).len;
    m.menu.selected = 0;
    m.folders.typed_ms = 0;
    try rebuild(m);
}

/// Asks the daemon for what is wanted, at each tick while the sentence is in sight.
pub fn refresh(m: *Model, ctx: *Ctx, open: bool) void {
    const ui = &m.folders;
    if (!m.enable_network) return;
    if (!ui.asked_known) {
        ui.asked_known = true;
        ask(m, "", ctx);
    }
    const typed = m.menu.typed.text();
    if (!open or typed.len == 0 or m.now_ms - ui.typed_ms < pause_ms) return;
    const q = question(typed);
    if (std.mem.eql(u8, ui.asked.text(), q.text())) return;
    ui.asked = q;
    ask(m, q.text(), ctx);
}

fn ask(m: *Model, q: []const u8, ctx: *Ctx) void {
    const own = m.gpa.dupe(u8, q) catch return;
    ctx.spawn(fetchWorker, .{ m.gpa, ctx.io, m.state.endpoint, own, ctx.queue }) catch |err| {
        m.gpa.free(own);
        log.debug("folders not asked for: {t}", .{err});
    };
}

/// Keeps an answer.
pub fn take(m: *Model, got: Listing, open: bool) Allocator.Error!void {
    const place = if (got.asked.len == 0) &m.folders.known else &m.folders.found;
    if (place.*) |*old| old.deinit();
    place.* = got;
    if (open) try rebuild(m);
}

fn fetchWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, q: []u8, queue: *Queue) void {
    defer gpa.free(q);
    var out: Listing = .{ .arena = .init(gpa) };
    fill(&out, io, endpoint, q) catch |err| {
        out.trouble = if (err == error.Refused) "Not there, or tau cannot read it" else "The daemon does not answer";
    };
    queue.putOneUncancelable(io, .{ .custom = .{ .folders = out } }) catch out.deinit();
}

fn fill(out: *Listing, io: std.Io, endpoint: protocol.Endpoint, q: []const u8) !void {
    const a = out.arena.allocator();
    if (q.len == 0) {
        const got = try http.getLeaky(struct { home: ?[]const u8 = null, default: ?[]const u8 = null, recent: []const Place = &.{} }, a, io, endpoint, "/folders");
        out.home = got.home orelse "";
        out.by_default = got.default orelse "";
        out.found = got.recent;
        return;
    }
    out.asked = try a.dupe(u8, q);
    const Found = struct { path: []const u8, folders: []const Place = &.{} };
    if (isPath(q)) {
        const hidden = std.mem.endsWith(u8, q, "/.");
        const path = try protocol.urlEncode(a, if (hidden) q[0 .. q.len - 1] else q);
        const got = try http.getLeaky(Found, a, io, endpoint, try a.print("/folders?path={s}{s}", .{ path, if (hidden) "&hidden=1" else "" }));
        out.here = got.path;
        out.found = got.folders;
    } else out.found = (try http.getLeaky(Found, a, io, endpoint, try a.print("/folders?path=~&q={s}", .{try protocol.urlEncode(a, q)}))).folders;
}

/// The thread works in the folder of the row `i` from now on.
pub fn choose(m: *Model, i: usize, io: std.Io) Allocator.Error!void {
    const st = m.state;
    const path = m.folders.rows[i].path;
    if (std.mem.eql(u8, path, st.folder())) return;
    if (m.enable_network) if (try move(m, path, io)) |why| return m.setToast(.err, why);
    try st.setOwnedOpt(&st.session_cwd, path);
    // Chosen before the first word, it is also the one of the next threads.
    if (m.entries.items.len == 0) try st.setOwnedOpt(&st.chosen_cwd, path);
    m.toolbox.moved();
    // What was allowed stays with the former folder.
    if (m.enable_network) chat_perms.refreshBadge(m.gpa, io, st, &m.sandbox_badge);
}

/// Says why, when the daemon does not want to.
fn move(m: *Model, folder: []const u8, io: std.Io) Allocator.Error!?[]const u8 {
    const path = try m.gpa.print("/sessions/{s}", .{m.state.session_id});
    defer m.gpa.free(path);
    const body = try std.json.Stringify.valueAlloc(m.gpa, .{ .cwd = folder }, .{});
    defer m.gpa.free(body);
    var resp = http.requestJson(m.gpa, io, m.state.endpoint, "PATCH", path, body) catch return "The daemon does not answer";
    defer resp.deinit(m.gpa);
    return switch (resp.status) {
        200 => null,
        400 => "tau cannot work in this folder",
        409 => "tau is at work, it can move once it is done",
        else => "The daemon refused it",
    };
}

test "a long folder is told by its end" {
    var buf: [200]u8 = undefined;
    const home = "/home/someone";
    try std.testing.expectEqualStrings("~", short(&buf, home, home));
    try std.testing.expectEqualStrings("~/dev/x", short(&buf, "/home/someone/dev/x", home));
    try std.testing.expectEqualStrings("/home/someone-else/x", short(&buf, "/home/someone-else/x", home));
    try std.testing.expectEqualStrings("…/to/tools/of/every/kind/the-last", short(&buf, "/home/someone/a/long/way/to/tools/of/every/kind/the-last", home));
}

test "a folder is chosen among those of before, by a name, or by its path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-folder");
    state.cwd = "/h/dev/x";
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const recent = [_]Place{ .{ .path = "/h/dev/x" }, .{ .path = "/h/dev/other" } };
    _ = try harness.send(.{ .custom = .{ .folders = .{ .arena = .init(gpa), .home = "/h", .by_default = "/h", .found = &recent } } });
    try mock.expectOnPage(gpa, &harness, &.{ "works in", "~/dev/x" });
    _ = try harness.feedBytes("\t\t\t\t\r");
    try mock.expectOnPage(gpa, &harness, &.{ "■ ~/dev/x", "the one in use", "~/dev/other", "the usual one", "a name, or a path" });
    _ = try harness.feedBytes("\x1b[B\r");
    try std.testing.expectEqualStrings("/h/dev/other", state.folder());
    try mock.expectOnPage(gpa, &harness, &.{"[~/dev/other]and keeps"});

    // A path shows what it holds, and tab goes into a folder of it.
    _ = try harness.feedBytes("\r~/d");
    try mock.expectOnPage(gpa, &harness, &.{"Looking"});
    const in_home = [_]Place{ .{ .path = "/h/dev", .name = "dev", .git = true }, .{ .path = "/h/music", .name = "music" } };
    _ = try harness.send(.{ .custom = .{ .folders = .{ .arena = .init(gpa), .asked = "~/", .here = "/h", .found = &in_home } } });
    try mock.expectOnPage(gpa, &harness, &.{ "~/dev  ", "git" });
    try mock.expectNotOnPage(gpa, &harness, "music");
    _ = try harness.feedBytes("\t");
    try std.testing.expectEqualStrings("~/dev/", model.menu.typed.text());
    _ = try harness.send(.{ .custom = .{ .folders = .{ .arena = .init(gpa), .asked = "~/dev/", .here = "/h/dev" } } });
    try mock.expectOnPage(gpa, &harness, &.{"this one"});
    _ = try harness.feedBytes("\r");
    try std.testing.expectEqualStrings("/h/dev", state.newFolder());
    _ = try harness.feedBytes("\rnowhere");
    _ = try harness.send(.{ .custom = .{ .folders = .{ .arena = .init(gpa), .asked = "nowhere" } } });
    try mock.expectOnPage(gpa, &harness, &.{"No folder by that name"});
}
