//! The space of the models: the chat models by family, everyone else who can sit on the card, and
//! what one does there. The card is looked at only while the space is on the screen. How it is drawn
//! is in `chat_models_view.zig`.

const std = @import("std");
const tui = @import("tui");
const chat_card = @import("chat_card.zig");
const chat_family = @import("chat_family.zig");
const chat_models = @import("chat_models.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const log = std.log.scoped(.chat);
const dropdown = tui.widgets.dropdown;
const squares = tui.widgets.squares;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Rect = tui.buffer.Rect;

/// Between two looks, and between two tries when nobody answers.
const look_ms = 1000;
const retry_ms = 3000;
/// A look that takes longer is no answer.
const patience_ms = 5000;
/// The limit is sent once its key rests.
const rest_ms = 500;

/// One line one can stop on.
pub const Row = union(enum) {
    family: *const chat_family.Family,
    slot: *const chat_card.Slot,
};

/// A row that can be pressed, or one version in it.
const Hit = struct { at: Rect, row: usize, version: ?u8 = null };

/// The space, open or not.
pub const Space = struct {
    open: bool = false,
    /// Loads or frees even while something runs.
    force: bool = false,
    card: chat_card.Card = .{},
    /// The row one is on: the families, then who can sit on the card.
    row: usize = 0,
    /// One moved: the list does not choose the row by itself any more.
    moved: bool = false,
    /// The version picked in the family one is on. `null`: the one in use, else the first.
    version: ?u8 = null,
    /// When the models were asked for; `null` once they came.
    models_ms: ?i64 = null,
    /// The modes of someone, or the presets.
    menu: dropdown.Dropdown = .{},
    asks: union(enum) { mode: chat_card.Slot, preset } = .preset,
    /// The last preset that was taken here: neutrino does not tell which one it follows.
    preset: ?chat_card.Preset = null,
    /// The limit that is wanted, until neutrino has it.
    limit: ?struct { mib: u64, ms: i64, sent: bool = false } = null,

    // Where things are on the screen, for a press.
    /// First line of the list on the screen.
    first: usize = 0,
    hits: [128]Hit = undefined,
    hits_len: usize = 0,
    list_at: Rect = .empty,
    card_at: Rect = .empty,
    card_step: u16 = 3,
    card_rows: u16 = 4,
    /// What a menu opens under.
    row_at: Rect = .empty,
    sum_at: Rect = .empty,
    keys_buf: [256]u8 = undefined,

    /// The squares of the card, as they are on the screen.
    pub fn squaresOf(self: *const Space, look: *const chat_card.Look, buf: *chat_card.Parts) squares.Squares {
        return .{ .parts = look.card(buf), .total = look.total_mib, .rows = self.card_rows, .step = self.card_step };
    }

    /// Keeps where a row, or a version, was drawn.
    pub fn hit(self: *Space, surf: tui.buffer.Surface, at: Rect, row: usize, version: ?u8) void {
        if (self.hits_len == self.hits.len) return;
        self.hits[self.hits_len] = .{ .at = onScreen(surf, at), .row = row, .version = version };
        self.hits_len += 1;
    }

    /// The limit to show: the one that is wanted, else the one there is. 0 when there is none.
    pub fn limitNow(self: *const Space) u64 {
        if (self.limit) |l| return l.mib;
        return if (self.card.look) |*look| look.limit_mib else 0;
    }
};

/// `at` of `surf` in the window: a press is told in those terms.
pub fn onScreen(surf: tui.buffer.Surface, at: Rect) Rect {
    return .{ .x = surf.clip.x + at.x, .y = surf.clip.y + at.y, .w = at.w, .h = at.h };
}

fn holds(r: Rect, col: u16, row: u16) bool {
    return col >= r.x and col < r.x +| r.w and row >= r.y and row < r.y +| r.h;
}

/// Who can sit on the card, as last seen.
pub fn slots(m: *const Model) []const chat_card.Slot {
    return if (m.models.card.look) |*l| l.slots() else &.{};
}

/// The `i`-th row.
pub fn rowAt(m: *const Model, i: usize) ?Row {
    const all = m.model_ui.families();
    if (i < all.len) return .{ .family = &all[i] };
    const others = slots(m);
    return if (i - all.len < others.len) .{ .slot = &others[i - all.len] } else null;
}

/// Rows there are.
pub fn count(m: *const Model) usize {
    return m.model_ui.families().len + slots(m).len;
}

/// The model that answers, `""` when none does.
pub fn active(m: *const Model) []const u8 {
    const id = m.model_ui.activeModelSlice() orelse return "";
    return if (std.mem.eql(u8, id, "none")) "" else id;
}

/// The model on its way, asked for here or elsewhere, `""` when none is.
pub fn coming(m: *const Model) []const u8 {
    if (m.model_ui.isLoading()) return if (isFreeing(m)) "" else m.model_ui.loadingSlice();
    return if (m.models.card.look) |*l| l.loading.text() else "";
}

/// The chat model is leaving the card.
pub fn isFreeing(m: *const Model) bool {
    return std.mem.eql(u8, m.model_ui.loadingSlice(), "unloading");
}

/// The version of `f` that enter would load.
pub fn versionOf(m: *const Model, f: *const chat_family.Family) u8 {
    const v = m.models.version orelse f.find(active(m)) orelse 0;
    return @min(v, @as(u8, @intCast(f.variants.len - 1)));
}

/// Opens the space where the model in use is.
pub fn show(m: *Model, ctx: *Ctx) void {
    const s = &m.models;
    m.autocomplete_open = false;
    s.open = true;
    s.force = false;
    s.menu.open = false;
    s.version = null;
    s.moved = false;
    s.first = 0;
    s.hits_len = 0;
    if (m.now_ms - (s.card.asked_ms orelse m.now_ms) > patience_ms) s.card.forget();
    if (!s.card.asking) s.card.asked_ms = null;
    goToActive(m);
    if (m.enable_network) askModels(m, ctx);
    clock(m, ctx);
}

fn goToActive(m: *Model) void {
    m.models.row = 0;
    for (m.model_ui.families(), 0..) |*f, i| if (f.find(active(m)) != null) {
        m.models.row = i;
    };
}

/// Asks again for what is on the screen when it is time, and sends the limit once its key rests.
pub fn clock(m: *Model, ctx: *Ctx) void {
    const s = &m.models;
    if (s.limit) |*l| if (!l.sent and m.now_ms - l.ms >= rest_ms) {
        l.sent = true;
        change(m, .{ .limit = l.mib }, ctx);
    };
    if (!s.open or !m.enable_network) return;
    const card = &s.card;
    if (card.asking) {
        if (card.lost == null and m.now_ms - (card.asked_ms orelse m.now_ms) > patience_ms) {
            card.lost = .tau;
            ctx.markDirty();
        }
    } else if (card.asked_ms == null or m.now_ms - card.asked_ms.? >= if (card.lost != null) @as(i64, retry_ms) else look_ms) {
        card.asking = true;
        card.asked_ms = m.now_ms;
        ctx.spawn(chat_card.lookAsync, .{ m.gpa, ctx.io, m.state.endpoint, ctx.queue }) catch |err| {
            log.debug("the card was not asked: {t}", .{err});
            card.asking = false;
        };
    }
    const snap = m.model_ui.snapshot;
    if ((snap == null or snap.?.lost) and m.now_ms - (s.models_ms orelse 0) >= retry_ms) askModels(m, ctx);
}

fn askModels(m: *Model, ctx: *Ctx) void {
    m.models.models_ms = m.now_ms;
    ctx.spawn(chat_models.fetchModelsAsync, .{ m.gpa, ctx.io, m.state.endpoint, ctx.queue }) catch |err| log.debug("the models were not asked: {t}", .{err});
}

/// Asks neutrino for a change. Without a daemon it is made at once.
fn change(m: *Model, what: chat_card.Change, ctx: *Ctx) void {
    if (!m.enable_network) return told(m, .{ .changed = .{ .what = what } });
    ctx.spawn(chat_card.changeAsync, .{ m.gpa, ctx.io, m.state.endpoint, what, ctx.queue }) catch |err| {
        log.debug("the card was not changed: {t}", .{err});
        m.models.limit = null;
        m.setToast(.err, "Too much at once, try again");
    };
}

/// The list of the models came: the row one is on stays the same.
pub fn listed(m: *Model, snap: chat_models.OwnedModelsSnapshot) void {
    const s = &m.models;
    const was = m.model_ui.families().len;
    m.model_ui.applySnapshot(snap);
    const now = m.model_ui.families().len;
    if (!s.moved) return goToActive(m);
    if (s.row >= was) s.row = s.row - was + now;
    s.row = @min(s.row, count(m) -| 1);
}

/// What came back about the card.
pub fn told(m: *Model, what: chat_card.Told) void {
    const s = &m.models;
    var own = what;
    defer own.deinit(m.gpa);
    switch (own) {
        .look => |look| {
            s.card.asking = false;
            if (!s.open) return;
            // Someone may have come in above the row one is on.
            const held: ?chat_card.Id = if (rowAt(m, s.row)) |r| (if (r == .slot) r.slot.id else null) else null;
            s.card.take(look.*, m.telemetry.active_slots > 0);
            m.model_ui.setActiveModel(if (look.active.len > 0) look.active.text() else "none");
            if (held) |id| for (slots(m), 0..) |*o, i| if (std.mem.eql(u8, o.id.text(), id.text())) {
                s.row = m.model_ui.families().len + i;
            };
            s.row = @min(s.row, count(m) -| 1);
        },
        .lost => |why| {
            s.card.asking = false;
            s.card.lost = why;
        },
        .changed => |*c| {
            // One may have moved it again meanwhile.
            if (c.what == .limit) if (s.limit) |l| if (l.mib == c.what.limit) {
                s.limit = null;
            };
            if (c.why) |why| return m.setToast(.err, why);
            s.card.changed(&c.what);
            switch (c.what) {
                .mode => s.preset = null,
                .preset => |p| s.preset = p,
                .limit => {},
            }
            if (!s.card.asking) s.card.asked_ms = null;
        },
    }
}

// ---- keys

/// Room for what a menu holds.
pub const Room = [4]dropdown.Option;

/// What the open menu holds.
pub fn choices(m: *const Model, room: *Room) dropdown.Choices {
    const s = &m.models;
    switch (s.asks) {
        .mode => |*slot| for (std.enums.values(chat_card.Mode), room) |mode, *o| {
            const name, const hint = mode.words();
            o.* = .{ .name = name, .hint = hint, .on = mode == slot.mode };
        },
        .preset => for (std.enums.values(chat_card.Preset), room) |p, *o| {
            const name, const hint = p.words();
            o.* = .{ .name = name, .hint = hint, .on = p == s.preset };
        },
    }
    return .{ .options = room };
}

fn openMenu(m: *Model) void {
    var room: Room = undefined;
    m.models.menu.show(choices(m, &room));
}

fn takeMenu(m: *Model, was: usize, out: dropdown.Outcome, ctx: *Ctx) void {
    m.hearList(&m.models.menu, was, out);
    if (out != .take) return;
    switch (m.models.asks) {
        .mode => |slot| {
            const mode = std.enums.values(chat_card.Mode)[out.take];
            if (mode != slot.mode) change(m, .{ .mode = .{ .slot = slot, .mode = mode } }, ctx);
        },
        .preset => change(m, .{ .preset = std.enums.values(chat_card.Preset)[out.take] }, ctx),
    }
}

/// Keys while the space is open: it takes them all.
pub fn handleKey(m: *Model, k: tui.input.KeyEvent, ctx: *Ctx) bool {
    const s = &m.models;
    if (!s.open) return false;
    ctx.markDirty();
    var key = k;
    if (k.code == .char and !k.mods.ctrl and !k.mods.alt) switch (k.code.char) {
        'q', 'Q' => key.code = .escape,
        'k', 'K' => key.code = .up,
        'j', 'J' => key.code = .down,
        'h', 'H' => key.code = .left,
        'l', 'L' => key.code = .right,
        else => {},
    };
    if (s.menu.open) {
        var room: Room = undefined;
        const was = s.menu.selected;
        takeMenu(m, was, s.menu.handleKey(choices(m, &room), key), ctx);
        return true;
    }
    const n = count(m);
    switch (key.code) {
        .escape => s.open = false,
        .up => goTo(m, if (s.row == 0) n -| 1 else s.row - 1),
        .down => goTo(m, if (s.row + 1 >= n) 0 else s.row + 1),
        .home => goTo(m, 0),
        .end => goTo(m, n -| 1),
        .left, .right => if (rowAt(m, s.row)) |r| if (r == .family and r.family.variants.len > 1) {
            const all: u8 = @intCast(r.family.variants.len);
            s.version = (versionOf(m, r.family) + if (key.code == .right) 1 else all - 1) % all;
            s.moved = true;
            m.hear(.tick);
        },
        .enter => take(m, ctx),
        .char => |c| if (!k.mods.ctrl and !k.mods.alt) switch (c) {
            'f', 'F' => s.force = !s.force,
            'u', 'U' => if (!isTaken(m)) m.model_ui.startUnload(m, s.force, ctx),
            'p', 'P' => {
                s.asks = .preset;
                openMenu(m);
            },
            '+', '=' => moveLimit(m, true),
            '-', '_' => moveLimit(m, false),
            else => {},
        },
        else => {},
    }
    return true;
}

fn goTo(m: *Model, row: usize) void {
    const s = &m.models;
    s.moved = true;
    if (row == s.row) return;
    s.row = row;
    s.version = null;
    m.hear(.tick);
}

/// A model is on its way in or out: that is said, and nothing else can be done with one.
fn isTaken(m: *Model) bool {
    const taken = m.model_ui.isLoading() or coming(m).len > 0;
    if (taken) m.setToast(.info, if (isFreeing(m)) "The card is being freed" else "One is on its way already");
    return taken;
}

/// Enter: loads the version that is picked, or opens the modes of who is there.
fn take(m: *Model, ctx: *Ctx) void {
    const s = &m.models;
    switch (rowAt(m, s.row) orelse return) {
        .family => |f| {
            const id = f.variants[versionOf(m, f)].id;
            if (isTaken(m)) return;
            if (std.mem.eql(u8, id, active(m))) return m.setToast(.info, "This one answers already");
            m.hear(.press);
            m.model_ui.startLoad(m, id, s.force, ctx);
        },
        .slot => |slot| {
            if (slot.group() == .chat) return m.setToast(.info, "It comes and goes with the chat model");
            m.hear(.press);
            s.asks = .{ .mode = slot.* };
            openMenu(m);
        },
    }
}

fn moveLimit(m: *Model, up: bool) void {
    const s = &m.models;
    const look = if (s.card.look) |*l| l else return m.hear(.refuse);
    if (look.limit_mib == 0) return m.hear(.refuse);
    const step = chat_card.step_mib;
    const low, const high = look.bounds();
    const from = (s.limitNow() + step / 2) / step * step;
    const to = std.math.clamp(if (up) from + step else from -| step, low, high);
    if (to == s.limitNow()) return m.hear(.refuse);
    s.limit = .{ .mib = to, .ms = m.now_ms };
    m.hear(.tick);
}

/// A press or a turn of the wheel while the space is open.
pub fn handleMouse(m: *Model, ev: tui.input.MouseEvent, ctx: *Ctx) void {
    const s = &m.models;
    const wheel = ev.kind == .scroll;
    if (!wheel and (ev.kind != .press or ev.button != .left)) return;
    ctx.markDirty();
    if (s.menu.open) {
        var room: Room = undefined;
        const all = choices(m, &room);
        const was = s.menu.selected;
        return if (wheel) s.menu.scroll(all, ev.button == .wheel_down) else takeMenu(m, was, s.menu.press(all, ev.col, ev.row), ctx);
    }
    if (wheel) return goTo(m, if (ev.button == .wheel_down) @min(s.row + 1, count(m) -| 1) else s.row -| 1);
    // The versions are told after their row.
    var i = s.hits_len;
    while (i > 0) {
        i -= 1;
        const h = s.hits[i];
        if (!holds(h.at, ev.col, ev.row)) continue;
        goTo(m, h.row);
        if (h.version) |v| s.version = v;
        return take(m, ctx);
    }
    if (holds(s.card_at, ev.col, ev.row)) {
        const look = if (s.card.look) |*l| l else return;
        var buf: chat_card.Parts = undefined;
        const part = s.squaresOf(look, &buf).at(ev.col - s.card_at.x, ev.row - s.card_at.y) orelse return;
        return if (part > 0) goTo(m, m.model_ui.families().len + part - 1);
    }
    if (!holds(s.list_at, ev.col, ev.row)) s.open = false;
}
