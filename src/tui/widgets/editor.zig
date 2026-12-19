//! Multiline UTF-8 `Editor` widget with auto-growing intrinsic `measure()`,
//! grapheme-safe cursor movement, word jumps, kill commands, bounded history,
//! `Ctrl+V` clipboard PNG/text paste, automatic long-paste collapsing into
//! atomic `[Pasted text #N +Kchars]` & `[Image #N]` chips, and mouse-hover /
//! cursor-focus hit-testing for floating `AttachmentPopover` previews.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const clampUtf8Boundary = protocol.clampUtf8Boundary;
const unicode = @import("../unicode.zig");
const input = @import("../input.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const graphics = @import("../graphics.zig");
const clipboard = @import("../clipboard.zig");
const attachments_mod = @import("attachments.zig");

const Allocator = std.mem.Allocator;

/// Outcome of handling a key or clipboard event inside `Editor`.
pub const EditOutcome = enum {
    ignored,
    changed,
    submit,
};

/// Maximum inline chip hitboxes recorded per frame for zero-alloc mouse hover detection.
pub const max_chip_hits: usize = 16;

/// Multiline UTF-8 text input widget with intrinsic auto-grow sizing and inline chips.
pub const Editor = struct {
    text: std.ArrayList(u8) = .empty,
    /// Byte offset of cursor inside `text.items` (always on a UTF-8 codepoint boundary).
    cursor: usize = 0,
    history: std.ArrayList([]u8) = .empty,
    history_idx: ?usize = null,
    max_history: usize = 128,

    /// Inline image & collapsed long-paste attachment store.
    attachments: attachments_mod.AttachmentStore = .{},
    /// Accumulator used between `paste_start` and `paste_end` bracketed paste events.
    paste_accum: std.ArrayList(u8) = .empty,
    in_paste: bool = false,
    /// Pastes exceeding this byte count or line count collapse into `[Pasted text #N +Kchars]`.
    paste_collapse_bytes: usize = 280,
    paste_collapse_lines: usize = 5,
    /// Pluggable clipboard reader invoked on `Ctrl+V` (overridable in mock tests).
    clipboard_provider: clipboard.Provider = .system,

    /// Screen-space chip bounding boxes recorded on last `render()` (zero heap alloc).
    chip_hits: [max_chip_hits]attachments_mod.ChipHit = undefined,
    chip_hit_count: usize = 0,
    /// Attachment ID currently under the mouse pointer (`null` when not hovering a chip).
    hovered_chip_id: ?u32 = null,

    prompt: []const u8 = "❯ ",
    /// Optional animated spinner glyph replacing `prompt` while the main model is generating.
    busy_spinner: ?u21 = null,
    placeholder: []const u8 = "Message tau… (Enter send, Alt+Enter newline, Ctrl+V paste image, /help)",
    title: []const u8 = "",
    min_lines: u16 = 1,
    max_lines: u16 = 8,
    bordered: bool = true,
    focused: bool = true,

    /// Releases owned text, attachment, paste accumulator, and history buffers.
    pub fn deinit(self: *Editor, gpa: Allocator) void {
        self.text.deinit(gpa);
        self.paste_accum.deinit(gpa);
        self.attachments.deinit(gpa);
        for (self.history.items) |entry| gpa.free(entry);
        self.history.deinit(gpa);
    }

    /// Returns the raw UTF-8 text slice (with inline chip tokens intact).
    pub fn slice(self: *const Editor) []const u8 {
        return self.text.items;
    }

    /// Expands all `[Pasted text #N ...]` chips back to full text for submission (caller frees).
    pub fn expandPromptAlloc(self: *const Editor, gpa: Allocator) Allocator.Error![]u8 {
        return self.attachments.expandTextAlloc(gpa, self.text.items);
    }

    /// Clears the editor text, attachments, hover state, and cursor.
    pub fn clear(self: *Editor, gpa: Allocator) void {
        self.text.clearRetainingCapacity();
        self.paste_accum.clearRetainingCapacity();
        self.attachments.clear(gpa);
        self.cursor = 0;
        self.history_idx = null;
        self.chip_hit_count = 0;
        self.hovered_chip_id = null;
    }

    /// Replaces the current buffer contents with `content` and places cursor at end.
    pub fn setText(self: *Editor, gpa: Allocator, content: []const u8) Allocator.Error!void {
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(gpa, content);
        self.cursor = self.text.items.len;
        self.attachments.pruneUnused(gpa, self.text.items);
    }

    /// Saves `entry` to the bounded prompt history (skipping empty or consecutive duplicates).
    pub fn pushHistory(self: *Editor, gpa: Allocator, entry: []const u8) Allocator.Error!void {
        const trimmed = std.mem.trim(u8, entry, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.history.items.len > 0 and std.mem.eql(u8, self.history.items[self.history.items.len - 1], trimmed)) {
            self.history_idx = null;
            return;
        }
        if (self.history.items.len >= self.max_history) {
            gpa.free(self.history.items[0]);
            std.mem.copyForwards([]u8, self.history.items[0 .. self.history.items.len - 1], self.history.items[1..]);
            _ = self.history.pop();
        }
        const owned = try gpa.dupe(u8, trimmed);
        errdefer gpa.free(owned);
        try self.history.append(gpa, owned);
        self.history_idx = null;
    }

    /// Inserts a single Unicode scalar at `self.cursor`.
    pub fn insertChar(self: *Editor, gpa: Allocator, cp: u21) Allocator.Error!void {
        var utf8_buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &utf8_buf) catch return;
        try self.insertSlice(gpa, utf8_buf[0..len]);
    }

    /// Inserts UTF-8 bytes at `self.cursor` (normalizing `\r\n` and `\r` to `\n`).
    pub fn insertSlice(self: *Editor, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        if (bytes.len == 0) return;
        var i: usize = 0;
        while (i < bytes.len) {
            if (bytes[i] == '\r') {
                try self.text.insert(gpa, self.cursor, '\n');
                self.cursor += 1;
                if (i + 1 < bytes.len and bytes[i + 1] == '\n') i += 1;
                i += 1;
            } else {
                const start = i;
                while (i < bytes.len and bytes[i] != '\r') : (i += 1) {}
                try self.text.insertSlice(gpa, self.cursor, bytes[start..i]);
                self.cursor += (i - start);
            }
        }
        self.history_idx = null;
    }

    /// Attaches a PNG image buffer and inserts its `[Image #N]` chip at the cursor.
    pub fn attachImagePng(
        self: *Editor,
        gpa: Allocator,
        png_bytes: []const u8,
        label: []const u8,
    ) (Allocator.Error || graphics.PngError)!*attachments_mod.Attachment {
        const info = try graphics.parsePngInfo(png_bytes);
        const att = try self.attachments.addImage(gpa, png_bytes, info.width, info.height, label);
        const need_space_before = self.cursor > 0 and self.text.items[self.cursor - 1] != ' ' and self.text.items[self.cursor - 1] != '\n';
        if (need_space_before) try self.insertSlice(gpa, " ");
        try self.insertSlice(gpa, att.token);
        try self.insertSlice(gpa, " ");
        return att;
    }

    /// Begins buffering a bracketed paste sequence (`\x1b[200~`).
    pub fn beginPaste(self: *Editor) void {
        self.in_paste = true;
        self.paste_accum.clearRetainingCapacity();
    }

    /// Appends one chunk of a bracketed paste sequence.
    pub fn appendPasteChunk(self: *Editor, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        if (self.in_paste) {
            try self.paste_accum.appendSlice(gpa, bytes);
        } else {
            try self.insertSlice(gpa, bytes);
        }
    }

    /// Finishes a bracketed paste (`\x1b[201~`): inserts directly if short, or collapses
    /// into an atomic `[Pasted text #N +Kchars]` chip if long.
    pub fn endPaste(self: *Editor, gpa: Allocator) Allocator.Error!void {
        self.in_paste = false;
        if (self.paste_accum.items.len == 0) return;
        const pasted = try normalizeLineEndingsAlloc(gpa, self.paste_accum.items);
        defer gpa.free(pasted);
        self.paste_accum.clearRetainingCapacity();
        try self.insertMaybeCollapsedPaste(gpa, pasted);
    }

    /// Reads the host (or mocked) clipboard on `Ctrl+V`: pastes PNG as `[Image #N]`,
    /// long text as `[Pasted text #N +Kchars]`, or short text directly.
    pub fn pasteFromClipboard(self: *Editor, gpa: Allocator, io: std.Io) Allocator.Error!EditOutcome {
        var content = self.clipboard_provider.read(gpa, io);
        defer content.deinit(gpa);

        switch (content) {
            .empty => return .ignored,
            .image_png => |img| {
                const att = try self.attachments.addImage(gpa, img.bytes, img.px_w, img.px_h, "clipboard.png");
                const need_sp = self.cursor > 0 and self.text.items[self.cursor - 1] != ' ' and self.text.items[self.cursor - 1] != '\n';
                if (need_sp) try self.insertSlice(gpa, " ");
                try self.insertSlice(gpa, att.token);
                try self.insertSlice(gpa, " ");
                return .changed;
            },
            .text => |raw_txt| {
                const norm = try normalizeLineEndingsAlloc(gpa, raw_txt);
                defer gpa.free(norm);
                try self.insertMaybeCollapsedPaste(gpa, norm);
                return .changed;
            },
        }
    }

    /// Updates hover state from a screen-space `input.MouseEvent`. Returns `true` if
    /// hovered attachment changed (caller should mark dirty).
    pub fn handleMouse(self: *Editor, ev: input.MouseEvent) bool {
        if (ev.kind != .move and ev.kind != .drag and ev.kind != .press) return false;
        var found: ?u32 = null;
        for (self.chip_hits[0..self.chip_hit_count]) |hit| {
            if (hit.rect.contains(ev.col, ev.row)) {
                found = hit.attachment_id;
                break;
            }
        }
        if (found != self.hovered_chip_id) {
            self.hovered_chip_id = found;
            return true;
        }
        return false;
    }

    /// Returns the attachment currently previewed — mouse hover takes priority,
    /// falling back to any chip containing or touching the text cursor.
    pub fn activePreviewAttachment(self: *const Editor) ?*const attachments_mod.Attachment {
        if (self.hovered_chip_id) |hid| {
            if (self.attachments.getById(hid)) |att| return att;
        }
        if (self.attachments.chipAtCursor(self.text.items, self.cursor)) |span| {
            return self.attachments.getById(span.attachment_id);
        }
        return null;
    }

    /// Mutable variant of `activePreviewAttachment` (used to lazily upload Kitty graphics).
    pub fn activePreviewAttachmentMut(self: *Editor) ?*attachments_mod.Attachment {
        if (self.hovered_chip_id) |hid| {
            if (self.attachments.getByIdMut(hid)) |att| return att;
        }
        if (self.attachments.chipAtCursor(self.text.items, self.cursor)) |span| {
            return self.attachments.getByIdMut(span.attachment_id);
        }
        return null;
    }

    /// Handles a normalized keyboard event (`Enter` submit, `Alt+Enter`/`Shift+Enter` newline,
    /// atomic chip backspace/delete, UTF-8 word movement, and history).
    pub fn handleKey(self: *Editor, gpa: Allocator, ev: input.KeyEvent) Allocator.Error!EditOutcome {
        if (ev.kind == .release) return .ignored;

        switch (ev.code) {
            .enter => {
                if (ev.mods.alt or ev.mods.shift) {
                    try self.insertChar(gpa, '\n');
                    return .changed;
                }
                return .submit;
            },
            .backspace => {
                if (self.cursor == 0) return .ignored;
                // Atomic chip deletion if cursor is inside or right at the end of a chip.
                if (self.attachments.chipAtCursor(self.text.items, self.cursor)) |span| {
                    if (self.cursor > span.start) {
                        self.removeRange(span.start, span.end);
                        self.cursor = span.start;
                        self.attachments.pruneUnused(gpa, self.text.items);
                        return .changed;
                    }
                }
                if (ev.mods.alt or ev.mods.ctrl) {
                    self.deleteWordBack();
                    self.attachments.pruneUnused(gpa, self.text.items);
                    return .changed;
                }
                const prev = prevCharBoundary(self.text.items, self.cursor);
                self.removeRange(prev, self.cursor);
                self.cursor = prev;
                self.attachments.pruneUnused(gpa, self.text.items);
                return .changed;
            },
            .delete => {
                if (self.cursor >= self.text.items.len) return .ignored;
                if (self.attachments.chipAtCursor(self.text.items, self.cursor)) |span| {
                    if (self.cursor < span.end) {
                        self.removeRange(span.start, span.end);
                        self.cursor = span.start;
                        self.attachments.pruneUnused(gpa, self.text.items);
                        return .changed;
                    }
                }
                const nxt = nextCharBoundary(self.text.items, self.cursor);
                self.removeRange(self.cursor, nxt);
                self.attachments.pruneUnused(gpa, self.text.items);
                return .changed;
            },
            .left => {
                if (self.cursor == 0) return .ignored;
                self.cursor = if (ev.mods.ctrl or ev.mods.alt)
                    prevWordBoundary(self.text.items, self.cursor)
                else
                    prevCharBoundary(self.text.items, self.cursor);
                return .changed;
            },
            .right => {
                if (self.cursor >= self.text.items.len) return .ignored;
                self.cursor = if (ev.mods.ctrl or ev.mods.alt)
                    nextWordBoundary(self.text.items, self.cursor)
                else
                    nextCharBoundary(self.text.items, self.cursor);
                return .changed;
            },
            .home => {
                self.cursor = lineStart(self.text.items, self.cursor);
                return .changed;
            },
            .end => {
                self.cursor = lineEnd(self.text.items, self.cursor);
                return .changed;
            },
            .up => {
                if (self.moveLineVertical(-1)) return .changed;
                if (try self.historyPrev(gpa)) return .changed;
                return .ignored;
            },
            .down => {
                if (self.moveLineVertical(1)) return .changed;
                if (try self.historyNext(gpa)) return .changed;
                return .ignored;
            },
            .char => |cp| {
                if (ev.mods.ctrl and !ev.mods.alt) {
                    switch (cp) {
                        'a', 'A' => {
                            self.cursor = lineStart(self.text.items, self.cursor);
                            return .changed;
                        },
                        'e', 'E' => {
                            self.cursor = lineEnd(self.text.items, self.cursor);
                            return .changed;
                        },
                        'u', 'U' => {
                            const ls = lineStart(self.text.items, self.cursor);
                            if (ls < self.cursor) {
                                self.removeRange(ls, self.cursor);
                                self.cursor = ls;
                                self.attachments.pruneUnused(gpa, self.text.items);
                                return .changed;
                            }
                            return .ignored;
                        },
                        'k', 'K' => {
                            const le = lineEnd(self.text.items, self.cursor);
                            if (self.cursor < le) {
                                self.removeRange(self.cursor, le);
                                self.attachments.pruneUnused(gpa, self.text.items);
                                return .changed;
                            }
                            return .ignored;
                        },
                        'w', 'W' => {
                            if (self.cursor > 0) {
                                self.deleteWordBack();
                                self.attachments.pruneUnused(gpa, self.text.items);
                                return .changed;
                            }
                            return .ignored;
                        },
                        'j', 'J' => {
                            try self.insertChar(gpa, '\n');
                            return .changed;
                        },
                        else => return .ignored,
                    }
                }
                if (!ev.mods.alt and !ev.mods.super) {
                    try self.insertChar(gpa, cp);
                    return .changed;
                }
                return .ignored;
            },
            else => return .ignored,
        }
    }

    /// 2-pass intrinsic sizing: computes exact wrapped visual row count for `avail.max_w`,
    /// clamped to `[min_lines..max_lines]` plus border chrome.
    pub fn measure(self: *const Editor, avail: layout.SizeLimits) layout.SizeHint {
        const chrome: u16 = if (self.bordered) 2 else 0;
        const inner_w: u16 = avail.max_w -| chrome;
        const prompt_w: u16 = @intCast(@min(unicode.displayWidth(self.prompt), inner_w));
        const text_w: u16 = @max(@as(u16, 4), inner_w -| prompt_w);

        const wrapped = self.countVisualLines(text_w);
        const content_h: u16 = std.math.clamp(wrapped, self.min_lines, self.max_lines);
        const min_h = self.min_lines +| chrome;
        const pref_h = content_h +| chrome;
        const max_h = self.max_lines +| chrome;

        return .{
            .min = .{ .w = @min(avail.max_w, 16), .h = min_h },
            .preferred = .{ .w = avail.max_w, .h = pref_h },
            .max = .{ .w = avail.max_w, .h = max_h },
            .flex = 0,
            .priority = 180,
        };
    }

    /// Renders the editor box, wrapped text, highlighted inline attachment chips
    /// (recording screen hitboxes for mouse hover), placeholder, and hardware cursor.
    pub fn render(self: *const Editor, surf: buffer.Surface, theme: style.Theme) void {
        const mut_self: *Editor = @constCast(self);
        mut_self.chip_hit_count = 0;

        if (surf.width() == 0 or surf.height() == 0) return;
        const border_st = if (self.focused) theme.border_focus else theme.border;
        const inner = if (self.bordered and surf.width() >= 3 and surf.height() >= 3) blk: {
            surf.drawBox(
                .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() },
                .rounded,
                border_st,
                self.title,
                theme.accent,
            );
            break :blk surf.sub(.{ .x = 1, .y = 1, .w = surf.width() - 2, .h = surf.height() - 2 });
        } else surf;

        if (inner.width() == 0 or inner.height() == 0) return;

        const prompt_w: u16 = if (self.busy_spinner) |sp| blk: {
            inner.putChar(0, 0, sp, theme.warning);
            inner.putChar(1, 0, ' ', theme.warning);
            break :blk 2;
        } else inner.putText(0, 0, self.prompt, theme.accent);
        const text_area = inner.sub(.{
            .x = prompt_w,
            .y = 0,
            .w = inner.width() -| prompt_w,
            .h = inner.height(),
        });
        if (text_area.width() == 0) return;

        if (self.text.items.len == 0) {
            _ = text_area.putText(0, 0, self.placeholder, theme.muted);
            if (self.focused) text_area.setCursor(0, 0, true);
            return;
        }

        const cursor_pos = self.locateCursor(text_area.width());
        const vis_rows = text_area.height();
        const scroll_y: u16 = if (cursor_pos.row >= vis_rows) cursor_pos.row - vis_rows + 1 else 0;
        const active_att = self.activePreviewAttachment();
        const active_id: ?u32 = if (active_att) |a| a.id else null;

        var vrow: u16 = 0;
        var col: u16 = 0;
        var byte_pos: usize = 0;
        var active_chip_end: usize = 0;
        var active_chip_id: ?u32 = null;

        var it = unicode.GraphemeIterator.init(self.text.items);
        while (it.next()) |cluster| {
            const cur_byte = byte_pos;
            byte_pos = it.pos;

            if (cur_byte >= active_chip_end) {
                active_chip_id = null;
                if (self.attachments.chipStartingAt(self.text.items, cur_byte)) |span| {
                    active_chip_end = span.end;
                    active_chip_id = span.attachment_id;
                }
            }

            if (cluster.first_cp == '\n') {
                vrow +|= 1;
                col = 0;
                continue;
            }
            if (cluster.width == 0) continue;
            if (col +| cluster.width > text_area.width()) {
                vrow +|= 1;
                col = 0;
            }
            if (vrow >= scroll_y and vrow < scroll_y +| vis_rows) {
                const screen_y = vrow - scroll_y;
                const cell_style = if (active_chip_id) |cid|
                    (if (active_id != null and active_id.? == cid) theme.selection else theme.code_inline)
                else
                    theme.text;
                _ = text_area.putText(col, screen_y, cluster.bytes, cell_style);

                // Record or expand screen-space hitbox for this chip row.
                if (active_chip_id) |cid| {
                    recordChipHit(
                        mut_self,
                        cid,
                        text_area.clip.x + col,
                        text_area.clip.y + screen_y,
                        cluster.width,
                    );
                }
            }
            col +|= cluster.width;
        }

        if (self.focused) {
            const cy = cursor_pos.row -| scroll_y;
            const cx = @min(cursor_pos.col, text_area.width() -| 1);
            text_area.setCursor(cx, @min(cy, vis_rows -| 1), true);
        }
    }

    fn insertMaybeCollapsedPaste(self: *Editor, gpa: Allocator, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        var lines: usize = 1;
        for (text) |b| {
            if (b == '\n') lines += 1;
        }
        if (text.len >= self.paste_collapse_bytes or lines >= self.paste_collapse_lines) {
            const att = try self.attachments.addPastedText(gpa, text);
            const need_sp = self.cursor > 0 and self.text.items[self.cursor - 1] != ' ' and self.text.items[self.cursor - 1] != '\n';
            if (need_sp) try self.insertSlice(gpa, " ");
            try self.insertSlice(gpa, att.token);
            try self.insertSlice(gpa, " ");
        } else {
            try self.insertSlice(gpa, text);
        }
    }

    fn countVisualLines(self: *const Editor, max_w: u16) u16 {
        if (self.text.items.len == 0 or max_w == 0) return 1;
        var lines: u16 = 1;
        var col: u16 = 0;
        var it = unicode.GraphemeIterator.init(self.text.items);
        while (it.next()) |cluster| {
            if (cluster.first_cp == '\n') {
                lines +|= 1;
                col = 0;
                continue;
            }
            if (cluster.width == 0) continue;
            if (col +| cluster.width > max_w) {
                lines +|= 1;
                col = 0;
            }
            col +|= cluster.width;
        }
        return lines;
    }

    fn locateCursor(self: *const Editor, max_w: u16) struct { row: u16, col: u16 } {
        var row: u16 = 0;
        var col: u16 = 0;
        const prefix = self.text.items[0..@min(self.cursor, self.text.items.len)];
        var it = unicode.GraphemeIterator.init(prefix);
        while (it.next()) |cluster| {
            if (cluster.first_cp == '\n') {
                row +|= 1;
                col = 0;
                continue;
            }
            if (cluster.width == 0) continue;
            if (col +| cluster.width > max_w) {
                row +|= 1;
                col = 0;
            }
            col +|= cluster.width;
        }
        return .{ .row = row, .col = col };
    }

    fn removeRange(self: *Editor, start: usize, end: usize) void {
        if (end <= start or end > self.text.items.len) return;
        const tail = self.text.items[end..];
        std.mem.copyForwards(u8, self.text.items[start .. start + tail.len], tail);
        self.text.items.len -= (end - start);
    }

    fn deleteWordBack(self: *Editor) void {
        const target = prevWordBoundary(self.text.items, self.cursor);
        self.removeRange(target, self.cursor);
        self.cursor = target;
    }

    fn moveLineVertical(self: *Editor, dir: i2) bool {
        const s = self.text.items;
        const cur_ls = lineStart(s, self.cursor);
        const col_bytes = self.cursor - cur_ls;
        if (dir < 0) {
            if (cur_ls == 0) return false;
            const prev_le = cur_ls - 1;
            const prev_ls = lineStart(s, prev_le);
            self.cursor = clampUtf8Boundary(s, prev_ls + @min(col_bytes, prev_le - prev_ls));
            return true;
        }
        const cur_le = lineEnd(s, self.cursor);
        if (cur_le >= s.len) return false;
        const next_ls = cur_le + 1;
        const next_le = lineEnd(s, next_ls);
        self.cursor = clampUtf8Boundary(s, next_ls + @min(col_bytes, next_le - next_ls));
        return true;
    }

    fn historyPrev(self: *Editor, gpa: Allocator) Allocator.Error!bool {
        if (self.history.items.len == 0) return false;
        const next_idx = if (self.history_idx) |idx|
            (if (idx > 0) idx - 1 else 0)
        else
            self.history.items.len - 1;
        self.history_idx = next_idx;
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(gpa, self.history.items[next_idx]);
        self.cursor = self.text.items.len;
        return true;
    }

    fn historyNext(self: *Editor, gpa: Allocator) Allocator.Error!bool {
        const idx = self.history_idx orelse return false;
        if (idx + 1 >= self.history.items.len) {
            self.history_idx = null;
            self.text.clearRetainingCapacity();
            self.cursor = 0;
            return true;
        }
        self.history_idx = idx + 1;
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(gpa, self.history.items[idx + 1]);
        self.cursor = self.text.items.len;
        return true;
    }
};

fn recordChipHit(ed: *Editor, cid: u32, gx: u16, gy: u16, w: u16) void {
    if (ed.chip_hit_count > 0) {
        const last = &ed.chip_hits[ed.chip_hit_count - 1];
        if (last.attachment_id == cid and last.rect.y == gy and last.rect.right() == gx) {
            last.rect.w +|= w;
            return;
        }
    }
    if (ed.chip_hit_count < max_chip_hits) {
        ed.chip_hits[ed.chip_hit_count] = .{
            .rect = .{ .x = gx, .y = gy, .w = w, .h = 1 },
            .attachment_id = cid,
        };
        ed.chip_hit_count += 1;
    }
}

fn normalizeLineEndingsAlloc(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\r') {
            try out.append(gpa, '\n');
            if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
        } else {
            try out.append(gpa, raw[i]);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn prevCharBoundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var i = pos - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn nextCharBoundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    var i = pos + 1;
    while (i < s.len and (s[i] & 0xC0) == 0x80) : (i += 1) {}
    return i;
}

fn lineStart(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i > 0 and s[i - 1] != '\n') : (i -= 1) {}
    return i;
}

fn lineEnd(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i < s.len and s[i] != '\n') : (i += 1) {}
    return i;
}

fn isWordChar(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

fn prevWordBoundary(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i > 0 and !isWordChar(s[i - 1])) : (i -= 1) {}
    while (i > 0 and isWordChar(s[i - 1])) : (i -= 1) {}
    return protocol.clampUtf8Boundary(s, i);
}

fn nextWordBoundary(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i < s.len and isWordChar(s[i])) : (i += 1) {}
    while (i < s.len and !isWordChar(s[i])) : (i += 1) {}
    return protocol.clampUtf8Boundary(s, i);
}

// ---- Unit tests ------------------------------------------------------------

test "Editor auto-grows, collapses long pastes, pastes Ctrl+V PNG, detects cursor/hover, and expands" {
    const gpa = std.testing.allocator;
    const mock_clip = struct {
        fn read(_: ?*anyopaque, alloc: Allocator, _: std.Io) clipboard.ClipboardContent {
            const png = [_]u8{
                0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
                0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
                0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00,
            };
            const dup = alloc.dupe(u8, &png) catch return .empty;
            return .{ .image_png = .{ .bytes = dup, .px_w = 256, .px_h = 256 } };
        }
    };

    var ed: Editor = .{
        .min_lines = 1,
        .max_lines = 5,
        .bordered = true,
        .clipboard_provider = .{ .readFn = mock_clip.read },
    };
    defer ed.deinit(gpa);

    // 1. Ctrl+V pastes PNG as `[Image #1]` chip.
    try std.testing.expectEqual(EditOutcome.changed, try ed.pasteFromClipboard(gpa, std.testing.io));
    try std.testing.expect(std.mem.find(u8, ed.slice(), "[Image #1]") != null);

    // 2. Long bracketed paste collapses into `[Pasted text #1 +Kchars]` chip.
    ed.beginPaste();
    try ed.appendPasteChunk(gpa, "row1\nrow2\nrow3\nrow4\nrow5\nrow6");
    try ed.endPaste(gpa);
    try std.testing.expect(std.mem.find(u8, ed.slice(), "[Pasted text #1 +") != null);

    // 3. Expanding prompt restores full pasted text.
    const expanded = try ed.expandPromptAlloc(gpa);
    defer gpa.free(expanded);
    try std.testing.expect(std.mem.find(u8, expanded, "row1\nrow2\nrow3\nrow4\nrow5\nrow6") != null);

    // 4. Render records chip hitboxes so mouse hover triggers activePreviewAttachment().
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 5);
    screen.beginFrame();
    ed.render(screen.surface(), style.Theme.dark);
    try std.testing.expect(ed.chip_hit_count >= 2);
    const first_hit = ed.chip_hits[0];
    try std.testing.expect(ed.handleMouse(.{
        .kind = .move,
        .button = .none,
        .col = first_hit.rect.x + 1,
        .row = first_hit.rect.y,
    }));
    const hovered = ed.activePreviewAttachment().?;
    try std.testing.expectEqualStrings("[Image #1]", hovered.token);

    // 5. Moving cursor inside `[Image #1]` + Backspace deletes the whole chip atomically.
    ed.hovered_chip_id = null;
    ed.cursor = 5;
    try std.testing.expectEqualStrings("[Image #1]", ed.activePreviewAttachment().?.token);
    _ = try ed.handleKey(gpa, .{ .code = .backspace });
    try std.testing.expect(std.mem.find(u8, ed.slice(), "[Image #1]") == null);
    try std.testing.expectEqual(@as(usize, 1), ed.attachments.items.items.len);
}
