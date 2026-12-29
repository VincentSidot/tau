//! The rows of every list, with a white bar on the chosen one, and the list that takes the whole
//! width: commands and sessions open in it. The values of a setting open under their word
//! (`dropdown.zig`), with the same rows.

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const input = @import("../input.zig");
const layout = @import("../layout.zig");

/// Some cells of one color, in a strip that sums a session up.
pub const Ribbon = struct { hue: style.Hue, cells: u16 };

/// What is written to search a list. It has its own room: no allocation while one types.
pub const Query = struct {
    /// A path fits in it.
    buf: [512]u8 = undefined,
    len: usize = 0,

    /// The words so far.
    pub fn text(self: *const Query) []const u8 {
        return self.buf[0..self.len];
    }

    /// Adds or takes back a letter. Returns `false` when the key is for someone else.
    pub fn handleKey(self: *Query, k: input.KeyEvent) bool {
        switch (k.code) {
            .backspace => {
                while (self.len > 0) {
                    self.len -= 1;
                    if (self.buf[self.len] & 0xC0 != 0x80) break;
                }
                return true;
            },
            .char => |cp| {
                if (cp == 'u' and k.mods.ctrl) {
                    self.len = 0;
                    return true;
                }
                if (k.mods.ctrl or k.mods.alt or cp < 0x20) return false;
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8) catch return false;
                if (self.len + n > self.buf.len) return true;
                @memcpy(self.buf[self.len..][0..n], utf8[0..n]);
                self.len += n;
                return true;
            },
            else => return false,
        }
    }
};

/// One row, made when it is drawn.
pub const Row = struct {
    name: []const u8,
    /// More about it, in a second column.
    detail: []const u8 = "",
    right: []const u8 = "",
    /// Drawn before `right`.
    ribbon: []const Ribbon = &.{},
    /// Color of the square before the name.
    hue: ?style.Hue = null,
    /// The square is only a frame: on its way.
    hollow: bool = false,
    /// Cannot be chosen now.
    off: bool = false,
    /// A sign at the left of the name, out of the text.
    mark: []const u8 = "",
    /// The color of the bar when it is not the usual one: this row asks something grave.
    alarm: ?style.Hue = null,
    /// The name is being written: its end is in sight, with the cursor after it.
    typing: bool = false,
    /// The title of the rows from here on, drawn once above them.
    head: []const u8 = "",
};

/// Room for the texts a row is made of.
pub const RowBuf = [256]u8;

/// How a list looks; the rows themselves come from who draws it.
pub const Drawer = struct {
    title: []const u8,
    /// Beside the title, on the right.
    aside: []const u8 = "",
    /// A sentence under the rows.
    note: []const u8 = "",
    /// Said when there is no row.
    empty: []const u8 = "",
    count: usize,
    selected: ?usize = null,
    /// Columns of the names, before the details.
    name_cols: u16 = 20,
    /// Some rows have a square: the others leave its place empty.
    squares: bool = false,
    /// How many titles the rows have between them.
    heads: u16 = 0,

    /// Rows it needs, title and sentence included.
    pub fn height(self: Drawer, max_rows: u16) u16 {
        const rows: u16 = @intCast(@min(@max(self.count, 1) + self.heads, max_rows));
        return 1 + rows + if (self.note.len > 0) @as(u16, 2) else 0;
    }

    /// Draws the list on the whole width of `surf`. `source` has `row(index, *RowBuf) Row`.
    pub fn render(self: Drawer, surf: buffer.Surface, theme: style.Theme, source: anytype) void {
        if (surf.width() < 20 or surf.height() < 2) return;
        surf.occludeImages(.{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() });
        surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() }, ' ', theme.panel_bg);
        const edge = layout.readingEdge(surf.width());
        const x0 = layout.text_x;
        const title_w = surf.putText(x0, 0, self.title, theme.text);
        putRight(surf, edge, 0, unicode.truncateToWidth(self.aside, edge -| (x0 + title_w + 2)).slice, theme.muted);

        const foot: u16 = if (self.note.len > 0 and surf.height() >= 5) 2 else 0;
        const vis: usize = surf.height() - 1 - foot;
        if (self.count == 0) {
            _ = surf.putText(x0, 1, unicode.truncateToWidth(self.empty, edge - x0).slice, theme.muted);
        } else {
            const sel = @min(self.selected orelse 0, self.count - 1);
            var buf: RowBuf = undefined;
            // Back from the chosen row, with the title over each group.
            var start = sel;
            var used: usize = if (source.row(sel, &buf).head.len > 0) 2 else 1;
            while (start > 0) : (start -= 1) {
                const more = 1 + @as(usize, @intFromBool(!std.mem.eql(u8, source.row(start - 1, &buf).head, source.row(start, &buf).head)));
                if (used + more > vis) break;
                used += more;
            }
            var y: u16 = 1;
            var under: []const u8 = "";
            for (start..self.count) |i| {
                const row = source.row(i, &buf);
                if (!std.mem.eql(u8, row.head, under)) {
                    under = row.head;
                    if (y + 1 > vis) break;
                    _ = surf.putText(x0, y, under, theme.muted);
                    y += 1;
                }
                if (y > vis) break;
                self.renderRow(surf, theme, y, edge, row, self.selected != null and i == sel);
                y += 1;
            }
        }
        if (foot > 0) _ = surf.putText(x0, surf.height() - 1, unicode.truncateToWidth(self.note, edge - x0).slice, theme.muted);
    }

    fn renderRow(self: Drawer, surf: buffer.Surface, theme: style.Theme, y: u16, edge: u16, row: Row, on: bool) void {
        const place: Place = .{
            .y = y,
            .bar = layout.margin_x,
            .edge = edge,
            .square = layout.text_x,
            .name = layout.text_x + @as(u16, if (row.hue != null or self.squares) 3 else 0),
            .name_cols = self.name_cols,
        };
        place.render(surf, theme, row, on);
    }
};

/// Where the parts of a row go, in a drawer as in the list under a word.
pub const Place = struct {
    y: u16,
    /// First column of the bar of the chosen row, and the one after its last.
    bar: u16,
    edge: u16,
    square: u16,
    name: u16,
    /// Columns of the names, before the details.
    name_cols: u16,

    /// Draws `row` there.
    pub fn render(p: Place, surf: buffer.Surface, theme: style.Theme, row: Row, on: bool) void {
        const bar = if (row.alarm) |h| theme.fill(h) else theme.selection;
        if (on) surf.fill(.{ .x = p.bar, .y = p.y, .w = p.edge - p.bar, .h = 1 }, ' ', bar);
        var plain = if (on) bar else theme.muted;
        plain.attrs.bold = false;
        if (row.hue) |h| surf.putChar(p.square, p.y, if (row.hollow) '□' else '■', if (on) theme.selection else theme.ink(h));

        if (row.mark.len > 0) _ = surf.putText(p.bar + 1, p.y, row.mark, if (on) bar else theme.soft);
        if (row.typing) {
            const room_w = (p.edge - 2) -| p.name;
            var text = row.name;
            while (unicode.displayWidth(text) > room_w) text = text[std.unicode.utf8ByteSequenceLength(text[0]) catch 1 ..];
            const n = surf.putText(p.name, p.y, text, bar);
            return surf.setCursor(p.name + n, p.y, true);
        }

        var right_w: u16 = @intCast(unicode.displayWidth(row.right));
        if (row.ribbon.len > 0 and p.edge >= 96) {
            right_w = 8;
            var rx = p.edge - 1 - right_w;
            for (row.ribbon) |r| rx -|= r.cells;
            right_w = p.edge - 1 - rx;
            ribbon(surf, theme, rx, p.y, right_w, row.ribbon, on);
        }
        const room = (p.edge - 1) -| (p.name + if (right_w > 0) right_w + 2 else 0);
        const name = unicode.truncateToWidth(row.name, room).slice;
        const name_w = surf.putText(p.name, p.y, name, if (on) bar else if (row.off) theme.muted else theme.soft);
        const at = @max(name_w + 2, p.name_cols);
        if (row.detail.len > 0 and at + 4 < room) {
            _ = surf.putText(p.name + at, p.y, unicode.truncateToWidth(row.detail, room - at).slice, plain);
        }
        putRight(surf, p.edge - 1, p.y, row.right, plain);
    }
};

/// Draws a ribbon from (`x`, `y`), on `room` cells at most. `on`: over the chosen row.
pub fn ribbon(surf: buffer.Surface, theme: style.Theme, x: u16, y: u16, room: u16, parts: []const Ribbon, on: bool) void {
    var n: u16 = 0;
    for (parts) |r| for (0..r.cells) |_| {
        if (n == room) return;
        const st = theme.half(r.hue);
        surf.putChar(x + n, y, '▄', if (on) .{ .fg = st.fg, .bg = theme.selection.bg, .attrs = st.attrs } else st);
        n += 1;
    };
}

fn putRight(surf: buffer.Surface, edge: u16, y: u16, text: []const u8, st: style.Style) void {
    const w: u16 = @intCast(unicode.displayWidth(text));
    if (w == 0 or w > edge) return;
    _ = surf.putText(edge - w, y, text, st);
}

test "what one types to search counts in letters, not in bytes" {
    var q: Query = .{};
    for ([_]u21{ 'e', 'é', 'x' }) |c| try std.testing.expect(q.handleKey(.{ .code = .{ .char = c } }));
    try std.testing.expectEqualStrings("eéx", q.text());
    for (0..2) |_| _ = q.handleKey(.{ .code = .backspace });
    try std.testing.expectEqualStrings("e", q.text());
    try std.testing.expect(!q.handleKey(.{ .code = .up }));
    _ = q.handleKey(.{ .code = .{ .char = 'u' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("", q.text());
}

test "a list keeps the chosen row on the screen and lets the name win over the rest" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(60, 6);
    screen.beginFrame();
    const Source = struct {
        word: []const u8,

        /// Makes one row.
        pub fn row(self: @This(), i: usize, buf: *RowBuf) Row {
            return .{ .name = std.mem.print(buf, "{s}-{d}", .{ self.word, i }) catch "", .detail = "what it does", .right = "ctrl+x" };
        }
    };
    const d: Drawer = .{ .title = "Things", .aside = "nine", .count = 9, .selected = 7 };
    try std.testing.expectEqual(@as(u16, 9), d.height(8));
    d.render(screen.surface(), style.Theme.dark, Source{ .word = "item" });
    _ = try screen.diffToSlice();
    const top = try screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(top);
    try std.testing.expect(std.mem.find(u8, top, "Things") != null);
    const last = try screen.frontRowTextAlloc(gpa, 5);
    defer gpa.free(last);
    try std.testing.expect(std.mem.find(u8, last, "item-7") != null);
    try std.testing.expect(std.mem.find(u8, last, "ctrl+x") != null);
    try std.testing.expect(screen.frontCellAt(3, 5).style.bg.eql(style.Theme.dark.selection.bg));
}
