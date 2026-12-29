//! The page of `tau chat`: the name of the session, its line of time, and at the bottom the
//! place where one writes, on the line that ends in the mark of tau. Lists open above it.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_tui = @import("chat_tui.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");
const chat_dictate = @import("chat_dictate.zig");
const chat_films = @import("chat_films.zig");
const chat_models = @import("chat_models.zig");
const chat_entry = @import("chat_entry.zig");
const chat_know_view = @import("chat_know_view.zig");
const chat_look = @import("chat_look.zig");
const chat_reel = @import("chat_reel.zig");
const chat_side = @import("chat_side.zig");
const chat_spaces = @import("chat_spaces.zig");
const chat_start = @import("chat_start.zig");
const chat_steps = @import("chat_steps.zig");
const chat_talk_view = @import("chat_talk_view.zig");
const dictation = @import("dictation.zig");

const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Surface = tui.buffer.Surface;
const Theme = tui.style.Theme;
const Style = tui.style.Style;
const SizeLimits = tui.layout.SizeLimits;
const Drawer = tui.widgets.drawer.Drawer;
const text_x = tui.layout.text_x;
const margin_x = tui.layout.margin_x;
const width = tui.unicode.displayWidth;
const clip = tui.unicode.truncateToWidth;

/// What the conversation on the screen was built from: it is built again only when this changes.
pub const Drawn = struct {
    doc: u64 = 0,
    tail: u64 = 0,
    width: u16 = 0,
    rows: u16 = 0,
    /// The drawing under way: it is the largest.
    drawing: ?u32 = null,
    kitty: bool = false,
    ground: tui.style.Color = .default,
};

/// Window from which the agents stand beside the conversation. A wider one has a panel for them.
const agents_from = 116;

/// Draws one frame.
pub fn renderView(self: *const Model, surf: Surface, theme: Theme) void {
    // Drawing keeps what it made for the next frame: the document, the pictures, where things are.
    const m: *Model = @constCast(self);
    const w = surf.width();
    const h = surf.height();
    if (w < 24 or h < 6) {
        _ = surf.putText(0, 0, clip("tau needs a larger window", w).slice, theme.soft);
        return;
    }
    m.films.cols = w;
    m.films.rows = h;
    if (m.films.isWhole()) return m.films.render(m.gpa, surf, theme);
    if (chat_look.isOpen(m)) {
        reviveImages(m, surf.screen);
        chat_look.render(m, surf, theme);
        return uploadImages(m, surf.screen);
    }
    const beside = m.agents.open and !m.agents.zoomed and w >= agents_from and w < tui.layout.side_from;
    const split = m.agents.computeBodyRects(.{ .x = 0, .y = 0, .w = w, .h = h });
    const page = if (beside) surf.sub(split.chat_rect) else surf;
    if (beside) renderAgents(m, surf.sub(.{ .x = split.panel_rect.x, .y = 1, .w = split.panel_rect.w, .h = h - 1 }), theme, true);

    m.sessions.now_s = @intCast(@divTrunc(std.Io.Timestamp.now(m.state.io, .real).nanoseconds, std.time.ns_per_s));
    m.places.clear();
    m.scroll.places = &m.places;
    var p: Page = .init(m, page, surf, theme);
    defer p.toast();
    // The microphone stays open while one looks at a view over the conversation.
    const talks = m.talking.isOn() and !chat_spaces.isOver(m);
    const stage = !beside and chat_talk_view.isStage(m, w, h);
    if (m.know.isReading()) {
        p.header();
        chat_know_view.render(&p);
        return p.line();
    }
    if (!m.talking.isOn() and chat_start.isShown(m) and !m.agents.zoomed and chat_start.render(&p)) {
        m.start_row = p.line_row;
        p.line();
        return chat_start.menu(&p);
    }
    if (m.start_row) |from| {
        m.start_row = null;
        if (m.motion == .all and m.isMoving() and m.streaming) m.slide = .{ .from = from };
    }
    p.build();
    p.header();
    if (m.approval_modal.open) {
        p.question();
    } else if (talks) {
        chat_talk_view.words(&p);
        p.strip();
        p.floor = p.top;
    } else if (m.slide != null) {
        p.top = h - 3;
    } else {
        p.writing();
        p.settings();
        p.strip();
        p.pending();
        p.floor = p.top;
        p.drawers();
    }
    if (stage) chat_talk_view.cloud(&p) else p.body(!beside);
    chat_look.mark(m, surf, theme);
    uploadImages(m, surf.screen);
    p.line();
    chat_start.menu(&p);
}

/// The agents, on the whole of `surf`. With `side`, a line stands on their left.
pub fn renderAgents(m: *Model, surf: Surface, theme: Theme, side: bool) void {
    var views_buf: [32]tui.widgets.agent_inspector.AgentView = undefined;
    const insp: tui.widgets.AgentInspector = .{
        .agents = m.agents.collectViews(&views_buf, m.streaming),
        .selected_idx = m.agents.selected_idx,
        .focused = m.agents.focused,
        .zoomed = m.agents.zoomed,
        .side = side,
        .steer_active = m.agents.steer_active,
        .steer_text = m.agents.steer_buf[0..m.agents.steer_len],
        .aside = if (m.agents.zoomed) "esc makes it small" else if (m.agents.open) "alt+a hides them" else "alt+a goes there",
    };
    insp.render(surf, theme);
}

/// One frame, laid out from the bottom: each part takes its rows and gives back the first one
/// it uses; the conversation gets what is left.
pub const Page = struct {
    m: *Model,
    surf: Surface,
    /// The whole window, for the bar at its top, and the rows of the header.
    bar: Surface,
    head: u16,
    theme: Theme,
    /// Columns of the window, and the one where what crosses it all ends.
    w: u16,
    h: u16,
    far: u16,
    /// Columns of the page itself: the panel has the others.
    cols: u16,
    /// Where the words of the page end.
    edge: u16,
    /// Enough rows to leave some empty.
    airy: bool,
    /// First row taken at the bottom, by the page and by what crosses the window.
    top: u16,
    floor: u16,
    /// Row of the line, when it is not at the bottom: the start screen.
    line_row: ?u16 = null,
    starting: bool = false,
    /// First row of the lists (`top` is then 0 when one is open), when they open under the line.
    under: ?u16 = null,
    keys: []const u8 = "",
    caret: ?u16 = null,

    fn init(m: *Model, surf: Surface, bar: Surface, theme: Theme) Page {
        const w = surf.width();
        const h = surf.height();
        const cols = tui.layout.pageCols(w);
        return .{ .m = m, .surf = surf, .bar = bar, .head = headRows(m, bar.width(), h), .theme = theme, .w = w, .h = h, .far = w -| 2, .cols = cols, .edge = tui.layout.readingEdge(cols), .airy = h >= 16, .top = h - 2, .floor = h - 2 };
    }

    /// There is room for a second panel.
    pub fn isWide(p: *const Page) bool {
        return p.cols < p.w;
    }

    fn row(p: *Page, y: u16, rows: u16) Surface {
        return p.surf.sub(.{ .x = 0, .y = y, .w = p.cols, .h = rows });
    }

    /// Writes `text` so that it ends before `edge`.
    pub fn right(p: *Page, edge: u16, y: u16, text: []const u8, st: Style) void {
        const n: u16 = @intCast(width(text));
        if (n > 0 and n + text_x <= edge) _ = p.surf.putText(edge - n, y, text, st);
    }

    // -- top

    /// Rows of the header: under the bar, the name of the thread has a row of its own, except in a
    /// window so wide that it stands in the bar, or so low that it is left out.
    fn headRows(m: *const Model, w: u16, h: u16) u16 {
        const named = !m.know.isReading() and (m.talking.isOn() or !chat_start.isShown(m));
        return if (named and w < tui.layout.side_from and h >= 12) 2 else 1;
    }

    /// The bar of the views, always there; then the name of the thread and what is out of the ordinary.
    pub fn header(p: *Page) void {
        const m = p.m;
        const t = p.theme;
        const edge = p.bar.width() -| 2;
        const named = p.starting or m.know.isReading();
        var bufs: [4][64]u8 = undefined;
        const now = p.states(&bufs);
        // Without a row of its own, the first of the states still has a place.
        const keep: u16 = if (named or p.head > 1 or now.len == 0) 0 else @intCast(width(now.items[0][0]) + 5);
        const from, const to = chat_spaces.render(m, p.bar, t, edge, keep);
        if (named) {
            const words = if (m.telemetry.running_tasks > 0) "alt+a shows the agents" else "ctrl+p everything";
            if (from + words.len + 1 <= to) p.right(to, 0, words, t.muted);
            return;
        }
        if (p.head == 1) {
            const x = now.render(p.surf, to, if (p.h < 12) to -| from else (to -| from) * 2 / 3, 0);
            if (p.h < 12 or x < from + 14) return;
            _ = p.surf.putText(from + 1, 0, "│", t.border);
            var name: [640]u8 = undefined;
            _ = p.surf.putText(from + 4, 0, tui.unicode.shorten(&name, m.title(), x -| (from + 7)), t.soft);
            return;
        }
        const said: u16 = if (m.toast_len > 0) @intCast(width(p.toastText()) + 2) else 0;
        const x = if (said > 0) p.far -| said else now.render(p.surf, p.far, p.far / 2, 1);
        // The rows of the title are always the same ones: what is under it does not move.
        var name: [640]u8 = undefined;
        _ = p.surf.putText(text_x, 1, tui.unicode.shorten(&name, m.title(), x -| (text_x + 2)), t.soft);
    }

    fn toastText(p: *const Page) []const u8 {
        return clip(p.m.toast_buf[0..p.m.toast_len], p.far -| (text_x + 2)).slice;
    }

    /// What tau chat has to say for a moment, at the right of the row under the bar, over the page.
    pub fn toast(p: *Page) void {
        const m = p.m;
        if (m.toast_len == 0) return;
        const said = p.toastText();
        const n: u16 = @intCast(width(said));
        const block = p.theme.fill(switch (m.toast_level) {
            .info, .success => .write,
            .warning => .run,
            .err => .bad,
        });
        const at: tui.buffer.Rect = .{ .x = p.far -| (n + 2), .y = 1, .w = n + 2, .h = 1 };
        p.surf.fill(at, ' ', block);
        _ = p.surf.putText(at.x + 1, 1, said, block);
    }

    /// What is out of the ordinary, then the model.
    fn states(p: *Page, bufs: *[4][64]u8) States {
        const m = p.m;
        const t = p.theme;
        var out: States = .{};
        const loading = m.model_ui.loadingSlice();
        if (std.mem.eql(u8, loading, "unloading")) {
            out.add("freeing the card", t.ink(.write));
        } else if (loading.len > 0) {
            out.add(std.mem.print(&bufs[0], "loading {s}", .{protocol.fmt.shortModelName(loading)}) catch "loading", t.ink(.write));
        }
        if (m.state.private) out.add("private", t.ink(.ask));
        if (m.sandbox_badge.afk) out.add("you are away", t.ink(.ask));
        const guard = m.sandbox_badge.guardSlice();
        if (std.mem.eql(u8, guard, "auto")) out.add("a judge decides", t.soft);
        if (std.mem.eql(u8, guard, "strict")) out.add("strict", t.soft);
        if (std.mem.eql(u8, guard, "disabled")) out.add("no guard", t.ink(.bad));
        if (m.state.staged_image != null) out.add("1 picture ready", t.soft);
        const tel = &m.telemetry;
        if (tel.running_tasks > 0) {
            out.add(std.mem.print(&bufs[1], "{d} agent{s}", .{ tel.running_tasks, if (tel.running_tasks == 1) "" else "s" }) catch "agents", t.ink(.agent));
        }
        if (tel.loop_max > 0) out.add(std.mem.print(&bufs[2], "loop {d} of {d}", .{ tel.loop_iter, tel.loop_max }) catch "loop", t.soft);
        if (tel.active_crons > 0) out.add(std.mem.print(&bufs[3], "{d} on a timer", .{tel.active_crons}) catch "timers", t.soft);
        if (m.state.reasoning) |r| out.add(r, t.soft);
        if (!std.mem.eql(u8, m.state.branch, "main")) out.add(clip(m.state.branch, 20).slice, t.soft);
        const model = p.modelName();
        if (loading.len == 0) out.add(model orelse "no model", if (model == null) t.ink(.run) else t.muted);
        return out;
    }

    /// The model that answers, in short; `null` when none is loaded.
    pub fn modelName(p: *Page) ?[]const u8 {
        const m = p.m;
        const tel = &m.telemetry;
        const model = if (tel.modelSlice().len > 0) tel.modelSlice() else m.model_ui.activeModelSlice() orelse m.state.model orelse return null;
        return if (std.mem.eql(u8, model, "none")) null else clip(protocol.fmt.shortModelName(model), 24).slice;
    }

    // -- bottom

    /// Where one writes, under what the microphone does.
    fn writing(p: *Page) void {
        const m = p.m;
        const rows = p.writingRows();
        p.top = p.h - 2 - rows;
        p.write(p.top, rows);
        if (!m.dictate.isOn()) return;
        const large = p.top >= 10;
        p.top -|= if (large) 5 else 2;
        if (large) tui.widgets.headline.title(&m.horizon.pictures, m.gpa, p.surf, p.theme, text_x, p.top, 2, dictating(m));
        p.hearing(p.top + if (large) @as(u16, 3) else 0);
    }

    /// The sentence that says how tau behaves, above the line, once it was asked for.
    fn settings(p: *Page) void {
        if (p.m.picked != .choice) return;
        const rows = chat_start.sentenceRows(p);
        if (p.top < rows + 4) return;
        p.top -= rows + 1;
        _ = chat_start.sentence(p, p.top);
        p.keys = if (p.m.menu.open) "enter takes it   esc closes" else "enter shows all it can be   tab the next   esc";
    }

    /// The word for what the microphone does.
    pub fn dictating(m: *const Model) tui.widgets.headline.Title {
        return if (m.dictate.phase == .listening) .listening else .writing;
    }

    /// The same on the start screen, from row `y`. Returns the row under it.
    pub fn writingAt(p: *Page, y: u16) u16 {
        const rows = @min(p.writingRows(), p.h -| (y + 2));
        p.write(y, rows);
        return y + rows;
    }

    fn writingRows(p: *Page) u16 {
        const hint = p.m.editor.measure(.{ .max_w = p.writingRoom(), .max_h = p.h });
        return @min(hint.preferred.h, @max(1, p.h / 3));
    }

    fn writingRoom(p: *Page) u16 {
        const ball = if (p.starting) tui.widgets.horizon.bigFrom(p.surf, p.far) else p.far -| tui.widgets.horizon.ball_cols;
        return ball -| (text_x + 1);
    }

    fn write(p: *Page, y: u16, rows: u16) void {
        const m = p.m;
        const t = p.theme;
        const at = p.surf.sub(.{ .x = text_x, .y = y, .w = p.writingRoom(), .h = rows });

        const search: ?struct { []const u8, []const u8 } = if (m.palette.open)
            .{ m.palette.query(), "Any command" }
        else if (m.sessions.open)
            .{ m.sessions.query.text(), "Any word you remember" }
        else if (m.know.open)
            .{ m.know.query.text(), "Any word of it" }
        else
            null;
        if (search) |q| {
            _ = p.surf.putText(margin_x, y, "/", t.muted);
            const x = at.putText(0, 0, q[0], t.text);
            if (x == 0) _ = at.putText(0, 0, q[1], t.muted);
            at.setCursor(x, 0, true);
            return;
        }
        if (m.model_ui.list.open) {
            _ = p.surf.putText(margin_x, y, "τ", t.muted);
            var x = at.putText(0, 0, answers, t.muted);
            x += at.putText(x, 0, p.modelName() orelse "nothing yet", t.fill(.write));
            if (m.model_ui.force) _ = at.putText(x + 2, 0, "even if something runs", t.ink(.run));
            return;
        }
        const words = std.mem.trimStart(u8, m.editor.slice(), " \t");
        const shell = std.mem.startsWith(u8, words, "!");
        const sign: []const u8 = if (shell) "$" else "τ";
        const state = m.lineState();
        const sign_st = if (shell) t.ink(.run) else if (words.len > 0) t.text else if (!p.surf.screen.kitty_graphics and state != .rest) t.ink(state.hue()) else t.muted;
        _ = p.surf.putText(margin_x, y, sign, sign_st);
        m.editor.placeholder = if (m.dictate.phase == .listening) "Speak now" else if (m.dictate.phase == .writing) "Writing it down" else if (m.streaming) "Steer it, or wait" else if (p.starting) (if (m.imagine.on) "Say what to draw" else if (m.state.term_env.remote) "Write the first line" else "Write the first line, or hold space and say it") else "Say something";
        m.editor.focused = !m.usage_modal_open and !(m.agents.open and m.agents.focused);
        m.editor.render(at, t);
        if (p.surf.screen.cursor_visible) p.caret = p.surf.screen.cursor_x -| p.surf.clip.x;
    }

    /// The turn so far, while something is being done.
    fn strip(p: *Page) void {
        const m = p.m;
        if (!m.isBusy() or p.h < 10) return;
        const gap: u16 = if (p.airy) 2 else 1;
        p.top -|= gap;
        p.stripAt(p.top, margin_x);
    }

    /// The strip of the work under way, on the row `y`.
    pub fn stripAt(p: *Page, y: u16, x: u16) void {
        const m = p.m;
        const at = p.surf.sub(.{ .x = x, .y = y, .w = p.far - x, .h = 1 });
        var buf: [96]u8 = undefined;
        if (!m.streaming) {
            const run = m.shell_running;
            const since = if (run) m.turn_ms else m.model_ui.loading_since_ms;
            const spent: u64 = @intCast(@max(0, m.now_ms - since));
            const step: [1]chat_steps.Step = .{.{ .kind = if (run) .run else .write, .from = 0, .to = 0, .ms = @max(1, spent) }};
            chat_reel.renderStrip(at, p.theme, &step, 0, if (run) "RUN" else "LOAD", "", spent);
            return;
        }
        const turn = &m.reel.turn;
        const spent: u64 = @intCast(@max(0, m.now_ms - m.turn_ms));
        const lp = &m.agents.live_prefill;
        var word: []const u8 = "SENT";
        var detail: []const u8 = "";
        var writing_ms: u64 = 0;
        if (turn.current()) |s| {
            word = s.kind.word();
        } else if (turn.answer != null) {
            word = "WRITE";
            writing_ms = @max(1, turn.ms -| stepsMs(turn.steps.items));
        }
        if (lp.phase == .prefilling and lp.prefill_total > 0) {
            word = "READ";
            var a: [20]u8 = undefined;
            var b: [20]u8 = undefined;
            detail = std.mem.print(&buf, "{s} of {s}, {d:.0} a second", .{
                protocol.fmt.formatTokensCompact(&a, @min(lp.prefill_done, lp.prefill_total)),
                protocol.fmt.formatTokensCompact(&b, lp.prefill_total),
                lp.live_tps,
            }) catch "";
        }
        if (m.link_lost) {
            word = "LOST";
            detail = "the daemon does not answer, trying again";
        } else if (m.drawing) |d| {
            word = "DRAW";
            detail = d.words(&buf);
        }
        chat_reel.renderStrip(at, p.theme, turn.steps.items, writing_ms, word, detail, spent);
    }

    /// What was said and waits for its moment.
    fn pending(p: *Page) void {
        const m = p.m;
        const next = m.pending_steer;
        const after = m.queued_messages.items;
        const rows: u16 = @intFromBool(next != null) + @as(u16, @intFromBool(after.len > 0));
        if (rows == 0 or p.top < rows + 4) return;
        p.top -= rows + @intFromBool(p.airy);
        var y = p.top;
        if (next) |n| {
            p.waiting(y, "Next step", n.text, "ctrl+x s now   e edit");
            y += 1;
        }
        if (after.len > 0) {
            var buf: [24]u8 = undefined;
            const label = if (after.len == 1) "After it" else std.mem.print(&buf, "After it, {d}", .{after.len}) catch "After it";
            p.waiting(y, label, after[0].text, "ctrl+x p sooner   q drop");
        }
    }

    fn waiting(p: *Page, y: u16, label: []const u8, text: []const u8, keys: []const u8) void {
        const t = p.theme;
        p.surf.fill(.{ .x = margin_x, .y = y, .w = 2, .h = 1 }, '▄', .{ .fg = t.text.fg });
        const x = text_x + p.surf.putText(text_x, y, label, t.muted) + 2;
        const key_w: u16 = @intCast(width(keys));
        const with_keys = p.far > x + key_w + 14;
        const first = std.mem.trim(u8, text, " \t\r\n");
        const cut = first[0 .. std.mem.findScalar(u8, first, '\n') orelse first.len];
        _ = p.surf.putText(x, y, clip(cut, p.far -| (x + if (with_keys) key_w + 2 else 0)).slice, t.text);
        if (with_keys) p.right(p.far, y, keys, t.muted);
    }

    /// The list that is open, from row `y` to the bottom. Returns whether there is one.
    pub fn below(p: *Page, y: u16) bool {
        p.under = y;
        const top = p.top;
        p.drawers();
        return p.top != top;
    }

    /// The list that is open, if there is one.
    fn drawers(p: *Page) void {
        const m = p.m;
        const t = p.theme;
        m.usage_modal_rect = .empty;
        const free = if (p.under) |y| p.h -| y else p.top -| 2;
        if (free < 3) return;
        const avail: SizeLimits = .{ .max_w = p.cols, .max_h = free };
        if (m.leader_pending) {
            const d: Drawer = .{ .title = "ctrl+x, then", .count = chat_tui_keys.leader_keys.len, .name_cols = 6 };
            d.render(p.take(@min(free, d.height(32))), t, Leader{});
        } else if (m.palette.open) {
            p.keys = "enter does it   esc closes";
            m.palette.render(p.take(m.palette.measure(avail).preferred.h), t);
        } else if (m.sessions.open) {
            p.keys = "enter opens it   esc goes back";
            var list = m.sessions.list();
            var buf: [32]u8 = undefined;
            list.aside = std.mem.print(&buf, "{d} of {d}", .{ list.count, @max(list.count, m.sessions.total()) }) catch "";
            list.render(p.take(@min(free, list.height(if (p.h > 40) 16 else 8))), t, &m.sessions);
        } else if (m.know.open) {
            p.keys = "enter reads it   esc goes back";
            var buf: [64]u8 = undefined;
            const list = m.know.drawerOf(&buf);
            list.render(p.take(@min(free, list.height(if (p.h > 40) 16 else 8))), t, &m.know);
        } else if (m.model_ui.list.open) {
            p.keys = "enter loads   u frees the card   f even if busy";
            p.models(free);
        } else if (m.usage_modal_open) {
            p.keys = "r asks again   esc closes";
            const modal: tui.widgets.UsageModal = .{
                .stats = m.session_stats,
                .telemetry = m.telemetry.toModalData(m.state.model, m.state.session_id, m.state.branch, m.streaming),
            };
            const at = p.take(modal.measure(avail).preferred.h);
            m.usage_modal_rect = at.clip;
            modal.render(at, t);
        } else if (m.autocomplete_open and m.autocomplete.matchCount() > 0) {
            m.autocomplete.render(p.take(m.autocomplete.measure(avail).preferred.h), t);
        } else if (m.editor.activePreviewAttachment()) |att| {
            const pop: tui.widgets.AttachmentPopover = .{
                .attachment = att,
                .cell_metrics = p.surf.screen.cell_metrics,
                .kitty_graphics = p.surf.screen.kitty_graphics,
            };
            const size = pop.measure(.{ .max_w = p.edge - text_x, .max_h = free }).preferred;
            if (size.h == 0) return;
            pop.render(p.take(size.h).sub(.{ .x = text_x, .y = 0, .w = size.w, .h = size.h }), t);
        }
    }

    /// The models tau can answer with, under the name of the one it has. Over a thread they open
    /// above it, with the memory of the card.
    fn models(p: *Page, free: u16) void {
        const ui = &p.m.model_ui;
        var room: chat_models.Room = .{};
        const all = ui.choices(&room);
        const want = ui.list.height(all);
        const start = p.under;
        const with_card = start == null and free >= want + 3;
        const at = p.take(@min(free, want + if (with_card) @as(u16, 3) else 0));
        if (with_card) p.card(at);
        const surf = if (start) |y| p.surf.sub(.{ .x = 0, .y = y - 1, .w = p.w, .h = p.h - y + 1 }) else at;
        ui.list.render(surf, p.theme, .{ .x = text_x + answers.len, .y = if (start == null) surf.height() else 0, .w = 1, .h = 1 }, all);
    }

    /// What fills the memory of the card, on the first two rows of `at`.
    pub fn card(p: *Page, at: Surface) void {
        const m = p.m;
        const tel = m.telemetry.toModalData(m.state.model, m.state.session_id, m.state.branch, m.streaming);
        tui.widgets.usage_modal.renderCard(at.sub(.{ .x = 0, .y = 0, .w = p.edge, .h = 2 }), p.theme, tel);
    }

    /// Gives the `rows` above what is already there, and an empty one in between.
    fn take(p: *Page, rows: u16) Surface {
        if (p.under) |y| {
            p.top = 0;
            return p.row(y, rows);
        }
        const gap: u16 = if (p.top > rows + 3) 1 else 0;
        p.top -= @min(p.top, rows + gap);
        return p.row(p.top, rows);
    }

    /// tau asks before it runs something: nothing else can be done meanwhile.
    fn question(p: *Page) void {
        const m = p.m;
        const most = p.h - 2 - p.head;
        const want = m.approval_modal.measure(.{ .max_w = p.cols, .max_h = most }).preferred.h;
        const rows = @min(want + @intFromBool(p.airy), most);
        p.top = p.h - 2 - rows;
        m.approval_modal.render(p.row(p.top, @min(want, rows)), p.theme);
    }

    // -- middle

    fn body(p: *Page, with_agents: bool) void {
        const m = p.m;
        const first = p.head + @intFromBool(p.airy);
        const rows = (p.top -| @intFromBool(p.airy)) -| first;
        if (rows == 0) return;
        var rect: tui.buffer.Rect = .{ .x = 0, .y = first, .w = p.cols, .h = rows };
        if (p.isWide()) {
            if (m.agents.open and m.agents.zoomed) return renderAgents(m, p.surf.sub(.{ .x = 0, .y = first, .w = p.w, .h = rows }), p.theme, false);
            p.thread(rect);
            chat_side.render(p, .{ .x = p.cols, .y = first, .w = p.w - p.cols, .h = (p.floor -| @intFromBool(p.airy)) -| first });
        } else if (with_agents and m.agents.open) {
            const split = m.agents.computeBodyRects(rect);
            rect = split.chat_rect;
            if (!rect.isEmpty()) p.thread(rect);
            renderAgents(m, p.surf.sub(split.panel_rect), p.theme, false);
        } else p.thread(rect);
    }

    /// Makes the document again when the conversation or the window changed.
    fn build(p: *Page) void {
        const m = p.m;
        const screen = p.surf.screen;
        const kitty = screen.kitty_graphics;
        const now: Drawn = .{ .doc = m.doc_version, .tail = m.tail_version, .width = p.cols, .rows = p.h, .drawing = if (m.drawing) |d| d.image else null, .kitty = kitty, .ground = p.theme.ground.fg };
        if (!std.meta.eql(now, m.drawn)) {
            const only_tail = now.doc == m.drawn.doc and now.width == m.drawn.width and now.rows == m.drawn.rows and now.kitty == m.drawn.kitty and now.ground.eql(m.drawn.ground);
            const before = m.scroll.lineCount();
            m.reel.rebuild(m.gpa, m.state.io, &m.scroll, &m.math_cache, m.entries.items, only_tail, .{
                .theme = p.theme,
                .edge = p.edge,
                .open = m.state.show_thoughts,
                .live = m.streaming,
                .blink = m.blink(),
                .now_ms = m.now_ms,
                .math_mode = m.math_mode,
                .cell_metrics = screen.cell_metrics,
                .kitty = kitty,
                .tall = p.h,
                .beside = p.isWide(),
                .drawing = now.drawing,
            }) catch |err| log.warn("the thread could not be drawn: {t}", .{err});
            // Who reads the past stays there while the end grows.
            if (only_tail and m.scroll.scroll_from_bottom > 0) m.scroll.scroll_from_bottom += m.scroll.lineCount() -| before;
            if (m.lines_before) |was| {
                m.lines_before = null;
                if (m.scroll.scroll_from_bottom > 0) m.scroll.scroll_from_bottom += m.scroll.lineCount() -| was;
            }
            m.drawn = now;
        }
    }

    fn thread(p: *Page, rect: tui.buffer.Rect) void {
        p.m.scroll.last_viewport_rows = rect.h;
        reviveImages(p.m, p.surf.screen);
        chat_look.reach(p.m);
        p.m.scroll.render(p.surf.sub(rect), p.theme);
        const rows = chat_films.band_rows;
        if (!p.isWide() and p.m.films.inBand() and p.m.scroll.lineCount() + 1 + rows <= rect.h and p.edge >= margin_x + chat_films.band_cols) {
            p.m.films.render(p.m.gpa, p.surf.sub(.{ .x = margin_x, .y = rect.y + rect.h - rows, .w = p.edge - margin_x, .h = rows }), p.theme);
        }
    }

    // -- the line

    fn line(p: *Page) void {
        const m = p.m;
        const t = p.theme;
        const start = p.line_row;
        if (m.slide) |s| {
            const row_ = s.row(p.h - 2, start orelse p.h - 2);
            _ = p.surf.putText(margin_x, row_ -| 1, "τ", t.text);
            return m.horizon.render(m.gpa, p.surf, t, .{ .x0 = margin_x, .x1 = p.far, .row = row_, .state = m.lineState(), .frame = m.frame });
        }
        // Under the first line everything is said by the sentence and what follows it.
        const y = start orelse p.h - 1;
        const state = m.lineState();
        const end = p.far -| tui.widgets.horizon.ball_cols;
        var buf: [48]u8 = undefined;
        if (m.dictate.isOn()) {
            // Said above the line, large.
        } else if (start != null) {
            if (p.keys.len > 0 and y + 1 < p.h) _ = p.surf.putText(text_x, y + 1, p.keys, t.muted);
        } else if (m.approval_modal.open) {
            const keys = m.approval_modal.keys();
            const n = p.surf.putText(text_x, y, clip(keys[0], end -| text_x).slice, t.muted);
            if (text_x + n + 2 + keys[1].len < end) p.right(end, y, keys[1], t.muted);
        } else if (m.talking.isOn()) {
            chat_talk_view.state(p, y, end);
        } else {
            const keys = if (p.keys.len > 0) p.keys else p.usualKeys();
            const key_w: u16 = @intCast(width(keys));
            p.right(end, y, keys, t.muted);
            const used = if (m.ctx_used_tokens > 0) m.ctx_used_tokens else m.telemetry.kv_used_tokens;
            const most = m.telemetry.max_ctx;
            if (used > 0 and most > 0) {
                var a: [20]u8 = undefined;
                var b: [20]u8 = undefined;
                const s = std.mem.print(&buf, "{s} of {s}", .{ protocol.fmt.formatTokensCompact(&a, used), protocol.fmt.formatTokensCompact(&b, most) }) catch "";
                const tight = used * 100 >= most * 85;
                if (text_x + s.len + 3 + key_w < end) _ = p.surf.putText(text_x, y, s, if (tight) t.ink(.bad) else t.muted);
            }
        }
        var ln: tui.widgets.horizon.Line = .{ .x0 = margin_x, .x1 = p.far, .row = start orelse p.h - 2, .big = start != null and (p.top != 0 or p.isWide()), .state = state, .frame = m.frame, .still = !m.isMoving() };
        if (p.caret) |col| if (m.pluck_tick) |tick| {
            ln.pluck = .{ .col = col, .age = @intCast(@min(m.tick_count -% tick, 99)) };
        };
        var said: dictation.Levels = .{};
        if (m.dictate.phase == .listening and m.motion != .off) {
            if (m.dictate.live) |l| said = l.hearing();
            ln.voice = .{ .ctx = &said, .height = dictation.Levels.heightOf };
        }
        // Without the cloud, the line is the voice.
        if (m.talking.isOn() and m.motion != .off and !chat_talk_view.hasCloud(m, p.w, p.h)) {
            ln.voice = .{ .ctx = &m.talking.levels, .height = dictation.Levels.heightOf, .tau = m.talking.speaking };
        }
        m.horizon.render(m.gpa, p.surf, t, ln);
    }

    /// The microphone is open: that is always said, on a solid block, with what to do or what is wrong.
    pub fn hearing(p: *Page, y: u16) void {
        const m = p.m;
        const t = p.theme;
        const d = &m.dictate;
        const word: []const u8 = if (d.phase == .listening) " MIC " else " WRITE ";
        var x = text_x + p.surf.putText(text_x, y, word, if (d.phase == .listening) t.selection else t.fill(.write)) + 1;
        if (d.phase == .listening) {
            var buf: [16]u8 = undefined;
            const s: u64 = @intCast(@max(0, @divTrunc(m.now_ms - d.since_ms, 1000)));
            x += p.surf.putText(x, y, std.mem.print(&buf, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "", t.soft) + 2;
        }
        var buf: [120]u8 = undefined;
        const now = chat_dictate.status(m, &buf);
        _ = p.surf.putText(x + 1, y, clip(now.text, p.far -| (x + 1)).slice, if (now.wrong) t.ink(.ask) else t.muted);
    }

    fn usualKeys(p: *Page) []const u8 {
        const m = p.m;
        const steps = m.reel.turn.steps.items.len > 0;
        if (m.look.picked != null) return "enter makes it large   arrows go on   esc leaves";
        if (m.scroll.scroll_from_bottom > 0) return "ctrl+end goes back down";
        if (m.streaming or m.shell_running) return "esc stops it";
        if (m.state.show_thoughts) return "ctrl+t closes the steps";
        if (m.places.len > 0) return "alt+i the pictures   ctrl+o talks";
        return if (steps) "ctrl+t opens the steps   ctrl+o talks" else "ctrl+o talks   ctrl+p everything";
    }
};

/// A picture that left the screen may have left the terminal too: it is sent again.
fn reviveImages(m: *Model, screen: *tui.buffer.Screen) void {
    var buf: [32]u32 = undefined;
    const vanished = screen.drainVanishedImageIds(&buf);
    if (m.pictures_era != screen.era()) {
        m.pictures_era = screen.era();
        m.math_cache.forgetUploads();
        m.image_cache.clear();
        m.look.full_sent = false;
        for (m.entries.items) |*e| for (e.images.items) |*img| {
            img.needs_reupload = true;
        };
        if (m.editor.activePreviewAttachmentMut()) |att| {
            _ = tui.widgets.attachments.AttachmentStore.ensureKittyUploaded(att, screen, &m.image_cache) catch |err| log.warn("the picture on the line could not be sent again: {t}", .{err});
        }
    }
    if (vanished.len == 0) return;
    m.math_cache.markVanished(vanished);
    if (std.mem.findScalar(u32, vanished, m.look.full_id) != null) m.look.full_sent = false;
    for (m.entries.items) |*e| for (e.images.items) |*img| {
        if (std.mem.findScalar(u32, vanished, img.image_id) != null) img.needs_reupload = true;
    };
}

/// Sends those that are on the screen and that the terminal has no more.
fn uploadImages(m: *Model, screen: *tui.buffer.Screen) void {
    if (!screen.kitty_graphics) return;
    m.math_cache.flushUploads(screen) catch |err| log.warn("math PNG upload flush failed: {t}", .{err});
    for (m.entries.items) |*e| for (e.images.items) |*img| {
        if (!img.needs_reupload or img.png_bytes.len == 0 or !screen.hasBackPlacementForImage(img.image_id)) continue;
        screen.queueImageUploadDirect(img.image_id, .png, img.px_w, img.px_h, img.png_bytes) catch |err| {
            log.warn("feed PNG re-upload failed: {t}", .{err});
        };
        img.needs_reupload = false;
    };
}

/// Draws a picture in the cells `at` of `surf`, where a click finds it.
pub fn drawPicture(p: *Page, surf: Surface, at: tui.buffer.Rect, img: *const chat_entry.EntryImage, placement: u32) void {
    p.m.places.add(surf, at, img.image_id);
    if (surf.screen.kitty_graphics and img.state == .ready) {
        surf.drawImage(at, img.image_id, placement, .{}, 0);
    } else if (img.mosaic) |small| {
        surf.drawMosaic(at, small, at.w, at.h, 0);
    } else surf.fill(at, ' ', p.theme.code_block);
}

fn stepsMs(steps: []const chat_steps.Step) u64 {
    var n: u64 = 0;
    for (steps) |s| n += s.ms;
    return n;
}

const answers = "answers with ";

const Leader = struct {
    keys: []const [2][]const u8 = &chat_tui_keys.leader_keys,

    /// One key of the chord.
    pub fn row(self: Leader, i: usize, _: *tui.widgets.drawer.RowBuf) tui.widgets.drawer.Row {
        const k = self.keys[i];
        return .{ .name = k[0], .detail = k[1] };
    }
};

/// Short words at the right of the first row; the first ones matter most.
const States = struct {
    items: [12]struct { []const u8, Style } = undefined,
    len: usize = 0,

    fn add(s: *States, text: []const u8, st: Style) void {
        if (s.len == s.items.len or text.len == 0) return;
        s.items[s.len] = .{ text, st };
        s.len += 1;
    }

    /// Draws those that fit in `room` columns and returns where they start.
    fn render(s: *const States, surf: Surface, edge: u16, room: u16, y: u16) u16 {
        var n: usize = 0;
        var total: u16 = 0;
        while (n < s.len) : (n += 1) {
            const w = @as(u16, @intCast(width(s.items[n][0]))) + 3;
            if (total + w > room) break;
            total += w;
        }
        const x0 = edge -| (total -| 3);
        var x = x0;
        for (s.items[0..n]) |it| x += surf.putText(x, y, it[0], it[1]) + 3;
        return x0;
    }
};
