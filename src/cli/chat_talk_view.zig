//! The page of a conversation: the cloud that both voices shape in front of huge words, and under
//! it the words that are said. With the thread in sight, only the words.

const std = @import("std");
const tui = @import("tui");
const chat_doing = @import("chat_doing.zig");
const chat_spaces = @import("chat_spaces.zig");
const chat_start = @import("chat_start.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_view = @import("chat_tui_view.zig");
const lyrics = @import("lyrics.zig");

const Model = chat_tui.ChatTuiModel;
const Page = chat_tui_view.Page;
const Style = tui.style.Style;
const text_x = tui.layout.text_x;
const margin_x = tui.layout.margin_x;
const width = tui.unicode.displayWidth;

/// Rows of the words that are said.
const word_rows = 3;

/// Whether the cloud has the page. A small window keeps the thread.
pub fn isStage(m: *const Model, w: u16, h: u16) bool {
    return m.talking.isOn() and !chat_spaces.isOver(m) and m.talking.face != null and !m.talking.thread and w >= 44 and w < tui.layout.side_from and h >= 14;
}

/// Whether the cloud is somewhere on the screen: on the page, or in the panel beside it.
pub fn hasCloud(m: *const Model, w: u16, h: u16) bool {
    return isStage(m, w, h) or (m.talking.face != null and w >= tui.layout.side_from);
}

/// The cloud, from under the name of the thread to the first row taken at the bottom.
pub fn cloud(p: *Page) void {
    const f = p.m.talking.face orelse return;
    if (p.top < 7) return;
    f.render(p.surf.sub(.{ .x = 0, .y = p.head, .w = p.w, .h = p.top - 1 - p.head }), p.theme);
}

/// In the place of the line where one writes: what was heard, then what tau says. The settings
/// while one of them is picked.
pub fn words(p: *Page) void {
    const m = p.m;
    const t = &m.talking;
    p.top = p.h - 2 - word_rows;
    if (m.picked == .choice) {
        p.top = @max(2, p.h - 2 - @max(word_rows, chat_start.sentenceRows(p)));
        _ = chat_start.sentence(p, p.top);
        return;
    }
    const scene = chat_talk.sceneOf(m);
    if (t.answer.items.len > 0 and (t.at != null or t.heard.items.len == 0)) {
        const copy = m.gpa.dupe(u8, t.answer.items) catch return;
        defer m.gpa.free(copy);
        lyrics.bare(copy);
        const s = lyrics.sung(copy, t.at) orelse return;
        return say(p, copy[s.from..s.to], if (s.word) |w| w - s.from else null, scene == .speak);
    }
    if (t.agent) {
        _ = p.surf.putText(text_x, p.top, "An agent came back", p.theme.muted);
        return;
    }
    if (t.heard.items.len > 0) {
        _ = p.surf.putText(margin_x, p.top, "▄▄", p.theme.text);
        return say(p, t.heard.items, null, false);
    }
    const hint: []const u8 = switch (scene) {
        .wake => "One moment, tau wakes up",
        .mute => "tau hears nothing",
        .rest => "Hold space and speak",
        .hear => if (t.holding) "Speak, then let go" else "Speak, tau listens",
        .think, .speak, .ask => "",
    };
    _ = p.surf.putText(text_x, p.top, hint, p.theme.muted);
}

/// Writes `text` on the rows there are, the word at `at` in a block. The rest is brighter behind the
/// voice than in front of it.
fn say(p: *Page, text: []const u8, at: ?usize, lit: bool) void {
    const t = p.theme;
    const room = p.edge -| (text_x + 1);
    // The row of the word first: a long line goes up when the voice is past what is shown.
    var row: u16 = 0;
    var here: u16 = 0;
    var x: u16 = 0;
    var it: lyrics.Words = .{ .text = text };
    while (it.next()) |w| {
        x = place(&row, x, room, text[w.from..w.to]);
        if (at == null or w.from <= at.?) here = row;
    }
    const skip = if (at == null) 0 else (here + 1) -| word_rows;
    row = 0;
    x = 0;
    it = .{ .text = text };
    while (it.next()) |w| {
        const word = text[w.from..w.to];
        x = place(&row, x, room, word);
        if (row < skip) continue;
        if (row - skip >= word_rows) return;
        const y = p.top + row - skip;
        const from = text_x + x - @as(u16, @intCast(@min(x, width(word))));
        const cut = tui.unicode.truncateToWidth(word, room).slice;
        const now = lit and at != null and w.from == at.?;
        const st: Style = if (now) t.fill(.write) else if (at == null or w.from <= at.?) t.text else t.muted;
        _ = p.surf.putText(from, y, cut, st);
    }
}

/// The column after `word`, on this row or on the next one.
fn place(row: *u16, x: u16, room: u16, word: []const u8) u16 {
    const n: u16 = @intCast(@min(room, width(word)));
    if (x == 0) return n;
    if (x + 1 + n <= room) return x + 1 + n;
    row.* += 1;
    return n;
}

/// What goes on, on a solid block, and the keys: the row under the line.
pub fn state(p: *Page, y: u16, end: u16) void {
    const m = p.m;
    const t = p.theme;
    const talking = &m.talking;
    const scene = chat_talk.sceneOf(m);
    var d: chat_doing.Doing = undefined;
    var said: [160]u8 = undefined;
    const word: []const u8, const st: Style = switch (scene) {
        .wake => .{ " WAKE ", t.fill(.think) },
        .rest => .{ " READY ", t.selection },
        .hear => .{ " LISTEN ", t.selection },
        .think => if (m.streaming) blk: {
            chat_doing.now(m, &d);
            const far = d.farSlice();
            break :blk .{ std.mem.print(&said, " {s}{s}{s} ", .{ tui.unicode.truncateToWidth(d.text, 40).slice, if (far.len > 0) "  " else "", far }) catch " THINK ", t.fill(d.kind.hue()) };
        } else .{ " THINK ", t.fill(.think) },
        .speak => .{ " SPEAK ", t.fill(.write) },
        .mute => .{ " MUTED ", t.fill(.bad) },
        .ask => .{ " ALLOW? ", t.fill(.ask) },
    };
    var x = text_x + p.surf.putText(text_x, y, word, st) + 2;
    if (talking.sees) x += p.surf.putText(x, y, " SEES YOUR SCREEN ", t.fill(.ask)) + 2;
    var buf: [120]u8 = undefined;
    if (chat_talk.trouble(m, &buf)) |why|
        x += p.surf.putText(x, y, tui.unicode.truncateToWidth(why, end -| x).slice, t.ink(.ask)) + 3;
    const picked = m.picked == .choice;
    const busy = scene == .speak or scene == .think;
    const keys = if (chat_spaces.isOver(m)) [_][]const u8{ p.keys, "ctrl+o ends the talk", "", "", "", "" } else if (picked) [_][]const u8{
        if (m.menu.open) "enter takes it" else "enter shows all it can be",
        if (m.menu.open) "esc closes" else "tab goes to the next one",
        "",
        "",
        "",
        "",
    } else [_][]const u8{
        if (busy) "esc quiets it" else if (talking.hands) "" else if (talking.holding) "let go when done" else "hold space",
        "ctrl+o ends",
        if (talking.muted) "m hears again" else "m mutes",
        if (p.isWide() or talking.face == null) "" else if (talking.thread) "t the cloud" else "t the thread",
        "tab changes it",
        if (busy) "" else "r says it again",
    };
    for (keys) |k| {
        if (k.len == 0) continue;
        if (x + k.len > end) return;
        x += p.surf.putText(x, y, k, t.muted) + 3;
    }
}
