//! The other sessions of `tau chat`: the list one searches by a word, and going to one of them.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_away = @import("chat_away.zig");
const chat_history = @import("chat_history.zig");
const chat_perms = @import("chat_perms.zig");
const chat_steps = @import("chat_steps.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const Ribbon = tui.widgets.drawer.Ribbon;
const drawer = tui.widgets.drawer;

/// Sessions whose steps are asked for: more is more work for the daemon than for the eye.
const with_steps = 24;
const ribbon_cells = 20;
/// Letters from which the words of the sessions are searched too, not only their names.
const min_query = 3;
/// Quiet time after a letter before the daemon is asked.
const pause_ms = 250;
const fresh_ms = 20_000;

/// One session, ready to be drawn.
pub const Item = struct {
    id: []const u8,
    name: []const u8,
    /// Its project, or the words that were found.
    detail: []const u8 = "",
    ts: i64 = 0,
    ribbon: []const Ribbon = &.{},
};

/// What the daemon answered: all the sessions, or those that hold `query`.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    query: []const u8 = "",
    items: []const Item = &.{},

    /// Releases every text.
    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }
};

/// The list, open or not: the start screen shows its first rows.
pub const SessionsUi = struct {
    open: bool = false,
    query: drawer.Query = .{},
    selected: usize = 0,
    all: ?Snapshot = null,
    found: ?Snapshot = null,
    asked_ms: ?i64 = null,
    /// When the words to search last changed.
    typed_ms: ?i64 = null,
    /// Now, in seconds since 1970: set before drawing.
    now_s: i64 = 0,

    /// Releases both lists.
    pub fn deinit(self: *SessionsUi) void {
        if (self.all) |*s| s.deinit();
        if (self.found) |*s| s.deinit();
        self.* = .{};
    }

    /// Keeps a new answer.
    pub fn apply(self: *SessionsUi, snap: Snapshot) void {
        const place = if (snap.query.len == 0) &self.all else &self.found;
        if (place.*) |*old| old.deinit();
        place.* = snap;
        self.selected = @min(self.selected, self.count() -| 1);
    }

    /// Opens the list with nothing written.
    pub fn show(self: *SessionsUi) void {
        self.open = true;
        self.query = .{};
        self.selected = 0;
        self.asked_ms = null;
    }

    /// The `n`-th last session, whatever is written in the search.
    pub fn recent(self: *const SessionsUi, n: usize) ?Item {
        const all = self.all orelse return null;
        return if (n < all.items.len) all.items[n] else null;
    }

    /// How many sessions there are.
    pub fn total(self: *const SessionsUi) usize {
        return if (self.all) |a| a.items.len else 0;
    }

    /// Rows that match what is written.
    pub fn count(self: *const SessionsUi) usize {
        var n: usize = 0;
        while (self.at(n) != null) n += 1;
        return n;
    }

    /// The `n`-th row: names first, then what was found in the words of the others.
    pub fn at(self: *const SessionsUi, n: usize) ?Item {
        const q = self.query.text();
        const all: []const Item = if (self.all) |s| s.items else &.{};
        var left = n;
        for (all) |it| {
            if (!matches(it, q)) continue;
            if (left == 0) return it;
            left -= 1;
        }
        const found = self.found orelse return null;
        if (q.len < min_query or !std.mem.eql(u8, found.query, q)) return null;
        for (found.items) |it| {
            const known = for (all) |a| {
                if (std.mem.eql(u8, a.id, it.id)) break matches(a, q);
            } else false;
            if (known) continue;
            if (left == 0) return it;
            left -= 1;
        }
        return null;
    }

    /// One row, for `Drawer`.
    pub fn row(self: *const SessionsUi, i: usize, buf: *drawer.RowBuf) drawer.Row {
        const it = self.at(i) orelse return .{ .name = "" };
        return .{ .name = it.name, .detail = it.detail, .right = ago(buf, it.ts, self.now_s), .ribbon = it.ribbon };
    }

    /// The list as it is drawn.
    pub fn list(self: *const SessionsUi) drawer.Drawer {
        const n = self.count();
        return .{ .title = "Sessions", .count = n, .selected = self.selected, .name_cols = 36, .empty = if (self.all == null) "Asking the daemon" else "Nothing with these words" };
    }
};

fn matches(it: Item, q: []const u8) bool {
    return q.len == 0 or std.ascii.findIgnoreCase(it.name, q) != null or std.ascii.findIgnoreCase(it.detail, q) != null;
}

/// Asks the daemon when the list is on the screen and old, or when the words changed.
pub fn refresh(m: *Model, ctx: *tui.app.Context(chat_stream.ChatAsyncEvent)) void {
    const ui = &m.sessions;
    if (!m.enable_network) return;
    if (ui.asked_ms == null or m.now_ms - ui.asked_ms.? > fresh_ms) {
        ui.asked_ms = m.now_ms;
        ask(m, "", ctx);
    }
    const typed = ui.typed_ms orelse return;
    if (!ui.open or m.now_ms - typed < pause_ms) return;
    ui.typed_ms = null;
    if (ui.query.text().len >= min_query) ask(m, ui.query.text(), ctx);
}

fn ask(m: *Model, query: []const u8, ctx: *tui.app.Context(chat_stream.ChatAsyncEvent)) void {
    const own = m.gpa.dupe(u8, query) catch return;
    ctx.spawn(fetchWorker, .{ m.gpa, ctx.io, m.state.endpoint, own, ctx.queue }) catch |err| {
        m.gpa.free(own);
        log.debug("sessions not asked for: {t}", .{err});
    };
}

/// Keys of the open list. Returns `false` when it is closed.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *tui.app.Context(chat_stream.ChatAsyncEvent)) Allocator.Error!bool {
    const ui = &m.sessions;
    if (!ui.open) return false;
    ctx.markDirty();
    if (k.isCtrlC() or k.code == .escape) {
        ui.open = false;
    } else if (k.code == .up) {
        ui.selected -|= 1;
    } else if (k.code == .down) {
        ui.selected = @min(ui.selected + 1, ui.count() -| 1);
    } else if (k.code == .enter) {
        const it = ui.at(ui.selected) orelse return true;
        ui.open = false;
        try openSession(m, it.id, ctx.io);
    } else if (ui.query.handleKey(k)) {
        ui.selected = 0;
        ui.typed_ms = m.now_ms;
    }
    return true;
}

/// Leaves this session for `id`. A turn under way goes on without being watched.
pub fn openSession(m: *Model, id: []const u8, io: std.Io) Allocator.Error!void {
    if (std.mem.eql(u8, id, m.state.session_id)) return;
    if (m.away) |a| if (std.mem.eql(u8, id, a.session_id)) return chat_away.turnTo(m, a.picture, io);
    var entries: std.ArrayList(chat_stream.ChatEntry) = .empty;
    errdefer {
        for (entries.items) |*e| e.deinit(m.gpa);
        entries.deinit(m.gpa);
    }
    var about: chat_history.About = .{};
    const there = try chat_history.loadSessionHistory(m.gpa, io, m.state.endpoint, id, "main", &entries, &about);
    if (!there) {
        for (entries.items) |*e| e.deinit(m.gpa);
        entries.deinit(m.gpa);
        m.setToast(.err, "This session cannot be read");
        return;
    }
    const own = try m.gpa.dupe(u8, id);
    defer m.gpa.free(own);
    m.leaveSession(io);
    try m.state.setSession(own, "main");
    m.state.private = protocol.isPrivateSessionId(own);
    m.entries.deinit(m.gpa);
    m.entries = entries;
    m.setTitle(about.title());
    m.state.draws = about.draws;
    m.pictures_wanted = true;
    m.join_wanted = true;
    m.scroll.scrollToBottom();
    chat_perms.refreshBadge(m.gpa, io, m.state, &m.sandbox_badge);
}

fn fetchWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, query: []u8, queue: *Queue) void {
    defer gpa.free(query);
    var snap: Snapshot = .{ .arena = .init(gpa) };
    fill(&snap, gpa, io, endpoint, query) catch |err| {
        log.debug("sessions not read: {t}", .{err});
        snap.deinit();
        return;
    };
    queue.putOneUncancelable(io, .{ .custom = .{ .sessions = snap } }) catch snap.deinit();
}

fn fill(snap: *Snapshot, gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, query: []const u8) !void {
    const a = snap.arena.allocator();
    snap.query = try a.dupe(u8, query);
    if (query.len > 0) {
        const enc = try protocol.urlEncode(a, query);
        const hits = try get(protocol.timeline.SearchResponse, a, gpa, io, endpoint, try a.print("/search?q={s}", .{enc}));
        snap.items = try fromHits(a, hits.hits);
        return;
    }
    const all = try get(protocol.SessionsListResponse, a, gpa, io, endpoint, "/sessions?archived=false");
    snap.items = try fromSummaries(a, all.sessions);
    const path = std.mem.print(try a.alloc(u8, 64), "/sessions?archived=false&timeline=1&limit={d}", .{with_steps}) catch return;
    // The names are worth showing without their ribbons.
    const steps = get(protocol.SessionsListResponse, a, gpa, io, endpoint, path) catch return;
    snap.items = try withRibbons(a, snap.items, steps.sessions);
}

fn get(T: type, a: Allocator, gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, path: []const u8) !T {
    var resp = try http.requestJson(gpa, io, endpoint, "GET", path, null);
    defer resp.deinit(gpa);
    if (resp.status != 200) return error.Refused;
    // Everything is copied: the answer leaves with this function.
    return std.json.parseFromSliceLeaky(T, a, resp.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

fn fromSummaries(a: Allocator, all: []const protocol.SessionSummary) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(a);
    for (all) |s| {
        // Opened, and never used: it holds its two first nodes only.
        if (s.node_count < 3) continue;
        try out.append(a, .{
            .id = s.id,
            .name = if (s.title) |t| firstLine(t) else "Without a name",
            .detail = s.project orelse std.Io.Dir.path.basename(s.cwd),
            .ts = if (s.updated_ts > 0) s.updated_ts else s.created_ts,
        });
    }
    return out.toOwnedSlice(a);
}

fn fromHits(a: Allocator, hits: []const protocol.timeline.SearchHit) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(a);
    next: for (hits) |h| {
        for (out.items) |o| if (std.mem.eql(u8, o.id, h.session_id)) continue :next;
        try out.append(a, .{ .id = h.session_id, .name = if (h.title) |t| firstLine(t) else "Without a name", .detail = firstLine(h.snippet), .ts = h.ts });
    }
    return out.toOwnedSlice(a);
}

fn withRibbons(a: Allocator, items: []const Item, steps: []const protocol.SessionSummary) Allocator.Error![]const Item {
    const out = try a.dupe(Item, items);
    for (out) |*it| for (steps) |s| {
        if (!std.mem.eql(u8, s.id, it.id)) continue;
        const points = s.timeline orelse break;
        const times = try a.alloc(u64, points.len);
        for (times, points) |*t, p| t.* = p.ms;
        const cells = try a.alloc(u16, points.len);
        const n = chat_steps.share(ribbon_cells, times, cells);
        const ribbon = try a.alloc(Ribbon, n);
        for (ribbon, points[points.len - n ..], cells[0..n]) |*r, p, c| r.* = .{ .hue = chat_steps.Kind.of(p.kind).hue() orelse .write, .cells = c };
        it.ribbon = ribbon;
        break;
    };
    return out;
}

fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return t[0 .. std.mem.findScalar(u8, t, '\n') orelse t.len];
}

/// `Now`, `12 min`, `4 h`, `3 d`, `5 w`, `2 y`.
pub fn ago(buf: []u8, ts: i64, now_s: i64) []const u8 {
    if (ts <= 0 or now_s <= 0) return "";
    const s: u64 = @intCast(@max(0, now_s - ts));
    const n, const unit = if (s < 90) return "Now" else if (s < 5400) .{ (s + 30) / 60, "min" } else if (s < 36 * 3600) .{ (s + 1800) / 3600, "h" } else if (s < 14 * 86400) .{ s / 86400, "d" } else if (s < 730 * 86400) .{ s / (7 * 86400), "w" } else .{ s / (365 * 86400), "y" };
    return std.mem.print(buf, "{d} {s}", .{ n, unit }) catch "";
}

test "sessions are found by their name first, then by their words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const a = arena.allocator();
    const items = try fromSummaries(a, &.{
        .{ .id = "s-1", .cwd = "/x/house", .model = "", .head = "", .node_count = 9, .created_ts = 5, .title = "Fans that hunt" },
        .{ .id = "s-2", .cwd = "/x/builder", .model = "", .head = "", .node_count = 9, .created_ts = 4, .title = "A slow build" },
        .{ .id = "s-3", .cwd = "/x", .model = "", .head = "", .node_count = 1, .created_ts = 3 },
    });
    const ribbons = try withRibbons(a, items, &.{.{ .id = "s-1", .cwd = "", .model = "", .head = "", .node_count = 9, .created_ts = 5, .timeline = &.{ .{ .kind = .read, .ms = 9 }, .{ .kind = .run, .ms = 9 } } }});
    var ui: SessionsUi = .{ .all = .{ .arena = arena, .items = ribbons }, .now_s = 7300 };
    defer ui.deinit();
    try std.testing.expectEqual(2, ui.count());
    try std.testing.expectEqual(2, ui.at(0).?.ribbon.len);
    for ("hunt") |c| _ = ui.query.handleKey(.{ .code = .{ .char = c } });
    try std.testing.expectEqual(1, ui.count());
    var other = std.heap.ArenaAllocator.init(std.testing.allocator);
    const hits = try fromHits(other.allocator(), &.{
        .{ .session_id = "s-2", .title = "A slow build", .kind = "assistant", .snippet = "a hunt for time" },
        .{ .session_id = "s-1", .title = "Fans that hunt", .kind = "user", .snippet = "they hunt" },
        .{ .session_id = "s-2", .kind = "user", .snippet = "hunt" },
    });
    ui.apply(.{ .arena = other, .query = "hunt", .items = hits });
    try std.testing.expectEqual(2, ui.count());
    try std.testing.expectEqualStrings("s-2", ui.at(1).?.id);
    var buf: drawer.RowBuf = undefined;
    try std.testing.expectEqualStrings("2 h", ui.row(0, &buf).right);
}
