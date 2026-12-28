//! The question tau asks before a command leaves the sandbox (`#26`, `#78`): a flat band over
//! the whole width, the command, why, what it needs, and five answers.
//! - Keeps the FULL `cmd`, `needs`, `reason`, and `judge` strings (zero silent truncation).
//! - Escapes control characters, ANSI/CSI sequences (`\r`, `\x1b[2K`, C0/C1), and Unicode
//!   bidi/invisible spoofing marks (`U+200F`, `U+202E`, etc.) as visible literal text.
//! - Wraps all fields into a scrollable viewport (`PgDn`/`PgUp`/`Ctrl+D`/`Ctrl+U`/`Home`/`End`/mouse wheel),
//!   showing the exact count of hidden lines (`"12 more lines"`).
//! - Blocks `[2/s]` (`allow_session`) and `[3/p]` (`allow_project`) until the user has
//!   scrolled to the end of the details (`seen_end`).

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const input = @import("../input.zig");
const unicode = @import("../unicode.zig");

const Allocator = std.mem.Allocator;

/// Outcome emitted by `ApprovalModal.handleKey`.
pub const Action = union(enum) {
    none,
    consumed,
    submit: struct {
        decision: []const u8,
        reason: []const u8 = "",
    },
};

const SectionKind = enum { need, cmd, why, judge };

const Section = struct {
    kind: SectionKind,
    label: []const u8,
    text: []const u8,
};

const WrappedRow = struct {
    kind: SectionKind,
    prefix: []const u8,
    slice: []const u8,
};

/// Zero-allocation iterator yielding wrapped display rows across the modal's detail sections.
const WrappedDocIter = struct {
    sections: [4]Section,
    sec_count: usize,
    text_w: u16,
    sec_idx: usize = 0,
    byte_pos: usize = 0,
    first_in_sec: bool = true,
    done_sec: bool = false,

    fn init(modal: *const ApprovalModal, inner_w: u16) WrappedDocIter {
        var secs: [4]Section = undefined;
        var count: usize = 0;
        secs[count] = .{ .kind = .cmd, .label = "", .text = modal.cmd.items };
        count += 1;
        if (modal.reason.items.len > 0) {
            secs[count] = .{ .kind = .why, .label = "", .text = modal.reason.items };
            count += 1;
        }
        secs[count] = .{ .kind = .need, .label = "It needs ", .text = modal.needs.items };
        count += 1;
        if (modal.judge.items.len > 0) {
            secs[count] = .{ .kind = .judge, .label = "The judge says ", .text = modal.judge.items };
            count += 1;
        }
        return .{
            .sections = secs,
            .sec_count = count,
            .text_w = @max(@as(u16, 1), inner_w),
        };
    }

    fn next(self: *WrappedDocIter) ?WrappedRow {
        while (self.sec_idx < self.sec_count) {
            const sec = self.sections[self.sec_idx];
            if (self.done_sec) {
                self.sec_idx += 1;
                self.byte_pos = 0;
                self.first_in_sec = true;
                self.done_sec = false;
                continue;
            }
            const prefix: []const u8 = if (self.first_in_sec) sec.label else "";
            const room = @max(@as(u16, 1), self.text_w -| @as(u16, @intCast(prefix.len)));
            self.first_in_sec = false;

            if (sec.text.len == 0) {
                self.done_sec = true;
                return .{ .kind = sec.kind, .prefix = prefix, .slice = "" };
            }

            const rem = sec.text[self.byte_pos..];
            var col: u16 = 0;
            var pos: usize = 0;
            var hit_nl = false;
            var it = unicode.GraphemeIterator.init(rem);
            while (it.next()) |cl| {
                if (cl.first_cp == '\n') {
                    hit_nl = true;
                    break;
                }
                const w: u16 = if (cl.width == 0) 0 else cl.width;
                if (col + w > room and pos > 0) break;
                col += w;
                pos += cl.bytes.len;
                if (col >= room) break;
            }
            // Guarantee forward progress even if a single wide glyph exceeds `room == 1`.
            if (pos == 0 and !hit_nl and rem.len > 0) {
                var it2 = unicode.GraphemeIterator.init(rem);
                if (it2.next()) |cl| pos = cl.bytes.len else pos = 1;
            }

            const line_slice = rem[0..pos];
            self.byte_pos += pos;
            if (hit_nl and self.byte_pos < sec.text.len and sec.text[self.byte_pos] == '\n') {
                self.byte_pos += 1;
                // Keep emitting an empty trailing line only if there is text after `\n`?
                // If `\n` is at exact end, finish section cleanly.
                if (self.byte_pos >= sec.text.len) self.done_sec = true;
            } else if (self.byte_pos >= sec.text.len) {
                self.done_sec = true;
            }
            return .{ .kind = sec.kind, .prefix = prefix, .slice = line_slice };
        }
        return null;
    }
};

/// Returns `true` if `cp` is a Unicode bidi control, invisible format character,
/// or control scalar that could spoof or hide terminal text.
fn isDangerousFormatCodepoint(cp: u21) bool {
    if (cp == 0x061C) return true; // Arabic Letter Mark
    if (cp >= 0x200B and cp <= 0x200F) return true; // ZWSP, ZWNJ, ZWJ, LRM, RLM
    if (cp >= 0x2028 and cp <= 0x202E) return true; // Line/Para Sep, LRE, RLE, PDF, LRO, RLO
    if (cp >= 0x2060 and cp <= 0x206F) return true; // Word Joiner, LRI, RLI, FSI, PDI, invisible ops
    if (cp == 0xFEFF) return true; // BOM / ZWNBSP
    return false;
}

/// Sanitizes untrusted decision text (`cmd`, `needs`, `reason`, `judge`) into `out`
/// so control characters (`\r`, `\t`, `\x1b`, C0, DEL, C1) and Unicode bidi/invisible
/// marks (`U+200F`, `U+202E`, etc.) render as literal printable ASCII text and can
/// never clear, overwrite, or visually reorder terminal output (`#78`).
/// Preserves `\n` as a real line break for readable multi-line command wrapping.
pub fn sanitizeForDisplay(gpa: Allocator, raw: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(gpa, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b < 0x80) {
            switch (b) {
                '\n' => try out.append(gpa, '\n'),
                '\r' => try out.appendSlice(gpa, "\\r"),
                '\t' => try out.appendSlice(gpa, "\\t"),
                0x1B => try out.appendSlice(gpa, "\\x1b"),
                0x00...0x08, 0x0B...0x0C, 0x0E...0x1A, 0x1C...0x1F, 0x7F => {
                    try out.print(gpa, "\\x{x:0>2}", .{b});
                },
                else => try out.append(gpa, b),
            }
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            try out.print(gpa, "\\x{x:0>2}", .{b});
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            try out.print(gpa, "\\x{x:0>2}", .{b});
            i += 1;
            continue;
        }
        const cp: u21 = switch (seq_len) {
            2 => std.unicode.utf8Decode2(raw[i .. i + 2][0..2].*),
            3 => std.unicode.utf8Decode3(raw[i .. i + 3][0..3].*),
            4 => std.unicode.utf8Decode4(raw[i .. i + 4][0..4].*),
            else => error.Utf8InvalidStartByte,
        } catch {
            try out.print(gpa, "\\x{x:0>2}", .{b});
            i += 1;
            continue;
        };
        if ((cp >= 0x80 and cp <= 0x9F) or isDangerousFormatCodepoint(cp)) {
            try out.print(gpa, "\\u{{{X:0>4}}}", .{cp});
        } else {
            try out.appendSlice(gpa, raw[i .. i + seq_len]);
        }
        i += seq_len;
    }
}

/// Floating 1-key elevation approval modal implementing the 2-pass widget contract.
pub const ApprovalModal = struct {
    open: bool = false,
    approval_id: std.ArrayList(u8) = .empty,
    cmd: std.ArrayList(u8) = .empty,
    needs: std.ArrayList(u8) = .empty,
    reason: std.ArrayList(u8) = .empty,
    judge: std.ArrayList(u8) = .empty,
    is_high_risk: bool = false,
    deny_input_active: bool = false,
    deny_reason_buf: [192]u8 = undefined,
    deny_reason_len: usize = 0,
    selected_idx: u8 = 0,
    scroll_offset: usize = 0,
    seen_end: bool = false,
    /// Columns of the text when it was last drawn.
    last_inner_w: u16 = 72,
    /// Rows of the text when it was last drawn.
    last_viewport_h: u16 = 14,
    /// Total deadline in milliseconds (`null` = wait indefinitely without deadline, `#44`).
    timeout_ms: ?u32 = null,
    /// Live remaining milliseconds updated by the TUI tick (`#44`).
    remaining_ms: ?u32 = null,

    /// Releases all dynamically owned text buffers.
    pub fn deinit(self: *ApprovalModal, gpa: Allocator) void {
        self.approval_id.deinit(gpa);
        self.cmd.deinit(gpa);
        self.needs.deinit(gpa);
        self.reason.deinit(gpa);
        self.judge.deinit(gpa);
    }

    /// Populates and opens the modal for a newly arrived `approval_required` SSE event.
    pub fn show(
        self: *ApprovalModal,
        gpa: Allocator,
        approval_id: []const u8,
        cmd: []const u8,
        needs: []const u8,
        reason: []const u8,
        judge_verdict: []const u8,
    ) Allocator.Error!void {
        try self.showWithDeadline(gpa, approval_id, cmd, needs, reason, judge_verdict, null);
    }

    /// Populates and opens the modal with full unsliced sanitized strings and optional deadline (`#44`, `#78`).
    pub fn showWithDeadline(
        self: *ApprovalModal,
        gpa: Allocator,
        approval_id: []const u8,
        cmd: []const u8,
        needs: []const u8,
        reason: []const u8,
        judge_verdict: []const u8,
        timeout_ms: ?u32,
    ) Allocator.Error!void {
        self.approval_id.clearRetainingCapacity();
        try self.approval_id.appendSlice(gpa, approval_id);
        try sanitizeForDisplay(gpa, cmd, &self.cmd);
        try sanitizeForDisplay(gpa, needs, &self.needs);
        try sanitizeForDisplay(gpa, reason, &self.reason);
        try sanitizeForDisplay(gpa, judge_verdict, &self.judge);

        self.is_high_risk = std.mem.find(u8, needs, "sandbox:off") != null or
            std.mem.find(u8, needs, ".ssh") != null or
            std.mem.find(u8, needs, ".aws") != null or
            std.mem.find(u8, needs, ".gnupg") != null;

        self.open = true;
        self.deny_input_active = false;
        self.deny_reason_len = 0;
        self.selected_idx = 0;
        self.scroll_offset = 0;
        self.seen_end = false;
        self.timeout_ms = timeout_ms;
        self.remaining_ms = timeout_ms;
    }

    /// Advances the countdown by `dt_ms` while open; returns `true` if displayed seconds changed.
    pub fn tickCountdown(self: *ApprovalModal, dt_ms: u32) bool {
        if (!self.open) return false;
        if (self.remaining_ms) |rem| {
            const prev_s = (rem + 999) / 1000;
            const next = rem -| dt_ms;
            self.remaining_ms = next;
            return ((next + 999) / 1000) != prev_s;
        }
        return false;
    }

    /// Closes the modal and resets selection, scroll, and inline deny-reason state.
    pub fn close(self: *ApprovalModal) void {
        self.open = false;
        self.deny_input_active = false;
        self.deny_reason_len = 0;
        self.selected_idx = 0;
        self.scroll_offset = 0;
        self.seen_end = false;
        self.timeout_ms = null;
        self.remaining_ms = null;
    }

    /// Returns the active `approval_id` slice.
    pub fn approvalId(self: *const ApprovalModal) []const u8 {
        return self.approval_id.items;
    }

    /// Counts total wrapped detail lines at `inner_w` columns with zero allocations.
    pub fn totalLinesAt(self: *const ApprovalModal, inner_w: u16) usize {
        var it = WrappedDocIter.init(self, inner_w);
        var count: usize = 0;
        while (it.next() != null) count += 1;
        return count;
    }

    /// Returns total wrapped detail lines at the last rendered width.
    pub fn totalLines(self: *const ApprovalModal) usize {
        return self.totalLinesAt(self.last_inner_w);
    }

    /// Returns how many wrapped detail lines remain hidden below the current viewport.
    pub fn hiddenLinesBelow(self: *const ApprovalModal) usize {
        const total = self.totalLines();
        const vh: usize = @max(@as(usize, 1), self.last_viewport_h);
        return total -| (self.scroll_offset + vh);
    }

    /// Returns `true` when the end of the details has been shown (`allow_session` / `allow_project` unlocked).
    pub fn canAllowBroad(self: *const ApprovalModal) bool {
        return self.seen_end or self.hiddenLinesBelow() == 0;
    }

    /// Scrolls the details viewport down by `lines` rows, unlocking broad allow once the end is reached.
    pub fn scrollDown(self: *ApprovalModal, lines: usize) void {
        const total = self.totalLines();
        const vh: usize = @max(@as(usize, 1), self.last_viewport_h);
        const max_scroll = total -| vh;
        self.scroll_offset = @min(max_scroll, self.scroll_offset +| lines);
        if (self.scroll_offset >= max_scroll) self.seen_end = true;
    }

    /// Scrolls the details viewport up by `lines` rows.
    pub fn scrollUp(self: *ApprovalModal, lines: usize) void {
        self.scroll_offset -|= lines;
    }

    /// Jumps directly to the bottom of the details viewport and marks `seen_end = true`.
    pub fn scrollToEnd(self: *ApprovalModal) void {
        const total = self.totalLines();
        const vh: usize = @max(@as(usize, 1), self.last_viewport_h);
        self.scroll_offset = total -| vh;
        self.seen_end = true;
    }

    /// Processes a keypress while the modal is open:
    /// - Details scrolling: `PgDn`/`Ctrl+D`/`Ctrl+F`/`Space`, `PgUp`/`Ctrl+U`/`Ctrl+B`, `Home`/`g`, `End`/`G`, `[`/`]`.
    /// - Option selection: `1..5`, `y`/`s`/`p`/`n`, `Up`/`Down`/`j`/`k` + `Enter`, `Esc`, or inline deny reason typing.
    pub fn handleKey(self: *ApprovalModal, k: input.KeyEvent) Action {
        if (!self.open) return .none;
        if (self.deny_input_active) {
            switch (k.code) {
                .escape => {
                    self.deny_input_active = false;
                    self.deny_reason_len = 0;
                    return .consumed;
                },
                .backspace => {
                    if (self.deny_reason_len > 0) self.deny_reason_len -= 1;
                    return .consumed;
                },
                .enter => {
                    const r = std.mem.trim(u8, self.deny_reason_buf[0..self.deny_reason_len], " \t");
                    self.open = false;
                    self.deny_input_active = false;
                    return .{ .submit = .{ .decision = "deny", .reason = r } };
                },
                .char => |cp| {
                    if (!k.mods.ctrl and !k.mods.alt and cp >= 0x20 and cp <= 0x10FFFF) {
                        var ubuf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                        if (n > 0 and self.deny_reason_len + n <= self.deny_reason_buf.len) {
                            @memcpy(self.deny_reason_buf[self.deny_reason_len .. self.deny_reason_len + n], ubuf[0..n]);
                            self.deny_reason_len += n;
                        }
                    }
                    return .consumed;
                },
                else => return .consumed,
            }
        }

        const page: usize = @max(@as(usize, 1), self.last_viewport_h -| 1);
        switch (k.code) {
            .escape => {
                self.close();
                return .{ .submit = .{ .decision = "deny", .reason = "" } };
            },
            .page_down => {
                self.scrollDown(page);
                return .consumed;
            },
            .page_up => {
                self.scrollUp(page);
                return .consumed;
            },
            .home => {
                self.scroll_offset = 0;
                return .consumed;
            },
            .end => {
                self.scrollToEnd();
                return .consumed;
            },
            .up => {
                if (k.mods.ctrl) {
                    self.scrollUp(1);
                } else {
                    self.selected_idx = if (self.selected_idx == 0) 4 else self.selected_idx - 1;
                }
                return .consumed;
            },
            .down => {
                if (k.mods.ctrl) {
                    self.scrollDown(1);
                } else {
                    self.selected_idx = (self.selected_idx + 1) % 5;
                }
                return .consumed;
            },
            .enter => return self.activateOption(self.selected_idx),
            .char => |cp| {
                if (k.mods.ctrl and !k.mods.alt) {
                    return switch (cp) {
                        // Who wants out does not want the command either.
                        'c', 'C' => blk: {
                            self.close();
                            break :blk .{ .submit = .{ .decision = "deny" } };
                        },
                        'd', 'D', 'f', 'F' => blk: {
                            self.scrollDown(page);
                            break :blk .consumed;
                        },
                        'u', 'U', 'b', 'B' => blk: {
                            self.scrollUp(page);
                            break :blk .consumed;
                        },
                        'j', 'J' => blk: {
                            self.scrollDown(1);
                            break :blk .consumed;
                        },
                        'k', 'K' => blk: {
                            self.scrollUp(1);
                            break :blk .consumed;
                        },
                        else => .consumed,
                    };
                }
                if (k.mods.alt) return .consumed;
                return switch (cp) {
                    '1', 'y', 'Y' => self.activateOption(0),
                    '2', 's', 'S' => self.activateOption(1),
                    '3', 'p', 'P' => self.activateOption(2),
                    '4', 'n', 'N' => self.activateOption(3),
                    '5' => self.activateOption(4),
                    ' ' => blk: {
                        self.scrollDown(page);
                        break :blk .consumed;
                    },
                    'G' => blk: {
                        self.scrollToEnd();
                        break :blk .consumed;
                    },
                    'g' => blk: {
                        self.scroll_offset = 0;
                        break :blk .consumed;
                    },
                    ']' => blk: {
                        self.scrollDown(3);
                        break :blk .consumed;
                    },
                    '[' => blk: {
                        self.scrollUp(3);
                        break :blk .consumed;
                    },
                    'j' => blk: {
                        self.selected_idx = (self.selected_idx + 1) % 5;
                        break :blk .consumed;
                    },
                    'k' => blk: {
                        self.selected_idx = if (self.selected_idx == 0) 4 else self.selected_idx - 1;
                        break :blk .consumed;
                    },
                    else => .consumed,
                };
            },
            else => return .consumed,
        }
    }

    fn activateOption(self: *ApprovalModal, idx: u8) Action {
        return switch (idx) {
            0 => blk: {
                self.close();
                break :blk .{ .submit = .{ .decision = "allow_once" } };
            },
            1 => blk: {
                // Disallow session-wide elevation until the end of the details has been shown (`#78`).
                if (!self.canAllowBroad()) break :blk .consumed;
                self.close();
                break :blk .{ .submit = .{ .decision = "allow_session" } };
            },
            2 => blk: {
                // Disallow project-wide elevation until the end of the details has been shown (`#78`).
                if (!self.canAllowBroad()) break :blk .consumed;
                self.close();
                break :blk .{ .submit = .{ .decision = "allow_project" } };
            },
            3 => blk: {
                self.close();
                break :blk .{ .submit = .{ .decision = "deny" } };
            },
            else => blk: {
                self.deny_input_active = true;
                self.deny_reason_len = 0;
                break :blk .consumed;
            },
        };
    }

    /// Whole width, and the rows the text needs up to the height it is given.
    pub fn measure(self: *const ApprovalModal, avail: layout.SizeLimits) layout.SizeHint {
        const inner_w = layout.readingEdge(avail.max_w) -| layout.text_x;
        const lines: u16 = @intCast(@min(self.totalLinesAt(@max(@as(u16, 12), inner_w)), 200));
        const h = @min(avail.max_h, @max(@as(u16, 10), lines +| chrome_rows));
        return .{
            .min = .{ .w = @min(avail.max_w, 36), .h = @min(avail.max_h, 10) },
            .preferred = .{ .w = avail.max_w, .h = h },
            .max = .{ .w = avail.max_w, .h = h },
            .priority = 250,
        };
    }

    /// Band, blank, text, blank or what is still hidden, five answers.
    const chrome_rows = 8;

    /// The keys that work now, for the last row of the window: on the left, on the right.
    pub fn keys(self: *const ApprovalModal) [2][]const u8 {
        if (self.deny_input_active) return .{ "enter sends it   esc goes back", "" };
        return .{ "1 to 5, or arrows and enter", "esc refuses" };
    }

    /// Draws the question with zero heap allocations.
    pub fn render(self: *ApprovalModal, surf: buffer.Surface, theme: style.Theme) void {
        if (!self.open or surf.width() < 20 or surf.height() < 8) return;
        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full);
        surf.fill(full, ' ', theme.panel_bg);
        const edge = layout.readingEdge(surf.width());
        const x0 = layout.text_x;
        var lbuf: [320]u8 = undefined;

        const band = theme.fill(if (self.is_high_risk) .bad else .ask);
        surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = 1 }, ' ', band);
        var strong = band;
        strong.attrs.bold = true;
        var x = x0 + surf.putText(x0, 0, "Run this?", strong) + 2;
        if (self.is_high_risk) x += surf.putText(x, 0, "Only a person can say yes", band) + 2;
        if (self.remaining_ms) |rem| {
            const s = (rem + 999) / 1000;
            const long = std.mem.print(&lbuf, "refused by itself in {d}:{d:0>2}", .{ s / 60, s % 60 }) catch "";
            const cut = if (x + long.len <= edge) long else long["refused by itself in ".len..];
            _ = surf.putText(edge -| @as(u16, @intCast(cut.len)), 0, cut, band);
        }

        const inner = surf.sub(.{ .x = x0, .y = 2, .w = edge -| x0, .h = surf.height() - 2 });
        const viewport_h: u16 = @max(@as(u16, 1), inner.height() -| (chrome_rows - 2));
        self.last_inner_w = inner.width();
        self.last_viewport_h = viewport_h;
        const total = self.totalLinesAt(inner.width());
        const max_scroll = total -| viewport_h;
        if (self.scroll_offset > max_scroll) self.scroll_offset = max_scroll;
        const hidden_below = total -| (self.scroll_offset + viewport_h);
        if (hidden_below == 0) self.seen_end = true;

        var it = WrappedDocIter.init(self, inner.width());
        var row_idx: usize = 0;
        var y: u16 = 0;
        while (it.next()) |row| : (row_idx += 1) {
            if (row_idx < self.scroll_offset) continue;
            if (y >= viewport_h) break;
            const st = switch (row.kind) {
                .cmd => theme.accent,
                .why, .judge => theme.soft,
                .need => if (self.is_high_risk) theme.ink(.bad) else theme.soft,
            };
            const px = inner.putText(0, y, row.prefix, theme.muted);
            _ = inner.putText(px, y, row.slice, st);
            y += 1;
        }

        if (hidden_below > 0) {
            const msg = std.mem.print(&lbuf, "{d} more lines, page down", .{hidden_below}) catch "more lines, page down";
            _ = inner.putText(0, viewport_h, msg, theme.ink(.ask));
        } else if (self.scroll_offset > 0) {
            _ = inner.putText(0, viewport_h, "that is the end of it", theme.muted);
        }

        const opt_y = viewport_h + 1;
        if (self.deny_input_active) {
            const lw = inner.putText(0, opt_y, "Why not? ", theme.muted);
            const said = self.deny_reason_buf[0..self.deny_reason_len];
            var from: usize = 0;
            while (from < said.len and unicode.displayWidth(said[from..]) + lw + 1 > inner.width()) {
                from += std.unicode.utf8ByteSequenceLength(said[from]) catch 1;
            }
            const tw = inner.putText(lw, opt_y, said[@min(from, said.len)..], theme.text);
            inner.fill(.{ .x = lw + tw, .y = opt_y, .w = 1, .h = 1 }, ' ', theme.fill(.write));
            _ = inner.putText(0, opt_y + 1, "tau will look for another way.", theme.muted);
            return;
        }

        const locked: []const u8 = "read to the end first";
        const broad_ok = self.canAllowBroad();
        const opts = [_]struct { []const u8, []const u8, bool }{
            .{ "Allow once", "", false },
            .{ "Allow for this session", if (broad_ok) "and the folder around a file" else locked, !broad_ok },
            .{ "Allow for this project", if (broad_ok) "kept in .tau/permissions.zon" else locked, !broad_ok },
            .{ "Refuse", "", false },
            .{ "Refuse, and say why", "", false },
        };
        for (opts, 0..) |o, i| {
            const oy = opt_y + @as(u16, @intCast(i));
            if (oy >= inner.height()) break;
            const on = self.selected_idx == i;
            if (on) surf.fill(.{ .x = x0 - 2, .y = 2 + oy, .w = @min(32, edge -| (x0 - 2)), .h = 1 }, ' ', theme.selection);
            _ = inner.putText(0, oy, &.{'1' + @as(u8, @intCast(i))}, if (on) theme.selection else theme.muted);
            _ = inner.putText(3, oy, o[0], if (on) theme.selection else if (o[2]) theme.muted else theme.soft);
            _ = inner.putText(33, oy, unicode.truncateToWidth(o[1], inner.width() -| 33).slice, theme.muted);
        }
    }
};

test "ApprovalModal handles 1..5 decisions and inline deny reason" {
    const gpa = std.testing.allocator;
    var modal: ApprovalModal = .{};
    defer modal.deinit(gpa);
    try modal.show(gpa, "apr-1", "git fetch", "net:github.com", "sync refs", "UNCERTAIN");
    try std.testing.expect(modal.open);

    // Press 5 -> enter deny reason -> submit
    try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .{ .char = '5' } }));
    try std.testing.expect(modal.deny_input_active);
    _ = modal.handleKey(.{ .code = .{ .char = 'n' } });
    _ = modal.handleKey(.{ .code = .{ .char = 'o' } });
    const act = modal.handleKey(.{ .code = .enter });
    try std.testing.expect(!modal.open);
    switch (act) {
        .submit => |s| {
            try std.testing.expectEqualStrings("deny", s.decision);
            try std.testing.expectEqualStrings("no", s.reason);
        },
        else => return error.TestUnexpectedResult,
    }

    // Reopen and render + navigate with Down + Enter -> allow_session (`#40`)
    try modal.show(gpa, "apr-2", "zig build", "fs:rw:/tmp", "build", "");
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 20);
    screen.beginFrame();
    modal.render(screen.surface(), style.Theme.dark);
    try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .down }));
    try std.testing.expectEqual(@as(u8, 1), modal.selected_idx);
    const act2 = modal.handleKey(.{ .code = .enter });
    switch (act2) {
        .submit => |s| try std.testing.expectEqualStrings("allow_session", s.decision),
        else => return error.TestUnexpectedResult,
    }

    // High-risk human_only target says that only a person can say yes and `y` triggers allow_once.
    try modal.show(gpa, "apr-3", "cat ~/.ssh/id_ed25519", "fs:ro:~/.ssh/id_ed25519", "inspect", "");
    screen.beginFrame();
    modal.render(screen.surface(), style.Theme.dark);
    _ = try screen.diffToSlice();
    const hdr = try screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(hdr);
    try std.testing.expect(std.mem.find(u8, hdr, "Only a person can say yes") != null);
    const act3 = modal.handleKey(.{ .code = .{ .char = 'y' } });
    switch (act3) {
        .submit => |s| try std.testing.expectEqualStrings("allow_once", s.decision),
        else => return error.TestUnexpectedResult,
    }
}

test "#78: 5000-byte command wraps, counts hidden lines, blocks session/project allow until scrolled to end, and holds at 80x24" {
    const gpa = std.testing.allocator;
    var modal: ApprovalModal = .{};
    defer modal.deinit(gpa);

    // Build a 5000+ byte command whose dangerous payload is strictly at the very end.
    var big_cmd: std.ArrayList(u8) = .empty;
    defer big_cmd.deinit(gpa);
    const pad = "echo harmless_step_ok && ";
    while (big_cmd.items.len < 4980) {
        try big_cmd.appendSlice(gpa, pad);
    }
    try big_cmd.appendSlice(gpa, "rm -rf /important_secret_tail");
    try std.testing.expect(big_cmd.items.len >= 5000);

    try modal.show(gpa, "apr-5k", big_cmd.items, "fs:rw:/important_secret_tail, net:example.com", "long command test", "UNCERTAIN");

    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 24);

    const avail: layout.SizeLimits = .{ .max_w = 80, .max_h = 24 };
    const hint = modal.measure(avail);
    try std.testing.expect(hint.preferred.w <= 80 and hint.preferred.h <= 24);
    const rect = layout.centeredModal(.{ .x = 0, .y = 0, .w = 80, .h = 24 }, hint.preferred.w, hint.preferred.h);
    try std.testing.expect(!rect.isEmpty());

    // Initial render at top: dangerous tail is hidden, hidden count matches exact math!
    screen.beginFrame();
    modal.render(screen.surface().sub(rect), style.Theme.dark);
    _ = try screen.diffToSlice();

    const total = modal.totalLines();
    const expected_hidden = total - modal.last_viewport_h;
    try std.testing.expect(expected_hidden > 40);
    try std.testing.expectEqual(expected_hidden, modal.hiddenLinesBelow());
    try std.testing.expect(!modal.canAllowBroad());

    // Verify rendered divider explicitly displays `"<N> more lines"`.
    var exp_buf: [48]u8 = undefined;
    const exp_label = try std.mem.print(&exp_buf, "{d} more lines", .{expected_hidden});
    var found_hidden_label = false;
    var found_tail_early = false;
    for (0..24) |r| {
        const line = try screen.frontRowTextAlloc(gpa, @intCast(r));
        defer gpa.free(line);
        if (std.mem.find(u8, line, exp_label) != null) found_hidden_label = true;
        if (std.mem.find(u8, line, "important_secret_tail") != null and std.mem.find(u8, line, "rm -rf") != null) {
            found_tail_early = true;
        }
    }
    try std.testing.expect(found_hidden_label);
    try std.testing.expect(!found_tail_early);

    // Allowing for session (`2`/`s`) or project (`3`/`p`) MUST be blocked before reaching the end!
    try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .{ .char = '2' } }));
    try std.testing.expect(modal.open);
    try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .{ .char = '3' } }));
    try std.testing.expect(modal.open);

    // Scroll down page by page until the bottom is reached.
    var pages: usize = 0;
    while (modal.hiddenLinesBelow() > 0 and pages < 40) : (pages += 1) {
        try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .page_down }));
    }
    try std.testing.expectEqual(@as(usize, 0), modal.hiddenLinesBelow());
    try std.testing.expect(modal.canAllowBroad());

    // Re-render at bottom: dangerous tail (`rm -rf /important_secret_tail`) MUST now be visible!
    screen.beginFrame();
    modal.render(screen.surface().sub(rect), style.Theme.dark);
    _ = try screen.diffToSlice();
    // Concatenate the rendered details viewport text (joining hard-wrapped lines) and verify the full tail is on screen.
    var tail_view: std.ArrayList(u8) = .empty;
    defer tail_view.deinit(gpa);
    for (rect.y + 2..rect.y + 2 + modal.last_viewport_h) |r| {
        const line = try screen.frontRowTextAlloc(gpa, @intCast(r));
        defer gpa.free(line);
        try tail_view.appendSlice(gpa, line[layout.text_x..@min(line.len, layout.text_x + modal.last_inner_w)]);
    }
    try std.testing.expect(std.mem.find(u8, tail_view.items, "rm -rf /important_secret_tail") != null);

    // Now `[2/s]` (allow_session) IS allowed!
    const act = modal.handleKey(.{ .code = .{ .char = '2' } });
    switch (act) {
        .submit => |s| try std.testing.expectEqualStrings("allow_session", s.decision),
        else => return error.TestUnexpectedResult,
    }

    // Long `needs` (>192B), `reason` (>192B), and `judge` (>32B) must also be preserved in full (zero silent truncation).
    var long_needs: std.ArrayList(u8) = .empty;
    defer long_needs.deinit(gpa);
    var long_reason: std.ArrayList(u8) = .empty;
    defer long_reason.deinit(gpa);
    for (0..20) |_| {
        try long_needs.appendSlice(gpa, "fs:rw:/a/b/c, ");
        try long_reason.appendSlice(gpa, "long explanation ");
    }
    try long_needs.appendSlice(gpa, "fs:rw:/tail_need_marker");
    try long_reason.appendSlice(gpa, "TAIL_REASON_MARKER");
    const long_judge = "UNCERTAIN_LONG_VERDICT_EXCEEDING_32_BYTES_TAIL";
    try modal.show(gpa, "apr-long-meta", "ls", long_needs.items, long_reason.items, long_judge);
    try std.testing.expect(std.mem.find(u8, modal.needs.items, "tail_need_marker") != null);
    try std.testing.expect(std.mem.find(u8, modal.reason.items, "TAIL_REASON_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, modal.judge.items, "EXCEEDING_32_BYTES_TAIL") != null);
}

test "#78: control characters, ESC sequences (\\r, \\x1b[2K), and RTL mark render as literal text" {
    const gpa = std.testing.allocator;
    var modal: ApprovalModal = .{};
    defer modal.deinit(gpa);

    // Contains CR (`\r`), ANSI clear-line (`\x1b[2K`), and Unicode RLM (`\u{200F}`) + RLO (`\u{202E}`).
    const nasty_cmd = "echo ok\r\x1b[2Krm -rf \u{200F}\u{202E}/etc";
    try modal.show(gpa, "apr-ctrl", nasty_cmd, "fs:rw:/etc\x1b[31m", "bad\rreason", "DENY");

    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 24);
    const rect = layout.centeredModal(.{ .x = 0, .y = 0, .w = 80, .h = 24 }, 78, 16);
    screen.beginFrame();
    modal.render(screen.surface().sub(rect), style.Theme.dark);
    _ = try screen.diffToSlice();

    var all_text: std.ArrayList(u8) = .empty;
    defer all_text.deinit(gpa);
    for (0..24) |r| {
        const line = try screen.frontRowTextAlloc(gpa, @intCast(r));
        defer gpa.free(line);
        try all_text.appendSlice(gpa, line);
        try all_text.append(gpa, '\n');
    }

    // Literal escape representations must appear in the rendered cells, never raw control bytes!
    try std.testing.expect(std.mem.find(u8, all_text.items, "\\r") != null);
    try std.testing.expect(std.mem.find(u8, all_text.items, "\\x1b[2K") != null);
    try std.testing.expect(std.mem.find(u8, all_text.items, "\\u{200F}") != null);
    try std.testing.expect(std.mem.find(u8, all_text.items, "\\u{202E}") != null);
    try std.testing.expect(std.mem.find(u8, all_text.items, "\\x1b[31m") != null);
    try std.testing.expect(std.mem.findScalar(u8, all_text.items, '\r') == null);
    try std.testing.expect(std.mem.findScalar(u8, all_text.items, 0x1B) == null);
    try std.testing.expect(std.mem.find(u8, all_text.items, "\u{200F}") == null);
    try std.testing.expect(std.mem.find(u8, all_text.items, "\u{202E}") == null);
}
