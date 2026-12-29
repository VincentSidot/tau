//! The start of a thread in `tau chat`: one sentence that says how tau will behave and is
//! changed in place, the line where one writes, and the last threads to pick up.

const std = @import("std");
const tui = @import("tui");
const chat = @import("chat.zig");
const chat_away = @import("chat_away.zig");
const chat_folder = @import("chat_folder.zig");
const chat_perms = @import("chat_perms.zig");
const chat_sentence = @import("chat_sentence.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_spaces = @import("chat_spaces.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_view = @import("chat_tui_view.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Page = chat_tui_view.Page;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const headline = tui.widgets.headline;
const text_x = tui.layout.text_x;
const width = tui.unicode.displayWidth;

/// What is picked on the start screen: a part of the sentence, or one of the last threads.
pub const Picked = union(enum) { nothing, choice: u8, past: u8 };

/// Last threads shown under the line.
const past_rows = 3;

/// Goes to the start of a thread or of a picture, from wherever one is.
pub fn go(m: *Model, picture: bool, io: std.Io) Allocator.Error!void {
    if ((!isShown(m) or m.state.draws) and !try renew(m, false, io)) return;
    m.imagine.on = picture;
    m.picked = .nothing;
}

/// Nothing was said yet: the thread starts here.
pub fn isShown(m: *const Model) bool {
    return m.entries.items.len == 0 and !m.streaming and !m.shell_running and !m.approval_modal.open;
}

/// What tab goes through: the line where one writes, then each part of the sentence, then the line again.
fn walk(m: *Model, back: bool) void {
    const n: u8 = @intCast(chat_sentence.topics(m).len);
    const at: u8 = if (m.picked == .choice) m.picked.choice + 1 else 0;
    const to = (at + if (back) n else 1) % (n + 1);
    m.menu.open = false;
    m.picked = if (to == 0) .nothing else .{ .choice = to - 1 };
}

/// Keys that go through a sentence and change it. Returns `false` for all the others.
pub fn sentenceKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    // In the list of the folders it goes into one.
    const goes_in = isOpen(m, .folder) and !k.mods.shift;
    if (k.code == .tab and !k.mods.ctrl and !k.mods.alt and !goes_in) {
        walk(m, k.mods.shift);
        ctx.markDirty();
        return true;
    }
    if (m.menu.open) {
        const t = topic(m);
        var room: chat_sentence.Room = .{};
        ctx.markDirty();
        const was = m.menu.selected;
        const out = m.menu.handleKey(chat_sentence.choices(m, t, &room), k);
        m.hearList(&m.menu, was, out);
        try chat_sentence.take(m, t, out, ctx);
        return true;
    }
    if (m.picked != .choice or k.mods.ctrl or k.mods.alt) return false;
    const n: u8 = @intCast(chat_sentence.topics(m).len);
    switch (k.code) {
        .left, .right => {
            if (m.editor.slice().len > 0) return false;
            m.picked = .{ .choice = (m.picked.choice + if (k.code == .right) @as(u8, 1) else n - 1) % n };
        },
        .down, .enter => try openMenu(m),
        .escape => m.picked = .nothing,
        .char => |c| {
            if (c != ' ') return false;
            try openMenu(m);
        },
        else => return false,
    }
    ctx.markDirty();
    return true;
}

/// Keys of the start screen. Returns `false` for all those that belong to the page.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    if (m.approval_modal.open or (m.autocomplete_open and m.autocomplete.matchCount() > 0)) return false;
    if (!isShown(m)) {
        // In a thread the sentence comes with tab, and goes with the first word.
        const comes = k.code == .tab and k.mods.eql(.none) and !m.agents.open and !m.state.draws;
        if (m.picked != .choice and !comes) return false;
        if (try sentenceKey(m, k, ctx)) return true;
        m.picked = .nothing;
        ctx.markDirty();
        return false;
    }
    if (try sentenceKey(m, k, ctx)) return true;
    if (k.mods.ctrl or k.mods.alt) return false;
    const empty = m.editor.slice().len == 0;
    switch (k.code) {
        .up, .down => {
            const down = k.code == .down;
            switch (m.picked) {
                .choice => return false,
                .nothing => {
                    if (!empty or !down or pastCount(m) == 0) return false;
                    m.picked = .{ .past = 0 };
                },
                .past => |i| m.picked = if (down) .{ .past = @min(i + 1, pastCount(m) - 1) } else if (i == 0) .nothing else .{ .past = i - 1 },
            }
        },
        .escape => {
            if (m.picked == .nothing) return false;
            m.picked = .nothing;
        },
        .enter => {
            if (m.picked != .past or !empty) return false;
            const it = m.sessions.recent(m.picked.past) orelse return false;
            try chat_sessions.openSession(m, it.id, ctx.io);
        },
        .char => {
            m.picked = .nothing;
            return false;
        },
        else => return false,
    }
    ctx.markDirty();
    return true;
}

fn topic(m: *const Model) chat_sentence.Topic {
    const all = chat_sentence.topics(m);
    return all[@min(m.picked.choice, all.len - 1)];
}

/// The list of `t` is open.
pub fn isOpen(m: *const Model, t: chat_sentence.Topic) bool {
    return m.menu.open and m.picked == .choice and topic(m) == t;
}

fn openMenu(m: *Model) Allocator.Error!void {
    m.menu.typed.len = 0;
    if (topic(m) == .folder) try chat_folder.typedIn(m);
    var room: chat_sentence.Room = .{};
    m.menu.show(chat_sentence.choices(m, topic(m), &room));
}

/// A press on the page: on a word it opens its list, on a value it takes it.
pub fn press(m: *Model, col: u16, row: u16, ctx: *Ctx) Allocator.Error!bool {
    if (!isShown(m) and !m.talking.isOn() and m.picked != .choice) return false;
    if (m.menu.open) {
        const t = topic(m);
        var room: chat_sentence.Room = .{};
        const out = m.menu.press(chat_sentence.choices(m, t, &room), col, row);
        m.hearList(&m.menu, m.menu.selected, out);
        try chat_sentence.take(m, t, out, ctx);
        return true;
    }
    // In a conversation the sentence is only there once it was asked for.
    if (m.talking.isOn() and m.picked != .choice) return false;
    for (m.word_places[0..chat_sentence.topics(m).len], 0..) |r, i| {
        if (row != r.y or col < r.x or col >= r.x + r.w) continue;
        m.picked = .{ .choice = @intCast(i) };
        try openMenu(m);
        return true;
    }
    return false;
}

fn pastCount(m: *const Model) u8 {
    var n: u8 = 0;
    while (n < past_rows and m.sessions.recent(n) != null) n += 1;
    return n;
}

/// A new empty session in the place of this one, with the same guard: one is private from its
/// birth, and has the tools of tau-imagine from its birth too. Returns `false`, and says it, when
/// the daemon would not.
pub fn renew(m: *Model, private: bool, io: std.Io) Allocator.Error!bool {
    const st = m.state;
    if (m.enable_network) {
        const made = chat.createSession(m.gpa, io, st.endpoint, st.newFolder(), st.system, st.persona, st.model, private, st.plain, st.desktop_mode != null) orelse {
            m.setToast(.err, "The daemon refused it");
            return false;
        };
        defer made.deinit(m.gpa);
        const guard = try m.gpa.dupe(u8, m.sandbox_badge.guardSlice());
        defer m.gpa.free(guard);
        m.leaveSession(io);
        try st.setSession(made.id, made.branch, made.cwd);
        m.toolbox.moved();
        st.fresh = true;
        const out = try chat_perms.execPermissionsSlash(m.gpa, io, st, &m.sandbox_badge, .guard, guard);
        if (out.system_body) |b| m.gpa.free(b);
    } else m.clearThread(io);
    st.private = private;
    st.draws = false;
    return true;
}

/// Draws the start screen. Returns `false` when the window is too small for it.
pub fn render(p: *Page) bool {
    if (p.h < 12 or p.w < 44) return false;
    const m = p.m;
    const t = p.theme;
    const s = p.surf;
    const big = p.h > 26;
    p.starting = true;

    p.header();

    var y: u16 = if (big) @max(4, p.h * @as(u16, if (p.isWide()) 24 else 17) / 100) else if (p.h > 20) 3 else 2;
    const rows: u16 = if (big) 3 else 2;
    const space = chat_spaces.current(m);
    headline.title(&m.horizon.pictures, m.gpa, s, t, text_x, y, rows, if (m.dictate.isOn()) Page.dictating(m) else switch (space) {
        .chat => .thread,
        .imagine => .picture,
        .sessions => .sessions,
        .models => .models,
        .usage => .usage,
        .knowledge => .knowledge,
    });
    y += rows + 1;
    switch (space) {
        .chat, .imagine => {
            const first = y;
            y = sentence(p, y);
            if (m.dictate.isOn()) {
                // It keeps its place: nothing moves under the words that are said.
                const at: tui.buffer.Rect = .{ .x = 0, .y = first -| 1, .w = p.w, .h = y + 2 - (first -| 1) };
                s.occludeImages(at);
                s.fill(.{ .x = 0, .y = first, .w = p.w, .h = y + 1 - first }, ' ', .{});
                p.hearing(first);
            }
        },
        .sessions => _ = s.putText(text_x, y, "All that was said, to read again or to go on with.", t.muted),
        .models => if (m.telemetry.vram_total_mib == 0) {
            _ = s.putText(text_x, y, "The card does not say what it holds.", t.muted);
        } else p.card(s.sub(.{ .x = 0, .y = y, .w = p.w, .h = 2 })),
        .usage => _ = s.putText(text_x, y, "What this thread used, and what the card holds.", t.muted),
        .knowledge => _ = s.putText(text_x, y, "What tau keeps for good. What it proposes waits for your yes.", t.muted),
    }
    if (chat_spaces.isOver(m)) y += 1;

    y += if (big) 3 else 2;
    y = p.writingAt(y);
    p.line_row = y;
    if (m.slide != null) {
        // The film left the line at the bottom: it climbs to its place alone.
        const all: tui.buffer.Rect = .{ .x = 0, .y = 0, .w = p.w, .h = p.h };
        s.fill(all, ' ', .{});
        s.occludeImages(all);
        return true;
    }
    y += 1;
    const gap: u16 = if (big) 2 else 1;
    if (p.below(y + gap)) return true;
    about(p, y);
    past(p, y + gap + 1, big);
    return true;
}

/// "tau uses every tool, asks first, …", from the row `first`: returns the row of its last line.
pub fn sentence(p: *Page, first: u16) u16 {
    return lay(p, first, true);
}

/// Rows the sentence takes on this page.
pub fn sentenceRows(p: *Page) u16 {
    return lay(p, 0, false) + 1;
}

fn lay(p: *Page, first: u16, draw: bool) u16 {
    const m = p.m;
    const t = p.theme;
    const edge = @min(p.w - 8, 66);
    var y = first;
    var x = text_x;
    var under = t.text;
    under.attrs.underline = true;
    for (chat_sentence.topics(m), 0..) |part, i| {
        var room: chat_sentence.Room = .{};
        const words = chat_sentence.wordsOf(m, part, &room);
        const n: u16 = @intCast(width(words));
        const lead = chat_sentence.lead(part, i == 0);
        x += if (draw) p.surf.putText(x, y, lead, t.muted) else @as(u16, @intCast(width(lead)));
        if (x + n > edge) {
            y += 1;
            x = text_x;
        }
        defer x += n;
        if (!draw) continue;
        const shown = m.menu.open and m.picked == .choice and m.picked.choice == i;
        _ = p.surf.putText(x, y, words, if (shown) t.fill(.write) else under);
        m.word_places[i] = .{ .x = x, .y = y, .w = n, .h = 1 };
    }
    if (!draw) return y;
    _ = p.surf.putText(x, y, ".", t.muted);
    if (m.picked == .choice) {
        const at = m.word_places[m.picked.choice];
        headline.corners(&m.horizon.pictures, m.gpa, p.surf, t, at.x, at.y, at.w);
    }
    return y;
}

/// The list of the part that is open, over everything else.
pub fn menu(p: *Page) void {
    const m = p.m;
    if (!m.menu.open or m.picked != .choice) return;
    var room: chat_sentence.Room = .{};
    m.menu.render(p.surf, p.theme, m.word_places[m.picked.choice], chat_sentence.choices(m, topic(m), &room));
}

/// The model that will answer, and a key.
fn about(p: *Page, y: u16) void {
    const m = p.m;
    const t = p.theme;
    if (m.model_ui.isLoading()) return p.stripAt(y, text_x);
    if (m.imagine.on) {
        const wrong = m.imagine.trouble();
        const n = p.surf.putText(text_x, y, if (wrong == null) "■" else "□", t.ink(if (wrong == null) .edit else .run)) + 1;
        _ = p.surf.putText(text_x + n, y, wrong orelse if (m.picked == .choice) "enter shows all it can be" else "ctrl+v adds a picture to start from", if (wrong == null) t.muted else t.soft);
        return;
    }
    const model = p.modelName();
    _ = p.surf.putText(text_x, y, if (model == null) "□" else "■", t.ink(if (model == null) .run else .done));
    var x = text_x + 2 + p.surf.putText(text_x + 2, y, model orelse "no model", t.soft);
    const hint: []const u8 = switch (m.picked) {
        .choice => "enter shows all it can be",
        .past => "enter opens it",
        .nothing => if (model == null) "ctrl+x l loads one" else "ctrl+o talks",
    };
    x += 3;
    if (x + 8 < p.edge) _ = p.surf.putText(x, y, tui.unicode.truncateToWidth(hint, p.edge - x).slice, t.muted);
}

/// The last threads, with the strip of their steps.
fn past(p: *Page, first: u16, big: bool) void {
    const m = p.m;
    const t = p.theme;
    const count = pastCount(m);
    if (count == 0 or first + count + 1 >= p.h) return;
    const n: u16 = if (p.w >= 76) 52 else p.w - 8;
    var y = first;
    _ = p.surf.putText(text_x, y, "Pick up", t.muted);
    y += 1;
    if (big) {
        p.surf.fill(.{ .x = text_x, .y = y, .w = n, .h = 1 }, '─', t.border);
        y += 1;
    }
    for (0..count) |i| {
        const it = m.sessions.recent(i) orelse break;
        const on = m.picked == .past and m.picked.past == i;
        if (on) p.surf.fill(.{ .x = text_x - 1, .y = y, .w = n + 2, .h = 1 }, ' ', t.selection);
        const wide = n == 52 and it.ribbon.len > 0;
        _ = p.surf.putText(text_x, y, tui.unicode.truncateToWidth(it.name, if (n == 52) 32 else n - 9).slice, if (on) t.selection else t.soft);
        if (wide) tui.widgets.drawer.ribbon(p.surf, t, text_x + 34, y, 10, it.ribbon, on);
        var buf: [24]u8 = undefined;
        var plain = if (on) t.selection else t.muted;
        plain.attrs.bold = false;
        p.right(text_x + n, y, chat_sessions.ago(&buf, it.ts, m.sessions.now_s), plain);
        y += 1;
    }
    const all = m.sessions.total();
    if (big) y += 1;
    if (all <= count or y >= p.h) return;
    var buf: [48]u8 = undefined;
    _ = p.surf.putText(text_x, y, std.mem.print(&buf, "{d} more, ctrl+x o", .{all - count}) catch "", t.muted);
}

/// Forgets a session nothing was said in, when this window made it.
pub fn dropEmpty(m: *Model, io: std.Io) void {
    const st = m.state;
    const unused = st.fresh and m.entries.items.len == 0 and m.title_len == 0;
    if (m.enable_network and (unused or st.private)) chat_away.dropSession(m, io, st.session_id);
}

test "tab goes round the line and the words, shift+tab the other way, and nothing is lost" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-tab");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const guard = model.sandbox_badge;
    for ([_]bool{ false, true }) |picture| {
        model.imagine.on = picture;
        _ = try harness.feedBytes("ab");
        const n: u8 = @intCast(chat_sentence.topics(&model).len);
        for (0..n) |i| {
            _ = try harness.feedBytes("\t");
            try std.testing.expectEqual(Picked{ .choice = @intCast(i) }, model.picked);
        }
        _ = try harness.feedBytes("\t");
        try std.testing.expectEqual(.nothing, model.picked);
        for (0..n) |i| {
            _ = try harness.feedBytes(if (i % 2 == 0) "\x1b[Z" else "\x1b[9;2u");
            try std.testing.expectEqual(Picked{ .choice = @intCast(n - 1 - i) }, model.picked);
        }
        _ = try harness.feedBytes("\x1b[Z");
        try std.testing.expectEqual(.nothing, model.picked);

        // A list that is open closes as it was.
        _ = try harness.feedBytes("\t\r\x1b[B");
        try std.testing.expect(model.menu.open);
        _ = try harness.feedBytes("\t");
        try std.testing.expect(!model.menu.open);
        try std.testing.expectEqual(Picked{ .choice = 1 }, model.picked);
        _ = try harness.feedBytes("\r\x1b[B\x1b[Z");
        try std.testing.expect(!model.menu.open);
        try std.testing.expectEqual(Picked{ .choice = 0 }, model.picked);
        try std.testing.expectEqual(null, state.allowed_tools_csv);
        try std.testing.expectEqual(4, model.imagine.drafts);

        // A letter goes back to the line.
        _ = try harness.feedBytes("c");
        try std.testing.expectEqual(.nothing, model.picked);
        try std.testing.expectEqualStrings("abc", model.editor.slice());
        model.editor.clear(gpa);
    }
    // In the sentence shift+tab is not the key of the guard.
    try std.testing.expectEqualStrings(guard.guardSlice(), model.sandbox_badge.guardSlice());
    // The commands keep tab while they show.
    model.imagine.on = false;
    _ = try harness.feedBytes("/usa\t");
    try std.testing.expectEqualStrings("/usage", std.mem.trim(u8, model.editor.slice(), " "));
    _ = try harness.feedBytes("\t");
    try std.testing.expectEqual(Picked{ .choice = 0 }, model.picked);
}
