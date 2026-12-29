//! Draws a conversation as a line of time: one colored square per step, its short sentence and
//! its duration, a strip that sums the turn up, then the answer.

const std = @import("std");
const tui = @import("tui");
const chat_entry = @import("chat_entry.zig");
const chat_steps = @import("chat_steps.zig");

const Allocator = std.mem.Allocator;
const ChatEntry = chat_entry.ChatEntry;
const ScrollView = tui.widgets.ScrollView;
const gallery = tui.widgets.gallery;
const Theme = tui.style.Theme;

const text_x = tui.layout.text_x;
const indent = "      ";
/// Steps shown one by one while tau works; the older ones become a ribbon.
const max_live_steps = 8;
const ribbon_cells = 24;
/// First placement of what stands beside the page, away from those of the page.
const side_seq = 30_000;

/// What the drawing depends on besides the conversation.
pub const Look = struct {
    theme: Theme,
    /// Columns of the view and of its text.
    edge: u16,
    /// Every step with its thoughts and results.
    open: bool = false,
    /// The last answer is still being made.
    live: bool = false,
    /// The square of the step under way is off for a moment.
    blink: bool = false,
    now_ms: i64 = 0,
    math_mode: tui.widgets.math_png.MathRenderMode = .png_hd,
    cell_metrics: tui.graphics.CellMetrics = .{},
    kitty: bool = false,
    /// Rows of the window: a picture takes its share of them.
    tall: u16 = 24,
    /// The large pictures are beside the page: here they stay small.
    beside: bool = false,
    /// The drawing under way, among those of its action.
    drawing: ?u32 = null,
    /// Lines of a program and of its output.
    code_lines: usize = 8,
    out_lines: usize = 12,
};

/// Builds the document and remembers where its last entry starts, so that a word that
/// arrives does not redo the whole conversation.
pub const Reel = struct {
    /// Steps of the last answer.
    turn: chat_steps.Turn = .{},
    times: std.ArrayList(u64) = .empty,
    tail: ScrollView.Mark = .{},
    tail_entry: usize = 0,
    tail_seq: u32 = 1,

    /// Releases the memory kept between two frames.
    pub fn deinit(self: *Reel, gpa: Allocator) void {
        self.turn.deinit(gpa);
        self.times.deinit(gpa);
    }

    /// Builds the document again: all of it, or only its last entry.
    pub fn rebuild(
        self: *Reel,
        gpa: Allocator,
        io: std.Io,
        scroll: *ScrollView,
        math_cache: *tui.widgets.math_png.MathPngCache,
        entries: []const ChatEntry,
        only_tail: bool,
        look: Look,
    ) Allocator.Error!void {
        var from: usize = 0;
        if (only_tail and entries.len > 0 and self.tail_entry == entries.len - 1) {
            scroll.truncate(self.tail);
            from = self.tail_entry;
        } else {
            scroll.clearRetainingCapacity();
            try self.turn.build(gpa, &.{}, false, 0);
            self.tail_seq = 1;
        }
        scroll.right_edge = look.edge;

        var p: Painter = .{ .reel = self, .gpa = gpa, .io = io, .scroll = scroll, .math_cache = math_cache, .look = look, .seq = self.tail_seq };
        for (entries[from..], from..) |*e, i| {
            const last = i + 1 == entries.len;
            if (last) {
                self.tail = scroll.mark();
                self.tail_entry = i;
                self.tail_seq = p.seq;
            }
            switch (e.role) {
                .user => try p.user(e),
                .assistant => try p.answer(e, look.live and last),
                .system => try p.notice(e),
                .shell => try p.shell(e),
            }
        }
    }

    /// Builds in `scroll` the last step of the last answer, with all it holds.
    pub fn lastStep(
        self: *Reel,
        gpa: Allocator,
        io: std.Io,
        scroll: *ScrollView,
        math_cache: *tui.widgets.math_png.MathPngCache,
        entry: *const ChatEntry,
        look: Look,
    ) Allocator.Error!void {
        scroll.clearRetainingCapacity();
        scroll.right_edge = look.edge;
        const steps = self.turn.steps.items;
        if (steps.len == 0) return;
        const s = steps[steps.len - 1];
        if (s.to > entry.blocks.items.len) return;
        var p: Painter = .{ .reel = self, .gpa = gpa, .io = io, .scroll = scroll, .math_cache = math_cache, .look = look, .seq = side_seq };
        try p.step(s, null);
        try p.scroll.pushBlank(gpa);
        try p.details(s, entry.blocks.items[s.from..s.to]);
    }

    /// Time of each step of the last answer, for a strip.
    fn stepTimes(self: *Reel, gpa: Allocator, steps: []const chat_steps.Step) Allocator.Error![]const u64 {
        self.times.clearRetainingCapacity();
        for (steps) |s| try self.times.append(gpa, s.ms);
        return self.times.items;
    }
};

const Painter = struct {
    reel: *Reel,
    gpa: Allocator,
    io: std.Io,
    scroll: *ScrollView,
    math_cache: *tui.widgets.math_png.MathPngCache,
    look: Look,
    seq: u32,

    fn user(p: *Painter, e: *const ChatEntry) Allocator.Error!void {
        const at = p.scroll.lineCount();
        try p.scroll.pushWrapped(p.gpa, e.text.items, p.look.edge, indent, p.look.theme.accent);
        p.scroll.setMark(at, .full, p.look.theme.selection);
        if (e.meta.items.len > 0) try p.scroll.pushWrapped(p.gpa, e.meta.items, p.look.edge, indent, p.look.theme.muted);
        try p.images(e);
        try p.scroll.pushBlank(p.gpa);
    }

    /// What tau says about itself, outside of an answer.
    fn notice(p: *Painter, e: *const ChatEntry) Allocator.Error!void {
        try p.scroll.pushWrapped(p.gpa, e.text.items, p.look.edge, indent, p.look.theme.soft);
        try p.images(e);
        try p.scroll.pushBlank(p.gpa);
    }

    fn shell(p: *Painter, e: *const ChatEntry) Allocator.Error!void {
        const theme = p.look.theme;
        const head = std.mem.trimStart(u8, e.meta.items, "$ ");
        const cut = std.mem.findLast(u8, head, "  (") orelse std.mem.findLast(u8, head, "  [") orelse head.len;
        const end = std.mem.trim(u8, head[cut..], " ()[]");
        const fine = std.mem.eql(u8, end, "exit=0");
        const at = try p.scroll.beginLine(p.gpa, .default);
        try p.scroll.pushDecor(p.gpa, indent, .{});
        const room = p.look.edge -| (text_x + 14);
        try p.scroll.pushRun(p.gpa, tui.unicode.truncateToWidth(head[0..cut], room).slice, theme.accent);
        if (!fine) {
            var buf: [32]u8 = undefined;
            const code = if (std.mem.cutPrefix(u8, end, "exit=")) |c| std.mem.print(&buf, "exit {s}", .{c}) catch end else end;
            try p.scroll.pushRight(p.gpa, code, p.look.edge, theme.ink(.bad));
        }
        p.scroll.setMark(at, .full, theme.fill(if (fine) .run else .bad));
        if (e.text.items.len > 0) try p.markdown(e.text.items, false);
        try p.scroll.pushBlank(p.gpa);
    }

    fn answer(p: *Painter, e: *const ChatEntry, live: bool) Allocator.Error!void {
        const theme = p.look.theme;
        const turn = &p.reel.turn;
        try turn.build(p.gpa, e.blocks.items, live, p.look.now_ms);
        const steps = turn.steps.items;

        if (p.look.open) {
            var was: ?chat_steps.Kind = null;
            for (steps) |s| {
                try p.step(s, was);
                try p.details(s, e.blocks.items[s.from..s.to]);
                was = s.kind;
            }
            if (e.thinking_budget_hit) try p.line("It reached the end of its time to think.", theme.muted);
            if (steps.len > 0) try p.scroll.pushBlank(p.gpa);
        } else if (live and turn.answer == null) {
            const hidden = if (steps.len > max_live_steps) steps.len - (max_live_steps - 1) else 0;
            if (hidden > 0) try p.summary("{d} earlier steps", .{hidden}, steps[0..hidden]);
            var was: ?chat_steps.Kind = null;
            for (steps[hidden..]) |s| {
                try p.step(s, was);
                was = s.kind;
            }
            if (turn.current()) |s| if (s.kind == .think) {
                try p.lastLines(e.blocks.items[s.to - 1].body.items, 2);
            };
            if (steps.len > 0) try p.scroll.pushBlank(p.gpa);
        } else if (steps.len > 0) {
            var buf: [16]u8 = undefined;
            const plural: []const u8 = if (steps.len == 1) "" else "s";
            if (turn.ms >= 1000) {
                try p.summary("{d} step{s}, {s}", .{ steps.len, plural, clock(&buf, turn.ms) }, steps);
            } else {
                try p.summary("{d} step{s}", .{ steps.len, plural }, steps);
            }
            try p.scroll.pushBlank(p.gpa);
        }

        if (turn.answer) |a| {
            for (e.blocks.items[a..]) |*b| {
                if (b.kind == .text) try p.markdown(b.body.items, true);
            }
            try p.scroll.pushBlank(p.gpa);
        } else if (e.blocks.items.len == 0 and e.text.items.len > 0) {
            try p.markdown(e.text.items, true);
            try p.scroll.pushBlank(p.gpa);
        }
        if (e.images.items.len > 0) {
            try p.images(e);
            try p.scroll.pushBlank(p.gpa);
        }
        if (e.stop_warning.items.len > 0) try p.flagged(e.stop_warning.items, .run);
        if (e.trouble.items.len > 0) try p.flagged(e.trouble.items, .bad);
        if (p.look.open and e.meta.items.len > 0) {
            try p.scroll.pushWrapped(p.gpa, e.meta.items, p.look.edge, indent, theme.muted);
            try p.scroll.pushBlank(p.gpa);
        }
    }

    /// Some words that matter, with a square: the first line in bold, the rest quiet.
    fn flagged(p: *Painter, text: []const u8, hue: tui.style.Hue) Allocator.Error!void {
        const at = p.scroll.lineCount();
        const cut = std.mem.findScalar(u8, text, '\n') orelse text.len;
        try p.scroll.pushWrapped(p.gpa, text[0..cut], p.look.edge, indent, p.look.theme.accent);
        if (cut < text.len) try p.scroll.pushWrapped(p.gpa, text[cut + 1 ..], p.look.edge, indent, p.look.theme.muted);
        p.scroll.setMark(at, .full, p.look.theme.fill(hue));
        try p.scroll.pushBlank(p.gpa);
    }

    /// `N steps, 0:46` and the ribbon of these steps.
    fn summary(p: *Painter, comptime fmt: []const u8, args: anytype, steps: []const chat_steps.Step) Allocator.Error!void {
        const theme = p.look.theme;
        var buf: [64]u8 = undefined;
        _ = try p.scroll.beginLine(p.gpa, .default);
        try p.scroll.pushDecor(p.gpa, indent, .{});
        try p.scroll.pushRun(p.gpa, std.mem.print(&buf, fmt, args) catch "steps", theme.muted);
        try p.scroll.pushPad(p.gpa, 2, .{});
        var cells: [ribbon_cells]u16 = undefined;
        const room = @min(ribbon_cells, p.look.edge -| @as(u16, @intCast(p.scroll.lineWidth())));
        const n = chat_steps.share(room, try p.reel.stepTimes(p.gpa, steps), &cells);
        for (steps[steps.len - n ..], cells[0..n]) |s, c| {
            const st = if (s.kind.hue()) |h| theme.half(h) else theme.text;
            for (0..c) |_| try p.scroll.pushDecor(p.gpa, "▄", st);
        }
    }

    fn step(p: *Painter, s: chat_steps.Step, was: ?chat_steps.Kind) Allocator.Error!void {
        const theme = p.look.theme;
        const at = try p.scroll.beginLine(p.gpa, .default);
        try p.scroll.pushDecor(p.gpa, indent, .{});
        const strong = s.live or s.kind == .note;
        const cut = tui.unicode.truncateToWidth(p.reel.turn.title(s), p.look.edge -| (text_x + 8)).slice;
        try p.scroll.pushRun(p.gpa, cut, if (strong) theme.accent else theme.soft);
        if (s.kind == .note) try p.scroll.pushRight(p.gpa, "said while it worked", p.look.edge, theme.muted);
        // The time tau waits for someone is not the time of tau.
        if (s.kind != .ask and s.ms >= 1000) {
            var buf: [16]u8 = undefined;
            try p.scroll.pushRight(p.gpa, duration(&buf, s.ms), p.look.edge, theme.muted);
        }
        if (s.live and p.look.blink and s.kind != .ask) return;
        const same = was != null and was.? == s.kind;
        if (s.kind.hue()) |h| {
            p.scroll.setMark(at, if (same) .half else .full, if (same) theme.half(h) else theme.fill(h));
        } else p.scroll.setMark(at, .full, theme.selection);
    }

    /// Everything a step holds, for who wants to see it.
    fn details(p: *Painter, s: chat_steps.Step, blocks: []const chat_entry.EntryBlock) Allocator.Error!void {
        const theme = p.look.theme;
        for (blocks) |*b| switch (b.kind) {
            // A thought of one sentence is already the title.
            .thought => if (!std.mem.eql(u8, std.mem.trim(u8, b.body.items, " \r\n."), std.mem.trimEnd(u8, p.reel.turn.title(s), "."))) try p.scroll.pushWrapped(p.gpa, std.mem.trim(u8, b.body.items, " \r\n"), p.look.edge, indent, theme.muted),
            .text => try p.markdown(b.body.items, false),
            .tool => {
                const call = b.call.?;
                if (call.code.len > 0) {
                    try p.program(call);
                } else if (s.to - s.from > 1 and call.target.len > 0) {
                    try p.line(call.target, theme.muted);
                }
                try p.lastLines(b.body.items, p.look.out_lines);
                const code = call.exit_code orelse 0;
                if (code != 0) {
                    var buf: [32]u8 = undefined;
                    try p.line(std.mem.print(&buf, "exit {d}", .{code}) catch "failed", theme.ink(.bad));
                }
            },
            .ask, .note => {},
        };
    }

    fn program(p: *Painter, call: chat_entry.ToolCall) Allocator.Error!void {
        const theme = p.look.theme;
        const lang: tui.widgets.syntax.Lang = switch (call.lang) {
            .none, .json, .diff => .json,
            .sh => .sh,
            .lisp => .lisp,
        };
        var depth: u8 = 0;
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, call.code, "\r\n"), '\n');
        var n: usize = 0;
        while (it.next()) |raw| : (n += 1) {
            if (n == p.look.code_lines) return p.line("…", theme.muted);
            if (call.lang == .diff) {
                try p.line(raw, theme.ink(if (raw.len > 0 and raw[0] == '-') .bad else .done));
                continue;
            }
            _ = try p.scroll.beginLine(p.gpa, .default);
            try p.scroll.pushDecor(p.gpa, indent, .{});
            if (call.lang == .sh) try p.scroll.pushDecor(p.gpa, if (n == 0) "$ " else "  ", theme.muted);
            const cut = tui.unicode.truncateToWidth(std.mem.trimEnd(u8, raw, "\r"), p.look.edge -| (text_x + 2)).slice;
            try tui.widgets.syntax.emitHighlightedLine(p.gpa, p.scroll, cut, lang, .default, theme, &depth);
        }
    }

    /// The last `max` lines of a text, cut to the width.
    fn lastLines(p: *Painter, text: []const u8, max: usize) Allocator.Error!void {
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len == 0) return;
        var from = t.len;
        var n: usize = 0;
        while (from > 0) : (from -= 1) {
            if (t[from - 1] != '\n') continue;
            n += 1;
            if (n == max) break;
        }
        var it = std.mem.splitScalar(u8, t[from..], '\n');
        while (it.next()) |raw| {
            const l = std.mem.trimEnd(u8, raw, " \t\r");
            if (l.len > 0) try p.line(l, p.look.theme.muted);
        }
    }

    fn line(p: *Painter, text: []const u8, st: tui.style.Style) Allocator.Error!void {
        _ = try p.scroll.beginLine(p.gpa, .default);
        try p.scroll.pushDecor(p.gpa, indent, .{});
        try p.scroll.pushRun(p.gpa, tui.unicode.truncateToWidth(text, p.look.edge -| text_x).slice, st);
    }

    fn markdown(p: *Painter, text: []const u8, lead: bool) Allocator.Error!void {
        const body = std.mem.trim(u8, text, "\r\n");
        if (std.mem.trim(u8, body, " \t").len == 0) return;
        try tui.widgets.markdown.appendMarkdownWithOptions(p.gpa, p.scroll, body, p.look.edge, indent, p.look.theme, .{
            .math_mode = p.look.math_mode,
            .math_cache = p.math_cache,
            .io = p.io,
            .kitty_graphics = p.look.kitty,
            .cell_metrics = p.look.cell_metrics,
            .placement_seq = &p.seq,
            .lead = lead,
        });
    }

    fn kept(p: *Painter, all: []const chat_entry.EntryImage) Allocator.Error![]const chat_entry.EntryImage {
        var out: std.ArrayList(chat_entry.EntryImage) = .empty;
        errdefer out.deinit(p.gpa);
        for (all) |img| if (img.isKept()) try out.append(p.gpa, img);
        return out.toOwnedSlice(p.gpa);
    }

    /// One large picture, or several side by side.
    fn images(p: *Painter, e: *const ChatEntry) Allocator.Error!void {
        const room = p.look.edge -| text_x;
        // Closed, only the picture that was chosen counts; its drafts are with the steps.
        const chosen = !p.look.open and for (e.images.items) |img| {
            if (img.isKept() and img.state == .ready) break true;
        } else false;
        const all = if (chosen) try p.kept(e.images.items) else e.images.items;
        defer if (chosen) p.gpa.free(all);
        var shown: [gallery.max]*const chat_entry.EntryImage = undefined;
        var sizes: [gallery.max]gallery.Item = undefined;
        var n: usize = 0;
        var lead: ?usize = null;
        var coming: u16 = 0;
        for (all) |*img| switch (img.state) {
            .ready, .waited => {
                if (img.px_w == 0 or img.px_h == 0 or n == shown.len) continue;
                shown[n] = img;
                sizes[n] = .{ .w = img.px_w, .h = img.px_h };
                if (img.src.len == 0 and img.index == p.look.drawing) lead = n;
                n += 1;
            },
            .coming => coming += 1,
            .lost => try p.line("A picture that cannot be shown here", p.look.theme.muted),
        };
        if (coming > 0) try p.line(if (coming == 1) "A picture is on its way" else "Pictures are on their way", p.look.theme.muted);
        if (n == 0) return;

        const tall = p.look.tall;
        var boxes: [gallery.max]gallery.Box = undefined;
        const alone = n == 1;
        const most: u16 = if (alone) 48 else 118;
        const per: u16 = if (alone) 1 else 4;
        const small: u16 = if (alone) 14 else 9;
        const pair: u16 = if (n == 4) 2 else 3;
        const rows = if (p.look.beside)
            gallery.even(sizes[0..n], @min(room, most), per, small, p.look.cell_metrics, &boxes)
        else if (alone or (p.look.live and lead != null))
            gallery.led(sizes[0..n], lead orelse 0, @min(room, 96), std.math.clamp(tall / 2, 10, 34), p.look.cell_metrics, &boxes)
        else
            gallery.even(sizes[0..n], room, @intCast(std.math.clamp((room + 2) / 24, 1, @min(n, pair))), std.math.clamp(tall / 3, 8, 22), p.look.cell_metrics, &boxes);
        const at = p.scroll.lineCount();
        for (shown[0..n], boxes[0..n]) |img, b| {
            if (b.cols == 0 or b.rows == 0) continue;
            try p.scroll.attachImageAt(p.gpa, .{
                .start_row = at + b.y,
                .indent_cols = text_x + b.x,
                .image_id = img.image_id,
                .placement_id = p.seq,
                .full_cols = b.cols,
                .full_rows = b.rows,
                .px_w = img.px_w,
                .px_h = img.px_h,
                .label = img.label,
                .kitty_graphics = p.look.kitty and img.state == .ready,
                .mosaic = img.mosaic,
                .picture = true,
            });
            p.seq += 1;
        }
        for (0..rows) |_| try p.scroll.pushBlank(p.gpa);
    }
};

/// `0:46`, `12:05`, `1:02:03`.
pub fn clock(buf: *[16]u8, ms: u64) []const u8 {
    const s = ms / 1000;
    return (if (s < 3600)
        std.mem.print(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 })
    else
        std.mem.print(buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 })) catch "";
}

/// `4 s`, then `1:05`.
pub fn duration(buf: *[16]u8, ms: u64) []const u8 {
    if (ms >= 60_000) return clock(buf, ms);
    return std.mem.print(buf, "{d} s", .{ms / 1000}) catch "";
}

/// The strip above the line while tau works: the turn so far, what it does now, its clock.
pub fn renderStrip(
    surf: tui.buffer.Surface,
    theme: Theme,
    steps: []const chat_steps.Step,
    /// Time spent writing the answer, which is not one of the steps.
    writing_ms: u64,
    word: []const u8,
    detail: []const u8,
    spent_ms: u64,
) void {
    const w = surf.width();
    if (w < 20 or surf.height() == 0) return;
    var buf: [16]u8 = undefined;
    const time = clock(&buf, spent_ms);
    const room = w - @as(u16, @intCast(time.len)) - 1;

    // It starts short and slows down as it grows, so that a long turn never fills it.
    const s = spent_ms / 1000;
    const most: u64 = room -| 14;
    const reach: usize = @intCast(@min(most, most * (s + 2) / (s + 24)));
    var times: [256]u64 = undefined;
    var cells: [256]u16 = undefined;
    const shown = steps[steps.len -| (times.len - 1)..];
    for (shown, 0..) |st, i| times[i] = st.ms;
    times[shown.len] = writing_ms;
    const count = shown.len + @intFromBool(writing_ms > 0);
    const n = chat_steps.share(reach, times[0..count], &cells);
    var x: u16 = 0;
    for (count - n..count, cells[0..n]) |i, c| {
        const hue: ?tui.style.Hue = if (i < shown.len) shown[i].kind.hue() else .write;
        surf.fill(.{ .x = x, .y = 0, .w = c, .h = 1 }, ' ', if (hue) |h| theme.fill(h) else theme.selection);
        x += c;
    }
    if (x > 0) x += 1;
    x += surf.putText(x, 0, word, theme.accent);
    if (detail.len > 0 and x + 3 < room) {
        _ = surf.putText(x + 2, 0, tui.unicode.truncateToWidth(detail, room - x - 3).slice, theme.muted);
    }
    _ = surf.putText(w - @as(u16, @intCast(time.len)), 0, time, theme.soft);
}

fn docText(gpa: Allocator, sv: *const ScrollView) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (sv.lines.items) |ln| {
        for (sv.runs.items[ln.run_start..][0..ln.run_count]) |r| try out.appendSlice(gpa, sv.text_pool.items[r.byte_start..][0..r.byte_len]);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "a turn is a list of steps while it lasts, then one line and its answer; ctrl+t opens it" {
    const gpa = std.testing.allocator;
    var entries: [2]ChatEntry = .{ .{ .role = .user }, .{ .role = .assistant } };
    defer for (&entries) |*e| e.deinit(gpa);
    try entries[0].text.appendSlice(gpa, "Fix the fans");
    const a = &entries[1];
    try a.appendThought(gpa, "The fans hunt between two speeds.\n", 0);
    for (0..30) |_| try a.appendThought(gpa, "It is a loop. ", 0);
    try a.startTool(gpa, try .init(gpa, "1", "bash", "{\"cmd\":\"make check\"}", .run), 4000);

    var reel: Reel = .{};
    defer reel.deinit(gpa);
    var sv: ScrollView = .{};
    defer sv.deinit(gpa);
    var math: tui.widgets.math_png.MathPngCache = .{};
    defer math.deinit(gpa);
    var look: Look = .{ .theme = .dark, .edge = 80, .live = true, .now_ms = 9000 };
    const has = std.mem.find;

    try reel.rebuild(gpa, std.testing.io, &sv, &math, &entries, false, look);
    {
        const t = try docText(gpa, &sv);
        defer gpa.free(t);
        try std.testing.expect(has(u8, t, "Fix the fans") != null);
        try std.testing.expect(has(u8, t, "The fans hunt between two speeds.") != null);
        try std.testing.expect(has(u8, t, "4 s") != null);
        try std.testing.expect(has(u8, t, "Running make check") != null);
    }

    try a.endTool(gpa, "1", "sensor_test ok", 0, 10_000);
    try a.appendText(gpa, "They are quiet now.", 10_000);
    a.settle(11_000);
    look.live = false;
    try reel.rebuild(gpa, std.testing.io, &sv, &math, &entries, true, look);
    {
        const t = try docText(gpa, &sv);
        defer gpa.free(t);
        try std.testing.expect(has(u8, t, "2 steps, 0:11") != null);
        try std.testing.expect(has(u8, t, "They are quiet now.") != null);
        try std.testing.expect(has(u8, t, "make check") == null);
    }

    look.open = true;
    try reel.rebuild(gpa, std.testing.io, &sv, &math, &entries, false, look);
    {
        const t = try docText(gpa, &sv);
        defer gpa.free(t);
        try std.testing.expect(has(u8, t, "Ran make check") != null);
        try std.testing.expect(has(u8, t, "$ make check") != null);
        try std.testing.expect(has(u8, t, "sensor_test ok") != null);
    }
}
