//! Core TUI geometry and cell value types: `Rect`, 128-bit `Cell`, `BorderStyle`,
//! and per-frame `GraphemePool` (zero steady-state allocations).

const std = @import("std");
const style_mod = @import("style.zig");

const Allocator = std.mem.Allocator;
const Style = style_mod.Style;

/// Axis-aligned rectangle in 0-based terminal cell coordinates.
pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    /// Empty 0x0 rectangle.
    pub const empty: Rect = .{};

    /// Returns `true` when width or height is zero.
    pub fn isEmpty(self: Rect) bool {
        return self.w == 0 or self.h == 0;
    }

    /// Exclusive right column (`x + w`, saturating).
    pub fn right(self: Rect) u16 {
        return self.x +| self.w;
    }

    /// Exclusive bottom row (`y + h`, saturating).
    pub fn bottom(self: Rect) u16 {
        return self.y +| self.h;
    }

    /// Returns `true` if `(col, row)` falls inside this rectangle.
    pub fn contains(self: Rect, col: u16, row: u16) bool {
        return col >= self.x and col < self.right() and row >= self.y and row < self.bottom();
    }

    /// Returns the intersection of two rectangles (or `.empty` if disjoint).
    pub fn intersect(self: Rect, other: Rect) Rect {
        const x0 = @max(self.x, other.x);
        const y0 = @max(self.y, other.y);
        const x1 = @min(self.right(), other.right());
        const y1 = @min(self.bottom(), other.bottom());
        if (x1 <= x0 or y1 <= y0) return .empty;
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// Shrinks this rectangle by `pad_x` on left/right and `pad_y` on top/bottom.
    pub fn inset(self: Rect, pad_x: u16, pad_y: u16) Rect {
        const dx = pad_x *| 2;
        const dy = pad_y *| 2;
        if (self.w <= dx or self.h <= dy) return .empty;
        return .{
            .x = self.x + pad_x,
            .y = self.y + pad_y,
            .w = self.w - dx,
            .h = self.h - dy,
        };
    }

    /// Returns the inner area inside a 1-cell border.
    pub fn inner(self: Rect) Rect {
        return self.inset(1, 1);
    }
};

/// 128-bit packed terminal cell (TrueColor `fg` + `bg` + `attrs` + glyph inline).
/// Two cells compare equal in a single 128-bit equality check.
pub const Cell = packed struct(u128) {
    /// Unicode codepoint (when `!is_grapheme`) or `GraphemePool` index (when `is_grapheme`).
    glyph: u21 = ' ',
    /// `true` when `glyph` indexes into the frame's `GraphemePool`.
    is_grapheme: bool = false,
    /// `0` = wide continuation, `1` = normal, `2` = wide, `3` = Kitty image placeholder.
    width: u2 = 1,
    /// Inline foreground, background, and text attributes (80 bits).
    style: Style = .{},
    /// Zeroed padding to maintain deterministic 128-bit equality.
    _pad: u24 = 0,

    /// Default blank cell (`' '`, default style).
    pub const blank: Cell = .{};

    /// Single-instruction 128-bit bitcast equality.
    pub fn eql(self: Cell, other: Cell) bool {
        return @as(u128, @bitCast(self)) == @as(u128, @bitCast(other));
    }
};

/// Border glyph preset for box drawing.
pub const BorderStyle = enum {
    none,
    single,
    rounded,
    double,
    heavy,
    ascii,

    /// Box-drawing codepoints for each border corner and edge.
    pub const Glyphs = struct {
        tl: u21,
        tr: u21,
        bl: u21,
        br: u21,
        h: u21,
        v: u21,
    };

    /// Returns the Unicode box-drawing glyph set for this border preset.
    pub fn glyphs(self: BorderStyle) Glyphs {
        return switch (self) {
            .none => .{ .tl = ' ', .tr = ' ', .bl = ' ', .br = ' ', .h = ' ', .v = ' ' },
            .single => .{ .tl = '┌', .tr = '┐', .bl = '└', .br = '┘', .h = '─', .v = '│' },
            .rounded => .{ .tl = '╭', .tr = '╮', .bl = '╰', .br = '╯', .h = '─', .v = '│' },
            .double => .{ .tl = '╔', .tr = '╗', .bl = '╚', .br = '╝', .h = '═', .v = '║' },
            .heavy => .{ .tl = '┏', .tr = '┓', .bl = '┗', .br = '┛', .h = '━', .v = '┃' },
            .ascii => .{ .tl = '+', .tr = '+', .bl = '+', .br = '+', .h = '-', .v = '|' },
        };
    }
};

/// Reusable per-frame pool storing multi-codepoint grapheme clusters (combining/ZWJ/flags)
/// so the hot `Cell` matrix stays flat and fixed-width.
pub const GraphemePool = struct {
    bytes: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,

    const Span = struct {
        start: u32,
        len: u16,
    };

    /// Releases retained pool memory.
    pub fn deinit(self: *GraphemePool, gpa: Allocator) void {
        self.bytes.deinit(gpa);
        self.spans.deinit(gpa);
    }

    /// Resets the pool for a new frame while retaining allocated capacity.
    pub fn clearRetainingCapacity(self: *GraphemePool) void {
        self.bytes.clearRetainingCapacity();
        self.spans.clearRetainingCapacity();
    }

    /// Stores `cluster_bytes` in the pool and returns its 21-bit handle, or `null`
    /// if capacity/limit is exceeded.
    pub fn intern(self: *GraphemePool, gpa: Allocator, cluster_bytes: []const u8) ?u21 {
        if (cluster_bytes.len == 0 or cluster_bytes.len > std.math.maxInt(u16)) return null;
        if (self.spans.items.len >= (1 << 20)) return null;
        if (self.bytes.items.len + cluster_bytes.len > std.math.maxInt(u32)) return null;
        const start: u32 = @intCast(self.bytes.items.len);
        self.bytes.appendSlice(gpa, cluster_bytes) catch return null;
        const idx: u21 = @intCast(self.spans.items.len);
        self.spans.append(gpa, .{ .start = start, .len = @intCast(cluster_bytes.len) }) catch return null;
        return idx;
    }

    /// Resolves a stored cluster handle back to its UTF-8 bytes.
    pub fn get(self: *const GraphemePool, handle: u21) []const u8 {
        const idx: usize = handle;
        if (idx >= self.spans.items.len) return " ";
        const sp = self.spans.items[idx];
        return self.bytes.items[sp.start .. sp.start + sp.len];
    }
};
