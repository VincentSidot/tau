//! A picture of the thread seen alone, over the page: which one, and what is known of it. The
//! gestures are in `tui.widgets.lens`. The page under it keeps its place.

const std = @import("std");
const tui = @import("tui");
const chat_entry = @import("chat_entry.zig");
const chat_facts = @import("chat_facts.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Context = tui.app.Context(chat_stream.ChatAsyncEvent);
const gallery = tui.widgets.gallery;
const lens = tui.widgets.lens;
const Model = chat_tui.ChatTuiModel;

/// A picture of the thread: its entry, and which one of its pictures.
const Spot = struct { entry: usize, image: usize };
const Cell = struct { col: u16, row: u16 };

/// What is looked at.
pub const Look = struct {
    /// The one that is large.
    at: ?Spot = null,
    lens: lens.Lens = .{},
    /// The one the keys are on, in the page.
    picked: ?Spot = null,
    /// The page has to show it.
    reach: bool = false,
    pointer: Cell = .{ .col = 0, .row = 0 },
    pressed: ?Cell = null,
    /// The file itself, once it came, and the small copy it was asked for.
    full: ?chat_pictures.Full = null,
    full_id: u32 = 0,
    full_sent: bool = false,
    asked_for: u32 = 0,
    /// What tau-imagine says of it, and the version it was asked for.
    facts: chat_facts.Facts = .{},
    facts_for: u32 = 0,
    ticket: u64 = 0,

    /// Releases the file.
    pub fn deinit(self: *Look, gpa: Allocator) void {
        if (self.full) |*f| f.deinit(gpa);
        self.full = null;
    }
};

fn imageAt(m: *Model, s: Spot) ?*chat_entry.EntryImage {
    if (s.entry >= m.entries.items.len) return null;
    const all = m.entries.items[s.entry].images.items;
    if (s.image >= all.len or all[s.image].state != .ready or all[s.image].px_w == 0) return null;
    return &all[s.image];
}

fn spotOf(m: *Model, image_id: u32) ?Spot {
    for (m.entries.items, 0..) |e, i| for (e.images.items, 0..) |img, j| {
        if (img.image_id == image_id and image_id != 0) return .{ .entry = i, .image = j };
    };
    return null;
}

/// Whether a picture has the window. A question of tau goes first: it comes back after.
pub fn isOpen(m: *const Model) bool {
    const s = m.look.at orelse return false;
    return !m.approval_modal.open and imageAt(@constCast(m), s) != null;
}

fn open(m: *Model, s: Spot, ctx: *Context) void {
    letGo(m, ctx);
    m.look.at = s;
    m.look.picked = null;
    m.look.pressed = null;
    m.look.lens = .{ .born_ms = m.now_ms };
    ask(m, ctx);
    askFacts(m, ctx);
    ctx.markDirty();
}

fn close(m: *Model, ctx: *Context) void {
    letGo(m, ctx);
    m.look.at = null;
    ctx.markDirty();
}

/// Forgets the file of the last one, here and in the terminal.
fn letGo(m: *Model, ctx: *Context) void {
    const l = &m.look;
    l.deinit(m.gpa);
    l.ticket += 1;
    l.asked_for = 0;
    l.facts = .{};
    l.facts_for = 0;
    if (l.full_id != 0 and ctx.caps.kitty_graphics) ctx.screen.queueImageDelete(l.full_id) catch |err| log.debug("a picture stays in the terminal: {t}", .{err});
    l.full_id = 0;
}

/// Asks what is known of a drawing, once its version has a number.
fn askFacts(m: *Model, ctx: *Context) void {
    const l = &m.look;
    const s = l.at orelse return;
    const n = chat_facts.versionOf(&m.entries.items[s.entry], imageAt(m, s) orelse return) orelse return;
    if (n == l.facts_for or !m.enable_network) return;
    l.facts_for = n;
    const path = m.gpa.print("/sessions/{s}", .{m.state.session_id}) catch return;
    ctx.spawn(chat_facts.worker, .{ m.gpa, ctx.io, m.state.endpoint, path, l.ticket, n, ctx.queue }) catch |err| {
        m.gpa.free(path);
        log.debug("a version is not described: {t}", .{err});
    };
}

/// Asks for all that is known of the picture, when the copy at hand is smaller or cannot be drawn.
fn ask(m: *Model, ctx: *Context) void {
    const l = &m.look;
    const img = imageAt(m, l.at orelse return) orelse return;
    if (img.image_id == l.asked_for) return;
    letGo(m, ctx);
    l.asked_for = img.image_id;
    const cells = !ctx.caps.kitty_graphics;
    const kept = img.src.len > 0 and @max(img.px_w, img.px_h) >= chat_pictures.max_side;
    if (!kept and !cells) return;
    spawn(m, ctx, img, kept, cells) catch |err| log.warn("the whole picture could not be asked for: {t}", .{err});
}

fn spawn(m: *Model, ctx: *Context, img: *const chat_entry.EntryImage, kept: bool, cells: bool) (Allocator.Error || std.Io.ConcurrentError)!void {
    if (kept and !m.enable_network) return;
    const gpa = m.gpa;
    var want: chat_pictures.Want = .{ .ticket = m.look.ticket, .pixels = cells };
    errdefer want.deinit(gpa);
    if (kept) {
        want.src = try gpa.dupe(u8, img.src);
        want.path = try gpa.print("/sessions/{s}", .{m.state.session_id});
    } else want.file = try gpa.dupe(u8, img.png_bytes);
    // Far away, only what the window can show.
    if (m.state.term_env.remote) {
        const c = ctx.screen.cell_metrics;
        want.most = @max(@as(u32, ctx.screen.cols) * c.cell_px_w, @as(u32, ctx.screen.rows) * c.cell_px_h);
    }
    if (kept and !cells and want.most <= chat_pictures.max_side) return want.deinit(gpa);
    try ctx.spawn(chat_pictures.fullWorker, .{ gpa, ctx.io, m.state.endpoint, want, ctx.queue });
}

/// The file came: it takes the place of the small copy.
pub fn arrived(m: *Model, got: *chat_pictures.Full, ctx: *Context) void {
    const l = &m.look;
    if (l.at == null or got.ticket != l.ticket) return;
    l.deinit(m.gpa);
    l.full = got.*;
    got.* = .{ .ticket = 0 };
    l.full_sent = false;
    m.next_picture_id += 1;
    l.full_id = m.next_picture_id;
    ctx.markDirty();
}

/// Time passes. A picture that changed while it is large is asked for again.
pub fn clock(m: *Model, ctx: *Context) void {
    const l = &m.look;
    const s = l.at orelse return;
    if (imageAt(m, s) == null) return close(m, ctx);
    ask(m, ctx);
    askFacts(m, ctx);
    if (l.lens.clock(m.now_ms) == .close) close(m, ctx);
}

/// The next picture that can be shown, `step` further among those of the entry.
fn beside(m: *Model, s: Spot, step: i32) ?Spot {
    if (s.entry >= m.entries.items.len) return null;
    var i = @as(i64, @intCast(s.image)) + step;
    const count = m.entries.items[s.entry].images.items.len;
    while (i >= 0 and i < count) : (i += step) {
        const to: Spot = .{ .entry = s.entry, .image = @intCast(i) };
        if (imageAt(m, to) != null) return to;
    }
    return null;
}

/// The same, going on through the whole thread.
fn along(m: *Model, s: Spot, step: i32) ?Spot {
    if (beside(m, s, step)) |to| return to;
    var e = @as(i64, @intCast(s.entry)) + step;
    while (e >= 0 and e < m.entries.items.len) : (e += step) {
        const n: i64 = @intCast(m.entries.items[@intCast(e)].images.items.len);
        const edge: Spot = .{ .entry = @intCast(e), .image = @intCast(if (step > 0) 0 else @max(0, n - 1)) };
        if (imageAt(m, edge) != null) return edge;
        if (n > 0) if (beside(m, edge, step)) |to| return to;
    }
    return null;
}

/// Puts the keys on the last picture of the thread.
pub fn pick(m: *Model) void {
    if (along(m, .{ .entry = m.entries.items.len, .image = 0 }, -1)) |s| {
        m.look.picked = s;
        m.look.reach = true;
    } else m.setToast(.info, "No picture in this thread yet");
}

/// Scrolls the thread to the picture the keys went to, once it is laid out.
pub fn reach(m: *Model) void {
    if (!m.look.reach) return;
    m.look.reach = false;
    const img = imageAt(m, m.look.picked orelse return) orelse return;
    _ = m.scroll.reveal(img.image_id);
}

/// Keys of a large picture, or of the one that is picked. Returns `true` when the key was for it.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Context) bool {
    const l = &m.look;
    if (isOpen(m)) {
        // While one speaks, the space bar is the microphone.
        if (m.talking.isOn() and k.code == .char and k.code.char == ' ') return false;
        if (k.kind == .release) return !m.talking.isOn();
        if (k.isCtrlC()) {
            close(m, ctx);
            return false;
        }
        switch (l.lens.key(k)) {
            .moved => ctx.markDirty(),
            .close => close(m, ctx),
            .none => switch (k.code) {
                .escape => close(m, ctx),
                .enter => close(m, ctx),
                .left, .right => if (!l.lens.isNear()) {
                    if (beside(m, l.at.?, if (k.code == .left) -1 else 1)) |to| {
                        open(m, to, ctx);
                        l.lens.born_ms = 0;
                    }
                },
                .char => |c| if (c == 'q' and k.mods.eql(.none)) close(m, ctx) else if (c == 'l' and k.mods.ctrl) ctx.invalidate(),
                else => {},
            },
        }
        return true;
    }
    const s = l.picked orelse return false;
    if (k.kind == .release) return false;
    ctx.markDirty();
    switch (k.code) {
        .enter => if (imageAt(m, s) != null) open(m, s, ctx),
        .left, .up, .right, .down => if (along(m, s, if (k.code == .left or k.code == .up) -1 else 1)) |to| {
            l.picked = to;
            l.reach = true;
        },
        .escape => l.picked = null,
        else => {
            // The keys go back to the line, with this one.
            l.picked = null;
            return false;
        },
    }
    return true;
}

/// The mouse on a large picture, or on those of the page. Returns `true` when nobody else needs it.
pub fn mouse(m: *Model, ev: tui.input.MouseEvent, ctx: *Context) bool {
    const l = &m.look;
    if (isOpen(m)) {
        switch (l.lens.mouse(ev, m.now_ms)) {
            .none => {},
            .moved => ctx.markDirty(),
            .close => close(m, ctx),
        }
        return true;
    }
    const was = l.pointer;
    l.pointer = .{ .col = ev.col, .row = ev.row };
    if (!std.meta.eql(m.places.rectAt(was.col, was.row), m.places.rectAt(ev.col, ev.row))) ctx.markDirty();
    switch (ev.kind) {
        .press => l.pressed = if (ev.button == .left and m.places.at(ev.col, ev.row) != null) l.pointer else null,
        // It may be a selection that begins on a picture.
        .drag => l.pressed = null,
        .release => {
            const from = l.pressed orelse return false;
            l.pressed = null;
            const id = m.places.at(from.col, from.row) orelse return false;
            if (m.places.at(ev.col, ev.row) != id) return false;
            _ = m.scroll.handleMouse(ev, m.tick_count);
            m.scroll.clearSelection();
            open(m, spotOf(m, id) orelse return false, ctx);
            return true;
        },
        .move, .scroll => {},
    }
    return false;
}

/// Draws the picture over the whole window, and one row that says which it is.
pub fn render(m: *Model, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
    const l = &m.look;
    const s = l.at orelse return;
    const img = imageAt(m, s) orelse return;
    const h = surf.height();
    const bar = h >= 8;
    const pic: lens.Shown = if (l.full) |f|
        .{ .image_id = l.full_id, .w = f.w, .h = f.h, .pixels = f.pixels }
    else
        .{ .image_id = img.image_id, .w = img.px_w, .h = img.px_h, .pixels = img.mosaic };
    l.lens.render(surf.sub(.{ .x = 0, .y = 0, .w = surf.width(), .h = h - @intFromBool(bar) }), pic);
    if (l.full) |f| if (surf.screen.kitty_graphics and !l.full_sent) {
        surf.screen.queueImageUploadDirect(l.full_id, .png, f.w, f.h, f.png) catch |err| return log.warn("the whole picture could not be sent: {t}", .{err});
        l.full_sent = true;
    };
    if (!bar) return;

    var count: usize = 0;
    var which: usize = 0;
    for (m.entries.items[s.entry].images.items, 0..) |_, i| {
        if (imageAt(m, .{ .entry = s.entry, .image = i }) == null) continue;
        count += 1;
        if (i == s.image) which = count;
    }
    var buf: [32]u8 = undefined;
    const x0 = tui.layout.margin_x;
    var x = x0;
    if (count > 1) x += surf.putText(x, h - 1, std.mem.print(&buf, "{d} of {d}", .{ which, count }) catch "", theme.text) + 3;
    if (l.lens.isNear()) x += surf.putText(x, h - 1, std.mem.print(&buf, "{d:.1}x", .{l.lens.k}) catch "", theme.text) + 3;
    const name: []const u8 = if (img.label.len > 0) img.label else if (img.isKept()) "the one tau kept" else if (img.src.len == 0) "still a draft" else "";
    const end = surf.width() - x0;
    const long: []const u8 = if (l.lens.isNear()) "arrows move   0 shows all of it   esc puts it back" else if (count > 1) "+ comes nearer   arrows change   esc puts it back" else "+ comes nearer   esc puts it back";
    // On a narrow window the size of the picture comes before the keys one can guess.
    const needs = x + tui.unicode.displayWidth(l.facts.size()) + if (name.len > 0) tui.unicode.displayWidth(name) + 3 else 0;
    const keys: []const u8 = if (l.facts.len > 0 and needs + 3 + tui.unicode.displayWidth(long) > end) "esc puts it back" else long;
    const keys_w = tui.unicode.displayWidth(keys);
    if (end > x + keys_w + 2) _ = surf.putText(@intCast(end - keys_w), h - 1, keys, theme.muted);
    const room = if (end > x + keys_w + 2) end - keys_w - 3 else end;
    if (room > x and name.len > 0) x += surf.putText(x, h - 1, tui.unicode.truncateToWidth(name, room - x).slice, theme.muted) + 3;
    if (room > x) _ = surf.putText(x, h - 1, l.facts.within(room - x), theme.muted);
}

/// Corners around the picture under the pointer, and around the one the keys are on.
pub fn mark(m: *const Model, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
    const l = &m.look;
    if (l.picked) |s| {
        const img = imageAt(@constCast(m), s) orelse return;
        for (m.places.items[0..m.places.len]) |p| if (p.image_id == img.image_id) return gallery.corners(surf, theme, p.rect);
    } else if (m.places.rectAt(l.pointer.col, l.pointer.row)) |r| gallery.corners(surf, theme, r);
}
