//! The page one left for the other one: the thread while one is in Imagine, or the picture while
//! one is in a thread. It waits as it was, with what was being written and the place in it.

const std = @import("std");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_agents = @import("chat_agents.zig");
const chat_perms = @import("chat_perms.zig");
const chat_start = @import("chat_start.zig");
const chat_stream = @import("chat_stream.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Queued = chat_tui.QueuedMessage;

/// How the last turn ended, and when.
pub const Ended = struct { at_ms: i64, well: bool };

/// A page that is not on the screen.
pub const Away = struct {
    /// It is one of Imagine.
    picture: bool,
    session_id: []u8,
    branch: []u8,
    cwd: ?[]u8,
    private: bool,
    fresh: bool,
    draws: bool,
    /// tau was at work in it: the daemon knows what happened since.
    working: bool,
    entries: std.ArrayList(chat_stream.ChatEntry),
    editor: tui.widgets.Editor,
    queued: std.ArrayList(Queued),
    steer: ?Queued,
    immediate: ?Queued,
    title_buf: [160]u8,
    title_len: usize,
    ended: ?Ended,
    ctx_used: u64,
    stats: tui.widgets.usage_modal.SessionStats,
    from_bottom: usize,
    lines: usize,

    /// Keeps the title of the session.
    pub fn setTitle(self: *Away, text: []const u8) void {
        const cut = protocol.truncateUtf8(text, self.title_buf.len);
        @memcpy(self.title_buf[0..cut.len], cut);
        self.title_len = cut.len;
    }

    /// Releases it. The session itself goes too when nothing was said in it, or when it is private.
    pub fn deinit(self: *Away, m: *Model, io: std.Io) void {
        const gpa = m.gpa;
        const unused = self.fresh and self.entries.items.len == 0;
        if (m.enable_network and (unused or self.private)) dropSession(m, io, self.session_id);
        gpa.free(self.session_id);
        gpa.free(self.branch);
        if (self.cwd) |c| gpa.free(c);
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.deinit(gpa);
        self.editor.deinit(gpa);
        for (self.queued.items) |*q| q.deinit(gpa);
        self.queued.deinit(gpa);
        if (self.steer) |*q| q.deinit(gpa);
        if (self.immediate) |*q| q.deinit(gpa);
    }
};

/// Has the daemon forget a session.
pub fn dropSession(m: *Model, io: std.Io, id: []const u8) void {
    const path = m.gpa.print("/sessions/{s}", .{id}) catch return;
    defer m.gpa.free(path);
    var resp = http.requestJson(m.gpa, io, m.state.endpoint, "DELETE", path, null) catch |err| return log.debug("session kept: {t}", .{err});
    resp.deinit(m.gpa);
}

/// The page is one of Imagine, whatever is open over it.
pub fn isPicture(m: *const Model) bool {
    return m.imagine.on or m.state.draws;
}

/// Goes to the thread, or to the picture, that was left; else to the start of one.
pub fn turnTo(m: *Model, picture: bool, io: std.Io) Allocator.Error!void {
    if (isPicture(m) == picture) return;
    const waits = if (m.away) |a| a.picture == picture else false;
    const talked = m.talking.isOn();
    if (talked) chat_talk.end(m);
    defer if (talked) m.setToast(.info, "The conversation is over");
    if (!waits and chat_start.isShown(m) and !m.state.draws) {
        // Nothing was said: the same line serves for both.
        m.imagine.on = picture;
        m.picked = .nothing;
        m.menu.open = false;
        return;
    }
    m.toast_len = 0;
    if (m.shell_running) return m.setToast(.info, "A command runs here, esc stops it");
    var left = try leave(m);
    if (waits) {
        var back = m.away.?;
        m.away = left;
        m.clearThread(io);
        return restore(m, &back, io);
    }
    if (!try chat_start.renew(m, false, io)) return putBack(m, &left);
    if (m.away) |*old| old.deinit(m, io);
    m.away = left;
    m.imagine.on = picture;
}

/// Takes the page out of the model. Only the turn under way is still in it.
fn leave(m: *Model) Allocator.Error!Away {
    const st = m.state;
    const id = try m.gpa.dupe(u8, st.session_id);
    errdefer m.gpa.free(id);
    const branch = try m.gpa.dupe(u8, st.branch);
    var out: Away = .{
        .picture = isPicture(m),
        .session_id = id,
        .branch = branch,
        .cwd = st.session_cwd,
        .private = st.private,
        .fresh = st.fresh,
        .draws = st.draws,
        .working = m.streaming,
        .entries = m.entries,
        .editor = m.editor,
        .queued = m.queued_messages,
        .steer = m.pending_steer,
        .immediate = m.pending_immediate,
        .title_buf = m.title_buf,
        .title_len = m.title_len,
        .ended = m.ended,
        .ctx_used = m.ctx_used_tokens,
        .stats = m.session_stats,
        .from_bottom = m.scroll.scroll_from_bottom,
        .lines = m.scroll.lineCount(),
    };
    st.session_cwd = null;
    m.entries = .empty;
    m.editor = .{ .clipboard_provider = m.editor.clipboard_provider };
    m.queued_messages = .empty;
    m.pending_steer = null;
    m.pending_immediate = null;
    // The session waits with the page: it is not one to forget.
    st.fresh = false;
    st.private = false;
    m.autocomplete_open = false;
    // What was said before can be called back in both.
    std.mem.swap(std.ArrayList(tui.widgets.editor.Past), &m.editor.history, &out.editor.history);
    return out;
}

/// Puts a page in the model, whose own is empty, without asking anything.
fn putBack(m: *Model, a: *Away) void {
    const st = m.state;
    m.gpa.free(a.session_id);
    m.gpa.free(a.branch);
    if (st.session_cwd) |c| m.gpa.free(c);
    st.session_cwd = a.cwd;
    st.private = a.private;
    st.fresh = a.fresh;
    st.draws = a.draws;
    std.mem.swap(std.ArrayList(tui.widgets.editor.Past), &m.editor.history, &a.editor.history);
    m.editor.deinit(m.gpa);
    m.editor = a.editor;
    m.entries.deinit(m.gpa);
    m.entries = a.entries;
    m.queued_messages.deinit(m.gpa);
    m.queued_messages = a.queued;
    m.pending_steer = a.steer;
    m.pending_immediate = a.immediate;
    m.title_buf = a.title_buf;
    m.title_len = a.title_len;
    m.ended = a.ended;
    m.ctx_used_tokens = a.ctx_used;
    m.session_stats = a.stats;
    m.imagine.on = a.picture and !a.draws;
    m.doc_version +%= 1;
}

fn restore(m: *Model, a: *Away, io: std.Io) Allocator.Error!void {
    try m.state.setSession(a.session_id, a.branch, null);
    m.toolbox.moved();
    const working = a.working;
    const from_bottom = a.from_bottom;
    const lines = a.lines;
    putBack(m, a);
    if (working) {
        // What happened meanwhile is in the session; the rest of the turn is joined.
        m.settleTurn();
        if (m.enable_network) {
            m.ended = null;
            chat_agents.reloadSessionHistory(m);
            m.join_wanted = true;
            if (m.pending_steer) |*q| if (isHeard(m, q.text)) {
                q.deinit(m.gpa);
                m.pending_steer = null;
            };
        }
    }
    m.scroll.scroll_from_bottom = from_bottom;
    m.lines_before = lines;
    if (m.enable_network) chat_perms.refreshBadge(m.gpa, io, m.state, &m.sandbox_badge);
}

fn isHeard(m: *const Model, text: []const u8) bool {
    for (m.entries.items) |*e| if (e.role == .user and std.mem.eql(u8, e.text.items, text)) return true;
    return false;
}

test "going to Imagine and back loses nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-away");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 24, false);
    defer harness.deinit();
    harness.start();
    // On the start screen both write on the same line.
    _ = try harness.feedBytes("a line\x1bOQ");
    try mock.expectOnPage(gpa, &harness, &.{ "Start a picture", "a line" });
    _ = try harness.feedBytes("\x1bOP");
    try mock.expectOnPage(gpa, &harness, &.{ "Start a thread", "a line" });
    try std.testing.expectEqual(null, model.away);

    for (0..60) |i| {
        const note = try gpa.print("note {d}", .{i});
        defer gpa.free(note);
        try model.pushSystem(note);
    }
    try model.queued_messages.append(gpa, .{ .text = try gpa.dupe(u8, "later") });
    _ = try harness.send(.{ .resize = .{ .cols = 100, .rows = 24 } });
    try mock.expectOnPage(gpa, &harness, &.{"note 59"});
    _ = try harness.feedBytes("\x1b[1;5H");
    try mock.expectOnPage(gpa, &harness, &.{ "note 0", "a line" });
    const place = model.scroll.scroll_from_bottom;

    _ = try harness.feedBytes("\x1bOQ");
    try mock.expectOnPage(gpa, &harness, &.{"Start a picture"});
    try mock.expectNotOnPage(gpa, &harness, "a line");
    try std.testing.expectEqual(0, model.queued_messages.items.len);
    _ = try harness.feedBytes("a quiet house");
    _ = try harness.feedBytes("\x1bOP");
    try mock.expectOnPage(gpa, &harness, &.{ "note 0", "a line" });
    try std.testing.expectEqual(place, model.scroll.scroll_from_bottom);
    try std.testing.expectEqualStrings("later", model.queued_messages.items[0].text);
    try std.testing.expectEqualStrings("s-mock-away", state.session_id);
    _ = try harness.feedBytes("\x1bOQ");
    try mock.expectOnPage(gpa, &harness, &.{ "Start a picture", "a quiet house" });
}
