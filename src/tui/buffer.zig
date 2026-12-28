//! 128-bit TrueColor cell grid, per-frame grapheme pool, clipped `Surface`,
//! and double-buffered `Screen` diff renderer with `DEC 2026` synchronized
//! output and Kitty Graphics placement diffing.

const std = @import("std");
const protocol = @import("protocol");
const style_mod = @import("style.zig");
const unicode = @import("unicode.zig");
const graphics = @import("graphics.zig");
const cell_mod = @import("cell.zig");

const Allocator = std.mem.Allocator;
const Style = style_mod.Style;
const ColorDepth = style_mod.ColorDepth;

/// Maximum number of active Kitty image placements tracked per frame.
pub const max_placements: usize = 64;

/// Axis-aligned rectangle in 0-based terminal cell coordinates.
pub const Rect = cell_mod.Rect;
/// 128-bit packed terminal cell (TrueColor `fg` + `bg` + `attrs` + glyph inline).
pub const Cell = cell_mod.Cell;
/// Border glyph preset for box drawing.
pub const BorderStyle = cell_mod.BorderStyle;
/// Reusable per-frame pool storing multi-codepoint grapheme clusters.
pub const GraphemePool = cell_mod.GraphemePool;

/// Clipped drawing viewport onto a `Screen`'s back buffer.
/// All coordinates are local `(0..clip.w, 0..clip.h)` and safely clipped.
pub const Surface = struct {
    screen: *Screen,
    clip: Rect,

    /// Creates a sub-surface translated by `(local.x, local.y)` and clipped to `self.clip`.
    pub fn sub(self: Surface, local: Rect) Surface {
        const abs: Rect = .{
            .x = self.clip.x +| local.x,
            .y = self.clip.y +| local.y,
            .w = local.w,
            .h = local.h,
        };
        return .{
            .screen = self.screen,
            .clip = self.clip.intersect(abs),
        };
    }

    /// Width of this surface in columns.
    pub fn width(self: Surface) u16 {
        return self.clip.w;
    }

    /// Height of this surface in rows.
    pub fn height(self: Surface) u16 {
        return self.clip.h;
    }

    /// Writes a raw `Cell` at local coordinates `(x, y)` if inside bounds.
    pub fn setCell(self: Surface, x: u16, y: u16, cell: Cell) void {
        if (x >= self.clip.w or y >= self.clip.h) return;
        const gx = self.clip.x + x;
        const gy = self.clip.y + y;
        if (gx >= self.screen.cols or gy >= self.screen.rows) return;
        self.screen.back.items[@as(usize, gy) * @as(usize, self.screen.cols) + @as(usize, gx)] = cell;
    }

    /// The cell written so far at `(x, y)`; an empty one outside of the bounds.
    pub fn getCell(self: Surface, x: u16, y: u16) Cell {
        const gx = self.clip.x + x;
        const gy = self.clip.y + y;
        if (x >= self.clip.w or y >= self.clip.h or gx >= self.screen.cols or gy >= self.screen.rows) return .{};
        return self.screen.back.items[@as(usize, gy) * @as(usize, self.screen.cols) + @as(usize, gx)];
    }

    /// Highlights the cell at `(x, y)` in reverse video (used for mouse text selection).
    pub fn invertCell(self: Surface, x: u16, y: u16) void {
        if (x >= self.clip.w or y >= self.clip.h) return;
        const gx = self.clip.x + x;
        const gy = self.clip.y + y;
        if (gx >= self.screen.cols or gy >= self.screen.rows) return;
        self.screen.back.items[@as(usize, gy) * @as(usize, self.screen.cols) + @as(usize, gx)].style.attrs.reverse = true;
    }

    /// Writes a single Unicode codepoint at `(x, y)` with `st`.
    pub fn putChar(self: Surface, x: u16, y: u16, cp: u21, st: Style) void {
        const w = unicode.codepointWidth(cp);
        if (w == 0) return;
        if (x +| w > self.clip.w or y >= self.clip.h) return;
        self.setCell(x, y, .{ .glyph = cp, .width = w, .style = st });
        if (w == 2) {
            self.setCell(x + 1, y, .{ .glyph = ' ', .width = 0, .style = st });
        }
    }

    /// Renders UTF-8 text at `(x, y)` clipped to the right edge of `self`, returning
    /// the number of terminal columns written.
    pub fn putText(self: Surface, x: u16, y: u16, text: []const u8, st: Style) u16 {
        if (y >= self.clip.h or x >= self.clip.w) return 0;
        var col = x;
        var it = unicode.GraphemeIterator.init(text);
        while (it.next()) |cluster| {
            if (cluster.width == 0) continue;
            if (col +| cluster.width > self.clip.w) break;
            if (cluster.is_multi) {
                if (self.screen.back_pool.intern(self.screen.gpa, cluster.bytes)) |handle| {
                    self.setCell(col, y, .{
                        .glyph = handle,
                        .is_grapheme = true,
                        .width = cluster.width,
                        .style = st,
                    });
                } else {
                    self.setCell(col, y, .{
                        .glyph = cluster.first_cp,
                        .width = cluster.width,
                        .style = st,
                    });
                }
            } else {
                self.setCell(col, y, .{
                    .glyph = cluster.first_cp,
                    .width = cluster.width,
                    .style = st,
                });
            }
            if (cluster.width == 2) {
                self.setCell(col + 1, y, .{ .glyph = ' ', .width = 0, .style = st });
            }
            col += cluster.width;
        }
        return col - x;
    }

    /// Renders a sequence of `StyledRun`s (such as `comptime style.markup(...)`) starting at `(x, y)`.
    pub fn putRuns(self: Surface, x: u16, y: u16, runs: []const style_mod.StyledRun) u16 {
        var col = x;
        for (runs) |run| {
            if (col >= self.clip.w) break;
            col += self.putText(col, y, run.text, run.style);
        }
        return col - x;
    }

    /// Fills `local` rectangle with codepoint `cp` and style `st`.
    pub fn fill(self: Surface, local: Rect, cp: u21, st: Style) void {
        const sub_s = self.sub(local);
        const cell: Cell = .{ .glyph = cp, .width = 1, .style = st };
        var r: u16 = 0;
        while (r < sub_s.clip.h) : (r += 1) {
            var c: u16 = 0;
            while (c < sub_s.clip.w) : (c += 1) {
                sub_s.setCell(c, r, cell);
            }
        }
    }

    /// Draws a horizontal rule of `len` cells starting at `(x, y)`.
    pub fn drawHLine(self: Surface, x: u16, y: u16, len: u16, cp: u21, st: Style) void {
        if (y >= self.clip.h) return;
        const max_len = @min(len, self.clip.w -| x);
        var i: u16 = 0;
        while (i < max_len) : (i += 1) {
            self.setCell(x + i, y, .{ .glyph = cp, .width = 1, .style = st });
        }
    }

    /// Draws a vertical rule of `len` cells starting at `(x, y)`.
    pub fn drawVLine(self: Surface, x: u16, y: u16, len: u16, cp: u21, st: Style) void {
        if (x >= self.clip.w) return;
        const max_len = @min(len, self.clip.h -| y);
        var i: u16 = 0;
        while (i < max_len) : (i += 1) {
            self.setCell(x, y + i, .{ .glyph = cp, .width = 1, .style = st });
        }
    }

    /// Draws a bordered frame around `local` with an optional left-aligned title.
    pub fn drawBox(
        self: Surface,
        local: Rect,
        border: BorderStyle,
        border_style: Style,
        title: []const u8,
        title_style: Style,
    ) void {
        if (border == .none or local.w < 2 or local.h < 2) return;
        const s = self.sub(local);
        if (s.clip.w < 2 or s.clip.h < 2) return;
        const g = border.glyphs();
        const last_x = s.clip.w - 1;
        const last_y = s.clip.h - 1;

        s.setCell(0, 0, .{ .glyph = g.tl, .style = border_style });
        s.setCell(last_x, 0, .{ .glyph = g.tr, .style = border_style });
        s.setCell(0, last_y, .{ .glyph = g.bl, .style = border_style });
        s.setCell(last_x, last_y, .{ .glyph = g.br, .style = border_style });

        s.drawHLine(1, 0, last_x - 1, g.h, border_style);
        s.drawHLine(1, last_y, last_x - 1, g.h, border_style);
        s.drawVLine(0, 1, last_y - 1, g.v, border_style);
        s.drawVLine(last_x, 1, last_y - 1, g.v, border_style);

        if (title.len > 0 and s.clip.w > 4) {
            var title_s = s.sub(.{ .x = 2, .y = 0, .w = s.clip.w - 4, .h = 1 });
            const used = title_s.putText(0, 0, " ", border_style);
            const t_used = title_s.putText(used, 0, title, title_style);
            _ = title_s.putText(used + t_used, 0, " ", border_style);
        }
    }

    /// Records a Kitty Graphics placement covering `local` (clipped to `self.clip`).
    /// When `z_index == 0`, marks covered cells as image placeholders (`width == 3`).
    /// Any other value leaves the cells alone: above the text (`> 0`) the terminal's own
    /// drag-selection still copies what is hidden (raw LaTeX beneath an opaque math PNG),
    /// below it (`< 0`) the text stays readable over the picture (the mark).
    pub fn drawImage(
        self: Surface,
        local: Rect,
        image_id: u32,
        placement_id: u32,
        crop: graphics.CropRect,
        z_index: i32,
    ) void {
        const sub_s = self.sub(local);
        if (sub_s.clip.isEmpty()) return;

        if (z_index == 0) {
            // Reserve cells as image placeholders.
            const placeholder: Cell = .{ .glyph = ' ', .width = 3, .style = .{} };
            var r: u16 = 0;
            while (r < sub_s.clip.h) : (r += 1) {
                var c: u16 = 0;
                while (c < sub_s.clip.w) : (c += 1) {
                    sub_s.setCell(c, r, placeholder);
                }
            }
        }

        if (self.screen.back_placement_count < max_placements) {
            self.screen.back_placements[self.screen.back_placement_count] = .{
                .placement_id = placement_id,
                .image_id = image_id,
                .col = sub_s.clip.x,
                .row = sub_s.clip.y,
                .cols = sub_s.clip.w,
                .rows = sub_s.clip.h,
                .crop = crop,
                .z_index = z_index,
            };
            self.screen.back_placement_count += 1;
        }
    }

    /// Records a placement as it is, without clipping: `p.col` and `p.row` count from this
    /// surface. For drawings kept at their own size (`Placement.native`) or already cut.
    pub fn placeImage(self: Surface, p: graphics.Placement) void {
        if (self.screen.back_placement_count >= max_placements) return;
        var abs = p;
        abs.col += self.clip.x;
        abs.row += self.clip.y;
        self.screen.back_placements[self.screen.back_placement_count] = abs;
        self.screen.back_placement_count += 1;
    }

    /// Suppresses any previously queued Kitty Graphics placements that overlap `local`
    /// so floating popups/modals (`/slash`, `/usage`, `AttachmentPopover`) always
    /// render cleanly above underlying feed images and `z=1` math PNGs.
    pub fn occludeImages(self: Surface, local: Rect) void {
        const sub_s = self.sub(local);
        if (sub_s.clip.isEmpty()) return;
        const r = sub_s.clip;
        var write_idx: usize = 0;
        for (self.screen.back_placements[0..self.screen.back_placement_count]) |p| {
            const p_rect: Rect = .{ .x = p.col, .y = p.row, .w = p.cols, .h = p.rows };
            const overlaps = !p_rect.intersect(r).isEmpty();
            if (!overlaps) {
                self.screen.back_placements[write_idx] = p;
                write_idx += 1;
            }
        }
        self.screen.back_placement_count = write_idx;
    }

    /// Draws a small picture with quarters of cells, for a terminal that shows no image.
    /// `local` is what is seen of a picture of `cols` by `rows` cells, from the row `skip`.
    pub fn drawMosaic(self: Surface, local: Rect, img: protocol.png.RgbImage, cols: u16, rows: u16, skip: u16) void {
        if (img.width == 0 or img.height == 0) return;
        for (0..local.h) |r| for (0..local.w) |c| {
            var px: [4][3]u8 = undefined;
            for (&px, 0..) |*p, i| {
                const x = (c * 2 + i % 2) * img.width / (@as(usize, cols) * 2);
                const y = ((r + skip) * 2 + i / 2) * img.height / (@as(usize, rows) * 2);
                p.* = img.pixels[(@min(y, img.height - 1) * img.width + @min(x, img.width - 1)) * 3 ..][0..3].*;
            }
            const cell = graphics.quarterCell(px);
            self.putChar(local.x + @as(u16, @intCast(c)), local.y + @as(u16, @intCast(r)), cell.glyph, .{ .fg = cell.fg, .bg = cell.bg });
        };
    }

    /// Positions the hardware terminal cursor relative to `self.clip`.
    pub fn setCursor(self: Surface, x: u16, y: u16, visible: bool) void {
        if (!visible or x >= self.clip.w or y >= self.clip.h) {
            self.screen.cursor_visible = false;
            return;
        }
        self.screen.cursor_x = self.clip.x + x;
        self.screen.cursor_y = self.clip.y + y;
        self.screen.cursor_visible = true;
    }
};

/// Double-buffered terminal screen with minimal cell + Kitty placement diffing
/// and `DEC 2026` synchronized output.
pub const Screen = struct {
    gpa: Allocator,
    cols: u16 = 0,
    rows: u16 = 0,
    color_depth: ColorDepth = .truecolor,
    cell_metrics: graphics.CellMetrics = .{},
    kitty_graphics: bool = false,

    front: std.ArrayList(Cell) = .empty,
    back: std.ArrayList(Cell) = .empty,
    front_pool: GraphemePool = .{},
    back_pool: GraphemePool = .{},

    front_placements: [max_placements]graphics.Placement = undefined,
    front_placement_count: usize = 0,
    back_placements: [max_placements]graphics.Placement = undefined,
    back_placement_count: usize = 0,
    /// Image IDs whose last active placement was deleted (so Ghostty/Kitty caches can re-upload if scrolled back).
    vanished_image_ids: [32]u32 = @splat(0),
    vanished_image_count: u8 = 0,

    pending_uploads: std.ArrayList(u8) = .empty,
    pending_escapes: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,

    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_visible: bool = false,
    /// Cursor as the terminal shows it since the last frame (`null`: hidden).
    front_cursor: ?[2]u16 = null,
    force_full_redraw: bool = true,
    /// Times the terminal was cleared. It drops every picture then, even those not on the screen.
    clears: u32 = 0,
    /// Our own background, when the terminal took one, and the one shown since the last frame.
    ground: ?[3]u8 = null,
    front_ground: ?[3]u8 = null,
    /// Background of the window for this frame only: a film has its own.
    film_ground: ?[3]u8 = null,

    /// Initializes an empty `Screen` backed by `gpa`.
    pub fn init(gpa: Allocator) Screen {
        return .{ .gpa = gpa };
    }

    /// Releases all retained cell, grapheme, upload, and frame output buffers.
    pub fn deinit(self: *Screen) void {
        self.front.deinit(self.gpa);
        self.back.deinit(self.gpa);
        self.front_pool.deinit(self.gpa);
        self.back_pool.deinit(self.gpa);
        self.pending_uploads.deinit(self.gpa);
        self.pending_escapes.deinit(self.gpa);
        self.out.deinit(self.gpa);
    }

    /// Resizes both buffers to `(cols, rows)` and marks the next frame for a full redraw.
    pub fn resize(self: *Screen, cols: u16, rows: u16) Allocator.Error!void {
        if (self.cols == cols and self.rows == rows and self.front.items.len == @as(usize, cols) * @as(usize, rows)) {
            return;
        }
        const total: usize = @as(usize, cols) * @as(usize, rows);
        try self.front.resize(self.gpa, total);
        try self.back.resize(self.gpa, total);
        @memset(self.front.items, .blank);
        @memset(self.back.items, .blank);
        self.front_pool.clearRetainingCapacity();
        self.back_pool.clearRetainingCapacity();
        self.front_placement_count = 0;
        self.back_placement_count = 0;
        self.cols = cols;
        self.rows = rows;
        self.force_full_redraw = true;
        try self.out.ensureTotalCapacity(self.gpa, @max(@as(usize, 4096), total * 8));
    }

    /// Clears the back buffer for a fresh frame without releasing retained capacity.
    pub fn beginFrame(self: *Screen) void {
        @memset(self.back.items, .blank);
        self.back_pool.clearRetainingCapacity();
        self.back_placement_count = 0;
        self.cursor_visible = false;
        self.film_ground = null;
    }

    /// Returns the root `Surface` spanning the entire screen.
    pub fn surface(self: *Screen) Surface {
        return .{
            .screen = self,
            .clip = .{ .x = 0, .y = 0, .w = self.cols, .h = self.rows },
        };
    }

    /// Marks the next `diffToSlice` / `flush` to redraw every cell (e.g. after `Ctrl+L`).
    pub fn invalidate(self: *Screen) void {
        self.force_full_redraw = true;
    }

    /// Changes each time the terminal loses its pictures: one sent in another era is to be sent again.
    pub fn era(self: *const Screen) u32 {
        return self.clears +% @intFromBool(self.force_full_redraw);
    }

    /// Queues a Kitty direct image upload to be emitted atomically in the next frame.
    pub fn queueImageUploadDirect(
        self: *Screen,
        image_id: u32,
        format: graphics.ImageFormat,
        px_w: u32,
        px_h: u32,
        payload: []const u8,
    ) Allocator.Error!void {
        try graphics.appendTransmitDirect(self.gpa, &self.pending_uploads, image_id, format, px_w, px_h, payload);
    }

    /// Returns `true` if `image_id` has at least one active placement in the current back frame.
    pub fn hasBackPlacementForImage(self: *const Screen, image_id: u32) bool {
        return containsImageId(self.back_placements[0..self.back_placement_count], image_id);
    }

    /// Returns image IDs whose last visible placement was deleted since the previous call,
    /// clearing the internal list (so caches can re-upload if Ghostty freed image storage).
    pub fn drainVanishedImageIds(self: *Screen, out_buf: *[32]u32) []const u32 {
        const n = self.vanished_image_count;
        @memcpy(out_buf[0..n], self.vanished_image_ids[0..n]);
        self.vanished_image_count = 0;
        return out_buf[0..n];
    }

    /// Queues a Kitty image deletion (`d=I`) to be emitted in the next frame.
    pub fn queueImageDelete(self: *Screen, image_id: u32) Allocator.Error!void {
        try graphics.appendDeleteImage(self.gpa, &self.pending_uploads, image_id);
    }

    /// Queues an `OSC 52` clipboard copy sequence (`\x1b]52;c;<base64>\x07`) to be
    /// emitted atomically inside the next frame (works locally and over SSH).
    pub fn queueOsc52Copy(self: *Screen, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        const enc_len = std.base64.standard.Encoder.calcSize(text.len);
        try self.pending_escapes.appendSlice(self.gpa, "\x1b]52;c;");
        const start = self.pending_escapes.items.len;
        try self.pending_escapes.resize(self.gpa, start + enc_len);
        _ = std.base64.standard.Encoder.encode(self.pending_escapes.items[start .. start + enc_len], text);
        try self.pending_escapes.append(self.gpa, 0x07);
    }

    /// Diffs `back` against `front` (cells + Kitty placements), emits a synchronized
    /// `DEC 2026` frame into `self.out`, swaps front/back buffers, and returns the bytes.
    /// Performs **zero steady-state heap allocations** after warmup, and returns an empty
    /// slice when the terminal already shows this frame.
    pub fn diffToSlice(self: *Screen) Allocator.Error![]const u8 {
        self.out.clearRetainingCapacity();
        if (self.cols == 0 or self.rows == 0) return self.out.items;

        // Begin synchronized update + hide cursor during paint.
        try self.out.appendSlice(self.gpa, frame_prefix);

        // Flush any queued terminal escapes (e.g. OSC 52 clipboard copy).
        if (self.pending_escapes.items.len > 0) {
            try self.out.appendSlice(self.gpa, self.pending_escapes.items);
            self.pending_escapes.clearRetainingCapacity();
        }

        if (self.ground) |ours| {
            const want = self.film_ground orelse ours;
            if (!std.mem.eql(u8, &want, &(self.front_ground orelse ours))) {
                try self.out.print(self.gpa, "\x1b]11;#{x:0>2}{x:0>2}{x:0>2}\x07", .{ want[0], want[1], want[2] });
            }
            self.front_ground = want;
        }

        // Clearing may drop pictures too: it goes before the uploads.
        if (self.force_full_redraw) {
            try self.out.appendSlice(self.gpa, "\x1b[0m\x1b[2J\x1b[H");
            self.clears +%= 1;
        }

        // Flush any queued Kitty image uploads / evictions first.
        if (self.kitty_graphics and self.pending_uploads.items.len > 0) {
            try self.out.appendSlice(self.gpa, self.pending_uploads.items);
            self.pending_uploads.clearRetainingCapacity();
        } else {
            self.pending_uploads.clearRetainingCapacity();
        }

        // Delete only Kitty placements that truly left the viewport or were occluded.
        // Placements with the same `(image_id, placement_id)` moving or re-cropping on scroll
        // are updated atomically in-place by `a=p` below (never `a=d` first, which causes
        // Ghostty 1.4 to evict the underlying image before `a=p` runs!).
        if (self.kitty_graphics) {
            const back_ps = self.back_placements[0..self.back_placement_count];
            for (self.front_placements[0..self.front_placement_count]) |fp| {
                if (!containsPlacementId(back_ps, fp.image_id, fp.placement_id)) {
                    try graphics.appendDeletePlacement(self.gpa, &self.out, fp.image_id, fp.placement_id);
                    if (!containsImageId(back_ps, fp.image_id) and self.vanished_image_count < self.vanished_image_ids.len) {
                        self.vanished_image_ids[self.vanished_image_count] = fp.image_id;
                        self.vanished_image_count += 1;
                    }
                }
            }
        }

        var cur_x: u16 = std.math.maxInt(u16);
        var cur_y: u16 = std.math.maxInt(u16);
        var active_style: ?Style = null;
        var sgr_buf: [96]u8 = undefined;
        var utf8_buf: [4]u8 = undefined;

        const w_usize: usize = self.cols;
        var y: u16 = 0;
        while (y < self.rows) : (y += 1) {
            const row_off = @as(usize, y) * w_usize;
            var x: u16 = 0;
            while (x < self.cols) : (x += 1) {
                const idx = row_off + @as(usize, x);
                const next = self.back.items[idx];
                const prev = self.front.items[idx];

                if (!self.force_full_redraw and self.cellsIdentical(prev, next)) {
                    continue;
                }
                // Continuation cell of a wide glyph: already painted by previous cell.
                if (next.width == 0) continue;

                if (cur_y != y or cur_x != x) {
                    try appendCup(self.gpa, &self.out, x, y);
                    cur_x = x;
                    cur_y = y;
                }

                var want_style = if (next.width == 3) Style.default else next.style;
                // The ink of an empty cell is not seen.
                if (active_style) |a| if (next.glyph == ' ' and !next.is_grapheme and !want_style.attrs.onBlank()) {
                    want_style.fg = a.fg;
                };
                if (active_style == null or !active_style.?.eql(want_style)) {
                    const seq = style_mod.formatSgrChange(&sgr_buf, active_style, want_style, self.color_depth);
                    try self.out.appendSlice(self.gpa, seq);
                    active_style = want_style;
                }

                if (next.width == 3) {
                    try self.out.append(self.gpa, ' ');
                    cur_x +|= 1;
                } else if (next.is_grapheme) {
                    const bytes = self.back_pool.get(next.glyph);
                    try self.out.appendSlice(self.gpa, bytes);
                    cur_x +|= next.width;
                } else {
                    const enc_len = std.unicode.utf8Encode(next.glyph, &utf8_buf) catch 1;
                    if (enc_len == 1 and next.glyph > 0x7F) {
                        try self.out.append(self.gpa, ' ');
                    } else {
                        try self.out.appendSlice(self.gpa, utf8_buf[0..enc_len]);
                    }
                    cur_x +|= next.width;
                }
            }
        }

        // Emit new or changed Kitty image placements on top of placeholder cells.
        if (self.kitty_graphics) {
            for (self.back_placements[0..self.back_placement_count]) |bp| {
                if (self.force_full_redraw or !containsPlacement(self.front_placements[0..self.front_placement_count], bp)) {
                    try graphics.appendPlace(self.gpa, &self.out, bp);
                }
            }
        }

        const cursor: ?[2]u16 = if (self.cursor_visible) .{ self.cursor_x, self.cursor_y } else null;
        const quiet = self.out.items.len == frame_prefix.len and std.meta.eql(cursor, self.front_cursor);
        self.front_cursor = cursor;

        if (self.cursor_visible) {
            try appendCup(self.gpa, &self.out, self.cursor_x, self.cursor_y);
            try self.out.appendSlice(self.gpa, "\x1b[?25h");
        }
        try self.out.appendSlice(self.gpa, "\x1b[0m\x1b[?2026l");

        // Swap front and back buffers (O(1) pointer swaps, zero allocations).
        std.mem.swap(std.ArrayList(Cell), &self.front, &self.back);
        std.mem.swap(GraphemePool, &self.front_pool, &self.back_pool);
        @memcpy(
            self.front_placements[0..self.back_placement_count],
            self.back_placements[0..self.back_placement_count],
        );
        self.front_placement_count = self.back_placement_count;
        self.force_full_redraw = false;
        if (quiet) self.out.clearRetainingCapacity();

        return self.out.items;
    }

    /// Errors returned by `Screen.flush`.
    pub const FlushError = Allocator.Error || std.Io.File.Writer.Error;

    /// Diffs and writes the synchronized frame atomically to `stdout` via `std.Io`,
    /// blocking task cancellation mid-frame so the terminal is never left corrupted.
    pub fn flush(self: *Screen, io: std.Io, stdout: std.Io.File) FlushError!void {
        const bytes = try self.diffToSlice();
        if (bytes.len == 0) return;
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        try stdout.writeStreamingAll(io, bytes);
    }

    /// Returns the rendered cell at `(x, y)` in the current front buffer (for tests).
    pub fn frontCellAt(self: *const Screen, x: u16, y: u16) Cell {
        if (x >= self.cols or y >= self.rows) return .blank;
        return self.front.items[@as(usize, y) * @as(usize, self.cols) + @as(usize, x)];
    }

    /// Extracts visible UTF-8 text of front-buffer row `y` (trimmed of trailing spaces) for tests.
    pub fn frontRowTextAlloc(self: *const Screen, gpa: Allocator, y: u16) Allocator.Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(gpa);
        if (y >= self.rows) return buf.toOwnedSlice(gpa);
        var utf8_tmp: [4]u8 = undefined;
        var x: u16 = 0;
        while (x < self.cols) : (x += 1) {
            const c = self.frontCellAt(x, y);
            if (c.width == 0) continue;
            if (c.width == 3) {
                try buf.append(gpa, ' ');
            } else if (c.is_grapheme) {
                try buf.appendSlice(gpa, self.front_pool.get(c.glyph));
            } else {
                const len = std.unicode.utf8Encode(c.glyph, &utf8_tmp) catch 0;
                if (len > 0) try buf.appendSlice(gpa, utf8_tmp[0..len]);
            }
        }
        while (buf.items.len > 0 and buf.items[buf.items.len - 1] == ' ') {
            _ = buf.pop();
        }
        return buf.toOwnedSlice(gpa);
    }

    fn cellsIdentical(self: *const Screen, prev: Cell, next: Cell) bool {
        if (!prev.is_grapheme and !next.is_grapheme) {
            return prev.eql(next);
        }
        if (prev.is_grapheme != next.is_grapheme) return false;
        if (prev.width != next.width or !prev.style.eql(next.style)) return false;
        return std.mem.eql(u8, self.front_pool.get(prev.glyph), self.back_pool.get(next.glyph));
    }
};

const frame_prefix = "\x1b[?2026h\x1b[?25l";

fn containsPlacement(slice: []const graphics.Placement, target: graphics.Placement) bool {
    for (slice) |p| {
        if (p.eql(target)) return true;
    }
    return false;
}

fn containsPlacementId(slice: []const graphics.Placement, image_id: u32, placement_id: u32) bool {
    for (slice) |p| {
        if (p.image_id == image_id and p.placement_id == placement_id) return true;
    }
    return false;
}

fn containsImageId(slice: []const graphics.Placement, image_id: u32) bool {
    for (slice) |p| {
        if (p.image_id == image_id) return true;
    }
    return false;
}

fn appendCup(gpa: Allocator, out: *std.ArrayList(u8), x: u16, y: u16) Allocator.Error!void {
    var buf: [24]u8 = undefined;
    var pos: usize = 0;
    buf[pos] = 0x1b;
    pos += 1;
    buf[pos] = '[';
    pos += 1;
    pos = writeU16Dec(&buf, pos, y + 1);
    buf[pos] = ';';
    pos += 1;
    pos = writeU16Dec(&buf, pos, x + 1);
    buf[pos] = 'H';
    pos += 1;
    try out.appendSlice(gpa, buf[0..pos]);
}

fn writeU16Dec(buf: *[24]u8, start: usize, val: u16) usize {
    var tmp: [5]u8 = undefined;
    var n: usize = 0;
    var v = val;
    if (v == 0) {
        buf[start] = '0';
        return start + 1;
    }
    while (v > 0) : (v /= 10) {
        tmp[n] = '0' + @as(u8, @intCast(v % 10));
        n += 1;
    }
    var pos = start;
    while (n > 0) {
        n -= 1;
        buf[pos] = tmp[n];
        pos += 1;
    }
    return pos;
}

// ---- Unit tests ------------------------------------------------------------

test "Cell packs to exactly 128 bits and diffs minimally with zero steady-state allocs" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Cell));

    const gpa = std.testing.allocator;
    var screen = Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(40, 10);

    // Frame 1 (warmup + full redraw).
    screen.beginFrame();
    const s = screen.surface();
    s.drawBox(.{ .x = 0, .y = 0, .w = 20, .h = 3 }, .rounded, .{ .fg = .cyan }, "tau", .{ .fg = .bright_white, .attrs = .{ .bold = true } });
    _ = s.putText(1, 1, "héllo 中文", .{ .fg = .green });
    const f1 = try screen.diffToSlice();
    try std.testing.expect(std.mem.startsWith(u8, f1, "\x1b[?2026h"));
    try std.testing.expect(std.mem.endsWith(u8, f1, "\x1b[?2026l"));

    const row1 = try screen.frontRowTextAlloc(gpa, 1);
    defer gpa.free(row1);
    try std.testing.expect(std.mem.find(u8, row1, "héllo 中文") != null);

    // Swap to FailingAllocator (fail_index=0) to prove 0 steady-state allocations!
    var no_alloc = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const saved = screen.gpa;
    screen.gpa = no_alloc.allocator();
    defer screen.gpa = saved;

    // Frame 2: identical content -> not one byte.
    screen.beginFrame();
    const s2 = screen.surface();
    s2.drawBox(.{ .x = 0, .y = 0, .w = 20, .h = 3 }, .rounded, .{ .fg = .cyan }, "tau", .{ .fg = .bright_white, .attrs = .{ .bold = true } });
    _ = s2.putText(1, 1, "héllo 中文", .{ .fg = .green });
    const f2 = try screen.diffToSlice();
    try std.testing.expectEqualStrings("", f2);

    // Frame 3: change 1 char -> only that cell emitted!
    screen.beginFrame();
    const s3 = screen.surface();
    s3.drawBox(.{ .x = 0, .y = 0, .w = 20, .h = 3 }, .rounded, .{ .fg = .cyan }, "tau", .{ .fg = .bright_white, .attrs = .{ .bold = true } });
    _ = s3.putText(1, 1, "Héllo 中文", .{ .fg = .green });
    const f3 = try screen.diffToSlice();
    try std.testing.expect(f3.len < f1.len / 2);
    try std.testing.expect(std.mem.find(u8, f3, "H") != null);
    try std.testing.expectEqual(@as(usize, 0), no_alloc.allocations);
}

test "Screen diffs Kitty placements cleanly (0 bytes when unchanged, delete when gone)" {
    const gpa = std.testing.allocator;
    var screen = Screen.init(gpa);
    defer screen.deinit();
    screen.kitty_graphics = true;
    try screen.resize(40, 12);

    screen.beginFrame();
    screen.surface().drawImage(.{ .x = 2, .y = 1, .w = 10, .h = 5 }, 42, 1, .{}, 0);
    const f1 = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, f1, "a=p,i=42,p=1,c=10,r=5") != null);

    // Frame 2: same placement -> 0 Kitty commands!
    screen.beginFrame();
    screen.surface().drawImage(.{ .x = 2, .y = 1, .w = 10, .h = 5 }, 42, 1, .{}, 0);
    const f2 = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, f2, "a=p") == null);
    try std.testing.expect(std.mem.find(u8, f2, "a=d") == null);

    // Frame 3: placement removed -> emits a=d!
    screen.beginFrame();
    const f3 = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, f3, "a=d,d=i,i=42,p=1") != null);
}
