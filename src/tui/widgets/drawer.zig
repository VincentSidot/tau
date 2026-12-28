//! The one list of the interface: a title, rows with a white bar on the chosen one, and a
//! sentence below. Commands, models, sessions, choices and figures all open in it, above the
//! line where one writes.

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");

/// One row, made when it is drawn.
pub const Row = struct {
    name: []const u8,
    /// More about it, in a second column.
    detail: []const u8 = "",
    right: []const u8 = "",
    /// Color of the square before the name.
    hue: ?style.Hue = null,
    /// The square is only a frame: on its way.
    hollow: bool = false,
    /// Cannot be chosen now.
    off: bool = false,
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

    /// Rows it needs, title and sentence included.
    pub fn height(self: Drawer, max_rows: u16) u16 {
        const rows: u16 = @intCast(@min(@max(self.count, 1), max_rows));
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
            const start = if (sel >= vis) sel - vis + 1 else 0;
            for (start..@min(self.count, start + vis), 1..) |i, y| {
                var buf: RowBuf = undefined;
                self.renderRow(surf, theme, @intCast(y), edge, source.row(i, &buf), self.selected != null and i == sel);
            }
        }
        if (foot > 0) _ = surf.putText(x0, surf.height() - 1, unicode.truncateToWidth(self.note, edge - x0).slice, theme.muted);
    }

    fn renderRow(self: Drawer, surf: buffer.Surface, theme: style.Theme, y: u16, edge: u16, row: Row, on: bool) void {
        if (on) surf.fill(.{ .x = layout.margin_x, .y = y, .w = edge - layout.margin_x, .h = 1 }, ' ', theme.selection);
        var plain = if (on) theme.selection else theme.muted;
        plain.attrs.bold = false;
        var x = layout.text_x;
        if (row.hue) |h| surf.putChar(x, y, if (row.hollow) '□' else '■', if (on) theme.selection else theme.ink(h));
        if (row.hue != null or self.squares) x += 3;

        const right_w: u16 = @intCast(unicode.displayWidth(row.right));
        const room = (edge - 1) -| (x + right_w + 2);
        const name = unicode.truncateToWidth(row.name, room).slice;
        const name_w = surf.putText(x, y, name, if (on) theme.selection else if (row.off) theme.muted else theme.soft);
        const at = @max(name_w + 2, self.name_cols);
        if (row.detail.len > 0 and at + 4 < room) {
            _ = surf.putText(x + at, y, unicode.truncateToWidth(row.detail, room - at).slice, plain);
        }
        putRight(surf, edge - 1, y, row.right, plain);
    }
};

fn putRight(surf: buffer.Surface, edge: u16, y: u16, text: []const u8, st: style.Style) void {
    const w: u16 = @intCast(unicode.displayWidth(text));
    if (w == 0 or w > edge) return;
    _ = surf.putText(edge - w, y, text, st);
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
