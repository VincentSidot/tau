//! One picture alone, as large as it can be: the wheel comes nearer, a drag moves around, and it
//! never leaves its frame. The gestures are those of tau studio. A move sends one short line to a
//! terminal that shows pictures, never the picture again.

const std = @import("std");
const protocol = @import("protocol");
const buffer = @import("../buffer.zig");
const graphics = @import("../graphics.zig");
const input = @import("../input.zig");

const Rect = buffer.Rect;

/// How much nearer two clicks come.
pub const near = 2.5;
/// Two clicks within this time are one gesture, in milliseconds.
pub const twice_ms = 260;
const placement: u32 = 640;

/// A point of the frame in pixels, from its middle.
const Point = struct { x: f32 = 0, y: f32 = 0 };

/// The picture under the lens.
pub const Shown = struct {
    /// Its number in the terminal, 0 when it is not there.
    image_id: u32 = 0,
    w: u32,
    h: u32,
    /// Its colors, for a terminal that shows no picture.
    pixels: ?protocol.png.RgbImage = null,
};

/// What a gesture asks for.
pub const Act = enum { none, moved, close };

/// Where one looks.
pub const Lens = struct {
    /// How much larger than fitted, and how far its middle is from the middle of the frame.
    k: f32 = 1,
    at: Point = .{},
    /// Pixels of the picture, of a cell, and cells of the frame, as last drawn.
    w: f32 = 1,
    h: f32 = 1,
    cell: [2]f32 = .{ 9, 18 },
    cols: u16 = 0,
    rows: u16 = 0,

    born_ms: i64 = 0,
    /// Button that is down, and the cell where the pointer was last.
    down: ?struct { button: input.MouseButton, col: u16, row: u16, slid: bool = false } = null,
    /// A click on the whole picture, which closes it if no second one follows.
    tapped: ?struct { ms: i64, p: Point } = null,

    /// Shows all of it again.
    pub fn fit(self: *Lens) void {
        self.k = 1;
        self.at = .{};
    }

    /// Whether only a part of it is seen.
    pub fn isNear(self: *const Lens) bool {
        return self.k > 1.01;
    }

    /// Comes nearer, or goes further, around a point.
    fn by(self: *Lens, f: f32, p: Point) void {
        const k = std.math.clamp(self.k * f, 1, self.most());
        const r = k / self.k;
        self.k = k;
        self.at = .{ .x = p.x - (p.x - self.at.x) * r, .y = p.y - (p.y - self.at.y) * r };
        self.keep();
    }

    fn move(self: *Lens, x: f32, y: f32) void {
        self.at.x += x;
        self.at.y += y;
        self.keep();
    }

    fn frame(self: *const Lens) [2]f32 {
        return .{ @as(f32, @floatFromInt(self.cols)) * self.cell[0], @as(f32, @floatFromInt(self.rows)) * self.cell[1] };
    }

    /// Pixels of the screen for one of the fitted picture.
    fn scale(self: *const Lens) f32 {
        const f = self.frame();
        return @max(0.001, @min(f[0] / self.w, f[1] / self.h));
    }

    /// Until one of its pixels is four of the screen, and never less than four times the fitted size.
    fn most(self: *const Lens) f32 {
        return std.math.clamp(4 / self.scale(), 4, 16);
    }

    fn keep(self: *Lens) void {
        if (self.k <= 1) return self.fit();
        const f = self.frame();
        const s = self.scale() * self.k;
        const mx = @max(0, (self.w * s - f[0]) / 2);
        const my = @max(0, (self.h * s - f[1]) / 2);
        self.at = .{ .x = std.math.clamp(self.at.x, -mx, mx), .y = std.math.clamp(self.at.y, -my, my) };
    }

    fn pointOf(self: *const Lens, m: input.MouseEvent) Point {
        const f = self.frame();
        return .{
            .x = (@as(f32, @floatFromInt(m.col)) + 0.5) * self.cell[0] - f[0] / 2,
            .y = (@as(f32, @floatFromInt(m.row)) + 0.5) * self.cell[1] - f[1] / 2,
        };
    }

    /// The keys that look closer. Left and right move only when there is more to see.
    pub fn key(self: *Lens, k: input.KeyEvent) Act {
        if (k.mods.ctrl or k.mods.alt) return .none;
        const f = self.frame();
        const was = .{ self.k, self.at.x, self.at.y };
        switch (k.code) {
            .char => |c| switch (c) {
                '+', '=' => self.by(1.5, .{}),
                '-' => self.by(1.0 / 1.5, .{}),
                '0' => self.fit(),
                else => return .none,
            },
            .left, .right, .up, .down => {
                if (!self.isNear()) return .none;
                const x: f32 = if (k.code == .left) 1 else if (k.code == .right) -1 else 0;
                const y: f32 = if (k.code == .up) 1 else if (k.code == .down) -1 else 0;
                self.move(x * f[0] / 5, y * f[1] / 5);
            },
            else => return .none,
        }
        return if (std.meta.eql(was, .{ self.k, self.at.x, self.at.y })) .none else .moved;
    }

    /// Everything the mouse does here.
    pub fn mouse(self: *Lens, m: input.MouseEvent, now_ms: i64) Act {
        const was = .{ self.k, self.at.x, self.at.y };
        const p = self.pointOf(m);
        switch (m.kind) {
            .move => return .none,
            .scroll => {
                const f = self.frame();
                const aside = m.mods.shift or m.button == .wheel_left or m.button == .wheel_right;
                const up = m.button == .wheel_up or m.button == .wheel_left;
                if (aside) self.move(if (up) f[0] / 12 else -f[0] / 12, 0) else self.by(if (up) 1.25 else 0.8, p);
            },
            .press => {
                if (m.button != .left and m.button != .middle) return .none;
                self.down = .{ .button = m.button, .col = m.col, .row = m.row };
                return .none;
            },
            .drag => {
                const d = if (self.down) |*d| d else return .none;
                const x = @as(f32, @floatFromInt(m.col)) - @as(f32, @floatFromInt(d.col));
                const y = @as(f32, @floatFromInt(m.row)) - @as(f32, @floatFromInt(d.row));
                // A hand that trembles still clicks, as long as nothing moves under it.
                if (!self.isNear() and !d.slid and @abs(x) <= 1 and @abs(y) <= 1) return .none;
                d.* = .{ .button = d.button, .col = m.col, .row = m.row, .slid = true };
                self.move(x * self.cell[0], y * self.cell[1]);
            },
            .release => {
                const d = self.down orelse return .none;
                self.down = null;
                if (d.slid or d.button != .left) return .none;
                return self.tap(p, now_ms);
            },
        }
        return if (std.meta.eql(was, .{ self.k, self.at.x, self.at.y })) .none else .moved;
    }

    fn tap(self: *Lens, p: Point, now_ms: i64) Act {
        // The second half of the two clicks that opened it.
        if (now_ms - self.born_ms < twice_ms) return .none;
        if (self.tapped) |t| {
            self.tapped = null;
            if (now_ms - t.ms < 2 * twice_ms) {
                self.by(near, t.p);
                return .moved;
            }
        }
        if (self.isNear()) {
            self.fit();
            return .moved;
        }
        const s = self.scale();
        if (@abs(p.x) > self.w * s / 2 or @abs(p.y) > self.h * s / 2) return .close;
        self.tapped = .{ .ms = now_ms, .p = p };
        return .none;
    }

    /// Time passes: a click that stayed alone closes.
    pub fn clock(self: *Lens, now_ms: i64) Act {
        const t = self.tapped orelse return .none;
        if (now_ms - t.ms < twice_ms) return .none;
        self.tapped = null;
        return .close;
    }

    /// Cells it takes, and the part of the picture they show.
    fn view(self: *const Lens) struct { cells: Rect, crop: graphics.CropRect } {
        const f = self.frame();
        const s = self.scale() * self.k;
        const x = side(f[0], self.cell[0], self.cols, self.w, s, self.at.x);
        const y = side(f[1], self.cell[1], self.rows, self.h, s, self.at.y);
        return .{
            .cells = .{ .x = x.cell, .y = y.cell, .w = x.cells, .h = y.cells },
            .crop = .{ .x = x.from, .y = y.from, .w = x.len, .h = y.len },
        };
    }

    const Side = struct { cell: u16, cells: u16, from: u32, len: u32 };

    /// The same along one side: `room` pixels of screen, cells of `cell`, `size` pixels of picture.
    fn side(room: f32, cell: f32, count: u16, size: f32, s: f32, shift: f32) Side {
        const start = room / 2 + shift - size * s / 2;
        const last: f32 = @floatFromInt(count);
        const a = std.math.clamp(@round(start / cell), 0, last - 1);
        const b = std.math.clamp(@round((start + size * s) / cell), a + 1, last);
        // The part keeps its size while one moves: it would tremble.
        const whole = size * s <= room + cell / 2;
        const len = if (whole) size else @min(size, @round((b - a) * cell / s));
        const from = if (whole) 0 else std.math.clamp(@round((a * cell - start) / s), 0, size - len);
        return .{ .cell = @intFromFloat(a), .cells = @intFromFloat(b - a), .from = @intFromFloat(from), .len = @intFromFloat(@max(1, len)) };
    }

    /// Draws it on the whole of `surf`.
    pub fn render(self: *Lens, surf: buffer.Surface, pic: Shown) void {
        if (surf.width() == 0 or surf.height() == 0 or pic.w == 0 or pic.h == 0) return;
        const metrics = surf.screen.cell_metrics;
        self.cell = .{ @floatFromInt(metrics.cell_px_w), @floatFromInt(metrics.cell_px_h) };
        self.cols = surf.width();
        self.rows = surf.height();
        self.w = @floatFromInt(pic.w);
        self.h = @floatFromInt(pic.h);
        self.k = @min(self.k, self.most());
        self.keep();
        const v = self.view();
        if (surf.screen.kitty_graphics and pic.image_id != 0) return surf.placeImage(.{
            .placement_id = placement,
            .image_id = pic.image_id,
            .col = v.cells.x,
            .row = v.cells.y,
            .cols = v.cells.w,
            .rows = v.cells.h,
            .crop = v.crop,
        });
        if (pic.pixels) |px| inCells(surf, v.cells, px, .{
            @as(f32, @floatFromInt(v.crop.x)) / self.w,
            @as(f32, @floatFromInt(v.crop.y)) / self.h,
            @as(f32, @floatFromInt(v.crop.w)) / self.w,
            @as(f32, @floatFromInt(v.crop.h)) / self.h,
        });
    }
};

/// The part `[x, y, w, h]` of a picture, from 0 to 1, in quarters of cells.
fn inCells(surf: buffer.Surface, cells: Rect, img: protocol.png.RgbImage, part: [4]f32) void {
    if (img.width == 0 or img.height == 0) return;
    const w: f32 = @floatFromInt(img.width);
    const h: f32 = @floatFromInt(img.height);
    const step_x = part[2] * w / @as(f32, @floatFromInt(@as(u32, cells.w) * 2));
    const step_y = part[3] * h / @as(f32, @floatFromInt(@as(u32, cells.h) * 2));
    for (0..cells.h) |r| for (0..cells.w) |c| {
        var px: [4][3]u8 = undefined;
        for (&px, 0..) |*p, i| {
            const x = part[0] * w + @as(f32, @floatFromInt(c * 2 + i % 2)) * step_x;
            const y = part[1] * h + @as(f32, @floatFromInt(r * 2 + i / 2)) * step_y;
            p.* = mean(img, x, y, step_x, step_y);
        }
        const cell = graphics.quarterCell(px);
        surf.putChar(cells.x + @as(u16, @intCast(c)), cells.y + @as(u16, @intCast(r)), cell.glyph, .{ .fg = cell.fg, .bg = cell.bg });
    };
}

/// The color of a small area, from nine points of it.
fn mean(img: protocol.png.RgbImage, x: f32, y: f32, w: f32, h: f32) [3]u8 {
    var sum: [3]u32 = @splat(0);
    for (0..9) |i| {
        const at_x: usize = @intFromFloat(@max(0, x + (@as(f32, @floatFromInt(i % 3)) + 0.5) * w / 3));
        const at_y: usize = @intFromFloat(@max(0, y + (@as(f32, @floatFromInt(i / 3)) + 0.5) * h / 3));
        const px = img.pixels[(@min(at_y, img.height - 1) * img.width + @min(at_x, img.width - 1)) * 3 ..][0..3];
        for (&sum, px) |*s, v| s.* += v;
    }
    return .{ @intCast(sum[0] / 9), @intCast(sum[1] / 9), @intCast(sum[2] / 9) };
}

const Bench = struct {
    screen: buffer.Screen,
    lens: Lens = .{},

    const pic: Shown = .{ .image_id = 7, .w = 1200, .h = 800 };

    fn init(cols: u16, rows: u16) std.mem.Allocator.Error!Bench {
        var b: Bench = .{ .screen = .init(std.testing.allocator) };
        errdefer b.screen.deinit();
        b.screen.kitty_graphics = true;
        b.screen.cell_metrics = .{ .cell_px_w = 10, .cell_px_h = 20 };
        try b.screen.resize(cols, rows);
        return b;
    }

    fn draw(b: *Bench) std.mem.Allocator.Error![]const u8 {
        b.screen.beginFrame();
        b.lens.render(b.screen.surface(), pic);
        return b.screen.diffToSlice();
    }

    fn click(b: *Bench, col: u16, row: u16, now_ms: i64) Act {
        _ = b.lens.mouse(.{ .kind = .press, .button = .left, .col = col, .row = row }, now_ms);
        return b.lens.mouse(.{ .kind = .release, .button = .left, .col = col, .row = row }, now_ms);
    }
};

test "fitted it is whole and in the middle, nearer it fills the frame, and a move is one short line" {
    var b: Bench = try .init(100, 40);
    defer b.screen.deinit();
    _ = try b.draw();
    // 1200 by 800 in 1000 by 800 pixels: 667 rows of pixels, 33 cells.
    try std.testing.expectEqual(Rect{ .x = 0, .y = 3, .w = 100, .h = 34 }, b.lens.view().cells);
    try std.testing.expectEqual(1200, b.lens.view().crop.w);

    try std.testing.expectEqual(Act.moved, b.lens.mouse(.{ .kind = .scroll, .button = .wheel_up, .col = 0, .row = 3 }, 0));
    for (0..9) |_| _ = b.lens.mouse(.{ .kind = .scroll, .button = .wheel_up, .col = 0, .row = 3 }, 0);
    _ = try b.draw();
    const v = b.lens.view();
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 40 }, v.cells);
    // The corner under the pointer stays there.
    try std.testing.expect(v.crop.x == 0 and v.crop.y < 40 and v.crop.w < 320);

    _ = b.lens.mouse(.{ .kind = .press, .button = .middle, .col = 50, .row = 20 }, 0);
    for (1..12) |i| {
        try std.testing.expectEqual(Act.moved, b.lens.mouse(.{ .kind = .drag, .button = .middle, .col = @intCast(50 - i), .row = 20 }, 0));
        const out = try b.draw();
        try std.testing.expect(out.len > 0 and out.len < 140);
        try std.testing.expectEqual(v.crop.w, b.lens.view().crop.w);
    }
    try std.testing.expectEqual(Act.none, b.lens.mouse(.{ .kind = .release, .button = .middle, .col = 39, .row = 20 }, 0));
    try std.testing.expectEqual(0, (try b.draw()).len);
    // It never leaves its frame.
    for (0..60) |_| _ = b.lens.key(.{ .code = .right });
    try std.testing.expectEqual(1200, b.lens.view().crop.x + b.lens.view().crop.w);
}

test "one click puts it back, two come nearer, and the end of a drag does nothing" {
    var b: Bench = try .init(100, 40);
    defer b.screen.deinit();
    b.lens.born_ms = 1000;
    _ = try b.draw();
    // The second half of the two clicks that opened it.
    try std.testing.expectEqual(Act.none, b.click(50, 20, 1100));
    try std.testing.expectEqual(Act.none, b.lens.clock(3000));

    try std.testing.expectEqual(Act.none, b.click(50, 20, 4000));
    try std.testing.expectEqual(Act.none, b.lens.clock(4100));
    try std.testing.expectEqual(Act.close, b.lens.clock(4300));

    try std.testing.expectEqual(Act.none, b.click(20, 20, 5000));
    try std.testing.expectEqual(Act.moved, b.click(20, 20, 5150));
    try std.testing.expectEqual(near, b.lens.k);
    try std.testing.expectEqual(Act.none, b.lens.clock(6000));

    _ = b.lens.mouse(.{ .kind = .press, .button = .left, .col = 20, .row = 20 }, 7000);
    try std.testing.expectEqual(Act.moved, b.lens.mouse(.{ .kind = .drag, .button = .left, .col = 25, .row = 20 }, 7000));
    try std.testing.expectEqual(Act.none, b.lens.mouse(.{ .kind = .release, .button = .left, .col = 25, .row = 20 }, 7050));
    try std.testing.expect(b.lens.isNear());
    try std.testing.expectEqual(Act.moved, b.click(20, 20, 8000));
    try std.testing.expect(!b.lens.isNear());
    // Beside the picture.
    try std.testing.expectEqual(Act.close, b.click(20, 0, 9000));
}

test "without pictures it is made of cells" {
    var b: Bench = try .init(40, 10);
    defer b.screen.deinit();
    b.screen.kitty_graphics = false;
    var px: [6 * 3]u8 = @splat(0);
    for (0..3) |i| px[i * 3] = 200;
    b.screen.beginFrame();
    b.lens.render(b.screen.surface(), .{ .w = 1200, .h = 800, .pixels = .{ .width = 3, .height = 2, .pixels = &px } });
    _ = try b.screen.diffToSlice();
    const top = b.screen.frontCellAt(20, 1);
    try std.testing.expectEqual([3]u8{ 200, 0, 0 }, top.style.bg.toRgb().?);
}
