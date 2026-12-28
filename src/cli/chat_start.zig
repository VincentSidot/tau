//! The start of a thread in `tau chat`: one sentence that says how tau will behave and is
//! changed in place, the line where one writes, and the last threads to pick up.

const std = @import("std");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const chat_agents = @import("chat_agents.zig");
const chat_perms = @import("chat_perms.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_view = @import("chat_tui_view.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Page = chat_tui_view.Page;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const headline = tui.widgets.headline;
const text_x = tui.layout.text_x;
const width = tui.unicode.displayWidth;

/// What the sentence lets one choose, in its order.
pub const Choice = enum { tools, guard, effort, memory };

/// What is picked on the start screen: a part of the sentence, or one of the last threads.
pub const Picked = union(enum) { nothing, choice: Choice, past: u8 };

/// A setting and the words that say it. The setting is what the slash command takes.
const Way = struct { value: []const u8, words: []const u8 };

const ways = std.enums.directEnumArray(Choice, []const Way, 0, .{
    .tools = &.{
        .{ .value = "all", .words = "uses every tool" },
        .{ .value = "read", .words = "only reads files" },
        .{ .value = "none", .words = "just talks" },
    },
    .guard = &.{
        .{ .value = "ask", .words = "asks first" },
        .{ .value = "auto", .words = "lets a judge decide" },
        .{ .value = "strict", .words = "stays in its folder" },
        .{ .value = "disabled", .words = "never asks" },
    },
    .effort = &.{
        .{ .value = "default", .words = "as much as needed" },
        .{ .value = "off", .words = "not at all" },
        .{ .value = "low", .words = "a little" },
        .{ .value = "medium", .words = "for a while" },
        .{ .value = "high", .words = "for a long time" },
    },
    .memory = &.{
        .{ .value = "keep", .words = "keeps this thread" },
        .{ .value = "private", .words = "keeps nothing" },
    },
});

/// Last threads shown under the line.
const past_rows = 3;
/// Letters of the names at the top, which also open what they say.
const spaces = [_]struct { []const u8, []const u8 }{ .{ "SESSIONS", "open_sessions" }, .{ "MODELS", "open_models" }, .{ "USAGE", "open_usage" } };

fn current(m: *const Model, c: Choice) []const u8 {
    return switch (c) {
        .tools => m.state.tool_mode orelse m.state.allowed_tools_csv orelse "all",
        .guard => m.sandbox_badge.guardSlice(),
        .effort => m.state.reasoning orelse "default",
        .memory => if (m.state.private) "private" else "keep",
    };
}

fn wordsOf(m: *const Model, c: Choice) []const u8 {
    const now = current(m, c);
    for (ways[@backingInt(c)]) |w| if (std.mem.eql(u8, w.value, now)) return w.words;
    return if (c == .tools) "uses some tools" else now;
}

/// Nothing was said yet: the thread starts here.
pub fn isShown(m: *const Model) bool {
    return m.entries.items.len == 0 and !m.streaming and !m.shell_running and !m.approval_modal.open;
}

/// Keys of the start screen. Returns `false` for all those that belong to the page.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    if (!isShown(m) or m.autocomplete_open or m.agents.open or k.mods.ctrl or k.mods.alt) return false;
    const empty = m.editor.slice().len == 0;
    switch (k.code) {
        .tab => {
            if (k.mods.shift) return false;
            m.picked = switch (m.picked) {
                .choice => |c| if (c == .memory) .nothing else .{ .choice = @fromBackingInt(@intCast(@backingInt(c) + 1)) },
                else => .{ .choice = .tools },
            };
        },
        .left, .right => {
            if (!empty or m.picked != .choice) return false;
            const n: usize = @backingInt(m.picked.choice);
            const all = ways.len;
            m.picked = .{ .choice = @fromBackingInt(@intCast((n + if (k.code == .right) @as(usize, 1) else all - 1) % all)) };
        },
        .up, .down => {
            const down = k.code == .down;
            switch (m.picked) {
                .choice => |c| try turn(m, c, down, ctx),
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
            if (m.picked == .past) m.picked = .nothing;
            return false;
        },
        else => return false,
    }
    ctx.markDirty();
    return true;
}

fn pastCount(m: *const Model) u8 {
    var n: u8 = 0;
    while (n < past_rows and m.sessions.recent(n) != null) n += 1;
    return n;
}

/// The next way of doing it, through the same command as the one that is typed.
fn turn(m: *Model, c: Choice, down: bool, ctx: *Ctx) Allocator.Error!void {
    const all = ways[@backingInt(c)];
    const now = current(m, c);
    const at = for (all, 0..) |w, i| {
        if (std.mem.eql(u8, w.value, now)) break i;
    } else all.len - 1;
    const next = all[(at + if (down) @as(usize, 1) else all.len - 1) % all.len].value;
    switch (c) {
        .tools => try chat_agents.handleSlashTui(m, .{ .allow = next }, ctx),
        .guard => try chat_agents.handleSlashTui(m, .{ .guard = next }, ctx),
        .effort => try chat_agents.handleSlashTui(m, .{ .reasoning = next }, ctx),
        .memory => try setPrivate(m, std.mem.eql(u8, next, "private"), ctx.io),
    }
    // The sentence says it already.
    if (m.toast_level != .err) m.toast_len = 0;
}

/// A session is private from its birth: another one takes the place of this empty one.
fn setPrivate(m: *Model, private: bool, io: std.Io) Allocator.Error!void {
    const st = m.state;
    if (m.enable_network) {
        const made = chat.createSession(m.gpa, io, st.endpoint, st.cwd, st.system, st.persona, st.model, private, st.plain, st.desktop_mode != null) orelse
            return m.setToast(.err, "The daemon refused it");
        defer m.gpa.free(made.id);
        defer m.gpa.free(made.branch);
        const guard = try m.gpa.dupe(u8, m.sandbox_badge.guardSlice());
        defer m.gpa.free(guard);
        m.leaveSession(io);
        try st.setSession(made.id, made.branch);
        st.fresh = true;
        const out = try chat_perms.execPermissionsSlash(m.gpa, io, st, &m.sandbox_badge, .guard, guard);
        if (out.system_body) |b| m.gpa.free(b);
    }
    st.private = private;
}

/// Opens the space whose name was clicked at the top.
pub fn spaceAt(col: u16) ?[]const u8 {
    var x: u16 = tui.layout.margin_x + 8;
    for (spaces) |s| {
        if (col >= x and col < x + s[0].len) return s[1];
        x += @as(u16, @intCast(s[0].len)) + 3;
    }
    return null;
}

/// Draws the start screen. Returns `false` when the window is too small for it.
pub fn render(p: *Page) bool {
    if (p.h < 12 or p.w < 44) return false;
    const m = p.m;
    const t = p.theme;
    const s = p.surf;
    const big = p.h > 26;
    p.starting = true;

    if (m.toast_len > 0) {
        p.header();
    } else {
        _ = s.putText(tui.layout.margin_x, 0, " CHAT ", t.selection);
        var x: u16 = tui.layout.margin_x + 8;
        for (spaces) |sp| {
            if (x + sp[0].len + 20 < p.edge) x += s.putText(x, 0, sp[0], t.muted) + 3;
        }
        p.right(p.edge, 0, if (m.telemetry.running_tasks > 0) "alt+a shows the agents" else "ctrl+p everything", t.muted);
    }

    var y: u16 = if (big) @max(4, p.h * 17 / 100) else if (p.h > 20) 3 else 2;
    const rows: u16 = if (big) 3 else 2;
    headline.title(&m.horizon.pictures, m.gpa, s, t, text_x, y, rows);
    y = sentence(p, y + rows + 1);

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

/// "tau uses every tool, asks first, …": returns the row of its last line.
fn sentence(p: *Page, first: u16) u16 {
    const m = p.m;
    const t = p.theme;
    const room = @min(p.w - 8, 66);
    var y = first;
    var x = text_x + p.surf.putText(text_x, y, "tau ", t.muted);
    const links = [ways.len][]const u8{ ", ", ", thinks ", " and ", "." };
    var under = t.text;
    under.attrs.underline = true;
    var picked: ?struct { u16, u16, u16 } = null;
    for (links, 0..) |link, i| {
        const c: Choice = @fromBackingInt(@intCast(i));
        const words = wordsOf(m, c);
        const n: u16 = @intCast(width(words));
        if (x + n > room) {
            y += 1;
            x = text_x;
        }
        _ = p.surf.putText(x, y, words, under);
        if (m.picked == .choice and m.picked.choice == c) picked = .{ x, y, n };
        x += n;
        x += p.surf.putText(x, y, link, t.muted);
    }
    if (picked) |at| headline.corners(&m.horizon.pictures, m.gpa, p.surf, t, at[0], at[1], at[2]);
    return y;
}

/// The model that will answer, and the folder it works in.
fn about(p: *Page, y: u16) void {
    const m = p.m;
    const t = p.theme;
    if (m.model_ui.isLoading()) return p.stripAt(y, text_x);
    const model = p.modelName();
    _ = p.surf.putText(text_x, y, if (model == null) "□" else "■", t.ink(if (model == null) .run else .done));
    var x = text_x + 2 + p.surf.putText(text_x + 2, y, model orelse "no model", t.soft);
    const hint: []const u8 = switch (m.picked) {
        .choice => "up and down change it",
        .past => "enter opens it",
        .nothing => if (model == null) "ctrl+x l loads one" else std.Io.Dir.path.basename(m.state.cwd),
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
    if (!m.enable_network or !(unused or st.private)) return;
    const path = m.gpa.print("/sessions/{s}", .{st.session_id}) catch return;
    defer m.gpa.free(path);
    var resp = http.requestJson(m.gpa, io, st.endpoint, "DELETE", path, null) catch |err| return log.debug("empty session kept: {t}", .{err});
    resp.deinit(m.gpa);
}

test "the sentence turns through real settings" {
    for (ways) |all| {
        try std.testing.expect(all.len >= 2);
        for (all, 0..) |a, n| for (all[n + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.value, b.value));
    }
    try std.testing.expectEqualStrings("open_sessions", spaceAt(12).?);
    try std.testing.expectEqualStrings("open_models", spaceAt(22).?);
    try std.testing.expectEqual(null, spaceAt(4));
}
