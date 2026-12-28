//! Virtualized scrollable viewport (`ScrollView`) with zero-steady-state-alloc
//! contiguous line & styled-run pools, sticky-bottom auto-follow, scrollbar,
//! and smooth line-by-line Kitty Graphics viewport clipping.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const input = @import("../input.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const graphics = @import("../graphics.zig");
const gallery = @import("gallery.zig");
const math_png = @import("math_png.zig");

const Allocator = std.mem.Allocator;

/// One styled run stored inside `ScrollView`'s contiguous byte pool.
pub const RunSpan = struct {
    byte_start: u32,
    byte_len: u32,
    style: style.Style,
    /// Margin, marker or time: drawn, but left out when the line is copied.
    decor: bool = false,
};

/// One visual line referencing a contiguous slice of `RunSpan`s.
pub const LineEntry = struct {
    run_start: u32,
    run_count: u16,
    bg_fill: style.Color = .default,
    /// Columns covered by `bg_fill` (`bg_x1` is clipped to the viewport).
    bg_x0: u16 = 0,
    bg_x1: u16 = std.math.maxInt(u16),
    /// Two colored cells in the margin, at the start of a step or of a message.
    mark: Mark = .none,
    mark_style: style.Style = .{},

    /// Shape of the colored cells: `half` follows a step of the same color.
    pub const Mark = enum { none, full, half };
    /// Column of the colored cells.
    pub const mark_x: u16 = 2;
};

/// An image embedded in the virtual document at row range `[start_row .. start_row + full_rows)`.
pub const ImageAnchor = struct {
    start_row: usize,
    indent_cols: u16 = 2,
    image_id: u32,
    placement_id: u32,
    full_cols: u16,
    full_rows: u16,
    px_w: u32,
    px_h: u32,
    label: []const u8 = "",
    kitty_graphics: bool = false,
    /// Small copy drawn with characters when the terminal shows no image.
    mosaic: ?protocol.png.RgbImage = null,
    /// A picture one can open, and not a formula.
    picture: bool = false,
    /// Kitty z-index (`0` = standard placeholder cells, `1` = overlay preserving underlying text).
    z_index: i32 = 0,
};

/// Interactive math block region inside `ScrollView` supporting hover toolbar & click-to-copy.
pub const MathRegion = struct {
    start_row: usize,
    row_count: u16,
    indent_cols: u16 = 2,
    latex_start: u32,
    latex_len: u32,
    block_hash: u64,
    mode: math_png.MathRenderMode,
    backend: math_png.BackendUsed = .pure_zig,
};

/// Which hover action button on a math block is targeted.
pub const MathButton = enum { none, latex, png, mode };

/// Interactive fenced code block region inside `ScrollView` supporting `[Copy]` click-to-copy (`#37`).
pub const CodeRegion = struct {
    header_row: usize,
    row_count: u16,
    indent_cols: u16 = 2,
    code_start: u32,
    code_len: u32,
};

/// Screen-space clickable `[Copy]` button hitbox recorded for one visible `CodeRegion`.
pub const CodeHit = struct {
    region_idx: usize,
    btn_copy: buffer.Rect,
};

/// Action returned by `ScrollView.handleMouse` when hovering, clicking math/code, or drag-selecting text.
pub const MathMouseEvent = union(enum) {
    none,
    hover_changed,
    selection_changed,
    copy_selection,
    copy_code: []const u8,
    copy_latex: []const u8,
    copy_png: []const u8,
    cycle_mode: u64,
};

/// Document-space cursor coordinate `(line, col)` used for mouse drag text selection.
pub const SelPos = struct {
    line: usize,
    col: u16,
};

/// Screen-space clickable hitbox recorded for one visible `MathRegion` during `render()`.
pub const MathHit = struct {
    region_idx: usize,
    block_rect: buffer.Rect,
    btn_latex: buffer.Rect,
    btn_png: buffer.Rect,
    btn_mode: buffer.Rect,
};

/// Virtualized scrollable document widget with reusable frame pools.
pub const ScrollView = struct {
    /// Maximum number of visible interactive math hitboxes tracked per frame.
    pub const max_math_hits: usize = 16;
    /// Maximum number of visible fenced code block `[Copy]` hitboxes tracked per frame.
    pub const max_code_hits: usize = 32;

    text_pool: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(RunSpan) = .empty,
    lines: std.ArrayList(LineEntry) = .empty,
    images: std.ArrayList(ImageAnchor) = .empty,
    /// Where the pictures of a frame are written down.
    places: ?*gallery.Places = null,
    math_regions: std.ArrayList(MathRegion) = .empty,
    code_regions: std.ArrayList(CodeRegion) = .empty,

    /// Screen-space hitboxes populated during the latest `render()` call.
    math_hits: [max_math_hits]MathHit = undefined,
    math_hit_count: u8 = 0,
    code_hits: [max_code_hits]CodeHit = undefined,
    code_hit_count: u8 = 0,
    hovered_math_idx: ?usize = null,
    hovered_btn: MathButton = .none,
    hovered_code_idx: ?usize = null,
    copied_flash_idx: ?usize = null,
    copied_flash_until_tick: u64 = 0,
    code_copied_flash_idx: ?usize = null,
    code_copied_flash_until_tick: u64 = 0,
    last_click_idx: ?usize = null,
    last_click_tick: u64 = 0,

    /// Distance in visual lines from the bottom (`0` = pinned to latest streaming output).
    scroll_from_bottom: usize = 0,
    show_scrollbar: bool = true,
    /// Column where the text block ends, for the words set against it (`0`: the viewport).
    right_edge: u16 = 0,
    /// Optional line height cached from the last `render()` call (for page scroll).
    last_viewport_rows: u16 = 20,
    /// Last rendered content viewport rect & top line index (used for mouse drag selection).
    last_content_rect: buffer.Rect = .empty,
    last_start_line: usize = 0,
    /// Active mouse drag text selection range (inclusive-start, exclusive-end in doc coords).
    sel_anchor: ?SelPos = null,
    sel_head: ?SelPos = null,
    sel_dragging: bool = false,

    /// Releases all retained pool buffers.
    pub fn deinit(self: *ScrollView, gpa: Allocator) void {
        self.text_pool.deinit(gpa);
        self.runs.deinit(gpa);
        self.lines.deinit(gpa);
        self.images.deinit(gpa);
        self.math_regions.deinit(gpa);
        self.code_regions.deinit(gpa);
    }

    /// Clears all lines and images while retaining allocated buffer capacity (0 steady-state allocs).
    pub fn clearRetainingCapacity(self: *ScrollView) void {
        self.text_pool.clearRetainingCapacity();
        self.runs.clearRetainingCapacity();
        self.lines.clearRetainingCapacity();
        self.images.clearRetainingCapacity();
        self.math_regions.clearRetainingCapacity();
        self.code_regions.clearRetainingCapacity();
        self.math_hit_count = 0;
        self.code_hit_count = 0;
    }

    /// Starts a new visual line and returns its index.
    pub fn beginLine(self: *ScrollView, gpa: Allocator, bg_fill: style.Color) Allocator.Error!usize {
        const idx = self.lines.items.len;
        try self.lines.append(gpa, .{
            .run_start = @intCast(self.runs.items.len),
            .run_count = 0,
            .bg_fill = bg_fill,
        });
        return idx;
    }

    /// Appends a styled text run to the most recently started line.
    pub fn pushRun(self: *ScrollView, gpa: Allocator, text: []const u8, st: style.Style) Allocator.Error!void {
        if (self.lines.items.len == 0) _ = try self.beginLine(gpa, .default);
        if (text.len == 0) return;
        const start: u32 = @intCast(self.text_pool.items.len);
        try self.text_pool.appendSlice(gpa, text);
        try self.runs.append(gpa, .{
            .byte_start = start,
            .byte_len = @intCast(text.len),
            .style = st,
        });
        self.lines.items[self.lines.items.len - 1].run_count +|= 1;
    }

    /// Puts colored cells in the margin of line `row`.
    pub fn setMark(self: *ScrollView, row: usize, shape: LineEntry.Mark, st: style.Style) void {
        self.lines.items[row].mark = shape;
        self.lines.items[row].mark_style = st;
    }

    /// Appends a run that is drawn but never copied (margins, colored squares, rules).
    pub fn pushDecor(self: *ScrollView, gpa: Allocator, text: []const u8, st: style.Style) Allocator.Error!void {
        const before = self.runs.items.len;
        try self.pushRun(gpa, text, st);
        if (self.runs.items.len > before) self.runs.items[before].decor = true;
    }

    /// Appends `n` decor spaces.
    pub fn pushPad(self: *ScrollView, gpa: Allocator, n: usize, st: style.Style) Allocator.Error!void {
        const spaces: [64]u8 = @splat(' ');
        var left = n;
        while (left > 0) {
            const k = @min(left, spaces.len);
            try self.pushDecor(gpa, spaces[0..k], st);
            left -= k;
        }
    }

    /// Columns taken so far by the most recently started line.
    pub fn lineWidth(self: *const ScrollView) usize {
        if (self.lines.items.len == 0) return 0;
        const line = self.lines.items[self.lines.items.len - 1];
        var w: usize = 0;
        for (self.runs.items[line.run_start .. line.run_start + line.run_count]) |run| {
            w += unicode.displayWidth(self.text_pool.items[run.byte_start .. run.byte_start + run.byte_len]);
        }
        return w;
    }

    /// Sets `text` against column `edge` of the current line (skipped when there is no room).
    pub fn pushRight(self: *ScrollView, gpa: Allocator, text: []const u8, edge: u16, st: style.Style) Allocator.Error!void {
        const used = self.lineWidth();
        const w = unicode.displayWidth(text);
        if (used + 1 + w > edge) return;
        try self.pushPad(gpa, edge - w - used, .{});
        try self.pushDecor(gpa, text, st);
    }

    /// Length of every pool, to go back to with `truncate`.
    pub const Mark = struct {
        text: usize = 0,
        runs: usize = 0,
        lines: usize = 0,
        images: usize = 0,
        math: usize = 0,
        code: usize = 0,
    };

    /// Remembers where the document ends now.
    pub fn mark(self: *const ScrollView) Mark {
        return .{
            .text = self.text_pool.items.len,
            .runs = self.runs.items.len,
            .lines = self.lines.items.len,
            .images = self.images.items.len,
            .math = self.math_regions.items.len,
            .code = self.code_regions.items.len,
        };
    }

    /// Drops everything appended after `m`, so that only the end of a long document is built again.
    pub fn truncate(self: *ScrollView, m: Mark) void {
        self.text_pool.shrinkRetainingCapacity(m.text);
        self.runs.shrinkRetainingCapacity(m.runs);
        self.lines.shrinkRetainingCapacity(m.lines);
        self.images.shrinkRetainingCapacity(m.images);
        self.math_regions.shrinkRetainingCapacity(m.math);
        self.code_regions.shrinkRetainingCapacity(m.code);
        self.math_hit_count = 0;
        self.code_hit_count = 0;
    }

    /// Appends one complete single-style line.
    pub fn pushLine(self: *ScrollView, gpa: Allocator, text: []const u8, st: style.Style) Allocator.Error!void {
        _ = try self.beginLine(gpa, .default);
        try self.pushRun(gpa, text, st);
    }

    /// Appends an empty blank separator line.
    pub fn pushBlank(self: *ScrollView, gpa: Allocator) Allocator.Error!void {
        _ = try self.beginLine(gpa, .default);
    }

    /// Wraps `text` by words/graphemes to fit `max_w` columns and appends the resulting lines.
    pub fn pushWrapped(
        self: *ScrollView,
        gpa: Allocator,
        text: []const u8,
        max_w: u16,
        indent: []const u8,
        st: style.Style,
    ) Allocator.Error!void {
        const indent_w: u16 = @intCast(@min(unicode.displayWidth(indent), max_w));
        const avail_w: u16 = @max(@as(u16, 8), max_w -| indent_w);

        var para_it = std.mem.splitScalar(u8, text, '\n');
        while (para_it.next()) |para| {
            if (para.len == 0) {
                try self.pushBlank(gpa);
                continue;
            }
            _ = try self.beginLine(gpa, .default);
            if (indent.len > 0) try self.pushDecor(gpa, indent, .{});
            var cur_w: usize = 0;

            var word_it = std.mem.tokenizeScalar(u8, para, ' ');
            while (word_it.next()) |word| {
                const w_cols = unicode.displayWidth(word);
                if (cur_w > 0 and cur_w + 1 + w_cols > avail_w) {
                    _ = try self.beginLine(gpa, .default);
                    if (indent.len > 0) try self.pushDecor(gpa, indent, .{});
                    cur_w = 0;
                }
                if (cur_w > 0) {
                    try self.pushRun(gpa, " ", st);
                    cur_w += 1;
                }
                if (w_cols <= avail_w) {
                    try self.pushRun(gpa, word, st);
                    cur_w += w_cols;
                } else {
                    // Hard-wrap overlong token (URLs/hashes) cleanly on grapheme boundaries.
                    var rest = word;
                    while (rest.len > 0) {
                        const room = avail_w -| @as(u16, @intCast(@min(cur_w, avail_w)));
                        if (room == 0) {
                            _ = try self.beginLine(gpa, .default);
                            if (indent.len > 0) try self.pushDecor(gpa, indent, .{});
                            cur_w = 0;
                            continue;
                        }
                        const cut = unicode.truncateToWidth(rest, room);
                        if (cut.slice.len == 0) break;
                        try self.pushRun(gpa, cut.slice, st);
                        cur_w += cut.cols;
                        rest = rest[cut.slice.len..];
                        if (rest.len > 0) {
                            _ = try self.beginLine(gpa, .default);
                            if (indent.len > 0) try self.pushDecor(gpa, indent, .{});
                            cur_w = 0;
                        }
                    }
                }
            }
        }
    }

    /// Reserves `full_rows` visual rows for an embedded Kitty image (with smooth scroll clipping).
    pub fn pushImage(self: *ScrollView, gpa: Allocator, anchor: ImageAnchor) Allocator.Error!void {
        var placed = anchor;
        placed.start_row = self.lines.items.len;
        try self.images.append(gpa, placed);
        for (0..anchor.full_rows) |_| {
            try self.pushBlank(gpa);
        }
    }

    /// Attaches an image anchor directly to an existing `start_row` without appending blank rows
    /// (used for `z=1` opaque overlays over hidden copyable LaTeX text lines).
    pub fn attachImageAt(self: *ScrollView, gpa: Allocator, anchor: ImageAnchor) Allocator.Error!void {
        try self.images.append(gpa, anchor);
    }

    /// Registers an interactive math block spanning `[start_row .. start_row + row_count)`.
    pub fn pushMathRegion(
        self: *ScrollView,
        gpa: Allocator,
        start_row: usize,
        row_count: u16,
        indent_cols: u16,
        latex: []const u8,
        block_hash: u64,
        mode: math_png.MathRenderMode,
        backend: math_png.BackendUsed,
    ) Allocator.Error!void {
        const l_start: u32 = @intCast(self.text_pool.items.len);
        try self.text_pool.appendSlice(gpa, latex);
        try self.math_regions.append(gpa, .{
            .start_row = start_row,
            .row_count = row_count,
            .indent_cols = indent_cols,
            .latex_start = l_start,
            .latex_len = @intCast(latex.len),
            .block_hash = block_hash,
            .mode = mode,
            .backend = backend,
        });
    }

    /// Registers a copyable fenced code block region storing its raw un-wrapped contents (`#37`).
    pub fn pushCodeRegion(
        self: *ScrollView,
        gpa: Allocator,
        header_row: usize,
        row_count: u16,
        indent_cols: u16,
        raw_code: []const u8,
    ) Allocator.Error!void {
        const start: u32 = @intCast(self.text_pool.items.len);
        try self.text_pool.appendSlice(gpa, raw_code);
        try self.code_regions.append(gpa, .{
            .header_row = header_row,
            .row_count = row_count,
            .indent_cols = indent_cols,
            .code_start = start,
            .code_len = @intCast(raw_code.len),
        });
    }

    /// Returns the raw un-wrapped text of the most recent fenced code block, or `null` if none.
    pub fn latestCodeBlock(self: *const ScrollView) ?[]const u8 {
        if (self.code_regions.items.len == 0) return null;
        const reg = self.code_regions.items[self.code_regions.items.len - 1];
        return self.text_pool.items[reg.code_start .. reg.code_start + reg.code_len];
    }

    /// Advances transient copy-flash timer on animation ticks, returning `true` if redraw needed.
    pub fn tick(self: *ScrollView, current_tick: u64) bool {
        var dirty = false;
        if (self.copied_flash_idx != null and current_tick >= self.copied_flash_until_tick) {
            self.copied_flash_idx = null;
            dirty = true;
        }
        if (self.code_copied_flash_idx != null and current_tick >= self.code_copied_flash_until_tick) {
            self.code_copied_flash_idx = null;
            dirty = true;
        }
        return dirty;
    }

    /// Handles mouse hover & click events over interactive math blocks (action buttons + double-click).
    pub fn handleMouse(self: *ScrollView, m: input.MouseEvent, current_tick: u64) MathMouseEvent {
        if (m.kind == .move) {
            var next_code_idx: ?usize = null;
            for (self.code_hits[0..self.code_hit_count]) |chit| {
                if (rectContains(chit.btn_copy, m.col, m.row)) {
                    next_code_idx = chit.region_idx;
                    break;
                }
            }
            var next_idx: ?usize = null;
            var next_btn: MathButton = .none;
            for (self.math_hits[0..self.math_hit_count]) |hit| {
                if (rectContains(hit.btn_latex, m.col, m.row)) {
                    next_idx = hit.region_idx;
                    next_btn = .latex;
                    break;
                } else if (rectContains(hit.btn_png, m.col, m.row)) {
                    next_idx = hit.region_idx;
                    next_btn = .png;
                    break;
                } else if (rectContains(hit.btn_mode, m.col, m.row)) {
                    next_idx = hit.region_idx;
                    next_btn = .mode;
                    break;
                } else if (rectContains(hit.block_rect, m.col, m.row)) {
                    next_idx = hit.region_idx;
                    next_btn = .none;
                    break;
                }
            }
            if (next_idx != self.hovered_math_idx or next_btn != self.hovered_btn or next_code_idx != self.hovered_code_idx) {
                self.hovered_math_idx = next_idx;
                self.hovered_btn = next_btn;
                self.hovered_code_idx = next_code_idx;
                return .hover_changed;
            }
            return .none;
        }

        if (m.kind == .press and m.button == .left) {
            for (self.code_hits[0..self.code_hit_count]) |chit| {
                if (chit.region_idx >= self.code_regions.items.len) continue;
                if (rectContains(chit.btn_copy, m.col, m.row)) {
                    const reg = self.code_regions.items[chit.region_idx];
                    self.code_copied_flash_idx = chit.region_idx;
                    self.code_copied_flash_until_tick = current_tick + 18;
                    return .{ .copy_code = self.text_pool.items[reg.code_start .. reg.code_start + reg.code_len] };
                }
            }
            for (self.math_hits[0..self.math_hit_count]) |hit| {
                if (hit.region_idx >= self.math_regions.items.len) continue;
                const reg = self.math_regions.items[hit.region_idx];
                const latex = self.text_pool.items[reg.latex_start .. reg.latex_start + reg.latex_len];
                if (rectContains(hit.btn_latex, m.col, m.row)) {
                    self.copied_flash_idx = hit.region_idx;
                    self.copied_flash_until_tick = current_tick + 18;
                    return .{ .copy_latex = latex };
                }
                if (rectContains(hit.btn_png, m.col, m.row)) {
                    self.copied_flash_idx = hit.region_idx;
                    self.copied_flash_until_tick = current_tick + 18;
                    return .{ .copy_png = latex };
                }
                if (rectContains(hit.btn_mode, m.col, m.row)) {
                    return .{ .cycle_mode = reg.block_hash };
                }
                if (rectContains(hit.block_rect, m.col, m.row)) {
                    if (self.last_click_idx == hit.region_idx and current_tick -| self.last_click_tick <= 6) {
                        self.last_click_idx = null;
                        self.copied_flash_idx = hit.region_idx;
                        self.copied_flash_until_tick = current_tick + 18;
                        return .{ .copy_latex = latex };
                    }
                    self.last_click_idx = hit.region_idx;
                    self.last_click_tick = current_tick;
                    return .none;
                }
            }
            if (self.hitPos(m.col, m.row)) |pos| {
                self.sel_anchor = pos;
                self.sel_head = pos;
                self.sel_dragging = true;
                return .selection_changed;
            }
            if (self.sel_anchor != null) {
                self.clearSelection();
                return .selection_changed;
            }
        }

        if (m.kind == .drag and self.sel_dragging) {
            if (self.hitPosClamped(m.col, m.row)) |pos| {
                if (self.sel_head == null or self.sel_head.?.line != pos.line or self.sel_head.?.col != pos.col) {
                    self.sel_head = pos;
                    return .selection_changed;
                }
            }
            return .none;
        }

        if (m.kind == .release and self.sel_dragging) {
            self.sel_dragging = false;
            if (self.hitPosClamped(m.col, m.row)) |pos| self.sel_head = pos;
            if (self.orderedSelection()) |rng| {
                if (rng.start.line != rng.end.line or rng.start.col != rng.end.col) {
                    return .copy_selection;
                }
            }
            self.clearSelection();
            return .selection_changed;
        }
        return .none;
    }

    /// Clears any active mouse text selection.
    pub fn clearSelection(self: *ScrollView) void {
        self.sel_anchor = null;
        self.sel_head = null;
        self.sel_dragging = false;
    }

    /// Extracts the plain UTF-8 text covered by the current mouse selection (caller frees).
    pub fn extractSelectedTextAlloc(self: *const ScrollView, gpa: Allocator) Allocator.Error!?[]u8 {
        const rng = self.orderedSelection() orelse return null;
        if (rng.start.line == rng.end.line and rng.start.col == rng.end.col) return null;
        if (self.lines.items.len == 0) return null;

        const max_line = @min(rng.end.line, self.lines.items.len - 1);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        var li = rng.start.line;
        while (li <= max_line) : (li += 1) {
            if (li > rng.start.line) try out.append(gpa, '\n');
            const c0: u16 = if (li == rng.start.line) rng.start.col else 0;
            const c1: u16 = if (li == rng.end.line) rng.end.col else std.math.maxInt(u16);
            try self.appendLineCols(gpa, li, c0, c1, &out);
        }
        if (out.items.len == 0) {
            out.deinit(gpa);
            return null;
        }
        return try out.toOwnedSlice(gpa);
    }

    fn orderedSelection(self: *const ScrollView) ?struct { start: SelPos, end: SelPos } {
        const a = self.sel_anchor orelse return null;
        const b = self.sel_head orelse return null;
        if (a.line < b.line or (a.line == b.line and a.col <= b.col)) {
            return .{ .start = a, .end = b };
        }
        return .{ .start = b, .end = a };
    }

    fn hitPos(self: *const ScrollView, col: u16, row: u16) ?SelPos {
        const r = self.last_content_rect;
        if (!rectContains(r, col, row) or self.lines.items.len == 0) return null;
        const line = @min(self.last_start_line + (row - r.y), self.lines.items.len - 1);
        return .{ .line = line, .col = col - r.x };
    }

    fn hitPosClamped(self: *const ScrollView, col: u16, row: u16) ?SelPos {
        const r = self.last_content_rect;
        if (r.isEmpty() or self.lines.items.len == 0) return null;
        const clamped_row = std.math.clamp(row, r.y, r.y +| (r.h -| 1));
        const clamped_col = std.math.clamp(col, r.x, r.x +| r.w);
        const line = @min(self.last_start_line + (clamped_row - r.y), self.lines.items.len - 1);
        return .{ .line = line, .col = clamped_col - r.x };
    }

    fn appendLineCols(self: *const ScrollView, gpa: Allocator, line_idx: usize, col_start: u16, col_end: u16, out: *std.ArrayList(u8)) Allocator.Error!void {
        const line = self.lines.items[line_idx];
        var cur_col: u16 = 0;
        const r_end = line.run_start + line.run_count;
        for (self.runs.items[line.run_start..r_end]) |run| {
            const txt = self.text_pool.items[run.byte_start .. run.byte_start + run.byte_len];
            if (run.decor) {
                cur_col +|= @intCast(@min(unicode.displayWidth(txt), std.math.maxInt(u16)));
                continue;
            }
            var it = unicode.GraphemeIterator.init(txt);
            while (it.next()) |cluster| {
                if (cluster.width == 0) continue;
                if (cur_col >= col_start and cur_col < col_end) {
                    try out.appendSlice(gpa, cluster.bytes);
                }
                cur_col +|= cluster.width;
            }
        }
    }

    /// Scrolls upward (into history) by `delta` lines.
    pub fn scrollUp(self: *ScrollView, delta: usize) void {
        const max_s = self.maxScroll();
        self.scroll_from_bottom = @min(max_s, self.scroll_from_bottom +| delta);
    }

    /// Scrolls downward (toward latest content) by `delta` lines.
    pub fn scrollDown(self: *ScrollView, delta: usize) void {
        self.scroll_from_bottom -|= delta;
    }

    /// Pins the viewport back to the bottom (auto-follow).
    pub fn scrollToBottom(self: *ScrollView) void {
        self.scroll_from_bottom = 0;
    }

    /// Scrolls to the very top of the document.
    pub fn scrollToTop(self: *ScrollView) void {
        self.scroll_from_bottom = self.maxScroll();
    }

    /// Scrolls just enough to show the picture `image_id`. Returns `false` when it is not there.
    pub fn reveal(self: *ScrollView, image_id: u32) bool {
        const img = for (self.images.items) |i| {
            if (i.image_id == image_id) break i;
        } else return false;
        const vis: usize = self.last_viewport_rows;
        const total = self.lines.items.len;
        const first = total -| vis -| self.scroll_from_bottom;
        const end = img.start_row + img.full_rows;
        if (img.start_row < first + 1 or img.full_rows + 2 > vis) {
            self.scroll_from_bottom = @min(self.maxScroll(), total -| vis -| (img.start_row -| 1));
        } else if (end + 1 > first + vis) self.scroll_from_bottom = total -| (end + 1);
        return true;
    }

    /// Returns total visual line count.
    pub fn lineCount(self: *const ScrollView) usize {
        return self.lines.items.len;
    }

    fn maxScroll(self: *const ScrollView) usize {
        const total = self.lines.items.len;
        const vis: usize = self.last_viewport_rows;
        return if (total > vis) total - vis else 0;
    }

    /// 2-pass intrinsic sizing: absorbs leftover vertical and horizontal viewport space.
    pub fn measure(self: *const ScrollView, avail: layout.SizeLimits) layout.SizeHint {
        _ = self;
        return .{
            .min = .{ .w = @min(avail.max_w, 16), .h = @min(avail.max_h, 4) },
            .preferred = .{ .w = avail.max_w, .h = avail.max_h },
            .max = .unbounded,
            .flex = 1,
            .priority = 220,
        };
    }

    /// Renders visible lines, smoothly clipped Kitty image placements, and optional scrollbar.
    pub fn render(self: *const ScrollView, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() == 0 or surf.height() == 0) return;

        const total = self.lines.items.len;
        const vis: usize = surf.height();
        // The bar only says where one is in the past: at the end there is nothing to say.
        const needs_bar = self.show_scrollbar and total > vis and surf.width() > 4 and self.scroll_from_bottom > 0;
        const content_w: u16 = if (self.show_scrollbar and surf.width() > 4) surf.width() - 1 else surf.width();
        const edge: u16 = if (self.right_edge > 0) @min(self.right_edge, content_w) else content_w -| 1;
        const content = surf.sub(.{ .x = 0, .y = 0, .w = content_w, .h = surf.height() });

        const max_s = if (total > vis) total - vis else 0;
        const clamped = @min(self.scroll_from_bottom, max_s);
        const start_line = max_s - clamped;
        const end_line = @min(total, start_line + vis);

        const mut_self_top: *ScrollView = @constCast(self);
        mut_self_top.last_content_rect = .{ .x = surf.clip.x, .y = surf.clip.y, .w = content_w, .h = surf.height() };
        mut_self_top.last_start_line = start_line;
        const sel_opt = self.orderedSelection();

        var row_y: u16 = 0;
        for (self.lines.items[start_line..end_line], 0..) |line, rel_i| {
            const doc_line = start_line + rel_i;
            if (line.bg_fill.tag != .default) {
                const x0 = @min(line.bg_x0, content_w);
                content.fill(.{ .x = x0, .y = row_y, .w = @min(line.bg_x1, content_w) -| x0, .h = 1 }, ' ', .{ .bg = line.bg_fill });
            }
            var col: u16 = 0;
            const r_end = line.run_start + line.run_count;
            for (self.runs.items[line.run_start..r_end]) |run| {
                if (col >= content_w) break;
                const txt = self.text_pool.items[run.byte_start .. run.byte_start + run.byte_len];
                col += content.putText(col, row_y, txt, run.style);
            }
            switch (line.mark) {
                .none => {},
                .full => content.fill(.{ .x = LineEntry.mark_x, .y = row_y, .w = 2, .h = 1 }, ' ', line.mark_style),
                .half => content.drawHLine(LineEntry.mark_x, row_y, 2, '▄', line.mark_style),
            }
            if (sel_opt) |rng| {
                if (doc_line >= rng.start.line and doc_line <= rng.end.line) {
                    const c0: u16 = if (doc_line == rng.start.line) @min(rng.start.col, content_w) else 0;
                    const c1: u16 = if (doc_line == rng.end.line) @min(rng.end.col, content_w) else @min(col, content_w);
                    var sx = c0;
                    while (sx < c1) : (sx += 1) {
                        content.invertCell(sx, row_y);
                    }
                }
            }
            row_y += 1;
        }

        // Render embedded images with smooth line-by-line scroll clipping.
        for (self.images.items) |img| {
            const rel_row: i32 = @as(i32, @intCast(img.start_row)) - @as(i32, @intCast(start_line));
            const clipped = graphics.clipPlacementToViewport(
                img.indent_cols,
                rel_row,
                img.full_cols,
                img.full_rows,
                img.px_w,
                img.px_h,
                0,
                0,
                content_w,
                surf.height(),
            ) orelse continue;

            const img_rect: buffer.Rect = .{
                .x = clipped.col,
                .y = clipped.row,
                .w = clipped.cols,
                .h = clipped.rows,
            };
            if (img.picture) if (self.places) |ps| ps.add(content, img_rect, img.image_id);
            if (img.kitty_graphics) {
                content.drawImage(img_rect, img.image_id, img.placement_id, clipped.crop, img.z_index);
            } else if (img.mosaic) |m| {
                content.drawMosaic(img_rect, m, img.full_cols, img.full_rows, @intCast(@max(0, -rel_row)));
            } else {
                content.fill(img_rect, ' ', .{ .bg = theme.code_block.bg });
                _ = content.putText(img_rect.x + 1, img_rect.y, img.label, theme.muted.withBg(theme.code_block.bg));
            }
        }

        // Record screen-space hitboxes and paint `[Copy]` pills on visible fenced code blocks (`#37`).
        const mut_self: *ScrollView = @constCast(self);
        mut_self.code_hit_count = 0;
        for (self.code_regions.items, 0..) |creg, c_idx| {
            const rel_hdr: i32 = @as(i32, @intCast(creg.header_row)) - @as(i32, @intCast(start_line));
            if (rel_hdr < 0 or rel_hdr >= @as(i32, surf.height())) continue;
            const hy: u16 = @intCast(rel_hdr);
            const is_flashed = self.code_copied_flash_idx == c_idx;
            const is_hovered = self.hovered_code_idx == c_idx;
            const lbl: []const u8 = if (is_flashed) "copied" else "copy";
            const lbl_w: u16 = @intCast(lbl.len);
            if (edge <= creg.indent_cols + lbl_w + 8) continue;
            const bx: u16 = edge - lbl_w;
            const btn_st = if (is_flashed)
                theme.success
            else if (is_hovered)
                theme.text.merge(.{ .attrs = .{ .underline = true } })
            else
                theme.muted.merge(.{ .attrs = .{ .underline = true } });
            _ = content.putText(bx, hy, lbl, btn_st);
            if (mut_self.code_hit_count < max_code_hits) {
                mut_self.code_hits[mut_self.code_hit_count] = .{
                    .region_idx = c_idx,
                    .btn_copy = .{
                        .x = surf.clip.x + bx,
                        .y = surf.clip.y + hy,
                        .w = lbl_w,
                        .h = 1,
                    },
                };
                mut_self.code_hit_count += 1;
            }
        }

        // Record screen-space hitboxes and paint hover/copy toolbar on visible math blocks.
        mut_self.math_hit_count = 0;
        for (self.math_regions.items, 0..) |reg, r_idx| {
            const rel_start: i32 = @as(i32, @intCast(reg.start_row)) - @as(i32, @intCast(start_line));
            const rel_end: i32 = rel_start + @as(i32, reg.row_count);
            if (rel_end <= 0 or rel_start >= @as(i32, surf.height())) continue;

            const vis_y0: u16 = @intCast(@max(rel_start, 0));
            const vis_y1: u16 = @intCast(@min(rel_end, @as(i32, surf.height())));
            const footer_rel: i32 = rel_end - 1;
            const footer_visible = footer_rel >= 0 and footer_rel < @as(i32, surf.height());

            const mode_lbl: []const u8 = switch (reg.mode) {
                .png_hd => "text",
                .unicode_2d => "source",
                .latex_raw => "picture",
            };
            const btn_l_lbl = "copy latex";
            const btn_p_lbl = "copy picture";
            const bar_w: u16 = @intCast(btn_l_lbl.len + 3 + btn_p_lbl.len + 3 + mode_lbl.len);

            var hit: MathHit = .{
                .region_idx = r_idx,
                .block_rect = .{
                    .x = surf.clip.x + reg.indent_cols,
                    .y = surf.clip.y + vis_y0,
                    .w = content_w -| reg.indent_cols,
                    .h = vis_y1 - vis_y0,
                },
                .btn_latex = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                .btn_png = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                .btn_mode = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
            };

            if (footer_visible and edge > reg.indent_cols + bar_w + 4) {
                const fy: u16 = @intCast(footer_rel);
                const bx0: u16 = edge -| bar_w;
                const bx1: u16 = bx0 + @as(u16, @intCast(btn_l_lbl.len)) + 3;
                const bx2: u16 = bx1 + @as(u16, @intCast(btn_p_lbl.len)) + 3;
                hit.btn_latex = .{ .x = surf.clip.x + bx0, .y = surf.clip.y + fy, .w = @intCast(btn_l_lbl.len), .h = 1 };
                hit.btn_png = .{ .x = surf.clip.x + bx1, .y = surf.clip.y + fy, .w = @intCast(btn_p_lbl.len), .h = 1 };
                hit.btn_mode = .{ .x = surf.clip.x + bx2, .y = surf.clip.y + fy, .w = @intCast(mode_lbl.len), .h = 1 };

                const is_hovered = self.hovered_math_idx == r_idx;
                const is_flashed = self.copied_flash_idx == r_idx;
                if (is_flashed) {
                    _ = content.putText(edge -| 6, fy, "copied", theme.success);
                } else if (is_hovered) {
                    const st_hi = theme.text.merge(.{ .attrs = .{ .underline = true } });
                    _ = content.putText(bx0, fy, btn_l_lbl, if (self.hovered_btn == .latex) st_hi else theme.muted);
                    _ = content.putText(bx1, fy, btn_p_lbl, if (self.hovered_btn == .png) st_hi else theme.muted);
                    _ = content.putText(bx2, fy, mode_lbl, if (self.hovered_btn == .mode) st_hi else theme.muted);
                }
            }

            if (mut_self.math_hit_count < max_math_hits) {
                mut_self.math_hits[mut_self.math_hit_count] = hit;
                mut_self.math_hit_count += 1;
            }
        }

        // Right-edge scrollbar.
        if (needs_bar) {
            const bar_x = surf.width() - 1;
            const h_u16 = surf.height();
            const thumb_h: u16 = @max(@as(u16, 1), @as(u16, @intCast((@as(usize, h_u16) * vis) / total)));
            const track_span = h_u16 -| thumb_h;
            const thumb_y: u16 = if (max_s > 0)
                @intCast((start_line * @as(usize, track_span)) / max_s)
            else
                0;

            surf.drawVLine(bar_x, thumb_y, thumb_h, '▐', theme.border);
        }
    }
};

fn rectContains(r: buffer.Rect, col: u16, row: u16) bool {
    return !r.isEmpty() and col >= r.x and col < r.x +| r.w and row >= r.y and row < r.y +| r.h;
}

// ---- Unit tests ------------------------------------------------------------

test "ScrollView renders sticky-bottom viewport, scrollbar, and clipped Kitty image" {
    const gpa = std.testing.allocator;
    var sv: ScrollView = .{};
    defer sv.deinit(gpa);

    try sv.pushLine(gpa, "line 0", .{});
    try sv.pushImage(gpa, .{
        .start_row = 0,
        .image_id = 9,
        .placement_id = 1,
        .full_cols = 16,
        .full_rows = 6,
        .px_w = 160,
        .px_h = 120,
        .kitty_graphics = true,
    });
    try sv.pushLine(gpa, "line bottom", .{});

    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.kitty_graphics = true;
    try screen.resize(40, 5);

    // At bottom (`scroll_from_bottom == 0`), viewport shows rows [3..8):
    // top 2 rows of image (rows 1..2) are scrolled off -> smooth crop!
    sv.last_viewport_rows = 5;
    screen.beginFrame();
    sv.render(screen.surface(), style.Theme.dark);
    const frame = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, frame, "a=p,i=9,p=1") != null);
    try std.testing.expect(std.mem.find(u8, frame, ",y=40,") != null);

    const last_row = try screen.frontRowTextAlloc(gpa, 4);
    defer gpa.free(last_row);
    try std.testing.expect(std.mem.find(u8, last_row, "line bottom") != null);
}

test "ScrollView mouse drag selects text across lines and extracts UTF-8 selection" {
    const gpa = std.testing.allocator;
    var sv: ScrollView = .{};
    defer sv.deinit(gpa);
    try sv.pushLine(gpa, "hello world", .{});
    try sv.pushLine(gpa, "second line", .{});

    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(40, 4);
    sv.last_viewport_rows = 4;
    screen.beginFrame();
    sv.render(screen.surface(), style.Theme.dark);

    // Drag from (col=6, row=0) -> (col=6, row=1) => "world\nsecond"
    try std.testing.expectEqual(MathMouseEvent.selection_changed, sv.handleMouse(.{ .kind = .press, .button = .left, .col = 6, .row = 0 }, 1));
    try std.testing.expectEqual(MathMouseEvent.selection_changed, sv.handleMouse(.{ .kind = .drag, .button = .left, .col = 6, .row = 1 }, 2));
    try std.testing.expectEqual(MathMouseEvent.copy_selection, sv.handleMouse(.{ .kind = .release, .button = .left, .col = 6, .row = 1 }, 3));

    const sel = (try sv.extractSelectedTextAlloc(gpa)).?;
    defer gpa.free(sel);
    try std.testing.expectEqualStrings("world\nsecond", sel);
}

test "ScrollView decor is drawn but never copied, and truncate goes back to a mark" {
    const gpa = std.testing.allocator;
    var sv: ScrollView = .{};
    defer sv.deinit(gpa);
    _ = try sv.beginLine(gpa, .default);
    try sv.pushPad(gpa, 6, .{});
    try sv.pushRun(gpa, "Read 3 files", .{});
    try sv.pushRight(gpa, "2 s", 30, .{});
    const m = sv.mark();
    try sv.pushLine(gpa, "gone", .{});
    sv.truncate(m);
    try std.testing.expectEqual(@as(usize, 1), sv.lineCount());
    try std.testing.expectEqual(@as(usize, 30), sv.lineWidth());

    sv.sel_anchor = .{ .line = 0, .col = 0 };
    sv.sel_head = .{ .line = 0, .col = 40 };
    const sel = (try sv.extractSelectedTextAlloc(gpa)).?;
    defer gpa.free(sel);
    try std.testing.expectEqualStrings("Read 3 files", sel);
}
