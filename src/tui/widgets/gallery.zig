//! Where pictures go when several share some room, which ones are on the screen, and the corners
//! that say that one can be opened.

const std = @import("std");
const buffer = @import("../buffer.zig");
const graphics = @import("../graphics.zig");
const style = @import("../style.zig");

const Rect = buffer.Rect;

/// Most pictures placed together.
pub const max = 32;

/// Size of a picture, in pixels.
pub const Item = struct { w: u32, h: u32 };

/// Cells of a picture, from the corner of the room. Without columns it is not shown.
pub const Box = struct { x: u16 = 0, y: u16 = 0, cols: u16 = 0, rows: u16 = 0 };

/// Columns and rows between two pictures.
const gap = 2;

/// Places pictures of the same height side by side, `per` in a row, in `room` columns and `tall`
/// rows each. Returns the rows they take.
pub fn even(items: []const Item, room: u16, per: u16, tall: u16, metrics: graphics.CellMetrics, out: []Box) u16 {
    const w = (room + gap) / @max(1, per) -| gap;
    var x: u16 = 0;
    var y: u16 = 0;
    var row: u16 = 0;
    for (items, out[0..items.len], 0..) |it, *b, i| {
        if (i > 0 and i % per == 0) {
            y += row + 1;
            x = 0;
            row = 0;
        }
        const s = graphics.computeAspectCells(it.w, it.h, w, tall, metrics, .contain);
        b.* = .{ .x = x, .y = y, .cols = s.cols, .rows = s.rows };
        x += s.cols + gap;
        row = @max(row, s.rows);
    }
    return y + row;
}

/// Places the picture `lead` as large as it can be in `room` columns and `tall` rows, and the
/// others small under it, the last ones when there are many. Returns the rows they take.
pub fn led(items: []const Item, lead: usize, room: u16, tall: u16, metrics: graphics.CellMetrics, out: []Box) u16 {
    @memset(out[0..items.len], .{});
    const others = items.len - 1;
    const small: u16 = if (others == 0 or tall < 14) 0 else std.math.clamp(tall / 5, 4, 9);
    const s = graphics.computeAspectCells(items[lead].w, items[lead].h, room, tall - if (small > 0) small + 1 else 0, metrics, .contain);
    out[lead] = .{ .cols = s.cols, .rows = s.rows };
    if (small == 0) return s.rows;

    const per: u16 = @intCast(std.math.clamp(others, 4, 8));
    const w = (room + gap) / per -| gap;
    var skip = others -| per;
    var x: u16 = 0;
    var row: u16 = 0;
    for (items, out[0..items.len], 0..) |it, *b, i| {
        if (i == lead) continue;
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        const t = graphics.computeAspectCells(it.w, it.h, w, small, metrics, .contain);
        b.* = .{ .x = x, .y = s.rows + 1, .cols = t.cols, .rows = t.rows };
        x += t.cols + gap;
        row = @max(row, t.rows);
    }
    return s.rows + 1 + row;
}

/// The pictures of a frame and the cells they have, so that a click finds them.
pub const Places = struct {
    items: [48]Place = undefined,
    len: usize = 0,

    /// Cells of the window that show the picture `image_id`.
    pub const Place = struct { rect: Rect, image_id: u32 };

    /// Forgets the last frame.
    pub fn clear(self: *Places) void {
        self.len = 0;
    }

    /// Remembers a picture drawn in `local` of `surf`.
    pub fn add(self: *Places, surf: buffer.Surface, local: Rect, image_id: u32) void {
        const rect = surf.sub(local).clip;
        if (self.len == self.items.len or rect.isEmpty() or image_id == 0) return;
        self.items[self.len] = .{ .rect = rect, .image_id = image_id };
        self.len += 1;
    }

    /// The picture under a cell of the window.
    pub fn at(self: *const Places, col: u16, row: u16) ?u32 {
        const p = self.placeAt(col, row) orelse return null;
        return p.image_id;
    }

    /// The cells of that picture.
    pub fn rectAt(self: *const Places, col: u16, row: u16) ?Rect {
        const p = self.placeAt(col, row) orelse return null;
        return p.rect;
    }

    fn placeAt(self: *const Places, col: u16, row: u16) ?Place {
        for (self.items[0..self.len]) |p| {
            if (col >= p.rect.x and col < p.rect.x + p.rect.w and row >= p.rect.y and row < p.rect.y + p.rect.h) return p;
        }
        return null;
    }
};

/// Draws corners around `rect` of `surf`, only where nothing is written.
pub fn corners(surf: buffer.Surface, theme: style.Theme, rect: Rect) void {
    const marks = [_]struct { i32, i32, u21 }{
        .{ -1, -1, '┌' },
        .{ rect.w, -1, '┐' },
        .{ -1, rect.h, '└' },
        .{ rect.w, rect.h, '┘' },
    };
    for (marks) |c| {
        const x = std.math.cast(u16, @as(i32, rect.x) + c[0]) orelse continue;
        const y = std.math.cast(u16, @as(i32, rect.y) + c[1]) orelse continue;
        if (x >= surf.width() or y >= surf.height()) continue;
        const was = surf.getCell(x, y);
        if (was.glyph == ' ' and !was.is_grapheme) surf.putChar(x, y, c[2], theme.text);
    }
}

test "pictures keep their proportions, and the one that leads is the largest" {
    const cells: graphics.CellMetrics = .{ .cell_px_w = 9, .cell_px_h = 20 };
    const items: [5]Item = @splat(.{ .w = 1200, .h = 800 });
    var out: [5]Box = undefined;

    try std.testing.expectEqual(led(&items, 1, 150, 50, cells, &out), out[1].rows + 1 + out[0].rows);
    try std.testing.expect(out[1].cols > 3 * out[0].cols and out[1].rows > 3 * out[0].rows);
    try std.testing.expectEqual(0, out[0].x);
    for ([_]usize{ 2, 3, 4 }) |i| try std.testing.expect(out[i].x > out[if (i == 2) 0 else i - 1].x and out[i].x + out[i].cols <= 150);

    _ = even(&items, 108, 3, 10, cells, &out);
    try std.testing.expectEqual(0, out[3].x);
    try std.testing.expect(out[3].y > out[2].y and out[2].x + out[2].cols <= 108);
    try std.testing.expectEqual(led(items[0..1], 0, 40, 40, cells, &out), out[0].rows);
}

test "even a small picture is not stretched" {
    const cells: graphics.CellMetrics = .{ .cell_px_w = 9, .cell_px_h = 20 };
    for ([_]Item{ .{ .w = 1024, .h = 576 }, .{ .w = 576, .h = 1024 }, .{ .w = 1120, .h = 480 }, .{ .w = 768, .h = 768 }, .{ .w = 640, .h = 960 } }) |it| {
        for (12..60) |room| for (4..24) |tall| {
            var out: [1]Box = undefined;
            _ = even(&.{it}, @intCast(room), 1, @intCast(tall), cells, &out);
            const b = out[0];
            try std.testing.expect(b.cols <= room and b.rows <= tall and b.cols > 0);
            const is = @as(f64, @floatFromInt(@as(u32, b.cols) * 9)) / @as(f64, @floatFromInt(@as(u32, b.rows) * 20));
            const wants = @as(f64, @floatFromInt(it.w)) / @as(f64, @floatFromInt(it.h));
            // Half a column at most.
            try std.testing.expect(@abs(is / wants - 1) <= 0.5 / (@as(f64, @floatFromInt(b.cols)) - 0.5) + 1e-9);
        };
    }
}

test "corners never cover a word, and a click finds the picture" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(20, 6);
    screen.beginFrame();
    const surf = screen.surface();
    _ = surf.putText(0, 0, "word", .{});
    corners(surf, .dark, .{ .x = 3, .y = 1, .w = 5, .h = 3 });
    try std.testing.expectEqual('d', surf.getCell(3, 0).glyph);
    try std.testing.expectEqual('r', surf.getCell(2, 0).glyph);
    try std.testing.expectEqual('┘', surf.getCell(8, 4).glyph);
    var places: Places = .{};
    places.add(surf.sub(.{ .x = 2, .y = 1, .w = 10, .h = 4 }), .{ .x = 1, .y = 0, .w = 5, .h = 3 }, 7);
    try std.testing.expectEqual(7, places.at(3, 1).?);
    try std.testing.expectEqual(null, places.at(2, 1));
}
