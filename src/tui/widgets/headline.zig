//! The large words of the start screen and the corners around a choice, drawn once and kept
//! by the terminal. Without images they are plain bold words and brackets.

const std = @import("std");
const buffer = @import("../buffer.zig");
const bitmap = @import("../bitmap.zig");
const style = @import("../style.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.tui_headline);

/// What the page is. The letters are those of tau studio.
pub const Title = enum {
    thread,
    picture,
    sessions,
    models,
    usage,
    knowledge,
    listening,
    writing,

    fn words(self: Title) []const u8 {
        return switch (self) {
            .thread => "Start a thread",
            .picture => "Start a picture",
            .sessions => "Sessions",
            .models => "Models",
            .usage => "Usage",
            .knowledge => "Knowledge",
            .listening => "Listening",
            .writing => "Writing",
        };
    }

    fn letters(self: Title) []const []const u8 {
        return switch (self) {
            .thread => &thread_letters,
            .picture => &picture_letters,
            .sessions => &sessions_letters,
            .models => &models_letters,
            .usage => &usage_letters,
            .knowledge => &knowledge_letters,
            .listening => &listening_letters,
            .writing => &writing_letters,
        };
    }
};

const thread_letters = [_][]const u8{
    ".###...#.................#...................#....#...........................#",
    "#...#..#.................#...................#....#...........................#",
    "#.....#####..###..##.##.#####......###......#####.#.##..##.##..###...###...##.#",
    ".###...#........#..##....#............#......#....##..#..##...#...#.....#.#..##",
    "....#..#.....####..#.....#.........####......#....#...#..#....#####..####.#...#",
    "....#..#....#...#..#.....#........#...#......#....#...#..#....#.....#...#.#...#",
    "#...#..#..#.#..##..#.....#..#.....#..##......#..#.#...#..#....#...#.#..##.#..##",
    ".###....##...##.#.####....##.......##.#.......##..#...#.####...###...##.#..##.#",
};
const picture_letters = [_][]const u8{
    ".###...#.................#.........................#.........#.....................",
    "#...#..#.................#...................................#.....................",
    "#.....#####..###..##.##.#####......###......#.##..##...###..#####.#...#.##.##..###.",
    ".###...#........#..##....#............#.....##..#..#..#...#..#....#...#..##...#...#",
    "....#..#.....####..#.....#.........####.....#...#..#..#......#....#...#..#....#####",
    "....#..#....#...#..#.....#........#...#.....#...#..#..#......#....#...#..#....#....",
    "#...#..#..#.#..##..#.....#..#.....#..##.....##..#..#..#...#..#..#.#..##..#....#...#",
    ".###....##...##.#.####....##.......##.#.....#.##..###..###....##...##.#.####...###.",
    "............................................#......................................",
    "............................................#......................................",
};
const sessions_letters = [_][]const u8{
    ".###......................#....................",
    "#...#..........................................",
    "#......###...###...###..###....###..#.##...###.",
    ".###..#...#.#...#.#...#...#...#...#.##..#.#...#",
    "....#.#####..###...###....#...#...#.#...#..###.",
    "....#.#.........#.....#...#...#...#.#...#.....#",
    "#...#.#...#.#...#.#...#...#...#...#.#...#.#...#",
    ".###...###...###...###..#####..###..#...#..###.",
};
const models_letters = [_][]const u8{
    "#...#...........#.......###........",
    "#...#...........#.........#........",
    "##.##..###...##.#..###....#....###.",
    "#.#.#.#...#.#..##.#...#...#...#...#",
    "#.#.#.#...#.#...#.#####...#....###.",
    "#...#.#...#.#...#.#.......#.......#",
    "#...#.#...#.#..##.#...#...#...#...#",
    "#...#..###...##.#..###..#####..###.",
};
const usage_letters = [_][]const u8{
    "#...#........................",
    "#...#........................",
    "#...#..###...###...##.#..###.",
    "#...#.#...#.....#.#..##.#...#",
    "#...#..###...####.#...#.#####",
    "#...#.....#.#...#.#...#.#....",
    "#...#.#...#.#..##.#..##.#...#",
    ".###...###...##.#..##.#..###.",
    "......................#......",
    "...................###.......",
};
const knowledge_letters = [_][]const u8{
    "#...#...................###.............#............",
    "#..#......................#.............#............",
    "#.#...#.##...###..#.#.#...#....###...##.#..##.#..###.",
    "###...##..#.#...#.#.#.#...#...#...#.#..##.#..##.#...#",
    "#..#..#...#.#...#.#.#.#...#...#####.#...#.#...#.#####",
    "#..#..#...#.#...#.#.#.#...#...#.....#...#.#...#.#....",
    "#...#.#...#.#...#.#.#.#...#...#...#.#..##.#..##.#...#",
    "#...#.#...#..###...#.##.#####..###...##.#..##.#..###.",
    "..............................................#......",
    "...........................................###.......",
};
const listening_letters = [_][]const u8{
    "#........#............#.....................#................",
    "#.....................#......................................",
    "#......###.....###...#####...###...#.##...###....#.##....##.#",
    "#........#....#...#...#.....#...#..##..#....#....##..#..#..##",
    "#........#.....###....#.....#####..#...#....#....#...#..#...#",
    "#........#........#...#.....#......#...#....#....#...#..#...#",
    "#........#....#...#...#..#..#...#..#...#....#....#...#..#..##",
    "#####..#####...###.....##....###...#...#..#####..#...#...##.#",
    "............................................................#",
    ".........................................................###.",
};
const writing_letters = [_][]const u8{
    "#...#...........#.....#.......#................",
    "#...#.................#........................",
    "#...#..##.##..###....#####..###....#.##....##.#",
    "#.#.#...##......#.....#.......#....##..#..#..##",
    "#.#.#...#.......#.....#.......#....#...#..#...#",
    ".#.#....#.......#.....#.......#....#...#..#...#",
    ".#.#....#.......#.....#..#....#....#...#..#..##",
    ".#.#...####...#####....##...#####..#...#...##.#",
    "..............................................#",
    "...........................................###.",
};
const title_placement: u32 = 60;
const corner_placement: u32 = 61;

/// Draws the title at (`x`, `y`), on about `rows` rows.
pub fn title(pictures: *bitmap.PictureCache, gpa: Allocator, surf: buffer.Surface, theme: style.Theme, x: u16, y: u16, rows: u16, what: Title) void {
    const letters = what.letters();
    const cw: u32 = surf.screen.cell_metrics.cell_px_w;
    const ch: u32 = surf.screen.cell_metrics.cell_px_h;
    const ink = theme.text.fg.toRgb();
    const n: u32 = @max(1, (rows * ch + ch / 2) / 13);
    const cols: u16 = @intCast((letters[0].len * n + cw - 1) / cw);
    if (!surf.screen.kitty_graphics or ink == null or x + cols + 4 > surf.width() or y + rows > surf.height()) {
        _ = surf.putText(x, y + rows / 2, what.words(), theme.accent);
        return;
    }
    const w = @as(u32, cols) * cw;
    const h = rows * ch;
    const key = keyOf(.{ w, h, n, ink.?, what });
    const id = pictures.find(surf.screen, key) catch null orelse blk: {
        var b = bitmap.Bitmap.init(gpa, w, h, 0) catch return;
        defer b.deinit(gpa);
        for (letters, 0..) |line, r| for (line, 0..) |c, i| if (c == '#') {
            b.dot(@intCast(i * n), @intCast(r * n + n), 1, n);
        };
        break :blk pictures.put(gpa, surf.screen, key, &b, &.{ink.?}) catch |err| {
            log.debug("title left out: {t}", .{err});
            return;
        };
    };
    surf.placeImage(.{ .placement_id = title_placement, .image_id = id, .col = x, .row = y, .cols = cols, .rows = rows });
}

/// Draws the corners around the `cells` columns at (`x`, `y`).
pub fn corners(pictures: *bitmap.PictureCache, gpa: Allocator, surf: buffer.Surface, theme: style.Theme, x: u16, y: u16, cells: u16) void {
    const ink = theme.ink(.write).fg.toRgb();
    if (!surf.screen.kitty_graphics or ink == null or x == 0 or y == 0 or x + cells + 1 > surf.width() or y + 2 > surf.height()) {
        if (x > 0) surf.putChar(x - 1, y, '[', theme.ink(.write));
        surf.putChar(x + cells, y, ']', theme.ink(.write));
        return;
    }
    const cw: u32 = surf.screen.cell_metrics.cell_px_w;
    const ch: u32 = surf.screen.cell_metrics.cell_px_h;
    const w = (@as(u32, cells) + 2) * cw;
    const h = 3 * ch;
    const hair = @max(1, (ch + 11) / 22);
    const key = keyOf(.{ w, h, ink.?, cells });
    const id = pictures.find(surf.screen, key) catch null orelse blk: {
        var b = bitmap.Bitmap.init(gpa, w, h, 0) catch return;
        defer b.deinit(gpa);
        const x0: i32 = @intCast(cw -| 3);
        const x1: i32 = @intCast(w - cw + 2);
        const y0: i32 = @intCast(ch -| 2);
        const y1: i32 = @intCast(2 * ch + 1);
        const arm: i32 = @intCast(@max(5, ch / 4));
        for ([_][4]i32{ .{ x0, y0, 1, 1 }, .{ x1, y0, -1, 1 }, .{ x0, y1, 1, -1 }, .{ x1, y1, -1, -1 } }) |c| {
            var i: i32 = 0;
            while (i < arm) : (i += 1) {
                b.dot(c[0] + c[2] * i, c[1], 1, hair);
                b.dot(c[0], c[1] + c[3] * i, 1, hair);
            }
        }
        break :blk pictures.put(gpa, surf.screen, key, &b, &.{ink.?}) catch |err| {
            log.debug("corners left out: {t}", .{err});
            return;
        };
    };
    surf.placeImage(.{ .placement_id = corner_placement, .image_id = id, .col = x - 1, .row = y - 1, .cols = cells + 2, .rows = 3, .z_index = -1 });
}

fn keyOf(parts: anytype) u64 {
    var h = std.hash.Wyhash.init(1);
    std.hash.autoHash(&h, parts);
    return h.final();
}

test "the title is a picture where there are some, and words elsewhere" {
    const gpa = std.testing.allocator;
    var pictures: bitmap.PictureCache = .{};
    defer pictures.deinit(gpa);
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.cell_metrics = .{ .cell_px_w = 9, .cell_px_h = 20 };
    try screen.resize(80, 10);
    for ([_]bool{ true, false }) |kitty| {
        screen.kitty_graphics = kitty;
        screen.beginFrame();
        title(&pictures, gpa, screen.surface(), .dark, 6, 2, 3, .thread);
        corners(&pictures, gpa, screen.surface(), .dark, 10, 7, 5);
        const out = try screen.diffToSlice();
        try std.testing.expectEqual(kitty, std.mem.find(u8, out, "p=60") != null);
        try std.testing.expectEqual(!kitty, std.mem.find(u8, out, Title.thread.words()) != null);
        try std.testing.expectEqual(!kitty, std.mem.find(u8, out, "[") != null and screen.frontCellAt(9, 7).glyph == '[');
    }
}
