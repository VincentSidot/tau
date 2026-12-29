//! The list that opens under a word one can change: every value, the one in use marked, and
//! where it makes sense a number of one's own. Long lists are searched by typing.

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const input = @import("../input.zig");
const drawer = @import("drawer.zig");

const Rect = buffer.Rect;

/// Lists longer than this are searched by typing.
const long = 8;
/// Rows shown at once, at most.
const max_rows = 12;
const max_name = 40;

/// One value. `on`: it is the one in use; `coming`: it is on its way. `note` is said under the
/// list while the value is the chosen one.
pub const Option = struct {
    name: []const u8,
    hint: []const u8 = "",
    note: []const u8 = "",
    on: bool = false,
    coming: bool = false,
    /// It goes on and off by itself, and the list stays.
    many: bool = false,
    /// The list stays, for what comes under it.
    stays: bool = false,
    /// It cannot be taken now: its hint says why.
    no: bool = false,
    /// The name of those that follow. One cannot stop on it.
    title: bool = false,
    /// Left and right change how much of it there is.
    turns: bool = false,
};

/// The numbers one may type.
pub const Number = struct { min: u32, max: u32 };

/// What can be chosen, made again for each key and each frame.
pub const Choices = struct {
    options: []const Option,
    number: ?Number = null,
    /// What one may type, when who opened the list looks for it: the options are then the answer.
    free: []const u8 = "",
    /// Letters are keys of who opened it: `/` comes before what is searched.
    letters: bool = false,
    /// Said when there is no option at all.
    empty: []const u8 = "",

    fn searched(self: Choices) bool {
        return self.free.len == 0 and self.number == null and self.options.len > long;
    }

    /// The row where one types, or where the note is.
    fn foot(self: Choices) u16 {
        for (self.options) |o| if (o.note.len > 0) return 1;
        return @intFromBool(self.free.len > 0 or self.number != null or self.searched());
    }
};

/// What a key did.
pub const Outcome = union(enum) {
    none,
    closed,
    /// The option with this place in `Choices.options`.
    take: usize,
    number: u32,
    /// Not this option, but what is in it.
    into: usize,
    typed,
    /// More of this option, or less.
    turn: struct { i: usize, more: bool },
};

/// The list and what is written in it.
pub const Dropdown = struct {
    open: bool = false,
    /// Row chosen, among those that match.
    selected: usize = 0,
    typed: drawer.Query = .{},
    /// The number was out of its limits.
    refused: bool = false,
    /// `/` was pressed: letters search.
    finding: bool = false,
    /// First option on the screen, and where the options are drawn.
    first: usize = 0,
    rows: Rect = .empty,

    /// Opens it on the value in use.
    pub fn show(self: *Dropdown, choices: Choices) void {
        self.* = .{ .open = true };
        for (choices.options, 0..) |o, i| if (o.on and !o.many) {
            self.selected = i;
        };
    }

    /// The options that match, one after the other.
    fn at(self: *const Dropdown, choices: Choices, n: usize) ?usize {
        const q = if (choices.searched()) self.typed.text() else "";
        var left = n;
        for (choices.options, 0..) |o, i| {
            if (q.len > 0 and o.title) continue;
            if (q.len > 0 and std.ascii.findIgnoreCase(o.name, q) == null and std.ascii.findIgnoreCase(o.hint, q) == null) continue;
            if (left == 0) return i;
            left -= 1;
        }
        return null;
    }

    fn count(self: *const Dropdown, choices: Choices) usize {
        var n: usize = 0;
        while (self.at(choices, n) != null) n += 1;
        return n;
    }

    /// Keys while it is open: it takes them all.
    pub fn handleKey(self: *Dropdown, choices: Choices, k: input.KeyEvent) Outcome {
        const n = self.count(choices);
        switch (k.code) {
            .escape => {
                if (!self.finding) return self.close(.closed);
                self.finding = false;
                self.typed.len = 0;
            },
            .up, .down => {
                // What is searched stays while one walks in what was found.
                if (choices.number != null) self.typed.len = 0;
                self.refused = false;
                for (0..n) |_| {
                    self.selected = (self.selected + if (k.code == .down) @as(usize, 1) else n - 1) % n;
                    if (!choices.options[self.at(choices, self.selected).?].title) break;
                }
            },
            .home => self.selected = 0,
            .end => self.selected = n -| 1,
            .enter => {
                const free = choices.number orelse return self.takeRow(choices, self.selected);
                if (self.typed.len == 0) return self.takeRow(choices, self.selected);
                const v = std.fmt.parseInt(u32, self.typed.text(), 10) catch free.max +| 1;
                if (v >= free.min and v <= free.max) return self.close(.{ .number = v });
                self.refused = true;
            },
            .char => |c| {
                if (c == ' ' and self.typed.len == 0 and k.mods.eql(.none)) {
                    if (self.at(choices, self.selected)) |i| if (choices.options[i].many) return self.takeRow(choices, self.selected);
                }
                const digit = c >= '0' and c <= '9';
                if (k.isCtrlC()) return self.close(.closed);
                if (choices.letters and !self.finding) {
                    self.finding = c == '/' and choices.searched();
                    return .none;
                }
                const wanted = if (choices.number != null) digit and self.typed.len < 9 else choices.free.len > 0 or choices.searched();
                if (wanted or k.mods.ctrl) return self.write(choices, k);
            },
            .backspace => return self.write(choices, k),
            .left, .right => if (choices.free.len > 0) {
                if (k.code == .right) if (self.at(choices, self.selected)) |i| return .{ .into = i };
            } else if (self.at(choices, self.selected)) |i| {
                if (choices.options[i].turns) return .{ .turn = .{ .i = i, .more = k.code == .right } };
            },
            .tab => if (choices.free.len > 0) if (self.at(choices, self.selected)) |i| return .{ .into = i },
            else => {},
        }
        return .none;
    }

    fn write(self: *Dropdown, choices: Choices, k: input.KeyEvent) Outcome {
        self.refused = false;
        if (choices.number == null) self.selected = 0;
        return if (self.typed.handleKey(k) and choices.free.len > 0) .typed else .none;
    }

    fn takeRow(self: *Dropdown, choices: Choices, row: usize) Outcome {
        const i = self.at(choices, row) orelse return .none;
        const o = choices.options[i];
        if (o.title or o.no) return .none;
        if (!o.many and !o.stays) return self.close(.{ .take = i });
        self.selected = row;
        return .{ .take = i };
    }

    fn close(self: *Dropdown, out: Outcome) Outcome {
        self.open = false;
        return out;
    }

    /// A press at (`col`, `row`): on an option it takes it, elsewhere it closes.
    pub fn press(self: *Dropdown, choices: Choices, col: u16, row: u16) Outcome {
        const r = self.rows;
        if (row < r.y or row >= r.y +| r.h or col < r.x or col >= r.x +| r.w) return self.close(.closed);
        return self.takeRow(choices, self.first + (row - r.y));
    }

    /// Goes `n` options up or down without turning around.
    pub fn scroll(self: *Dropdown, choices: Choices, down: bool) void {
        const was = self.selected;
        self.selected = if (down) @min(was + 1, self.count(choices) -| 1) else was -| 1;
        const i = self.at(choices, self.selected) orelse return;
        if (choices.options[i].title) self.selected = if (down) self.selected + 1 else self.selected -| 1;
    }

    /// Rows of the list when it has all the room it wants.
    pub fn height(self: *const Dropdown, choices: Choices) u16 {
        return @as(u16, @intCast(@min(@max(self.count(choices), 1), max_rows))) + choices.foot() + 2;
    }

    /// Draws it under `word`, or above it when there is more room there.
    pub fn render(self: *Dropdown, surf: buffer.Surface, theme: style.Theme, word: Rect, choices: Choices) void {
        const total = self.count(choices);
        const foot = choices.foot();
        var name_w: u16 = 0;
        var hint_w: u16 = 0;
        for (choices.options) |o| {
            name_w = @max(name_w, @min(max_name, @as(u16, @intCast(unicode.displayWidth(o.name)))));
            hint_w = @max(hint_w, @as(u16, @intCast(unicode.displayWidth(o.hint))));
        }
        if (choices.options.len == 0) name_w = @intCast(unicode.displayWidth(choices.empty));
        const inner = @max(name_w + 5 + if (hint_w > 0) hint_w + 2 else 0, if (foot > 0) @as(u16, 30) else 0);
        const w = @min(inner + 2, surf.width());
        const x = @min(word.x -| 4, surf.width() - w);

        const want = self.height(choices);
        const below = surf.height() -| (word.y + 1);
        const up = want > below and word.y > below;
        const h = @min(want, if (up) word.y else below);
        if (h < 3 + foot or w < 12) return;
        const y = if (up) word.y - h else word.y + 1;
        const box: Rect = .{ .x = x, .y = y, .w = w, .h = h };
        surf.occludeImages(box);
        surf.setCursor(0, 0, false);
        surf.fill(box, ' ', theme.panel_bg);
        surf.drawBox(box, .single, theme.border, "", theme.border);

        const vis: usize = h - 2 - foot;
        self.selected = @min(self.selected, total -| 1);
        self.first = @min(self.first, total -| vis);
        if (self.selected < self.first) self.first = self.selected;
        if (self.selected >= self.first + vis) self.first = self.selected - vis + 1;
        // Where it is in the window: a press is told in those terms.
        self.rows = .{ .x = surf.clip.x + x + 1, .y = surf.clip.y + y + 1, .w = w - 2, .h = @intCast(@min(vis, total)) };
        if (total == 0) _ = surf.putText(x + 4, y + 1, if (choices.options.len == 0) choices.empty else "Nothing by that name", theme.muted);
        for (0..self.rows.h) |r| {
            const o = choices.options[self.at(choices, self.first + r).?];
            const ry = y + 1 + @as(u16, @intCast(r));
            // A number that is being written is what enter takes, not a row.
            const on = self.first + r == self.selected and (choices.number == null or self.typed.len == 0);
            const place: drawer.Place = .{ .y = ry, .bar = x + 1, .edge = x + w - 1, .square = x + 2, .name = x + 4, .name_cols = name_w + 2 };
            if (o.title) {
                const n = surf.putText(x + 2, ry, o.name, theme.text) + 2;
                _ = surf.putText(x + 2 + n, ry, unicode.truncateToWidth(o.hint, w -| (n + 4)).slice, theme.muted);
                continue;
            }
            place.render(surf, theme, .{
                .off = o.no,
                .name = unicode.truncateToWidth(o.name, max_name).slice,
                .detail = o.hint,
                .hue = if (o.on or o.coming or (o.many and !o.no)) .write else null,
                .hollow = !o.on and (o.coming or o.many),
            }, on);
        }
        if (self.first > 0) surf.putChar(x + w - 1, y + 1, '▲', theme.muted);
        if (self.first + vis < total) surf.putChar(x + w - 1, y + h - 2 - foot, '▼', theme.muted);
        if (foot > 0) self.renderFoot(surf, theme, x, y + h - 2, w, choices);
    }

    /// Where one types: a number and its limits, or a few letters.
    fn renderFoot(self: *const Dropdown, surf: buffer.Surface, theme: style.Theme, x: u16, y: u16, w: u16, choices: Choices) void {
        var buf: [64]u8 = undefined;
        const at_x = x + 4;
        const chosen = if (self.at(choices, self.selected)) |i| choices.options[i].note else "";
        if (chosen.len > 0 and self.typed.len == 0 and !self.finding) {
            _ = surf.putText(at_x, y, unicode.truncateToWidth(chosen, w -| 6).slice, theme.muted);
            return;
        }
        // A long path shows its end.
        const room = w -| 7;
        var typed = self.typed.text();
        while (unicode.displayWidth(typed) > room) typed = typed[std.unicode.utf8ByteSequenceLength(typed[0]) catch 1 ..];
        const n = surf.putText(at_x, y, typed, theme.accent);
        if (self.typed.len > 0 or self.finding) surf.setCursor(at_x + n, y, true);
        const words = if (choices.number) |f|
            std.mem.print(&buf, "{s} {d} to {d}", .{ if (self.refused) "only" else if (n == 0) "or type a number," else "from", f.min, f.max }) catch ""
        else if (choices.free.len > 0) (if (n == 0) choices.free else if (at_x + n + 20 <= x + w) "tab goes into it" else "") else if (n > 0 or !choices.searched()) "" else if (choices.letters and !self.finding) "/ finds one" else "type to find one";
        const wx = at_x + if (n == 0) 0 else n + 2;
        _ = surf.putText(wx, y, unicode.truncateToWidth(words, x + w -| (wx + 1)).slice, if (self.refused) theme.ink(.bad) else theme.muted);
    }
};

fn typeIn(d: *Dropdown, choices: Choices, keys: []const u8) Outcome {
    var last: Outcome = .none;
    for (keys) |c| last = d.handleKey(choices, .{ .code = if (c == '\r') .enter else if (c == 'V') .down else if (c == '^') .up else .{ .char = c } });
    return last;
}

test "a value is chosen among all of them, or a number is typed within its limits" {
    const choices: Choices = .{ .options = &.{ .{ .name = "One" }, .{ .name = "4 drafts", .on = true }, .{ .name = "8 drafts" } }, .number = .{ .min = 1, .max = 8 } };
    var d: Dropdown = .{};
    d.show(choices);
    try std.testing.expectEqual(1, d.selected);
    try std.testing.expectEqual(Outcome{ .take = 2 }, typeIn(&d, choices, "V\r"));
    try std.testing.expect(!d.open);

    d.show(choices);
    try std.testing.expectEqual(Outcome.none, typeIn(&d, choices, "12\r"));
    try std.testing.expect(d.open and d.refused);
    _ = d.handleKey(choices, .{ .code = .backspace });
    _ = d.handleKey(choices, .{ .code = .backspace });
    try std.testing.expectEqual(Outcome{ .number = 7 }, typeIn(&d, choices, "x7\r"));
    d.show(choices);
    try std.testing.expectEqual(Outcome{ .take = 0 }, typeIn(&d, choices, "7^\r"));
    d.show(choices);
    try std.testing.expectEqual(Outcome.closed, d.handleKey(choices, .{ .code = .escape }));
}

test "a long list is searched, scrolls, and opens where there is room" {
    const gpa = std.testing.allocator;
    var names: [20]Option = undefined;
    var room: [20][8]u8 = undefined;
    for (&names, &room, 0..) |*o, *b, i| o.* = .{ .name = try std.mem.print(b, "model-{d}", .{i}), .hint = "a hint" };
    const choices: Choices = .{ .options = &names };
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(60, 16);
    var d: Dropdown = .{};
    for ([_]u16{ 1, 13 }) |y| {
        d.show(choices);
        d.selected = 19;
        screen.beginFrame();
        d.render(screen.surface(), .dark, .{ .x = 10, .y = y, .w = 5, .h = 1 }, choices);
        _ = try screen.diffToSlice();
        try std.testing.expectEqual(y == 1, d.rows.y > y);
        const row = try screen.frontRowTextAlloc(gpa, d.rows.y + d.rows.h - 1);
        defer gpa.free(row);
        try std.testing.expect(std.mem.find(u8, row, "model-19  a hint") != null);
    }
    _ = typeIn(&d, choices, "-1");
    try std.testing.expectEqual(11, d.count(choices));
    d.render(screen.surface(), .dark, .{ .x = 10, .y = 1, .w = 5, .h = 1 }, choices);
    try std.testing.expectEqual(Outcome{ .take = 11 }, d.press(choices, d.rows.x, d.rows.y + 2));
}
