//! The panel on the right of a wide window, the counterpart of the right screen of tau studio: what
//! matters now, large. A film, the cloud of a conversation, the agents, the pictures, the step under
//! way, and tau itself when there is nothing to show.

const std = @import("std");
const tui = @import("tui");
const chat_entry = @import("chat_entry.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_view = @import("chat_tui_view.zig");

const log = std.log.scoped(.chat);
const gallery = tui.widgets.gallery;
const Model = chat_tui.ChatTuiModel;
const Page = chat_tui_view.Page;
const Surface = tui.buffer.Surface;

/// What the panel keeps from one frame to the next.
pub const Side = struct {
    /// The step under way with all it holds.
    doc: tui.widgets.ScrollView = .{ .show_scrollbar = false },
    drawn: chat_tui_view.Drawn = .{},

    /// Releases the memory.
    pub fn deinit(self: *Side, gpa: std.mem.Allocator) void {
        self.doc.deinit(gpa);
    }
};

const Shown = union(enum) {
    film,
    cloud,
    agents,
    /// The entry they belong to.
    pictures: *const chat_entry.ChatEntry,
    step: *const chat_entry.ChatEntry,
    tau,
};

/// What matters most now.
fn shown(m: *const Model) Shown {
    if (m.films.inBand()) return .film;
    if (m.talking.isOn() and m.talking.face != null) return .cloud;
    if (m.agents.open) return .agents;
    if (m.approval_modal.open) return .tau;
    const all = m.entries.items;
    const last = if (all.len > 0) &all[all.len - 1] else return .tau;
    if (m.streaming) {
        if (m.drawing != null and hasPicture(last)) return .{ .pictures = last };
        if (last.role == .assistant) if (m.reel.turn.current()) |s| {
            if (s.kind == .draw and hasPicture(last)) return .{ .pictures = last };
            if (s.kind == .agent or (s.kind == .think and m.agents.running() > 0)) return .agents;
            return .{ .step = last };
        };
    }
    if (m.agents.running() > 0) return .agents;
    // The pictures of the last turn, also those that were sent with the words.
    var i = all.len;
    while (i > 0) {
        i -= 1;
        if (hasPicture(&all[i])) return .{ .pictures = &all[i] };
        if (all[i].role == .user) break;
    }
    return .tau;
}

fn isSeen(img: *const chat_entry.EntryImage) bool {
    return (img.state == .ready or img.state == .waited) and img.px_w > 0 and img.px_h > 0;
}

fn hasPicture(e: *const chat_entry.ChatEntry) bool {
    for (e.images.items) |img| if (isSeen(&img)) return true;
    return false;
}

/// Draws the panel in `rect` of the page.
pub fn render(p: *Page, rect: tui.buffer.Rect) void {
    const m = p.m;
    const surf = p.surf.sub(rect);
    if (surf.height() < 6 or surf.width() < 24) return;
    surf.drawVLine(0, 0, surf.height(), '│', p.theme.border);
    const inner = surf.sub(.{ .x = 2, .y = 0, .w = surf.width() - 4, .h = surf.height() });
    switch (shown(m)) {
        .film => {
            // Wide like a screen: its words would be stretched in a tall panel.
            const rows = @min(inner.height(), inner.width() * 3 / 10);
            m.films.render(m.gpa, inner.sub(.{ .x = 0, .y = (inner.height() - rows) / 2, .w = inner.width(), .h = rows }), p.theme);
        },
        .cloud => m.talking.face.?.render(inner, p.theme),
        .agents => chat_tui_view.renderAgents(m, surf, p.theme, true),
        .pictures => |e| pictures(p, inner, e),
        .step => |e| step(p, inner, e),
        .tau => m.horizon.alone(m.gpa, inner, p.theme, if (m.approval_modal.open) .ask else .rest),
    }
}

/// The picture being drawn, or the last one, as large as the panel, and the others of its entry
/// under it.
fn pictures(p: *Page, surf: Surface, e: *const chat_entry.ChatEntry) void {
    const m = p.m;
    var imgs: [gallery.max]*const chat_entry.EntryImage = undefined;
    var sizes: [gallery.max]gallery.Item = undefined;
    var boxes: [gallery.max]gallery.Box = undefined;
    var n: usize = 0;
    var lead: usize = 0;
    const from = e.images.items.len -| gallery.max;
    for (e.images.items[from..]) |*img| {
        if (!isSeen(img)) continue;
        imgs[n] = img;
        sizes[n] = .{ .w = img.px_w, .h = img.px_h };
        lead = n;
        n += 1;
    }
    if (n == 0) return;
    if (m.drawing) |d| for (imgs[0..n], 0..) |img, i| {
        if (img.src.len == 0 and img.index == d.image) lead = i;
    };
    const cells = surf.screen.cell_metrics;
    const room = surf.width() - 2;
    const tall = surf.height() - 2;
    const rows = gallery.led(sizes[0..n], lead, room, tall, cells, &boxes);
    const y0 = 1 + (tall - @min(tall, rows)) / 2;
    const thumbs = blk: {
        var end: u16 = 0;
        for (boxes[0..n], 0..) |b, i| if (i != lead) {
            end = @max(end, b.x + b.cols);
        };
        break :blk end;
    };
    for (imgs[0..n], boxes[0..n], 0..) |img, b, i| {
        if (b.cols == 0 or b.rows == 0) continue;
        const wide = if (i == lead) b.cols else thumbs;
        const at: tui.buffer.Rect = .{ .x = 1 + (room - @min(room, wide)) / 2 + b.x, .y = y0 + b.y, .w = b.cols, .h = b.rows };
        chat_tui_view.drawPicture(p, surf, at, img, side_places + @as(u32, @intCast(i)));
    }
}

/// First placement of the pictures of the panel.
const side_places = 31_000;

/// The step under way: its sentence, its command, what came out of it.
fn step(p: *Page, surf: Surface, e: *const chat_entry.ChatEntry) void {
    const m = p.m;
    const s = &m.side;
    const now: chat_tui_view.Drawn = .{ .doc = m.doc_version, .tail = m.tail_version, .width = surf.width(), .rows = surf.height(), .kitty = surf.screen.kitty_graphics, .ground = p.theme.ground.fg };
    if (!std.meta.eql(now, s.drawn)) {
        s.drawn = now;
        m.reel.lastStep(m.gpa, m.state.io, &s.doc, &m.math_cache, e, .{
            .theme = p.theme,
            .edge = surf.width() -| 2,
            .live = true,
            .blink = m.blink(),
            .now_ms = m.now_ms,
            .math_mode = m.math_mode,
            .cell_metrics = surf.screen.cell_metrics,
            .kitty = surf.screen.kitty_graphics,
            .code_lines = surf.height() * 2 / 3,
            .out_lines = surf.height(),
        }) catch |err| log.warn("the step could not be drawn: {t}", .{err});
    }
    s.doc.render(surf, p.theme);
}
