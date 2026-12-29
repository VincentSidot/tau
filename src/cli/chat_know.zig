//! What tau knows for good, in `tau chat`: the entries of kerr, found by a word and read, and the
//! ones an agent proposes, which wait for a yes. kerr keeps, checks and merges; here it is shown,
//! and the decision is passed on. How it is drawn is in `chat_know_view.zig`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_lend = @import("chat_lend.zig");
const chat_sheet = @import("chat_sheet.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const drawer = tui.widgets.drawer;
const KeyEvent = tui.input.KeyEvent;

const fresh_ms = 20_000;
const pause_ms = 250;
/// Letters from which kerr searches the texts too.
const min_query = 3;
const max_hits = 30;

// What kerr answers, of which only this is used.

/// An entry in a list.
pub const Listed = struct {
    id: []const u8,
    title: []const u8 = "",
    description: []const u8 = "",
    category: []const u8 = "",
    snippet: ?[]const u8 = null,
};
/// The head and the body of an entry.
pub const Text = struct {
    frontmatter: chat_sheet.Head = .{},
    body: []const u8 = "",
    layer: []const u8 = "",
};
/// An entry and what it goes with.
pub const Entry = struct {
    rev: []const u8 = "",
    entry: Text,
    neighborhood: struct {
        related: []const Listed = &.{},
        depends_on: []const Listed = &.{},
        referenced_by: []const Listed = &.{},
        supersedes: []const Listed = &.{},
        superseded_by: []const Listed = &.{},
    } = .{},
};
/// What an agent wants to write.
pub const Proposal = struct {
    id: []const u8,
    layer: []const u8 = "",
    commit_sha: []const u8 = "",
    subject: []const u8 = "",
    rationale: []const u8 = "",
    touches_essential: bool = false,
    status: ?[]const u8 = null,
    entries: []const struct { title: []const u8 = "", op: []const u8 = "" } = &.{},
};
/// The same with its texts, before and after.
pub const Plan = struct {
    summary: Proposal,
    changes: []const struct { id: []const u8 = "", op: []const u8 = "", conflict: bool = false, before: ?Text = null, after: ?Text = null } = &.{},
    validation: ?struct { errors: []const struct { message: []const u8 = "" } = &.{} } = null,
    mergeable: ?[]const u8 = null,

    /// kerr can take it as it is.
    pub fn isClean(self: *const Plan) bool {
        return self.mergeable == null or std.mem.eql(u8, self.mergeable.?, "clean");
    }
};

/// What is read now.
pub const Page = union(enum) { entry: Entry, plan: Plan };
const Kind = std.meta.Tag(Page);
const At = struct { kind: Kind, id: []const u8 };

/// Answers, or a decision that was taken. All its texts are in the arena.
pub const Told = struct {
    arena: Arena,
    what: What,

    const What = union(enum) {
        list: struct { waiting: []const Proposal, entries: []const Listed },
        found: struct { query: []const u8, hits: []const Listed },
        page: struct { at: At, page: Page },
        gone: At,
        /// `why` is empty when it is done.
        decided: struct { id: []const u8, yes: bool, why: []const u8 = "" },
        /// The person's own words went to kerr. `why` is empty when it took them.
        written: struct { at: At, entry: []const u8, why: []const u8 = "" },
        lost,
    };

    /// Releases every text.
    pub fn deinit(self: *Told) void {
        self.arena.deinit();
    }
};

const Ask = union(enum) { list, search: []const u8, read: At, approve: struct { id: []const u8, sha: []const u8 }, refuse: struct { id: []const u8, reason: []const u8 }, write: Order };

/// A text for kerr, ready to go.
const Order = struct { at: At, entry: []const u8, method: []const u8, path: []const u8, body: []const u8 };

/// What the person wrote in place of a text, until kerr has it.
pub const Draft = struct {
    kind: Kind,
    /// The page, and the entry in it.
    id: []u8,
    entry: []u8,
    /// The version it was written over: kerr refuses it when there is another one.
    base: []u8,
    layer: []u8,
    /// The text as it was, and as it is now.
    was: []u8,
    text: []u8,
    /// Why kerr does not have it.
    why: []u8 = &.{},
    /// It was said that a yes leaves it out.
    warned: bool = false,

    fn deinit(self: *const Draft, gpa: Allocator) void {
        for ([_][]u8{ self.id, self.entry, self.base, self.layer, self.was, self.text, self.why }) |t| gpa.free(t);
    }

    fn setWhy(self: *Draft, gpa: Allocator, why: []const u8) Allocator.Error!void {
        const own = try gpa.dupe(u8, why);
        gpa.free(self.why);
        self.why = own;
    }
};

/// The words one can click under a page.
pub const Answer = enum { yes, no, edit };

/// The space, open or not.
pub const Know = struct {
    open: bool = false,
    query: drawer.Query = .{},
    selected: usize = 0,
    list: ?Told = null,
    found: ?Told = null,
    asked_ms: ?i64 = null,
    typed_ms: ?i64 = null,
    /// kerr does not answer.
    lost: bool = false,

    /// What is read, once it came, and the way back.
    page: ?Told = null,
    trail: std.ArrayList(At) = .empty,
    /// One says why not.
    refusing: bool = false,
    reason: drawer.Query = .{},
    /// A decision, or a text, is on its way.
    deciding: bool = false,
    /// The text that is in the editor.
    editing: ?Draft = null,
    /// Those kerr did not take: nothing one wrote is lost.
    drafts: std.ArrayList(Draft) = .empty,
    places: [3]tui.buffer.Rect = @splat(.empty),
    scroll: tui.widgets.ScrollView = .{},
    /// Goes up with each page: it is laid out again.
    seen: u32 = 0,
    drawn: u32 = 0,
    drawn_cols: u16 = 0,

    /// Releases all it keeps.
    pub fn deinit(self: *Know, gpa: Allocator) void {
        self.leavePage(gpa);
        self.trail.deinit(gpa);
        if (self.editing) |d| d.deinit(gpa);
        for (self.drafts.items) |d| d.deinit(gpa);
        self.drafts.deinit(gpa);
        if (self.list) |*t| t.deinit();
        if (self.found) |*t| t.deinit();
        self.scroll.deinit(gpa);
    }

    fn leavePage(self: *Know, gpa: Allocator) void {
        for (self.trail.items) |at| gpa.free(at.id);
        self.trail.clearRetainingCapacity();
        if (self.page) |*t| t.deinit();
        self.page = null;
        self.refusing = false;
    }

    /// An entry or a proposal has the page.
    pub fn isReading(self: *const Know) bool {
        return self.open and self.trail.items.len > 0;
    }

    /// What is on the page, once it came.
    pub fn reading(self: *const Know) ?*const Page {
        return if (self.page) |*t| &t.what.page.page else null;
    }

    /// What one wrote for the page that is read, and kerr does not have.
    pub fn draft(self: *const Know) ?*Draft {
        const at = self.trail.getLastOrNull() orelse return null;
        for (self.drafts.items) |*d| if (d.kind == at.kind and std.mem.eql(u8, d.id, at.id)) return d;
        return null;
    }

    fn waiting(self: *const Know) []const Proposal {
        return if (self.list) |l| l.what.list.waiting else &.{};
    }

    fn entries(self: *const Know) []const Listed {
        return if (self.list) |l| l.what.list.entries else &.{};
    }

    const Found = union(enum) { proposal: *const Proposal, entry: *const Listed };

    /// The `n`-th row: what waits, the entries by their name, then those whose text has the words.
    fn rowAt(self: *const Know, n: usize) ?Found {
        const q = self.query.text();
        var left = n;
        for (self.waiting()) |*p| {
            if (!has(titleOf(p), q) and !has(p.subject, q)) continue;
            if (left == 0) return .{ .proposal = p };
            left -= 1;
        }
        for (self.entries()) |*e| {
            if (!matches(e, q)) continue;
            if (left == 0) return .{ .entry = e };
            left -= 1;
        }
        const f = if (self.found) |*f| &f.what.found else return null;
        if (q.len < min_query or !std.mem.eql(u8, f.query, q)) return null;
        for (f.hits) |*e| {
            const known = for (self.entries()) |*o| {
                if (std.mem.eql(u8, o.id, e.id)) break matches(o, q);
            } else false;
            if (known) continue;
            if (left == 0) return .{ .entry = e };
            left -= 1;
        }
        return null;
    }

    /// Rows that match what is written.
    pub fn count(self: *const Know) usize {
        var n: usize = 0;
        while (self.rowAt(n) != null) n += 1;
        return n;
    }

    /// One row, for `Drawer`.
    pub fn row(self: *const Know, i: usize, _: *drawer.RowBuf) drawer.Row {
        return switch (self.rowAt(i) orelse return .{ .name = "" }) {
            .proposal => |p| .{ .name = titleOf(p), .detail = p.subject, .right = if (p.entries.len == 1) opWord(p.entries[0].op) else "several", .hue = .ask },
            .entry => |e| .{ .name = e.title, .detail = e.snippet orelse e.description, .right = e.category },
        };
    }

    /// The list as it is drawn; `buf` holds what is said beside the title.
    pub fn drawerOf(self: *const Know, buf: []u8) drawer.Drawer {
        const wait = self.waiting().len;
        const all = self.entries().len;
        const aside = if (self.list == null) "" else if (wait > 0)
            std.mem.print(buf, "{d} wait{s} for you, {d} known", .{ wait, if (wait == 1) "s" else "", all })
        else
            std.mem.print(buf, "{d} known", .{all});
        return .{
            .title = "Knowledge",
            .aside = aside catch "",
            .count = self.count(),
            .selected = self.selected,
            .name_cols = 36,
            .squares = wait > 0,
            .empty = if (self.lost) "kerr is not running: it keeps what tau knows" else if (self.list == null) "Asking kerr" else if (all + wait == 0) "Nothing yet: tau proposes, you say yes" else "Nothing with these words",
        };
    }
};

fn has(text: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(text, q) != null;
}

fn matches(e: *const Listed, q: []const u8) bool {
    return has(e.title, q) or has(e.description, q) or has(e.category, q);
}

fn titleOf(p: *const Proposal) []const u8 {
    return if (p.entries.len > 0) p.entries[0].title else p.subject;
}

/// What is done to an entry, in a word.
pub fn opWord(op: []const u8) []const u8 {
    if (std.mem.eql(u8, op, "create")) return "new";
    return if (std.mem.eql(u8, op, "supersede")) "replaces one" else "a change";
}

/// Opens the space with nothing written.
pub fn show(m: *Model, ctx: *Ctx) void {
    const k = &m.know;
    k.leavePage(m.gpa);
    k.open = true;
    k.query = .{};
    k.selected = 0;
    k.asked_ms = null;
    refresh(m, ctx);
}

/// Goes back to the page of the thread.
pub fn close(m: *Model) void {
    m.know.open = false;
    m.know.leavePage(m.gpa);
}

/// Asks kerr when the list is old, or when the words changed.
pub fn refresh(m: *Model, ctx: *Ctx) void {
    const k = &m.know;
    if (!m.enable_network or !k.open) return;
    if (k.asked_ms == null or m.now_ms - k.asked_ms.? > fresh_ms) {
        k.asked_ms = m.now_ms;
        ask(m, .list, ctx);
    }
    if (m.now_ms - (k.typed_ms orelse return) < pause_ms) return;
    k.typed_ms = null;
    if (k.query.text().len >= min_query) ask(m, .{ .search = k.query.text() }, ctx);
}

/// Keys while the space is open: it takes them all.
pub fn handleKey(m: *Model, k: KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    const ui = &m.know;
    if (!ui.open) return false;
    ctx.markDirty();
    if (k.isCtrlC()) {
        close(m);
    } else if (ui.isReading()) {
        try readKey(m, k, ctx);
    } else switch (k.code) {
        .escape => close(m),
        .up => ui.selected -|= 1,
        .down => ui.selected = @min(ui.selected + 1, ui.count() -| 1),
        .enter => switch (ui.rowAt(ui.selected) orelse return true) {
            .proposal => |p| try read(m, .{ .kind = .plan, .id = p.id }, ctx),
            .entry => |e| try read(m, .{ .kind = .entry, .id = e.id }, ctx),
        },
        else => if (ui.query.handleKey(k)) {
            ui.selected = 0;
            ui.typed_ms = m.now_ms;
        },
    }
    return true;
}

fn readKey(m: *Model, k: KeyEvent, ctx: *Ctx) Allocator.Error!void {
    const ui = &m.know;
    if (ui.refusing) {
        switch (k.code) {
            .escape => ui.refusing = false,
            .enter => decide(m, false, ctx),
            else => _ = ui.reason.handleKey(k),
        }
        return;
    }
    const screen = @max(4, ui.scroll.last_viewport_rows -| 2);
    switch (k.code) {
        .escape, .backspace, .left => try back(m, ctx),
        .up => ui.scroll.scrollUp(1),
        .down => ui.scroll.scrollDown(1),
        .page_up => ui.scroll.scrollUp(screen),
        .page_down => ui.scroll.scrollDown(screen),
        .home => ui.scroll.scrollToTop(),
        .end => ui.scroll.scrollToBottom(),
        .char => |c| {
            if (k.mods.ctrl or k.mods.alt) return;
            const page = ui.reading() orelse return;
            switch (page.*) {
                .plan => |*p| switch (c) {
                    'e', 'E' => try edit(m, 0, ctx),
                    '1'...'9' => if (c - '1' < p.changes.len) try edit(m, c - '1', ctx),
                    'y', 'Y' => if (ui.draft() != null and !ui.draft().?.warned) {
                        ui.draft().?.warned = true;
                        m.setToast(.info, "Your text is not in it: e opens it, y keeps the one shown");
                    } else if (p.isClean()) decide(m, true, ctx) else m.setToast(.err, "kerr cannot take it as it is"),
                    'n', 'N' => {
                        ui.refusing = true;
                        ui.reason = .{};
                    },
                    else => {},
                },
                .entry => |*e| if (c == 'e' or c == 'E') {
                    try edit(m, 0, ctx);
                } else if (c >= '1' and c <= '9') {
                    const to = linkAt(e, c - '1') orelse return;
                    try read(m, .{ .kind = .entry, .id = to.id }, ctx);
                },
            }
            if (c == ' ') ui.scroll.scrollDown(screen);
        },
        else => {},
    }
}

/// Entries one can go to from another, in the order they are shown.
pub const Links = struct { word: []const u8, list: []const Listed };

/// What an entry goes with, by the way it does.
pub fn linksOf(e: *const Entry) [5]Links {
    const n = &e.neighborhood;
    return .{
        .{ .word = "Replaced by", .list = n.superseded_by },
        .{ .word = "Rests on", .list = n.depends_on },
        .{ .word = "Goes with", .list = n.related },
        .{ .word = "Named in", .list = n.referenced_by },
        .{ .word = "Replaces", .list = n.supersedes },
    };
}

fn linkAt(e: *const Entry, n: usize) ?*const Listed {
    var left = n;
    for (linksOf(e)) |l| {
        if (left < l.list.len) return &l.list[left];
        left -= l.list.len;
    }
    return null;
}

/// Goes to an entry or to a proposal. The page that is there stays until the other one came.
fn read(m: *Model, at: At, ctx: *Ctx) Allocator.Error!void {
    const own = try m.gpa.dupe(u8, at.id);
    m.know.trail.append(m.gpa, .{ .kind = at.kind, .id = own }) catch |err| {
        m.gpa.free(own);
        return err;
    };
    ask(m, .{ .read = .{ .kind = at.kind, .id = own } }, ctx);
}

fn back(m: *Model, ctx: *Ctx) Allocator.Error!void {
    const ui = &m.know;
    m.gpa.free(ui.trail.pop().?.id);
    if (ui.trail.items.len == 0) return ui.leavePage(m.gpa);
    ask(m, .{ .read = ui.trail.items[ui.trail.items.len - 1] }, ctx);
}

/// Says yes to exactly what is read, or no.
fn decide(m: *Model, yes: bool, ctx: *Ctx) void {
    const ui = &m.know;
    const p = &(ui.reading() orelse return).plan.summary;
    if (ui.deciding) return;
    ui.deciding = true;
    m.hear(if (yes) .press else .refuse);
    ask(m, if (yes) .{ .approve = .{ .id = p.id, .sha = p.commit_sha } } else .{ .refuse = .{ .id = p.id, .reason = std.mem.trim(u8, ui.reason.text(), " ") } }, ctx);
}

/// Does what the word under (`col`, `row`) says.
pub fn press(m: *Model, col: u16, row: u16, ctx: *Ctx) Allocator.Error!bool {
    const ui = &m.know;
    if (!ui.isReading() or ui.refusing) return false;
    for (ui.places, [_]u21{ 'y', 'n', 'e' }) |r, key| {
        if (r.isEmpty() or row != r.y or col < r.x or col >= r.x + r.w) continue;
        try readKey(m, .{ .code = .{ .char = key } }, ctx);
        ctx.markDirty();
        return true;
    }
    return true;
}

/// Opens the text of the `n`-th entry of the page in the editor of the person, or what they wrote
/// for it before.
fn edit(m: *Model, n: usize, ctx: *Ctx) Allocator.Error!void {
    const ui = &m.know;
    const gpa = m.gpa;
    if (ui.deciding) return;
    const at = ui.trail.getLastOrNull() orelse return;
    const text: *const Text, const base: []const u8, const layer: []const u8 = switch (ui.reading().?.*) {
        .entry => |*e| .{ &e.entry, e.rev, e.entry.layer },
        .plan => |*p| blk: {
            if (n >= p.changes.len or p.changes[n].after == null) return m.setToast(.info, "There is no text to edit in it");
            break :blk .{ &p.changes[n].after.?, p.summary.commit_sha, p.summary.layer };
        },
    };
    const entry = if (text.frontmatter.id.len > 0) text.frontmatter.id else at.id;
    var arena: Arena = .init(gpa);
    defer arena.deinit();
    const was = try chat_sheet.write(arena.allocator(), &text.frontmatter, text.body);
    const mine: ?*Draft = for (ui.drafts.items) |*d| {
        if (d.kind == at.kind and std.mem.eql(u8, d.id, at.id) and std.mem.eql(u8, d.entry, entry)) break d;
    } else null;
    const now: []const u8 = if (mine) |d| d.text else was;

    var own: [6][]u8 = undefined;
    var made: usize = 0;
    errdefer for (own[0..made]) |t| gpa.free(t);
    for (&own, [_][]const u8{ at.id, entry, base, layer, was, "" }) |*to, from| {
        to.* = try gpa.dupe(u8, from);
        made += 1;
    }
    try chat_lend.edit(m, .knowledge, now, ctx);
    if (ui.editing) |d| d.deinit(gpa);
    ui.editing = .{ .kind = at.kind, .id = own[0], .entry = own[1], .base = own[2], .layer = own[3], .was = own[4], .text = own[5] };
}

/// The editor is over: what was written goes to kerr. A yes is another gesture.
pub fn takeBack(m: *Model, told: *chat_lend.Back, ctx: *Ctx) Allocator.Error!void {
    const ui = &m.know;
    const gpa = m.gpa;
    var mine = ui.editing orelse return;
    ui.editing = null;
    if (told.how != .written) {
        mine.deinit(gpa);
        return m.setToast(if (told.how == .untouched or told.how == .refused) .info else .err, told.how.words());
    }
    std.mem.swap([]u8, &mine.text, &told.text);
    dropDraft(ui, gpa, &mine);
    if (std.mem.eql(u8, mine.text, mine.was)) {
        mine.deinit(gpa);
        return m.setToast(.info, chat_lend.Back.How.untouched.words());
    }
    // From here on it is kept until kerr has it.
    ui.drafts.append(gpa, mine) catch |err| {
        mine.deinit(gpa);
        return err;
    };
    const d = &ui.drafts.items[ui.drafts.items.len - 1];
    var arena: Arena = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sheet = switch (try chat_sheet.read(a, d.text)) {
        .sheet => |s| s,
        .why => |why| {
            try d.setWhy(gpa, why);
            return m.setToast(.err, "Not sent: the head cannot be read");
        },
    };
    const id = try protocol.urlEncode(a, d.id);
    const order: Order = switch (d.kind) {
        .plan => .{
            .at = .{ .kind = d.kind, .id = d.id },
            .entry = d.entry,
            .method = "PATCH",
            .path = try a.print("/api/v1/proposals/{s}", .{id}),
            .body = try std.json.Stringify.valueAlloc(a, .{ .entry_id = d.entry, .frontmatter = sheet.head, .body = sheet.body, .expected_sha = d.base }, .{}),
        },
        .entry => .{
            .at = .{ .kind = d.kind, .id = d.id },
            .entry = d.entry,
            .method = "PUT",
            .path = try a.print("/api/v1/entries/{s}", .{id}),
            .body = try std.json.Stringify.valueAlloc(a, .{ .layer = d.layer, .base_rev = d.base, .frontmatter = sheet.head, .body = sheet.body }, .{}),
        },
    };
    ui.deciding = m.enable_network;
    ask(m, .{ .write = order }, ctx);
}

fn dropDraft(ui: *Know, gpa: Allocator, like: *const Draft) void {
    for (ui.drafts.items, 0..) |d, i| {
        if (d.kind != like.kind or !std.mem.eql(u8, d.id, like.id) or !std.mem.eql(u8, d.entry, like.entry)) continue;
        d.deinit(gpa);
        _ = ui.drafts.swapRemove(i);
        return;
    }
}

/// Keeps what came. The answer to a page one left is dropped.
pub fn take(m: *Model, told: Told, ctx: *Ctx) Allocator.Error!void {
    const ui = &m.know;
    var got = told;
    ui.lost = got.what == .lost;
    switch (got.what) {
        .list => replace(&ui.list, got),
        .found => replace(&ui.found, got),
        .page => |p| {
            if (!isWanted(ui, p.at)) return got.deinit();
            replace(&ui.page, got);
            ui.seen +%= 1;
        },
        .gone => |at| {
            defer got.deinit();
            if (!isWanted(ui, at)) return;
            m.setToast(.info, "It is no longer there");
            ui.asked_ms = null;
            try back(m, ctx);
        },
        .decided => |d| {
            defer got.deinit();
            ui.deciding = false;
            ui.asked_ms = null;
            if (d.why.len > 0) {
                m.setToast(.err, d.why);
                // It may be another text now.
                if (isWanted(ui, .{ .kind = .plan, .id = d.id })) ask(m, .{ .read = ui.trail.items[ui.trail.items.len - 1] }, ctx);
                return;
            }
            m.setToast(.success, if (d.yes) "Kept" else "Refused");
            // Nothing can be written in it any more.
            var i = ui.drafts.items.len;
            while (i > 0) {
                i -= 1;
                const old = ui.drafts.items[i];
                if (old.kind != .plan or !std.mem.eql(u8, old.id, d.id)) continue;
                old.deinit(m.gpa);
                _ = ui.drafts.swapRemove(i);
            }
            if (!isWanted(ui, .{ .kind = .plan, .id = d.id })) return;
            // The next one comes by itself.
            const next = nextOf(ui, d.id);
            ui.leavePage(m.gpa);
            if (next) |id| try read(m, .{ .kind = .plan, .id = id }, ctx);
        },
        .written => |w| {
            defer got.deinit();
            ui.deciding = false;
            ui.asked_ms = null;
            for (ui.drafts.items, 0..) |*d, i| {
                if (d.kind != w.at.kind or !std.mem.eql(u8, d.id, w.at.id) or !std.mem.eql(u8, d.entry, w.entry)) continue;
                if (w.why.len > 0) {
                    try d.setWhy(m.gpa, w.why);
                } else {
                    d.deinit(m.gpa);
                    _ = ui.drafts.swapRemove(i);
                }
                break;
            }
            m.setToast(if (w.why.len > 0) .err else .success, if (w.why.len > 0) "kerr did not take your text" else if (w.at.kind == .plan) "Your text is in it, it still waits for your yes" else "Saved");
            // With its new differences, or the text that came meanwhile.
            if (isWanted(ui, w.at)) ask(m, .{ .read = ui.trail.items[ui.trail.items.len - 1] }, ctx);
        },
        .lost => {
            defer got.deinit();
            ui.deciding = false;
            for (ui.drafts.items) |*d| if (d.why.len == 0) try d.setWhy(m.gpa, "kerr does not answer");
            if (ui.isReading()) m.setToast(.err, "kerr does not answer");
        },
    }
}

fn nextOf(ui: *const Know, id: []const u8) ?[]const u8 {
    const all = ui.waiting();
    const i = for (all, 0..) |p, i| {
        if (std.mem.eql(u8, p.id, id)) break i;
    } else return null;
    return if (all.len < 2) null else all[(i + 1) % all.len].id;
}

fn replace(slot: *?Told, new: Told) void {
    if (slot.*) |*old| old.deinit();
    slot.* = new;
}

fn isWanted(ui: *const Know, at: At) bool {
    const now = ui.trail.getLastOrNull() orelse return false;
    return now.kind == at.kind and std.mem.eql(u8, now.id, at.id);
}

fn ask(m: *Model, what: Ask, ctx: *Ctx) void {
    if (!m.enable_network) return;
    var arena: Arena = .init(m.gpa);
    const own = copy(arena.allocator(), what) catch return arena.deinit();
    ctx.spawn(work, .{ arena, ctx.io, m.state.doors.kerr, own, ctx.queue }) catch |err| {
        log.debug("kerr not asked: {t}", .{err});
        arena.deinit();
    };
}

/// The same question, with texts of its own.
fn copy(a: Allocator, what: Ask) Allocator.Error!Ask {
    return switch (what) {
        .list => .list,
        .search => |q| .{ .search = try a.dupe(u8, q) },
        .read => |at| .{ .read = .{ .kind = at.kind, .id = try a.dupe(u8, at.id) } },
        .approve => |d| .{ .approve = .{ .id = try a.dupe(u8, d.id), .sha = try a.dupe(u8, d.sha) } },
        .refuse => |d| .{ .refuse = .{ .id = try a.dupe(u8, d.id), .reason = try a.dupe(u8, d.reason) } },
        .write => |o| .{ .write = .{
            .at = .{ .kind = o.at.kind, .id = try a.dupe(u8, o.at.id) },
            .entry = try a.dupe(u8, o.entry),
            .method = try a.dupe(u8, o.method),
            .path = try a.dupe(u8, o.path),
            .body = try a.dupe(u8, o.body),
        } },
    };
}

fn work(arena: Arena, io: std.Io, door: protocol.Endpoint, what: Ask, queue: *Queue) void {
    var own = arena;
    const said = answer(own.allocator(), io, door, what) catch |err| blk: {
        log.debug("kerr: {t}", .{err});
        break :blk if (err == error.Refused and what == .read) Told.What{ .gone = what.read } else .lost;
    };
    queue.putOneUncancelable(io, .{ .custom = .{ .know = .{ .arena = own, .what = said } } }) catch own.deinit();
}

/// `for=person`: what one reads must not count as what agents read.
fn answer(a: Allocator, io: std.Io, door: protocol.Endpoint, what: Ask) !Told.What {
    switch (what) {
        .list => {
            const entries = try http.getLeaky([]const Listed, a, io, door, "/api/v1/entries");
            const all = try http.getLeaky([]Proposal, a, io, door, "/api/v1/proposals");
            var n: usize = 0;
            for (all) |p| if (p.status == null or std.mem.eql(u8, p.status.?, "open")) {
                all[n] = p;
                n += 1;
            };
            return .{ .list = .{ .entries = entries, .waiting = all[0..n] } };
        },
        .search => |q| {
            const body = try std.json.Stringify.valueAlloc(a, .{ .query = q, .limit = max_hits }, .{});
            const resp = try http.requestJson(a, io, door, "POST", "/api/v1/search?for=person", body);
            const Hits = struct { hits: []const Listed = &.{} };
            const got = try std.json.parseFromSliceLeaky(Hits, a, resp.body, .{ .ignore_unknown_fields = true });
            return .{ .found = .{ .query = q, .hits = got.hits } };
        },
        .read => |at| {
            const id = try protocol.urlEncode(a, at.id);
            return .{ .page = .{ .at = at, .page = switch (at.kind) {
                .entry => .{ .entry = try http.getLeaky(Entry, a, io, door, try a.print("/api/v1/entries/{s}?for=person", .{id})) },
                .plan => .{ .plan = try http.getLeaky(Plan, a, io, door, try a.print("/api/v1/proposals/{s}", .{id})) },
            } } };
        },
        .approve => |d| return .{ .decided = .{ .id = d.id, .yes = true, .why = try post(a, io, door, d.id, "approve", .{ .expected_sha = d.sha }) } },
        .refuse => |d| {
            const reason: ?[]const u8 = if (d.reason.len > 0) d.reason else null;
            return .{ .decided = .{ .id = d.id, .yes = false, .why = try post(a, io, door, d.id, "reject", .{ .reason = reason }) } };
        },
        .write => |o| {
            const resp = try http.requestJson(a, io, door, o.method, o.path, o.body);
            const why = whyOf(a, resp.status, resp.body, "It changed meanwhile, this is the new text");
            return .{ .written = .{ .at = o.at, .entry = o.entry, .why = why } };
        },
    }
}

/// Passes a decision on. Returns why kerr does not follow it, or nothing.
fn post(a: Allocator, io: std.Io, door: protocol.Endpoint, id: []const u8, verb: []const u8, body: anytype) ![]const u8 {
    const path = try a.print("/api/v1/proposals/{s}/{s}", .{ try protocol.urlEncode(a, id), verb });
    const resp = try http.requestJson(a, io, door, "POST", path, try std.json.Stringify.valueAlloc(a, body, .{}));
    return whyOf(a, resp.status, resp.body, "It changed while you were reading, here is the new text");
}

/// Why kerr refuses, in a sentence; nothing when it does not.
fn whyOf(a: Allocator, status: u16, body: []const u8, changed: []const u8) []const u8 {
    if (status >= 200 and status < 300) return "";
    const Issue = struct { message: []const u8 = "" };
    const Said = struct { @"error": struct { code: []const u8 = "", message: []const u8 = "" } = .{}, validation: ?struct { errors: []const Issue = &.{} } = null };
    const said = std.json.parseFromSliceLeaky(Said, a, body, .{ .ignore_unknown_fields = true }) catch return "kerr refused it";
    const code = said.@"error".code;
    if (std.mem.eql(u8, code, "changed")) return changed;
    if (said.validation) |v| if (v.errors.len > 0) return v.errors[0].message;
    if (std.mem.eql(u8, code, "conflict")) return "The entry changed since, tau studio can settle it";
    if (std.mem.eql(u8, code, "layer_busy")) return "A file of this base is being edited, save it first";
    return if (said.@"error".message.len > 0) said.@"error".message else "kerr refused it";
}
