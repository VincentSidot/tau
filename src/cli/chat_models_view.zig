//! How the space of the models is drawn: the card as squares, the memory of the computer, the last
//! minute and what moved, and the list of those who can be there. In a wide window the list is on
//! the left; else it is under the card, and what has no room leaves: the memory first, then the minute.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_card = @import("chat_card.zig");
const chat_family = @import("chat_family.zig");
const chat_models_space = @import("chat_models_space.zig");
const chat_tui_view = @import("chat_tui_view.zig");

const squares = tui.widgets.squares;
const Page = chat_tui_view.Page;
const Rect = tui.buffer.Rect;
const Style = tui.style.Style;
const margin_x = tui.layout.margin_x;
const text_x = tui.layout.text_x;
const width = tui.unicode.displayWidth;
const clip = tui.unicode.truncateToWidth;

/// Columns the panel of the card needs, its border and its margins included.
const panel_cols = 76;
/// Widest list: a name and what is said of it stay close.
const list_cols = 78;
/// Rows of the memory and of the last minute, with their title and the empty row after them.
const memory_rows = 4;
const film_rows = 6;
const again = "Looking again every few seconds";

/// Draws the space between the names at the top and the line.
pub fn render(p: *Page) void {
    const m = p.m;
    const s = &m.models;
    s.hits_len = 0;
    s.list_at = .empty;
    s.card_at = .empty;
    s.row_at = .empty;
    s.card_step = 0;
    const over = m.palette.open or m.leader_pending;
    if (over) {
        if (m.palette.open) p.writing();
        p.drawers();
    } else p.keys = keys(p);
    const first: u16 = if (p.airy) 2 else 1;
    const note_y = p.top - 1;
    const end = note_y - @intFromBool(p.airy);
    if (end <= first) return;
    if (p.isWide()) {
        const cols = @min(p.cols, p.w - panel_cols);
        list(p, .{ .x = 0, .y = first, .w = @min(cols - 2, text_x + list_cols), .h = end - first });
        for (first..end) |y| p.surf.putChar(cols, @intCast(y), '│', p.theme.border);
        panel(p, .{ .x = cols + 3, .y = first, .w = p.far - (cols + 3), .h = end - first });
    } else {
        const at: Rect = .{ .x = text_x, .y = first, .w = p.far -| text_x, .h = end - first };
        var y = first + card(p, at, true);
        const left = end -| (y + rowsOf(m, false));
        if (left >= film_rows) {
            if (left >= film_rows + memory_rows) y += memory(p, .{ .x = at.x, .y = y, .w = at.w, .h = memory_rows });
            y += film(p, .{ .x = at.x, .y = y, .w = at.w, .h = film_rows });
        }
        if (y < end) list(p, .{ .x = 0, .y = y, .w = @min(p.far, text_x + list_cols), .h = end - y });
    }
    if (over) return;
    if (m.dictate.isOn()) p.hearing(note_y) else note(p, note_y);
    var room: chat_models_space.Room = undefined;
    // It stays over the line and the keys.
    if (s.menu.open) s.menu.render(p.surf.sub(.{ .x = 0, .y = 0, .w = p.w, .h = p.top }), p.theme, if (s.asks == .preset) s.sum_at else s.row_at, chat_models_space.choices(m, &room));
}

/// The card, the memory, the last minute and what moved, one under the other.
fn panel(p: *Page, at: Rect) void {
    var y = at.y + card(p, at, false);
    const end = at.y + at.h;
    const moved_rows = 6;
    const left = end -| y;
    if (left >= memory_rows + film_rows + moved_rows) y += memory(p, .{ .x = at.x, .y = y, .w = at.w, .h = memory_rows });
    if (end -| y >= film_rows + moved_rows) y += film(p, .{ .x = at.x, .y = y, .w = at.w, .h = film_rows });
    if (end -| y < 2) return;
    _ = p.surf.putText(at.x, y, "What just moved", p.theme.soft);
    y += 1;
    const lines = p.m.models.card.moved();
    if (lines.len == 0) _ = p.surf.putText(at.x, y, "Everyone is in place", p.theme.muted);
    for (lines[0..@min(lines.len, end - y)], 0..) |*l, i| {
        l.of.mark(p.surf, at.x, y, p.theme, .card, false);
        _ = p.surf.putText(at.x + 2, y, clip(l.text.text(), at.w -| 2).slice, if (i == 0) p.theme.text else p.theme.muted);
        y += 1;
    }
}

/// A figure, then what it is of. Returns the first free column.
fn sum(p: *Page, x: u16, y: u16, comptime fmt: []const u8, figure: f64, rest: []const u8) u16 {
    var buf: [16]u8 = undefined;
    const n = x + p.surf.putText(x, y, std.mem.print(&buf, fmt, .{figure}) catch "", p.theme.accent);
    return n + p.surf.putText(n, y, rest, p.theme.soft);
}

/// The card: how full it is, its squares, and its limit. With `last`, what moved last is there too.
/// Returns the rows it took, the empty one after it included.
fn card(p: *Page, at: Rect, last: bool) u16 {
    const m = p.m;
    const s = &m.models;
    const t = p.theme;
    s.sum_at = .{ .x = at.x, .y = at.y, .w = 4, .h = 1 };
    const look = if (s.card.look) |*l| l else {
        const why = s.card.lost orelse {
            _ = p.surf.putText(at.x, at.y, "Asking the card", t.muted);
            return 2;
        };
        _ = p.surf.putText(at.x, at.y, clip(why.words(), at.w).slice, t.text);
        if (at.h < 6) return 2;
        _ = p.surf.putText(at.x, at.y + 1, clip(again, at.w).slice, t.muted);
        return 3;
    };
    var buf: [64]u8 = undefined;
    if (s.card.lost) |why| {
        const n = at.x + p.surf.putText(at.x, at.y, clip(why.words(), at.w).slice, t.text) + 2;
        if (n + again.len <= at.x + at.w) _ = p.surf.putText(n, at.y, again, t.muted);
    } else {
        const rest = std.mem.print(&buf, " of {d:.0} GB on the card", .{chat_card.gib(look.total_mib)}) catch "";
        const n = sum(p, at.x, at.y, "{d:.1}", chat_card.gib(look.used_mib), rest);
        const lines = s.card.moved();
        if (last and lines.len > 0) {
            const words = lines[0].text.text();
            const x = (at.x + at.w) -| @as(u16, @intCast(width(words)));
            if (x >= n + 4) {
                lines[0].of.mark(p.surf, x - 2, at.y, t, .card, false);
                _ = p.surf.putText(x, at.y, words, t.muted);
            }
        }
    }
    if (at.h < 5) return 1;
    s.card_step = if (at.w >= 71) 3 else if (at.w >= 47) 2 else 1;
    s.card_rows = if (at.h >= 9) 4 else 2;
    var parts: chat_card.Parts = undefined;
    var sq = s.squaresOf(look, &parts);
    if (m.isMoving() and s.card.lost == null) sq.frame = m.frame;
    const chosen = slotOn(p);
    if (chosen) |i| {
        const o = &look.slots()[i];
        if (o.isHere() or o.inMemory() > 0) sq.lit = i + 1;
    }
    if (s.card.lost != null) sq.lit = parts.len;
    const y = at.y + 1 + @intFromBool(p.airy);
    const place: Rect = .{ .x = at.x, .y = y, .w = sq.width(), .h = sq.rows };
    sq.render(p.surf.sub(place), t);
    s.card_at = chat_models_space.onScreen(p.surf, place);
    const under = y + sq.rows;
    s.sum_at.y = under;
    const used = legend(p, look, chosen, at.x, under, at.w);
    limit(p, &sq, at.x, under, used);
    return under + 2 - at.y;
}

/// Who the bright squares are, or the other programs. Returns the columns it took.
fn legend(p: *Page, look: *const chat_card.Look, chosen: ?usize, x: u16, y: u16, w: u16) u16 {
    if (look.len == 0) return p.surf.putText(x, y, clip(chat_card.Lost.nobody.words(), w).slice, p.theme.soft);
    var size: [16]u8 = undefined;
    var buf: [128]u8 = undefined;
    const words = if (chosen) |i| words: {
        const o = &look.slots()[i];
        const here = o.isHere();
        o.of().mark(p.surf, x, y, p.theme, if (here) .card else if (o.inMemory() > 0) .memory else .disk, false);
        const what = if (here) chat_card.sizeText(&size, o.vram_mib) else "not on the card";
        break :words std.mem.print(&buf, "{s}, {s}", .{ o.name(), what }) catch "";
    } else words: {
        if (look.other_mib == 0) return 0;
        (squares.Owner{}).mark(p.surf, x, y, p.theme, .card, false);
        break :words std.mem.print(&buf, "Other apps {s}", .{chat_card.sizeText(&size, look.other_mib)}) catch "";
    };
    return 2 + p.surf.putText(x + 2, y, clip(words, w -| 2).slice, p.theme.soft);
}

/// Where the card stops, under its squares, as much of it as there is room for after `used` columns.
fn limit(p: *Page, sq: *const squares.Squares, x: u16, y: u16, used: u16) void {
    const s = &p.m.models;
    const mib = s.limitNow();
    if (mib == 0) return;
    const col = sq.columnOf(mib);
    if (col < used + 1) return;
    p.surf.putChar(x + col, y, '▲', p.theme.text);
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "limit ", "" }) |word| {
        const words = std.mem.print(&buf, "{s}{d:.1} GB ", .{ word, chat_card.gib(mib) }) catch return;
        if (words.len + used + 2 > col) continue;
        _ = p.surf.putText(x + col - @as(u16, @intCast(words.len)), y, words, if (s.limit == null) p.theme.muted else p.theme.text);
        return;
    }
}

/// The memory of the computer, on two rows of squares. Returns the rows it took.
fn memory(p: *Page, at: Rect) u16 {
    const s = &p.m.models;
    const look = if (s.card.look) |*l| l else return 0;
    if (look.ram_total_mib == 0) return 0;
    var buf: [48]u8 = undefined;
    _ = sum(p, at.x, at.y, "{d:.0}", chat_card.gib(look.ram_used_mib), std.mem.print(&buf, " of {d:.0} GB in memory", .{chat_card.gib(look.ram_total_mib)}) catch "");
    var parts: chat_card.Parts = undefined;
    const lost = s.card.lost != null;
    var sq: squares.Squares = .{ .parts = look.memory(&parts), .total = look.ram_total_mib, .cols = 36, .rows = 2, .step = if (at.w >= 71) 2 else 1, .by_row = true };
    if (slotOn(p)) |i| {
        if (look.slots()[i].isHere() or look.slots()[i].inMemory() > 0) sq.lit = i;
    }
    if (lost) sq.lit = parts.len;
    sq.render(p.surf.sub(.{ .x = at.x, .y = at.y + 1, .w = at.w, .h = 2 }), p.theme);
    return memory_rows;
}

/// The last minute of the card. Returns the rows it took.
fn film(p: *Page, at: Rect) u16 {
    const s = &p.m.models;
    const look = if (s.card.look) |*l| l else return 0;
    _ = p.surf.putText(at.x, at.y, "The last minute", p.theme.soft);
    const f: squares.Film = .{ .history = &s.card.history, .total = look.total_mib };
    f.render(p.surf.sub(.{ .x = at.x, .y = at.y + 1, .w = @min(at.w, squares.History.cols), .h = 4 }), p.theme);
    return film_rows;
}

/// The one of the card one is on.
fn slotOn(p: *const Page) ?usize {
    const s = &p.m.models;
    const before = p.m.model_ui.families().len;
    return if (s.row >= before and s.row < chat_models_space.count(p.m)) s.row - before else null;
}

// ---- the list

/// One line of the list.
const Line = union(enum) { blank, title: []const u8, words: []const u8, row: usize };

/// The lines one after the other: titles stand over those that go together.
const Lines = struct {
    m: *const chat_tui_view.Model,
    /// An empty line before each title.
    airy: bool,
    i: usize = 0,
    group: ?chat_card.Group = null,
    state: enum { start, models, title, rows } = .start,

    fn next(self: *Lines) ?Line {
        const all = self.m.model_ui.families();
        switch (self.state) {
            .start => {
                self.state = .models;
                return .{ .title = "Chat model" };
            },
            .models => {
                if (self.i < all.len) {
                    defer self.i += 1;
                    return .{ .row = self.i };
                }
                self.state = .rows;
                if (all.len == 0) return .{ .words = if (self.m.model_ui.snapshot) |*snap| (if (snap.lost) chat_card.Lost.tau.words() else "tau knows no model") else "Asking tau" };
            },
            .title => {
                self.state = .rows;
                return .{ .title = self.group.?.title() };
            },
            .rows => {},
        }
        const slots = chat_models_space.slots(self.m);
        const n = self.i - all.len;
        if (n >= slots.len) return null;
        const group = slots[n].group();
        if (self.group != group) {
            self.group = group;
            self.state = .title;
            return if (self.airy) .blank else self.next();
        }
        self.i += 1;
        return .{ .row = self.i - 1 };
    }
};

/// Lines of the whole list.
fn rowsOf(m: *const chat_tui_view.Model, airy: bool) u16 {
    var it: Lines = .{ .m = m, .airy = airy };
    var n: u16 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// The list, from the first column to the one before `at.w`; it follows the chosen row.
fn list(p: *Page, at: Rect) void {
    const m = p.m;
    const s = &m.models;
    const t = p.theme;
    s.list_at = chat_models_space.onScreen(p.surf, at);
    const airy = rowsOf(m, true) <= at.h;
    const all = rowsOf(m, airy);
    var it: Lines = .{ .m = m, .airy = airy };
    var n: usize = 0;
    var titled = true;
    while (it.next()) |l| : (n += 1) {
        if (l == .row and l.row == s.row) break;
        titled = l == .title;
    }
    // The title over the chosen row is seen with it.
    const top = if (titled and at.h > 1) n -| 1 else n;
    s.first = @min(s.first, all -| at.h);
    if (n < all) {
        if (top < s.first) s.first = top;
        if (n >= s.first + at.h) s.first = n + 1 - at.h;
    }
    it = .{ .m = m, .airy = airy };
    n = 0;
    while (it.next()) |l| : (n += 1) {
        if (n < s.first) continue;
        if (n >= s.first + at.h) break;
        const y = at.y + @as(u16, @intCast(n - s.first));
        switch (l) {
            .blank => {},
            .title => |w| _ = p.surf.putText(text_x, y, w, t.muted),
            .words => |w| _ = p.surf.putText(text_x, y, w, t.soft),
            .row => |i| row(p, i, y, at.w),
        }
    }
    if (s.first > 0) p.surf.putChar(at.w, at.y, '▲', t.muted);
    if (s.first + at.h < all) p.surf.putChar(at.w, at.y + at.h - 1, '▼', t.muted);
}

/// The inks of a row: the chosen one stands on a bar.
const Ink = struct {
    on: bool,
    name: Style,
    text: Style,
    quiet: Style,

    fn of(p: *const Page, on: bool) Ink {
        const t = p.theme;
        if (!on) return .{ .on = false, .name = t.accent, .text = t.text, .quiet = t.muted };
        var plain = t.selection;
        plain.attrs.bold = false;
        return .{ .on = true, .name = t.selection, .text = t.selection, .quiet = plain };
    }
};

fn row(p: *Page, i: usize, y: u16, edge: u16) void {
    const m = p.m;
    const s = &m.models;
    const on = i == s.row;
    const ink: Ink = .of(p, on);
    const at: Rect = .{ .x = margin_x - 1, .y = y, .w = edge -| (margin_x - 1), .h = 1 };
    if (on) {
        p.surf.fill(at, ' ', p.theme.selection);
        s.row_at = .{ .x = text_x, .y = y, .w = 4, .h = 1 };
    }
    s.hit(p.surf, at, i, null);
    switch (chat_models_space.rowAt(m, i) orelse return) {
        .family => |f| family(p, f, i, y, edge, &ink),
        .slot => |o| slot(p, o, y, edge, &ink),
    }
}

fn slot(p: *Page, o: *const chat_card.Slot, y: u16, edge: u16, ink: *const Ink) void {
    const t = p.theme;
    const here = o.isHere();
    o.of().mark(p.surf, margin_x, y, t, if (here) .card else if (o.inMemory() > 0) .memory else .disk, ink.on);
    var buf: [16]u8 = undefined;
    const size = chat_card.sizeText(&buf, if (here) o.vram_mib else o.ram_mib);
    const size_w: u16 = @intCast(size.len);
    if (edge < text_x + size_w + 2) return;
    _ = p.surf.putText(edge - 1 - size_w, y, size, if (here) ink.text else ink.quiet);
    const room = edge - 1 - size_w - @as(u16, if (size_w > 0) 2 else 0) - text_x;
    const name_w = p.surf.putText(text_x, y, clip(o.name(), room).slice, ink.name);
    const x = @max(text_x + name_w + 2, edge -| 29);
    var time: [24]u8 = undefined;
    var said: [40]u8 = undefined;
    const where = std.mem.print(&said, "{s}{s}", .{ if (o.mode == .pinned) "pinned, " else "", o.where(&time) }) catch "";
    _ = p.surf.putText(x, y, clip(where, (text_x + room) -| x).slice, if (o.busy) ink.text else ink.quiet);
}

fn family(p: *Page, f: *const chat_family.Family, i: usize, y: u16, edge: u16, ink: *const Ink) void {
    const m = p.m;
    const t = p.theme;
    const active = f.find(chat_models_space.active(m));
    const coming = f.find(chat_models_space.coming(m));
    chat_card.model_owner.mark(p.surf, margin_x, y, t, if (active != null) .card else .disk, ink.on);
    const picked: ?u8 = if (ink.on) chat_models_space.versionOf(m, f) else null;
    const end = edge -| 1;

    var buf: [96]u8 = undefined;
    const state: []const u8 = if (coming) |v| state: {
        const name = if (f.variants.len > 1) f.variants[v].name else "";
        const link: []const u8 = if (name.len > 0) ", " else "";
        if (!m.model_ui.isLoading()) break :state std.mem.print(&buf, "{s}{s}coming in", .{ name, link }) catch "coming in";
        const since: u64 = @intCast(@max(0, @divTrunc(m.now_ms - m.model_ui.loading_since_ms, 1000)));
        break :state std.mem.print(&buf, "{s}{s}coming in, {d} s", .{ name, link, since }) catch "coming in";
    } else if (active != null and chat_models_space.isFreeing(m)) "leaving" else "";
    if (state.len > 0) {
        const n: u16 = @intCast(width(state));
        const x = end -| n;
        title(p, f, y, x -| 4, ink);
        if (!m.blink()) p.surf.putChar(x -| 2, y, '□', if (ink.on) ink.text else t.ink(.write));
        _ = p.surf.putText(x, y, state, ink.text);
        return;
    }

    var all_w: u16 = 0;
    for (f.variants, 0..) |*v, n| all_w += versionCols(v.name, isAt(active, n)) + @as(u16, if (n > 0) 1 else 0);
    // The versions have a cell of the block on each side.
    const whole = all_w + text_x + @as(u16, @intCast(width(f.name))) + 2 <= end;
    if (f.variants.len > 1 and !whole) {
        const v = picked orelse active orelse 0;
        const n: u16 = @intCast(width(f.variants[v].name));
        const x = end -| (n + 4);
        title(p, f, y, x -| 2, ink);
        _ = p.surf.putText(x, y, "‹", ink.quiet);
        _ = p.surf.putText(x + 2, y, f.variants[v].name, if (isAt(active, v)) ink.text else ink.quiet);
        _ = p.surf.putText(x + n + 3, y, "›", ink.quiet);
        return;
    }
    var x = end -| all_w;
    title(p, f, y, x -| 1, ink);
    for (f.variants, 0..) |*v, n| {
        const here = isAt(active, n);
        const cols = versionCols(v.name, here);
        // On the bar, the one that enter takes is a hole in it.
        const hole = isAt(picked, n) and f.variants.len > 1;
        const st = if (hole) t.accent else if (here) ink.text else ink.quiet;
        if (hole) p.surf.fill(.{ .x = x, .y = y, .w = cols, .h = 1 }, ' ', t.text);
        if (here) p.surf.putChar(x + 1, y, '■', if (ink.on and !hole) ink.text else t.ink(.write));
        _ = p.surf.putText(x + 1 + @as(u16, if (here) 2 else 0), y, v.name, st);
        p.m.models.hit(p.surf, .{ .x = x, .y = y, .w = cols, .h = 1 }, i, @intCast(n));
        x += cols + 1;
    }
}

fn isAt(place: ?u8, n: usize) bool {
    return if (place) |v| v == n else false;
}

fn versionCols(name: []const u8, here: bool) u16 {
    return @as(u16, @intCast(width(name))) + if (here) @as(u16, 4) else 2;
}

/// The name of a family and its size, up to `edge`.
fn title(p: *Page, f: *const chat_family.Family, y: u16, edge: u16, ink: *const Ink) void {
    const x = text_x + p.surf.putText(text_x, y, clip(f.name, edge -| text_x).slice, ink.name) + 1;
    if (x + f.size.len <= edge) _ = p.surf.putText(x, y, f.size, ink.quiet);
}

// ---- under the list

/// What the chosen row is, and whether what runs is stopped for it.
fn note(p: *Page, y: u16) void {
    const m = p.m;
    var buf: [160]u8 = undefined;
    const words = switch (chat_models_space.rowAt(m, m.models.row) orelse return) {
        .slot => |o| o.hint(),
        .family => |f| about(f, &f.variants[chat_models_space.versionOf(m, f)], &buf),
    };
    var end = p.far;
    if (m.models.force) {
        const forced = "even if busy";
        end -|= forced.len;
        _ = p.surf.putText(end, y, forced, p.theme.ink(.run));
        end -|= 2;
    }
    _ = p.surf.putText(text_x, y, clip(words, end -| text_x).slice, p.theme.soft);
}

fn about(f: *const chat_family.Family, v: *const chat_family.Variant, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var tokens: [20]u8 = undefined;
    write: {
        if (v.fast > 0) w.print("{d} to {d} tokens a second", .{ v.slow, v.fast }) catch break :write;
        if (v.vision) w.print("{s}sees pictures", .{if (w.end > 0) ", " else ""}) catch break :write;
        if (f.ctx > 0) w.print("{s}remembers {s} tokens", .{ if (w.end > 0) ", " else "", protocol.fmt.formatTokensCompact(&tokens, f.ctx) }) catch break :write;
    }
    const out = w.buffered();
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// The keys there is room for: those that matter least leave first.
fn keys(p: *Page) []const u8 {
    const m = p.m;
    const s = &m.models;
    if (s.menu.open) return "enter takes it   esc goes back";
    const on = chat_models_space.rowAt(m, s.row);
    const many = if (on) |r| r == .family and r.family.variants.len > 1 else false;
    const enter: [2][]const u8 = if (on) |r| switch (r) {
        .family => .{ "enter loads it", "enter loads" },
        .slot => |o| if (o.group() == .chat) .{ "", "" } else .{ "enter says when", "enter when" },
    } else .{ "", "" };
    const seen = s.card.look != null;
    const loaded = chat_models_space.active(m).len > 0;
    // As they are read, long and short; the lowest rank stays the longest.
    const Key = struct { words: [2][]const u8, rank: u8, on: bool = true };
    const all = [_]Key{
        .{ .words = enter, .rank = 1 },
        .{ .words = .{ "← → version", "←→ version" }, .rank = 2, .on = many },
        .{ .words = .{ "+ - limit", "+- limit" }, .rank = 4, .on = seen },
        .{ .words = .{ "p presets", "p presets" }, .rank = 5, .on = seen },
        .{ .words = .{ "u frees it", "u frees" }, .rank = 3, .on = loaded },
        .{ .words = if (s.force) .{ "f only if idle", "f if idle" } else .{ "f even if busy", "f if busy" }, .rank = 6 },
        .{ .words = .{ "esc closes", "esc" }, .rank = 0 },
    };
    const room = p.far -| (tui.widgets.horizon.ball_cols + text_x);
    var ranks = all.len;
    var short = false;
    // All of them in long, then in short, then fewer.
    while (ranks > 0) : ({
        ranks -= @intFromBool(short);
        short = true;
    }) {
        var w: std.Io.Writer = .fixed(&s.keys_buf);
        for (all) |k| {
            const words = k.words[@intFromBool(short)];
            if (!k.on or words.len == 0 or k.rank >= ranks) continue;
            w.print("{s}{s}", .{ if (w.end > 0) "   " else "", words }) catch return "esc";
        }
        if (width(w.buffered()) <= room) return w.buffered();
    }
    return "";
}
