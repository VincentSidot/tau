//! The horizon: the line under the words, which ends in the mark of tau. It says what tau is
//! doing by the way it moves, and stays the lightest thing on the screen.
//!
//! With Kitty graphics each state is one drawing holding all its moments; to move is to show
//! another part of it, about 70 bytes. Without them the line is made of characters.

const std = @import("std");
const layout = @import("../layout.zig");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const bitmap = @import("../bitmap.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.tui_horizon);

/// Strokes of the mark, baked by `tools/bake_mark.mjs` from the line of tau studio.
const strokes = @embedFile("../assets/mark.bin");

/// What the line says. The order is the one of `mark.bin`.
pub const State = enum(u3) {
    rest,
    think,
    read,
    run,
    write,
    ask,
    done,
    failed,

    /// The color that goes with the state.
    pub fn hue(self: State) style.Hue {
        return switch (self) {
            .rest, .write => .write,
            .think => .think,
            .read => .read,
            .run => .run,
            .ask => .ask,
            .done => .done,
            .failed => .bad,
        };
    }
};

/// Where the line is and what it shows in one frame.
pub const Line = struct {
    /// First column, last column and row.
    x0: u16,
    x1: u16,
    row: u16,
    state: State = .rest,
    /// The large ball of the start screen.
    big: bool = false,
    /// Moments since the beginning, about six a second.
    frame: u32 = 0,
    /// Draws one moment only: nothing more is sent while the state stays the same.
    still: bool = false,
    /// Column of the writing cursor and age in frames of the last key, for the pluck of the line.
    pluck: ?struct { col: u16, age: u32 } = null,
    /// The ball alone, at this many pixels per unit of its field: see `Horizon.alone`.
    scale: ?f32 = null,
    /// Someone speaks: the line is their voice, from the ball to the left.
    voice: ?Voice = null,
};

/// How high the line is `i` moments ago, from 0 to 1.
pub const Voice = struct {
    ctx: *const anyopaque,
    height: *const fn (ctx: *const anyopaque, i: usize) f32,
    /// tau speaks: its voice has its own color.
    tau: bool = false,
};

/// Columns the ball needs at the end of the line on the row under it.
pub const ball_cols: u16 = 8;
/// Frames a pluck of the line lasts.
pub const pluck_frames: u32 = 4;
const packet_cols: u16 = 11;

const rule_id: u32 = 1;
const ball_id: u32 = 20;
const wave_id: u32 = 40;
const alone_id: u32 = 41;

/// Drawings already in the terminal, and the memory to make new ones.
pub const Horizon = struct {
    pictures: bitmap.PictureCache = .{},

    /// Releases the drawings kept in memory.
    pub fn deinit(self: *Horizon, gpa: Allocator) void {
        self.pictures.deinit(gpa);
    }

    /// Draws the line. A drawing that cannot be made leaves the line of characters in its place.
    pub fn render(self: *Horizon, gpa: Allocator, surf: buffer.Surface, theme: style.Theme, line: Line) void {
        if (line.row >= surf.height() or line.x1 >= surf.width() or line.x1 < line.x0 + 2 * ball_cols) return;
        if (surf.screen.kitty_graphics) {
            if (self.renderPictures(gpa, surf, theme, line)) return else |err| {
                log.debug("line drawn with characters: {t}", .{err});
            }
        }
        renderCells(surf, theme, line);
    }

    /// Draws the ball alone and still in the middle of `surf`.
    pub fn alone(self: *Horizon, gpa: Allocator, surf: buffer.Surface, theme: style.Theme, state: State) void {
        const fw: f32 = @floatFromInt(surf.screen.cell_metrics.cell_px_w);
        const fh: f32 = @floatFromInt(surf.screen.cell_metrics.cell_px_h);
        const w = @as(f32, @floatFromInt(surf.width())) * fw;
        const h = @as(f32, @floatFromInt(surf.height())) * fh;
        const k = @min(h * 0.5 / 86, w * 0.5 / 100);
        const x1 = (w / 2 + 48 * k) / fw;
        const row = (h / 2 - 13 * k) / fh;
        if (k < 0.8 or x1 + 1 >= w / fw or row < 0) return;
        const line: Line = .{ .x0 = 0, .x1 = @intFromFloat(x1), .row = @intFromFloat(row), .state = state, .big = true, .still = true, .scale = k };
        if (surf.screen.kitty_graphics) {
            if (self.renderPictures(gpa, surf, theme, line)) return else |err| {
                log.debug("ball drawn with characters: {t}", .{err});
            }
        }
        ballInCells(surf, theme, line);
    }

    fn renderPictures(self: *Horizon, gpa: Allocator, surf: buffer.Surface, theme: style.Theme, line: Line) bitmap.PngError!void {
        const g = Geometry.of(surf, line);
        const mark = theme.mark.fg.toRgb() orelse .{ 0x50, 0x50, 0x4e };
        const hue = theme.hue(line.state.hue()).fg.toRgb() orelse mark;
        const moments = Moments.of(line);

        const Kind = enum { rule, ball, wave };
        const ball_key = keyOf(.{ Kind.ball, line.state, line.big, line.still, g.cols, g.rows, g.cw, g.ch, mark, hue });
        const per = @max(1, sheet_px / (@as(u32, g.cols) * g.cw));
        const ball = try self.pictures.find(surf.screen, ball_key) orelse blk: {
            var b = try drawBall(gpa, g, line, moments, per);
            defer b.deinit(gpa);
            break :blk try self.pictures.put(gpa, surf.screen, ball_key, &b, &.{ mark, hue });
        };

        if (line.scale != null) return surf.placeImage(.{
            .placement_id = alone_id,
            .image_id = ball,
            .col = g.col,
            .row = g.row,
            .cols = g.cols,
            .rows = g.shown_rows,
            .crop = .{ .x = 0, .y = 0, .w = @as(u32, g.cols) * g.cw, .h = @as(u32, g.shown_rows) * g.ch },
            .z_index = -1,
        });

        const Rule = enum { dots, thin, thick };
        const rule: Rule = switch (line.state) {
            .ask, .failed => .thick,
            .done => .thin,
            .rest, .think, .read, .run, .write => .dots,
        };
        const rule_ink = if (rule == .dots) mark else hue;
        const rule_px: u32 = @max(1, g.left -| @as(u32, line.x0) * g.cw + 1);
        const rule_key = keyOf(.{ Kind.rule, rule, rule_px, g.ch, rule_ink });
        const rule_pic = try self.pictures.find(surf.screen, rule_key) orelse blk: {
            var b = try bitmap.Bitmap.init(gpa, rule_px, g.ch, 0);
            defer b.deinit(gpa);
            const y: i32 = @intCast(g.mid);
            for (0..rule_px) |x| {
                if (rule == .dots and !isDot(x, g.hair)) continue;
                b.dot(@intCast(x), y, 1, if (rule == .thick) g.hair * 2 else g.hair);
            }
            break :blk try self.pictures.put(gpa, surf.screen, rule_key, &b, &.{rule_ink});
        };
        if (line.voice) |v| {
            drawVoice(surf, theme, line.x0, @intCast(@min(g.left / g.cw, line.x1)), line.row, v);
        } else surf.placeImage(.{
            .placement_id = rule_id,
            .image_id = rule_pic,
            .col = line.x0,
            .row = line.row,
            .cols = @intCast(rule_px / g.cw + 1),
            .rows = 1,
            .z_index = -2,
            .native = true,
        });

        const i = moments.index(line.frame);
        surf.placeImage(.{
            .placement_id = ball_id,
            .image_id = ball,
            .col = g.col,
            .row = g.row,
            .cols = g.cols,
            .rows = g.shown_rows,
            .crop = .{
                .x = i % per * g.cols * g.cw,
                .y = i / per * g.rows * g.ch,
                .w = @as(u32, g.cols) * g.cw,
                .h = @as(u32, g.shown_rows) * g.ch,
            },
            .z_index = -1,
        });

        // One short wave on the line: what runs goes to the ball, a key plucks it under the words.
        const room = @as(u16, @intCast(g.left / g.cw)) -| line.x0 -| packet_cols;
        if (room <= 4 or line.still) return;
        var at: struct { x: u16, height: u32, hue: style.Hue } = undefined;
        if (line.state == .run) {
            at = .{ .x = line.x0 + @as(u16, @intCast(line.frame * 3 % room)), .height = 0, .hue = .run };
        } else if (line.pluck) |p| {
            if (p.age >= pluck_frames) return;
            at = .{
                .x = @min(@max(line.x0, p.col -| packet_cols / 2), line.x0 + room),
                .height = p.age,
                .hue = .write,
            };
        } else return;
        const wave_hue = theme.hue(at.hue).fg.toRgb() orelse mark;
        const ground = if (theme.ground.fg.toRgb()) |c| c else [3]u8{ 5, 5, 5 };
        const wave_key = keyOf(.{ Kind.wave, at.hue, g.cw, g.ch, mark, wave_hue });
        const wave = try self.pictures.find(surf.screen, wave_key) orelse blk: {
            var b = try drawPacket(gpa, g);
            defer b.deinit(gpa);
            break :blk try self.pictures.put(gpa, surf.screen, wave_key, &b, &.{ mark, wave_hue, ground });
        };
        surf.placeImage(.{
            .placement_id = wave_id,
            .image_id = wave,
            .col = at.x,
            .row = line.row,
            .cols = packet_cols,
            .rows = 1,
            .crop = .{ .x = 0, .y = at.height * g.ch, .w = @as(u32, packet_cols) * g.cw, .h = g.ch },
            .z_index = -1,
        });
    }
};

/// Widest sheet of moments: some terminals refuse larger pictures.
const sheet_px: u32 = 1200;

/// First column the large ball takes when the line ends at `x1`: words stop before it.
pub fn bigFrom(surf: buffer.Surface, x1: u16) u16 {
    if (surf.screen.kitty_graphics) return Geometry.of(surf, .{ .x0 = 0, .x1 = x1, .row = 0, .big = true }).col;
    return @intFromFloat(@max(0, @floor(@as(f32, @floatFromInt(x1)) - 49 * cellScale(surf))));
}

/// Dots per unit of the field when the ball is made of characters.
fn cellScale(surf: buffer.Surface) f32 {
    return bigScale(surf, @as(f32, @floatFromInt(surf.width())) * 2, @as(f32, @floatFromInt(surf.height())) * 4);
}

/// The large ball in a window of `w` by `h` points: a wide one has more room for it.
fn bigScale(surf: buffer.Surface, w: f32, h: f32) f32 {
    const wide = surf.width() >= layout.side_from;
    return @min(h * if (wide) @as(f32, 0.42) else 0.27, w * if (wide) @as(f32, 0.25) else 0.19) / 80;
}

fn keyOf(parts: anytype) u64 {
    var h = std.hash.Wyhash.init(0);
    std.hash.autoHash(&h, parts);
    return h.final();
}

fn isDot(x: usize, hair: u32) bool {
    return x / hair % 6 < 2;
}

/// Sizes in pixels of the line and its ball. The strokes live on a field 100 wide.
const Geometry = struct {
    cw: u32,
    ch: u32,
    hair: u32,
    /// Pixels per unit of the field.
    k: f32,
    /// Height of the line inside its row.
    mid: u32,
    /// Cells the ball takes, and how many rows of them are on the screen.
    col: u16,
    row: u16,
    cols: u16,
    rows: u16,
    shown_rows: u16,
    /// Center of the ball in its cells.
    ox: f32,
    oy: f32,
    /// Where the plain line stops, from the left of the surface.
    left: u32,

    fn of(surf: buffer.Surface, line: Line) Geometry {
        const cw: u32 = surf.screen.cell_metrics.cell_px_w;
        const ch: u32 = surf.screen.cell_metrics.cell_px_h;
        const fw: f32 = @floatFromInt(cw);
        const fh: f32 = @floatFromInt(ch);
        const x1: f32 = @floatFromInt(line.x1);
        const k: f32 = line.scale orelse if (line.big)
            bigScale(surf, @as(f32, @floatFromInt(surf.width())) * fw, @as(f32, @floatFromInt(surf.height())) * fh)
        else
            fh * 0.5 / 18.2;
        const mid = @floor(fh * 0.5 + 0.5);
        const col: u16 = if (line.big) @intFromFloat(@max(0, @floor((x1 * fw - 100 * k) / fw))) else line.x1 - (ball_cols - 1);
        const up: f32 = @min(@max(0, @ceil((30 * k - mid) / fh)), @as(f32, @floatFromInt(line.row)));
        const rows: u16 = @intFromFloat(@ceil((up * fh + mid + 56 * k) / fh));
        const row = line.row - @as(u16, @intFromFloat(up));
        const left_px: f32 = @as(f32, @floatFromInt(col)) * fw;
        const ox = x1 * fw - 48 * k - left_px;
        return .{
            .cw = cw,
            .ch = ch,
            .hair = @max(1, (ch + 11) / 22),
            .k = k,
            .mid = @intFromFloat(mid),
            .col = col,
            .row = row,
            .cols = line.x1 - col + 1,
            .rows = rows,
            .shown_rows = @min(rows, surf.height() - row),
            .ox = ox,
            .oy = up * fh + mid + 13 * k,
            .left = @intFromFloat(@max(0, left_px + ox - 50 * k)),
        };
    }
};

/// The moments of a state inside `mark.bin`.
const Moments = struct {
    /// Offset of the first one, and how many there are.
    at: usize,
    count: u32,
    /// One out of `step` is drawn.
    step: u32,
    still: bool,

    fn of(line: Line) Moments {
        var r: Reader = .{ .pos = header_len };
        for (0..@backingInt(line.state)) |_| {
            for (0..r.byte()) |_| r.skipMoment();
        }
        const count = r.byte();
        return .{ .at = r.pos, .count = count, .step = if (line.big) 2 else 1, .still = line.still };
    }

    fn drawn(self: Moments) u32 {
        return if (self.still) 1 else (self.count + self.step - 1) / self.step;
    }

    fn index(self: Moments, frame: u32) u32 {
        return if (self.still) 0 else frame / self.step % self.drawn();
    }
};

const header_len = 6;

const Reader = struct {
    pos: usize,

    fn byte(self: *Reader) u8 {
        defer self.pos += 1;
        return strokes[self.pos];
    }

    fn wide(self: *Reader) f32 {
        defer self.pos += 2;
        return @floatFromInt(std.mem.readInt(i16, strokes[self.pos..][0..2], .little));
    }

    fn delta(self: *Reader) f32 {
        return @floatFromInt(@as(i8, @bitCast(self.byte())));
    }

    fn skipMoment(self: *Reader) void {
        for (0..self.byte()) |_| {
            self.pos += 1;
            const n: usize = self.byte();
            self.pos += 4 + 2 * (n - 1);
        }
    }

    /// Calls `out.segment(ink, x0, y0, x1, y1)` for each segment of the next moment, in field units.
    fn moment(self: *Reader, out: anytype) void {
        for (0..self.byte()) |_| {
            const ink = self.byte();
            const n = self.byte();
            var x = self.wide() / 10;
            var y = self.wide() / 10;
            for (1..n) |_| {
                const nx = x + self.delta() / 10;
                const ny = y + self.delta() / 10;
                out.segment(ink, x, y, nx, ny);
                x = nx;
                y = ny;
            }
        }
    }
};

fn drawBall(gpa: Allocator, g: Geometry, line: Line, moments: Moments, per: u32) Allocator.Error!bitmap.Bitmap {
    const w = @as(u32, g.cols) * g.cw;
    const h = @as(u32, g.rows) * g.ch;
    const n = moments.drawn();
    var b = try bitmap.Bitmap.init(gpa, w * @min(per, n), h * ((n + per - 1) / per), 0);
    errdefer b.deinit(gpa);

    const Pen = struct {
        b: *bitmap.Bitmap,
        g: Geometry,
        dx: f32,
        dy: f32,
        w: f32,

        /// One moment never draws over its neighbor.
        pub fn segment(p: @This(), ink: u8, x0: f32, y0: f32, x1: f32, y1: f32) void {
            const a = p.g.ox + x0 * p.g.k;
            const c = p.g.ox + x1 * p.g.k;
            if (@max(a, c) >= p.w or @min(a, c) < 0) return;
            p.b.line(
                p.dx + a,
                p.dy + p.g.oy + y0 * p.g.k,
                p.dx + c,
                p.dy + p.g.oy + y1 * p.g.k,
                ink,
                p.g.hair,
            );
        }
    };

    var r: Reader = .{ .pos = moments.at };
    // The middle moment shows a state best when only one is kept.
    if (moments.still and line.state != .rest) {
        for (0..moments.count / 2) |_| r.skipMoment();
    }
    for (0..n) |i| {
        const dx: u32 = @as(u32, @intCast(i % per)) * w;
        const dy: u32 = @as(u32, @intCast(i / per)) * h;
        if (line.big) drawShade(&b, g, dx, dy, w, h);
        r.moment(Pen{ .b = &b, .g = g, .dx = @floatFromInt(dx), .dy = @floatFromInt(dy), .w = @floatFromInt(w) });
        if (moments.step == 2 and 2 * i + 1 < moments.count) r.skipMoment();
    }
    return b;
}

/// The shade of the large ball: a dust of single points, away from the line.
fn drawShade(b: *bitmap.Bitmap, g: Geometry, dx: u32, dy: u32, w: u32, h: u32) void {
    const step = 3 * g.hair;
    const radius = 40 * g.k;
    for (0..h / step) |j| {
        for (0..w / step) |i| {
            const x: f32 = @floatFromInt(i * step);
            const y: f32 = @floatFromInt(j * step);
            const u = (x - g.ox) / g.k;
            const v = (y - g.oy) / g.k;
            const rx = (x - g.ox) / radius;
            const ry = (y - g.oy) / radius;
            const r = @sqrt(rx * rx + ry * ry);
            const shade = @max(0, (rx * 0.82 + ry * 0.57) * 0.95 - 0.22) * (0.25 + 0.75 * r * r * r);
            if (r > 0.95 or shade <= threshold(i, j) or nearTail(u, v)) continue;
            if (@abs(v + 13) <= 5 and u <= 24) continue;
            b.dot(@intCast(dx + i * step), @intCast(dy + j * step), 1, g.hair);
        }
    }
}

/// Ordered dither, eight by eight: the engraving of tau studio.
fn threshold(i: usize, j: usize) f32 {
    var v: usize = 0;
    for (0..3) |bit| {
        const a = (i >> @intCast(bit)) & 1;
        const c = (j >> @intCast(bit)) & 1;
        v = v * 4 + ((a ^ c) * 2 + c);
    }
    return (@as(f32, @floatFromInt(v)) + 0.5) / 64;
}

fn nearTail(u: f32, v: f32) bool {
    const count = 13;
    const tail = strokes[strokes.len - 4 * count ..];
    for (0..count) |i| {
        const x = @as(f32, @floatFromInt(std.mem.readInt(i16, tail[4 * i ..][0..2], .little))) / 10;
        const y = @as(f32, @floatFromInt(std.mem.readInt(i16, tail[4 * i + 2 ..][0..2], .little))) / 10;
        if ((u - x) * (u - x) + (v - y) * (v - y) <= 25) return true;
    }
    return false;
}

/// A short wave at four heights, one under the other, on the ground so that it hides the dots.
fn drawPacket(gpa: Allocator, g: Geometry) Allocator.Error!bitmap.Bitmap {
    const w = @as(u32, packet_cols) * g.cw;
    var b = try bitmap.Bitmap.init(gpa, w, g.ch * pluck_frames, 3);
    const height: f32 = @floatFromInt(g.ch);
    const fw: f32 = @floatFromInt(w);
    for ([_]f32{ 0.40, 0.26, -0.2, -0.1 }, 0..) |amp, f| {
        const top = f * g.ch;
        var was: ?f32 = null;
        for (0..w) |x| {
            const d = (@as(f32, @floatFromInt(x)) - fw / 2) / (fw * 0.21);
            const y = @floor(height * 0.5 + height * amp * @exp(-d * d) * @sin(d * 4.75) + 0.5);
            if (@abs(y - height * 0.5) < 1.5 and @abs(d) > 1) {
                // The ends of the wave are dots again.
                if (isDot(x, g.hair)) for (0..g.hair) |z| {
                    b.px[(top + g.mid + z) * w + x] = 1;
                };
                was = null;
                continue;
            }
            const from = @min(y, was orelse y);
            const to = @max(y, was orelse y) + @as(f32, @floatFromInt(g.hair - 1));
            was = y;
            var q = @max(0, from);
            while (q <= @min(to, height - 1)) : (q += 1) {
                b.px[(top + @as(usize, @intFromFloat(q))) * w + x] = 2;
            }
        }
    }
    return b;
}

fn renderCells(surf: buffer.Surface, theme: style.Theme, line: Line) void {
    const hue = theme.ink(line.state.hue());
    const loud = switch (line.state) {
        .ask, .failed, .done => true,
        .rest, .think, .read, .run, .write => false,
    };
    // The large ball brings its own end of the line.
    const x1 = if (line.big) @max(line.x0 + 1, bigFrom(surf, line.x1)) else line.x1;
    const len = x1 - line.x0;
    if (line.voice) |v| {
        drawVoice(surf, theme, line.x0, x1, line.row, v);
        return if (line.big) ballInCells(surf, theme, line);
    }
    surf.drawHLine(line.x0, line.row, len, '⠤', if (loud) hue else theme.mark);
    const f = line.frame * 2;
    if (!line.still) switch (line.state) {
        .run => {
            var it = std.unicode.Utf8View.initUnchecked("⠤⠔⠒⠉⠒⠢⠤⣀⠤").iterator();
            var i: u32 = 0;
            while (it.nextCodepoint()) |cp| : (i += 1) {
                surf.putChar(line.x0 + @as(u16, @intCast((f * 2 + i) % len)), line.row, cp, hue);
            }
        },
        .think, .read => for (0..6) |i| {
            const speed: u32 = if (line.state == .read) 2 else 1;
            surf.putChar(line.x0 + @as(u16, @intCast((f * speed + i) % len)), line.row, '⠤', hue);
        },
        .write => surf.drawHLine(line.x0, line.row, @intCast(f * 2 % len), '⠤', hue),
        .rest, .ask, .done, .failed => {},
    };
    if (line.big) ballInCells(surf, theme, line);
}

/// Points around the line, two moments a column: the newest one comes out of the ball. A silence is
/// the dotted line again.
fn drawVoice(surf: buffer.Surface, theme: style.Theme, x0: u16, x1: u16, row: u16, voice: Voice) void {
    // Dots of the left and of the right half of a cell, by height.
    const dots = [5][2]u21{ .{ 0x04, 0x00 }, .{ 0x04, 0x20 }, .{ 0x06, 0x30 }, .{ 0x46, 0xB0 }, .{ 0x47, 0xB8 } };
    for (x0..x1) |x| {
        const i = 2 * (@as(usize, x1) - 1 - x);
        const right = stepOf(voice.height(voice.ctx, i));
        const left = stepOf(voice.height(voice.ctx, i + 1));
        const loud = left > 0 or right > 0;
        surf.putChar(@intCast(x), row, 0x2800 + (dots[left][0] | dots[right][1]), if (!loud) theme.mark else if (voice.tau) theme.ink(.write) else theme.text);
    }
}

fn stepOf(height: f32) usize {
    return @intFromFloat(@ceil(std.math.clamp(height, 0, 1) * 4));
}

/// The large ball in braille, eight dots a cell, only where nothing is written.
fn ballInCells(surf: buffer.Surface, theme: style.Theme, line: Line) void {
    const k = if (line.scale) |s| s * 4 / @as(f32, @floatFromInt(surf.screen.cell_metrics.cell_px_h)) else cellScale(surf);
    const Pen = struct {
        surf: buffer.Surface,
        st: style.Style,
        k: f32,
        ox: f32,
        oy: f32,

        /// Dots under one segment.
        pub fn segment(p: @This(), _: u8, x0: f32, y0: f32, x1: f32, y1: f32) void {
            const n = @max(1, @ceil(@max(@abs(x1 - x0), @abs(y1 - y0)) * p.k * 1.5));
            var i: f32 = 0;
            while (i <= n) : (i += 1) {
                const x = p.ox + (x0 + (x1 - x0) * i / n) * p.k;
                const y = p.oy + (y0 + (y1 - y0) * i / n) * p.k;
                if (x >= 0 and y >= 0) p.dot(@intFromFloat(x), @intFromFloat(y));
            }
        }

        fn dot(p: @This(), x: u32, y: u32) void {
            const bits = [4][2]u8{ .{ 1, 8 }, .{ 2, 16 }, .{ 4, 32 }, .{ 64, 128 } };
            const col = std.math.cast(u16, x / 2) orelse return;
            const row = std.math.cast(u16, y / 4) orelse return;
            if (col >= p.surf.width() or row >= p.surf.height()) return;
            const cell = p.surf.getCell(col, row);
            if (cell.is_grapheme or cell.style.bg.tag != .default) return;
            const old: u21 = switch (cell.glyph) {
                ' ' => 0,
                0x2800...0x28FF => cell.glyph - 0x2800,
                else => return,
            };
            p.surf.putChar(col, row, 0x2800 + (old | bits[y % 4][x % 2]), p.st);
        }
    };
    const moments = Moments.of(line);
    var r: Reader = .{ .pos = moments.at };
    for (0..moments.index(line.frame) * moments.step) |_| r.skipMoment();
    r.moment(Pen{
        .surf = surf,
        .st = theme.mark,
        .k = k,
        .ox = @as(f32, @floatFromInt(line.x1)) * 2 - 48 * k,
        .oy = @as(f32, @floatFromInt(line.row)) * 4 + 2 + 13 * k,
    });
}

test "the baked mark holds every state and ends where it says" {
    try std.testing.expectEqualStrings("TMK1", strokes[0..4]);
    var r: Reader = .{ .pos = header_len };
    const states = @typeInfo(State).@"enum".field_names;
    try std.testing.expectEqual(states.len, strokes[5]);
    for (states) |_| {
        const n = r.byte();
        try std.testing.expect(n > 0);
        for (0..n) |_| r.skipMoment();
    }
    try std.testing.expectEqual(@as(u8, 13), r.byte());
    try std.testing.expectEqual(strokes.len, r.pos + 13 * 4);
}

test "a moving line sends its drawing once, then only shows another part of it" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.kitty_graphics = true;
    screen.cell_metrics = .{ .cell_px_w = 10, .cell_px_h = 20 };
    try screen.resize(100, 30);
    var h: Horizon = .{};
    defer h.deinit(gpa);

    for ([_]bool{ false, true }) |big| {
        const row: u16 = if (big) 12 else 28;
        for (0..40) |i| {
            screen.beginFrame();
            h.render(gpa, screen.surface(), .dark, .{ .x0 = 2, .x1 = 98, .row = row, .state = .think, .big = big, .frame = @intCast(i) });
            const out = try screen.diffToSlice();
            if (i > 0) try std.testing.expect(out.len < 160);
        }
    }
    // Still: not one byte.
    for (0..3) |i| {
        screen.beginFrame();
        h.render(gpa, screen.surface(), .dark, .{ .x0 = 2, .x1 = 98, .row = 28, .still = true, .frame = @intCast(i) });
        const out = try screen.diffToSlice();
        if (i > 0) try std.testing.expectEqual(@as(usize, 0), out.len);
    }
}

test "without pictures the line is made of characters and never covers a word" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(100, 30);
    var h: Horizon = .{};
    defer h.deinit(gpa);
    screen.beginFrame();
    for (0..30) |y| _ = screen.surface().putText(80, @intCast(y), "word", .{});
    h.render(gpa, screen.surface(), .dark, .{ .x0 = 2, .x1 = 98, .row = 12, .big = true });
    _ = try screen.diffToSlice();
    for (0..30) |y| {
        if (y == 12) continue;
        try std.testing.expectEqual(@as(u21, 'w'), screen.frontCellAt(80, @intCast(y)).glyph);
    }
}
