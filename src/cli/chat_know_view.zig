//! How an entry of the knowledge base and a proposal are drawn: a page to read, and for a proposal
//! what it changes and the two answers.

const std = @import("std");
const tui = @import("tui");
const chat_know = @import("chat_know.zig");
const chat_tui_view = @import("chat_tui_view.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Page = chat_tui_view.Page;
const ScrollView = tui.widgets.ScrollView;
const Style = tui.style.Style;
const Theme = tui.style.Theme;
const margin_x = tui.layout.margin_x;
const text_x = tui.layout.text_x;
const indent: []const u8 = &@as([text_x]u8, @splat(' '));
const width = tui.unicode.displayWidth;

/// Lines compared at most: longer texts are shown as they will be.
const max_lines = 300;

/// The page that is read, from under the names to the line.
pub fn render(p: *Page) void {
    const k = &p.m.know;
    const t = p.theme;
    const y = p.h - 3;
    k.places = @splat(.empty);
    const page = k.reading() orelse {
        _ = p.surf.putText(text_x, 2, if (k.lost) "kerr does not answer" else "Asking kerr", t.muted);
        p.keys = "esc goes back";
        return;
    };
    p.keys = switch (page.*) {
        .entry => "↑ ↓ to read on   a number goes there   esc goes back",
        .plan => if (k.refusing) "enter refuses it   esc thinks again" else "↑ ↓ to read on   esc decides later",
    };
    answers(p, y, page);

    const first: u16 = if (p.airy) 2 else 1;
    // What kerr did not take is said over the answers.
    const why: []const u8 = if (k.draft()) |d| d.why else "";
    if (why.len > 0) {
        const x = text_x + p.surf.putText(text_x, y - 1, "Your text is not in: ", t.ink(.bad));
        _ = p.surf.putText(x, y - 1, tui.unicode.truncateToWidth(why, p.far -| x).slice, t.soft);
    }
    const rows = (y -| @intFromBool(p.airy) -| @intFromBool(why.len > 0)) -| first;
    if (rows == 0) return;
    k.scroll.last_viewport_rows = rows;
    const new = k.drawn != k.seen;
    if (new or k.drawn_cols != p.w) {
        k.drawn = k.seen;
        k.drawn_cols = p.w;
        k.scroll.clearRetainingCapacity();
        const w: Writer = .{ .gpa = p.m.gpa, .sv = &k.scroll, .t = t, .edge = tui.layout.readingEdge(p.w) };
        (switch (page.*) {
            .entry => |*e| w.entry(e),
            .plan => |*x| w.plan(x),
        }) catch |err| log.warn("the entry could not be drawn: {t}", .{err});
        if (new) k.scroll.scrollToTop();
    }
    k.scroll.render(p.surf.sub(.{ .x = 0, .y = first, .w = p.w, .h = rows }), t);
}

/// The answers, or the reason one writes, on the row `y`.
fn answers(p: *Page, y: u16, page: *const chat_know.Page) void {
    const t = p.theme;
    const k = &p.m.know;
    if (k.refusing) {
        const at = p.surf.sub(.{ .x = text_x, .y = y, .w = p.far -| text_x, .h = 1 });
        _ = p.surf.putText(margin_x, y, "n", t.ink(.bad));
        const x = at.putText(0, 0, k.reason.text(), t.text);
        if (x == 0) _ = at.putText(0, 0, "Say why not, tau will know. Or nothing", t.muted);
        return at.setCursor(x, 0, true);
    }
    if (k.deciding) {
        _ = p.surf.putText(text_x, y, "Telling kerr", t.muted);
        return;
    }
    var x = text_x;
    var many: usize = 0;
    if (page.* == .plan) {
        many = page.plan.changes.len;
        if (page.plan.isClean()) answer(p, &x, y, .yes, " y ", t.fill(.done), "keeps it");
        answer(p, &x, y, .no, " n ", t.fill(.bad), "refuses it");
    }
    const mine = k.draft() != null;
    answer(p, &x, y, .edit, " e ", t.fill(.edit), if (mine) "opens your text again" else if (many > 1) "edits the first, a number that one" else "edits it");
}

/// A key on its color and what it does. Both can be clicked.
fn answer(p: *Page, x: *u16, y: u16, what: chat_know.Answer, key: []const u8, st: Style, words: []const u8) void {
    const from = x.*;
    x.* += p.surf.putText(x.*, y, key, st) + 1;
    x.* += p.surf.putText(x.*, y, words, p.theme.soft);
    p.m.know.places[@backingInt(what)] = .{ .x = from, .y = y, .w = x.* - from, .h = 1 };
    x.* += 3;
}

const Writer = struct {
    gpa: Allocator,
    sv: *ScrollView,
    t: Theme,
    edge: u16,

    fn wrapped(w: Writer, text: []const u8, st: Style) Allocator.Error!void {
        try w.sv.pushWrapped(w.gpa, std.mem.trim(u8, text, " \r\n"), w.edge, indent, st);
    }

    fn markdown(w: Writer, text: []const u8) Allocator.Error!void {
        const body = std.mem.trim(u8, text, " \r\n");
        if (body.len > 0) try tui.widgets.markdown.appendMarkdown(w.gpa, w.sv, body, w.edge, indent, w.t);
    }

    /// Some words after a square.
    fn marked(w: Writer, square: Style, text: []const u8) Allocator.Error!void {
        const from = w.sv.lineCount();
        try w.wrapped(text, w.t.accent);
        w.sv.setMark(from, .full, square);
    }

    fn blank(w: Writer) Allocator.Error!void {
        try w.sv.pushBlank(w.gpa);
    }

    fn entry(w: Writer, e: *const chat_know.Entry) Allocator.Error!void {
        const h = &e.entry.frontmatter;
        try w.marked(w.t.selection, h.title);
        var buf: [200]u8 = undefined;
        var said: std.Io.Writer = .fixed(&buf);
        said.print("{s}, in {s}", .{ h.category, e.entry.layer }) catch |err| log.debug("cut: {t}", .{err});
        if (h.essential) said.writeAll(", always told to tau") catch |err| log.debug("cut: {t}", .{err});
        if (h.verified_at) |d| said.print(", checked {s}", .{d}) catch |err| log.debug("cut: {t}", .{err});
        try w.wrapped(said.buffered(), w.t.muted);
        try w.blank();
        if (h.description.len > 0) {
            try w.wrapped(h.description, w.t.soft);
            try w.blank();
        }
        try w.markdown(e.entry.body);
        var n: usize = 0;
        for (chat_know.linksOf(e)) |l| {
            if (l.list.len == 0) continue;
            try w.blank();
            try w.wrapped(l.word, if (n == 0 and l.list.ptr == e.neighborhood.superseded_by.ptr) w.t.ink(.run) else w.t.muted);
            for (l.list) |to| {
                n += 1;
                _ = try w.sv.beginLine(w.gpa, .default);
                try w.sv.pushDecor(w.gpa, indent, .{});
                try w.sv.pushDecor(w.gpa, if (n < 10) &.{ '0' + @as(u8, @intCast(n)), ' ', ' ' } else "   ", w.t.ink(.write));
                try w.sv.pushRun(w.gpa, tui.unicode.truncateToWidth(to.title, w.edge -| (text_x + 3)).slice, w.t.text);
            }
        }
    }

    fn plan(w: Writer, p: *const chat_know.Plan) Allocator.Error!void {
        const s = &p.summary;
        var buf: [200]u8 = undefined;
        for (p.changes, 0..) |*c, i| {
            if (i > 0) try w.blank();
            const after = c.after orelse c.before orelse continue;
            try w.marked(w.t.fill(.ask), after.frontmatter.title);
            try w.wrapped(std.mem.print(&buf, "{s}, {s}, in {s}", .{ chat_know.opWord(c.op), after.frontmatter.category, s.layer }) catch "", w.t.muted);
            if (i == 0) {
                if (s.touches_essential) try w.wrapped("tau would be told it in every thread", w.t.ink(.run));
                if (p.validation) |v| for (v.errors) |e| try w.wrapped(e.message, w.t.ink(.bad));
                if (!p.isClean()) try w.wrapped("The entry changed since it was proposed: tau studio can settle it", w.t.ink(.bad));
                if (s.rationale.len > 0) {
                    try w.blank();
                    try w.wrapped("Why", w.t.muted);
                    try w.wrapped(s.rationale, w.t.soft);
                }
            }
            try w.blank();
            const before = c.before orelse {
                if (after.frontmatter.description.len > 0) {
                    try w.wrapped(after.frontmatter.description, w.t.soft);
                    try w.blank();
                }
                try w.markdown(after.body);
                continue;
            };
            try w.heads(&before, &after);
            try w.compared(before.body, after.body);
        }
    }

    /// What changes in the head, one line for each.
    fn heads(w: Writer, before: *const chat_know.Text, after: *const chat_know.Text) Allocator.Error!void {
        const a = &before.frontmatter;
        const b = &after.frontmatter;
        var any = false;
        for ([_][3][]const u8{ .{ "Title", a.title, b.title }, .{ "Category", a.category, b.category }, .{ "In short", a.description, b.description } }) |f|
            any = try w.replaced(f[0], f[1], f[2]) or any;
        const lists = [_]struct { []const u8, []const []const u8, []const []const u8 }{
            .{ "Also called", a.aliases, b.aliases },
            .{ "Goes with", a.related, b.related },
            .{ "Rests on", a.depends_on, b.depends_on },
            .{ "Replaces", a.supersedes, b.supersedes },
        };
        for (lists) |f| {
            const was = try std.mem.join(w.gpa, ", ", f[1]);
            defer w.gpa.free(was);
            const is = try std.mem.join(w.gpa, ", ", f[2]);
            defer w.gpa.free(is);
            any = try w.replaced(f[0], was, is) or any;
        }
        any = try w.replaced("Always told to tau", if (a.essential) "yes" else "no", if (b.essential) "yes" else "no") or any;
        if (any) try w.blank();
    }

    fn replaced(w: Writer, name: []const u8, was: []const u8, is: []const u8) Allocator.Error!bool {
        if (std.mem.eql(u8, was, is)) return false;
        try w.wrapped(name, w.t.muted);
        if (was.len > 0) try w.changed('-', was, .{ 0, was.len });
        if (is.len > 0) try w.changed('+', is, .{ 0, is.len });
        return true;
    }

    /// The text after, with what left it and what came, line by line.
    fn compared(w: Writer, before: []const u8, after: []const u8) Allocator.Error!void {
        var lines: [2]std.ArrayList([]const u8) = .{ .empty, .empty };
        defer for (&lines) |*l| l.deinit(w.gpa);
        for (&lines, [_][]const u8{ before, after }) |*l, text| {
            var it = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \r\n"), '\n');
            while (it.next()) |x| try l.append(w.gpa, std.mem.trimEnd(u8, x, " \r"));
        }
        const a = lines[0].items;
        const b = lines[1].items;
        if (a.len > max_lines or b.len > max_lines) return w.markdown(after);
        // Longest run of common lines from each pair of places to the ends.
        const cols = b.len + 1;
        const run = try w.gpa.alloc(u16, (a.len + 1) * cols);
        defer w.gpa.free(run);
        @memset(run, 0);
        var i = a.len;
        while (i > 0) {
            i -= 1;
            var j = b.len;
            while (j > 0) {
                j -= 1;
                run[i * cols + j] = if (std.mem.eql(u8, a[i], b[j])) run[(i + 1) * cols + j + 1] + 1 else @max(run[(i + 1) * cols + j], run[i * cols + j + 1]);
            }
        }
        var j: usize = 0;
        i = 0;
        while (i < a.len or j < b.len) {
            if (i < a.len and j < b.len and std.mem.eql(u8, a[i], b[j])) {
                try w.sv.pushWrapped(w.gpa, a[i], w.edge, indent, w.t.soft);
                i += 1;
                j += 1;
                continue;
            }
            // What left and what came at this place, side by side.
            const from = .{ i, j };
            while (i < a.len or j < b.len) {
                if (i < a.len and j < b.len and std.mem.eql(u8, a[i], b[j])) break;
                if (j == b.len or (i < a.len and run[(i + 1) * cols + j] >= run[i * cols + j + 1])) i += 1 else j += 1;
            }
            const pairs = i - from[0] == j - from[1];
            for (a[from[0]..i], 0..) |x, n| try w.changed('-', x, if (pairs) part(x, b[from[1] + n]) else .{ 0, x.len });
            for (b[from[1]..j], 0..) |x, n| try w.changed('+', x, if (pairs) part(x, a[from[0] + n]) else .{ 0, x.len });
        }
    }

    /// A line that left or that came, its new part brighter than the rest.
    fn changed(w: Writer, sign: u8, text: []const u8, bright: [2]usize) Allocator.Error!void {
        const ink = w.t.ink(if (sign == '-') .bad else .done);
        const room = w.edge -| text_x;
        _ = try w.sv.beginLine(w.gpa, .default);
        try w.sv.pushDecor(w.gpa, indent[0 .. text_x - 2], .{});
        try w.sv.pushDecor(w.gpa, &.{ sign, ' ' }, ink);
        var x: usize = 0;
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |word| {
            const at = @intFromPtr(word.ptr) - @intFromPtr(text.ptr);
            const st = if (at < bright[1] and at + word.len > bright[0]) ink else w.t.muted;
            const n = width(word);
            if (x > 0 and x + 1 + n > room) {
                _ = try w.sv.beginLine(w.gpa, .default);
                try w.sv.pushDecor(w.gpa, indent, .{});
                x = 0;
            }
            if (x > 0) {
                try w.sv.pushRun(w.gpa, " ", st);
                x += 1;
            }
            try w.sv.pushRun(w.gpa, tui.unicode.truncateToWidth(word, room).slice, st);
            x += n;
        }
    }
};

/// Where `text` is not like `other`: from the end of what they begin with to the start of what
/// they end with.
fn part(text: []const u8, other: []const u8) [2]usize {
    const most = @min(text.len, other.len);
    var from: usize = 0;
    while (from < most and text[from] == other[from]) from += 1;
    var tail: usize = 0;
    while (tail < most - from and text[text.len - 1 - tail] == other[other.len - 1 - tail]) tail += 1;
    return .{ from, text.len - tail };
}

test "only what differs is bright" {
    const a = "Water every third day.";
    const b = "Water every second day.";
    const at = part(b, a);
    try std.testing.expectEqualStrings("secon", b[at[0]..at[1]]);
    try std.testing.expectEqual([2]usize{ 4, 4 }, part("same", "same"));
}
