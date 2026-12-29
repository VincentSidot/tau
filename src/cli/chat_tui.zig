//! Raw-mode interactive TUI frontend for `tau chat`, built on `tui.app.App`
//! (`std.Io`-native async SSE streaming, 2-pass widget-driven responsive layout,
//! multiline auto-grow `Editor`, `/slash` fuzzy autocomplete popup, streaming
//! Markdown, collapsible thoughts/tools, and Kitty Graphics image previews).

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat = @import("chat.zig");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_events = @import("chat_events.zig");
const chat_away = @import("chat_away.zig");
const chat_dictate = @import("chat_dictate.zig");
const chat_doing = @import("chat_doing.zig");
const chat_feed = @import("chat_feed.zig");
const chat_films = @import("chat_films.zig");
const chat_models = @import("chat_models.zig");
const chat_models_space = @import("chat_models_space.zig");
const chat_perms = @import("chat_perms.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_send = @import("chat_send.zig");
const chat_sentence = @import("chat_sentence.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tools = @import("chat_tools.zig");
const chat_notice = @import("chat_notice.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_spaces = @import("chat_spaces.zig");
const chat_side = @import("chat_side.zig");
const chat_start = @import("chat_start.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");
const chat_tui_view = @import("chat_tui_view.zig");
const render = @import("render.zig");
const sound = @import("sound.zig");
const chat_look = @import("chat_look.zig");
const chat_reel = @import("chat_reel.zig");
const chat_folder = @import("chat_folder.zig");
const chat_know = @import("chat_know.zig");
const chat_imagine = @import("chat_imagine.zig");
const chat_kit = @import("chat_kit.zig");
const chat_motion = @import("chat_motion.zig");

/// Re-exported async event type produced by `chat_stream.sseTurnWorker`.
pub const ChatAsyncEvent = chat_stream.ChatAsyncEvent;
/// Re-exported slash autocomplete catalogue.
pub const slash_catalog = chat_stream.slash_catalog;
/// Re-exported inline feed image entry.
pub const EntryImage = chat_stream.EntryImage;
/// Re-exported chat conversation entry.
pub const ChatEntry = chat_stream.ChatEntry;
/// Re-exported chat TUI keyboard actions.
pub const ChatAction = chat_tui_keys.ChatAction;
/// Re-exported comptime-verified keymap and legend for `tau chat`.
pub const chat_keys = chat_tui_keys.chat_keys;

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

const reasoning_cycle = [_]?[]const u8{ null, "low", "medium", "high", "off" };

/// Re-exported queued/steer user message container.
pub const QueuedMessage = chat_tui_keys.QueuedMessage;
/// Re-exported `/queue` directive extractor.
pub const extractQueueDirective = chat_tui_keys.extractQueueDirective;

/// MVU model for interactive raw-mode `tau chat` driven by `tui.app.App(ChatTuiModel)`.
pub const ChatTuiModel = struct {
    gpa: Allocator,
    state: *chat.ChatState,
    entries: std.ArrayList(ChatEntry) = .empty,
    editor: tui.widgets.Editor = .{},
    scroll: tui.widgets.ScrollView = .{},
    autocomplete: tui.widgets.SelectList = .{ .title = "Commands", .aside = "enter runs it   tab fills it in", .max_visible = 7 },
    image_cache: tui.graphics.ImageCache(32) = .{},
    math_cache: tui.widgets.math_png.MathPngCache = .{},
    /// The terminal had its pictures in this era, see `Screen.era`.
    pictures_era: u32 = 0,
    math_mode: tui.widgets.math_png.MathRenderMode = .png_hd,
    telemetry: chat_stream.TelemetrySnapshot = .{},
    agents: chat_agents.AgentPanelState = .{},
    session_stats: tui.widgets.usage_modal.SessionStats = .{},
    ctx_used_tokens: u64 = 0,
    last_turn_tps: f64 = 0.0,
    usage_modal_open: bool = false,
    usage_modal_rect: tui.buffer.Rect = .empty,
    model_ui: chat_models.ModelUiState = .{},
    /// The space of the models and of who sits on the card.
    models: chat_models_space.Space = .{},
    approval_modal: tui.widgets.ApprovalModal = .{},
    sandbox_badge: chat_perms.SandboxBadgeState = .{},
    palette: tui.widgets.CommandPalette = .{},
    leader_pending: bool = false,
    pending_steer: ?QueuedMessage = null,
    pending_immediate: ?QueuedMessage = null,
    queued_messages: std.ArrayList(QueuedMessage) = .empty,
    telemetry_started: bool = false,
    telemetry_cancel: std.atomic.Value(bool) = .init(false),
    telemetry_future: ?std.Io.Future(void) = null,
    tick_count: u64 = 0,
    /// The time, read again at each event: what the view shows depends on it alone.
    now_ms: i64 = 0,
    /// When the last tick came, for everything that counts real time.
    last_tick_ms: ?i64 = null,
    /// Moments of the line, about six a second, only while it moves.
    frame: u32 = 0,
    focus: bool = true,
    /// The terminal tells its focus.
    focus_told: bool = false,
    motion: chat_motion.Motion = .all,
    last_key_ms: i64 = 0,
    /// When the last letter was written: it plucks the line.
    pluck_tick: ?u64 = null,
    /// When the turn under way began, and how the last one ended.
    turn_ms: i64 = 0,
    ended: ?chat_away.Ended = null,
    title_buf: [160]u8 = undefined,
    title_len: usize = 0,

    toast_buf: [192]u8 = @splat(0),
    toast_len: usize = 0,
    toast_level: tui.widgets.Toast.Level = .info,
    toast_until_ms: i64 = 0,

    streaming: bool = false,
    autocomplete_open: bool = false,
    /// When `false` (used in mock-only tests), skips daemon HTTP calls.
    enable_network: bool = true,
    next_placement_id: u32 = 1,
    /// Ids of the pictures of the conversation, away from all the others.
    next_picture_id: u32 = 20_000,
    /// The daemon does not answer: the turn is asked for again.
    link_lost: bool = false,
    /// Part of the turn was missed: the session is read again when it ends.
    stale: bool = false,
    /// The turn under way was started somewhere else.
    joined: bool = false,
    /// How far the drawing under way is.
    drawing: ?chat_pictures.Progress = null,
    /// What the model does before its next word, as tau tells it.
    work: ?chat_doing.Work = null,
    /// When the last event of the turn came.
    still_ms: i64 = 0,
    /// An old session was opened: tau may be at work in it.
    join_wanted: bool = false,
    /// An old session was opened: its pictures are still to be fetched.
    pictures_wanted: bool = false,
    pictures_future: ?std.Io.Future(void) = null,
    /// The other sessions, and what is picked on the start screen.
    sessions: chat_sessions.SessionsUi = .{},
    picked: chat_start.Picked = .nothing,
    /// The list of the part of the sentence that is picked, and where its parts are.
    menu: tui.widgets.dropdown.Dropdown = .{},
    /// Where the names of the spaces end, on the first row, and where the key of a new thread starts.
    names_end: u16 = 0,
    new_from: u16 = std.math.maxInt(u16),
    word_places: [chat_sentence.max_parts]tui.buffer.Rect = @splat(.empty),
    imagine: chat_imagine.ImagineUi = .{},
    toolbox: chat_tools.Toolbox = .{},
    folders: chat_folder.Ui = .{},
    know: chat_know.Know = .{},
    feed: chat_feed.Feed = .{},
    /// The thread left for a picture, or the picture left for a thread.
    away: ?chat_away.Away = null,
    /// How long the page was when it was left: who read the past finds the same place.
    lines_before: ?usize = null,
    /// Turns left on their way whose last events are still in the queue.
    left_turns: u32 = 0,
    films: chat_films.Player = .{},
    /// The panel on the right of a wide window.
    side: chat_side.Side = .{},
    /// The pictures of the frame, where a click finds them.
    places: tui.widgets.gallery.Places = .{},
    /// The one that is looked at alone.
    look: chat_look.Look = .{},
    dictate: chat_dictate.Dictate = .{},
    talking: chat_talk.Talking = .{},
    speaker: sound.Speaker = .{},
    /// The line goes to another row, in four hard steps.
    slide: ?Slide = null,
    /// Where the line was on the start screen, while it is shown.
    start_row: ?u16 = null,

    /// Active cancel flag for the running SSE turn worker.
    turn_cancel: std.atomic.Value(bool) = .init(false),
    /// Active SSE turn future (canceled on `Esc` / `Ctrl+C` / exit).
    turn_future: ?std.Io.Future(void) = null,
    /// Inline `!cmd` local shell execution state (`#38`).
    shell_running: bool = false,
    shell_cancel: std.atomic.Value(bool) = .init(false),
    shell_future: ?std.Io.Future(void) = null,
    /// The conversation as it is drawn, and the line below it.
    reel: chat_reel.Reel = .{},
    horizon: tui.widgets.horizon.Horizon = .{},
    /// Goes up when the conversation changed: all of it, or only its last entry.
    doc_version: u64 = 1,
    tail_version: u64 = 1,
    drawn: chat_tui_view.Drawn = .{},

    /// Custom async event type required by `tui.app.App`.
    pub const CustomEvent = ChatAsyncEvent;

    // What the model does with its workers lives in files of its own.
    /// Ends the turn on the screen: nothing in it is under way any more.
    pub const settleTurn = chat_events.settleTurn;
    /// Takes what a worker brought back.
    pub const handleAsyncEvent = chat_events.handleAsyncEvent;
    /// Follows the turn that already runs in the session that was just opened.
    pub const joinTurn = chat_events.joinTurn;
    /// Fetches the pictures of the session that was just opened.
    pub const fetchPictures = chat_events.fetchPictures;
    /// The answer under way, begun if there is none.
    pub const ensureActiveAssistant = chat_events.ensureActiveAssistant;
    /// Expands pasted attachments and submits either a `/slash` command or a new chat turn.
    pub const submitComposer = chat_send.submitComposer;
    /// Stores `msg` as the live steering message and dispatches `POST /sessions/:id/steer` asynchronously.
    pub const enqueueSteer = chat_send.enqueueSteer;
    /// Promotes the oldest `/queue` message into live steering (`Ctrl+X p`).
    pub const promoteQueueToSteer = chat_send.promoteQueueToSteer;
    /// Interrupts the active turn (if any) and sends the current composer / steer / queued message immediately (`Ctrl+X s`).
    pub const sendSteerNow = chat_send.sendSteerNow;
    /// Clears all pending `/queue` messages (`Ctrl+X q`).
    pub const clearQueue = chat_send.clearQueue;
    /// Recalls the latest queued or steer message back into the editor for editing (`Ctrl+X e`).
    pub const recallPendingToEditor = chat_send.recallPendingToEditor;
    /// Opens the VS Code-style searchable Command Palette (`Ctrl+Shift+P`).
    pub const openCommandPalette = chat_send.openCommandPalette;
    /// Uploads the currently hovered/focused image attachment chip to Kitty Graphics if needed.
    pub const ensureActivePopoverUploaded = chat_send.ensureActivePopoverUploaded;
    /// Launches a new assistant turn (public within `cli` for `chat_agents.handleSlashTui`).
    pub const launchTurn = chat_send.launchTurn;
    /// Shows a picture the person sent with their words. `id` is the one the terminal has.
    pub const addSent = chat_send.addSent;
    /// Executes an inline `!cmd` local shell command in `self.state.cwd` without calling the LLM (`#38`).
    pub const launchLocalShell = chat_send.launchLocalShell;
    /// Cancels any active `!cmd` local shell execution (`#38`).
    pub const cancelActiveShell = chat_send.cancelActiveShell;
    /// Cancels any active streaming turn and optionally notifies `POST /sessions/:id/cancel`.
    pub const cancelActiveTurn = chat_send.cancelActiveTurn;

    /// Initializes a `ChatTuiModel` bound to an existing `ChatState`.
    pub fn init(gpa: Allocator, state: *chat.ChatState) ChatTuiModel {
        return .{
            .gpa = gpa,
            .state = state,
            .motion = .parse(state.term_env.motion),
        };
    }

    /// Cancels any active turn/telemetry workers and releases all owned UI buffers.
    pub fn deinit(self: *ChatTuiModel, io: std.Io) void {
        chat_talk.end(self);
        self.talking.deinit(self.gpa);
        self.telemetry_cancel.store(true, .release);
        if (self.telemetry_future) |*fut| {
            fut.cancel(io);
            self.telemetry_future = null;
        }
        self.feed.stop(io);
        if (self.pictures_future) |*fut| fut.cancel(io);
        self.cancelActiveShell(io);
        // A turn that was only watched belongs to who started it.
        self.cancelActiveTurn(io, self.streaming and !self.joined);
        if (self.pending_steer) |*ps| ps.deinit(self.gpa);
        if (self.pending_immediate) |*pi| pi.deinit(self.gpa);
        for (self.queued_messages.items) |*qm| qm.deinit(self.gpa);
        self.queued_messages.deinit(self.gpa);
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.editor.deinit(self.gpa);
        self.scroll.deinit(self.gpa);
        self.reel.deinit(self.gpa);
        self.horizon.deinit(self.gpa);
        self.autocomplete.deinit(self.gpa);
        self.math_cache.deinit(self.gpa);
        self.approval_modal.deinit(self.gpa);
        self.model_ui.deinit();
        self.agents.deinit();
        self.sessions.deinit();
        self.toolbox.deinit();
        self.folders.deinit();
        self.know.deinit(self.gpa);
        self.films.deinit(self.gpa);
        self.side.deinit(self.gpa);
        self.look.deinit(self.gpa);
        self.imagine.kit.deinit();
        self.speaker.deinit();
        chat_dictate.close(self);
        if (self.away) |*a| a.deinit(self, io);
    }

    /// Goes away from this session, which keeps working if it was: nobody watches it any more.
    pub fn leaveSession(self: *ChatTuiModel, io: std.Io) void {
        chat_start.dropEmpty(self, io);
        self.clearThread(io);
    }

    /// Empties the page for another session.
    pub fn clearThread(self: *ChatTuiModel, io: std.Io) void {
        if (self.talking.isOn()) chat_talk.end(self);
        if (self.turn_future != null) {
            self.left_turns += 1;
            self.cancelActiveTurn(io, false);
        } else if (self.streaming) self.settleTurn();
        if (self.pictures_future) |*f| f.cancel(io);
        self.pictures_future = null;
        // The figures and the agents of the last session are asked for again with the new one.
        self.telemetry_cancel.store(true, .release);
        if (self.telemetry_future) |*f| f.cancel(io);
        self.telemetry_future = null;
        self.telemetry_cancel.store(false, .release);
        self.telemetry_started = false;
        if (self.editor.slice().len == 0 and (self.pending_steer != null or self.queued_messages.items.len > 0)) {
            self.recallPendingToEditor() catch |err| log.warn("the words that waited are lost: {t}", .{err});
        }
        if (self.pending_steer) |*p| p.deinit(self.gpa);
        self.pending_steer = null;
        if (self.pending_immediate) |*p| p.deinit(self.gpa);
        self.pending_immediate = null;
        self.imagine.on = false;
        self.imagine.given = "auto";
        self.imagine.given_size = false;
        for (self.queued_messages.items) |*q| q.deinit(self.gpa);
        self.queued_messages.clearRetainingCapacity();
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.clearRetainingCapacity();
        self.title_len = 0;
        self.ended = null;
        self.ctx_used_tokens = 0;
        self.session_stats = .{};
        self.joined = false;
        self.stale = false;
        self.link_lost = false;
        self.picked = .nothing;
        self.menu.open = false;
        self.approval_modal.close();
        chat_films.stop(self);
        self.doc_version +%= 1;
    }

    /// Someone is there, and no microphone would hear a sound: neither here nor in another window.
    pub fn hears(self: *const ChatTuiModel) bool {
        return self.focus and !self.dictate.isOn() and !self.talking.isOn() and self.telemetry.voices == 0;
    }

    /// Plays a sound, if it is a moment for it.
    pub fn hear(self: *ChatTuiModel, what: sound.Sound) void {
        if (self.hears()) self.speaker.play(what, 1);
    }

    /// The sound of a list after a key: it moved from `was`, took something, or refused.
    pub fn hearList(self: *ChatTuiModel, list: *const tui.widgets.dropdown.Dropdown, was: usize, out: tui.widgets.dropdown.Outcome) void {
        switch (out) {
            .take, .number => self.hear(.press),
            .turn => self.hear(.tick),
            .none => if (list.refused) self.hear(.refuse) else if (list.selected != was) self.hear(.tick),
            .closed, .typed, .into => {},
        }
    }

    /// Asks the daemon how the card is, for the pages that show it.
    pub fn askCard(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) void {
        if (!self.enable_network) return;
        ctx.spawn(chat_stream.fetchTelemetryAsync, .{ self.gpa, ctx.io, self.state.endpoint, ctx.queue }) catch |err| log.debug("the card was not asked: {t}", .{err});
    }

    /// Says something for a moment, in the corner.
    pub fn setToast(self: *ChatTuiModel, level: tui.widgets.Toast.Level, msg: []const u8) void {
        const n = @min(msg.len, self.toast_buf.len);
        @memcpy(self.toast_buf[0..n], msg[0..n]);
        self.toast_len = n;
        self.toast_level = level;
        self.toast_until_ms = self.now_ms + if (level == .err) @as(i64, 8000) else 4000;
    }

    /// The name of the session: its title, else the first thing said in it.
    pub fn title(self: *const ChatTuiModel) []const u8 {
        if (self.title_len > 0) return self.title_buf[0..self.title_len];
        for (self.entries.items) |*e| {
            if (e.role != .user) continue;
            const t = std.mem.trim(u8, e.text.items, " \t\r\n");
            return t[0 .. std.mem.findScalar(u8, t, '\n') orelse t.len];
        }
        return "New thread";
    }

    /// Keeps the title of the session (empty: there is none).
    pub fn setTitle(self: *ChatTuiModel, text: []const u8) void {
        const cut = protocol.truncateUtf8(text, self.title_buf.len);
        @memcpy(self.title_buf[0..cut.len], cut);
        self.title_len = cut.len;
    }

    /// Something is being done, here or by tau.
    pub fn isBusy(self: *const ChatTuiModel) bool {
        return self.streaming or self.shell_running or self.model_ui.isLoading();
    }

    /// What the line says now.
    pub fn lineState(self: *const ChatTuiModel) tui.widgets.horizon.State {
        if (self.approval_modal.open) return .ask;
        if (self.talking.speaking) return .write;
        if (self.streaming) {
            var d: chat_doing.Doing = undefined;
            chat_doing.now(self, &d);
            return d.kind.state();
        }
        if (self.shell_running) return .run;
        if (self.model_ui.isLoading()) return .read;
        if (self.ended) |e| {
            const age = self.now_ms - e.at_ms;
            if (!e.well and age < 8000) return .failed;
            if (e.well and age < 3000) return .done;
        }
        return if (self.telemetry.running_tasks > 0) .run else .rest;
    }

    /// The line moves only for someone who looks, near enough for it to cost nothing.
    pub fn isMoving(self: *const ChatTuiModel) bool {
        if (self.motion == .off or self.state.term_env.remote or !self.focus or chat_look.isOpen(self)) return false;
        return self.lineState() != .rest or self.now_ms - self.last_key_ms < 60_000;
    }

    /// Appends a system notice card to the transcript.
    pub fn pushSystem(self: *ChatTuiModel, msg: []const u8) Allocator.Error!void {
        var entry: ChatEntry = .{ .role = .system };
        errdefer entry.deinit(self.gpa);
        try entry.text.appendSlice(self.gpa, msg);
        try self.entries.append(self.gpa, entry);
        self.doc_version +%= 1;
    }

    /// Keeps a picture in the cache of the terminal and returns its id (0 when it is no PNG).
    pub fn stageImagePreview(
        self: *ChatTuiModel,
        ctx: *tui.app.Context(CustomEvent),
        png_bytes: []const u8,
    ) Allocator.Error!u32 {
        const info = tui.graphics.parsePngInfo(png_bytes) catch return 0;
        const hash = std.hash.Wyhash.hash(0, png_bytes);
        const slot = self.image_cache.acquire(hash, .png, info.width, info.height);
        if (slot.evicted_id) |ev| {
            try ctx.screen.queueImageDelete(ev);
        }
        if (slot.needs_upload and ctx.caps.kitty_graphics) {
            try ctx.screen.queueImageUploadDirect(slot.image_id, .png, info.width, info.height, png_bytes);
        }
        return slot.image_id;
    }

    /// Handles every `tui.app.AppEvent(ChatAsyncEvent)` delivered by the `std.Io` runtime.
    pub fn update(
        self: *ChatTuiModel,
        ev: tui.app.AppEvent(CustomEvent),
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        self.now_ms = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.io, .awake).nanoseconds, std.time.ns_per_ms));
        switch (ev) {
            .tick => self.onTick(ctx),
            .resize => {
                self.drawn.width = 0;
                ctx.markDirty();
            },
            .paste_start => self.editor.beginPaste(),
            .paste_end => {
                try self.editor.endPaste(self.gpa);
                try self.refreshAutocomplete();
                ctx.markDirty();
            },
            .paste_chunk => |chunk| {
                try self.editor.appendPasteChunk(self.gpa, chunk.slice());
                ctx.markDirty();
            },
            .mouse => |m| {
                if (chat_look.mouse(self, m, ctx)) return;
                // Nothing leaves the line while words come into it.
                if (self.dictate.isOn() and m.kind == .press) return;
                if (m.kind == .press and m.button == .left and m.row == 0) {
                    ctx.markDirty();
                    return chat_spaces.press(self, m.col, ctx);
                }
                if (self.approval_modal.open) {
                    if (m.kind == .scroll) {
                        if (m.button == .wheel_up) {
                            self.approval_modal.scrollUp(3);
                            ctx.markDirty();
                        } else if (m.button == .wheel_down) {
                            self.approval_modal.scrollDown(3);
                            ctx.markDirty();
                        }
                    }
                    return;
                }
                if (self.talking.isOn() and m.kind != .scroll and !chat_spaces.isOver(self)) {
                    if (m.kind == .press and m.button == .left) try chat_talk.press(self, m.col, m.row, ctx);
                    return;
                }
                if (self.models.open) return chat_models_space.handleMouse(self, m, ctx);
                if (self.usage_modal_open) {
                    if (m.kind == .press and m.button == .left) {
                        const r = self.usage_modal_rect;
                        const inside = !r.isEmpty() and m.col >= r.x and m.col < r.x +| r.w and m.row >= r.y and m.row < r.y +| r.h;
                        if (!inside) {
                            self.usage_modal_open = false;
                            ctx.markDirty();
                        }
                    }
                    return;
                }
                if (m.kind == .press and m.button == .left and try chat_know.press(self, m.col, m.row, ctx)) return;
                if (m.kind == .press and m.button == .left and try chat_start.press(self, m.col, m.row, ctx)) {
                    ctx.markDirty();
                    return;
                }
                if (m.kind == .scroll) {
                    const sheet = if (self.know.isReading()) &self.know.scroll else &self.scroll;
                    if (m.button == .wheel_up) {
                        sheet.scrollUp(3);
                        ctx.markDirty();
                    } else if (m.button == .wheel_down) {
                        sheet.scrollDown(3);
                        ctx.markDirty();
                    }
                } else {
                    if (self.editor.handleMouse(m)) {
                        try self.ensureActivePopoverUploaded(ctx);
                        ctx.markDirty();
                    }
                    try chat_agents.handleScrollMathMouse(self, m, ctx);
                }
            },
            .key => |k| {
                self.last_key_ms = self.now_ms;
                self.focus = true;
                const before = self.editor.text.items.len;
                try chat_tui_keys.handleKey(self, k, ctx);
                if (self.editor.text.items.len != before) self.pluck_tick = self.tick_count;
            },
            .custom => |c| try self.handleAsyncEvent(c, ctx),
            .focus_gained => {
                if (self.focus_told and !self.focus) chat_notice.catchUp(self, ctx);
                self.focus_told = true;
                self.focus = true;
                self.last_key_ms = self.now_ms;
                ctx.markDirty();
            },
            .focus_lost => {
                self.focus = false;
                self.focus_told = true;
                self.speaker.hush(false);
                chat_dictate.blur(self, ctx);
                chat_talk.blur(self);
                ctx.markDirty();
            },
        }
    }

    fn onTick(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) void {
        self.tick_count +%= 1;
        if (self.enable_network and !self.telemetry_started) {
            self.telemetry_started = true;
            if (self.gpa.dupe(u8, self.state.session_id)) |sid_copy| {
                self.telemetry_future = ctx.io.concurrent(chat_stream.telemetryPollerWorker, .{ self.gpa, ctx.io, self.state.endpoint, sid_copy, &self.telemetry_cancel, ctx.queue }) catch blk: {
                    self.gpa.free(sid_copy);
                    break :blk null;
                };
            } else |err| {
                log.debug("telemetry poller sid dupe failed: {t}", .{err});
            }
        }
        if (self.enable_network and self.join_wanted) self.joinTurn(ctx) catch |err| log.warn("the turn under way could not be joined: {t}", .{err});
        if (self.enable_network and self.pictures_wanted) self.fetchPictures(ctx) catch |err| log.warn("the pictures could not be fetched: {t}", .{err});
        if (self.enable_network) self.feed.start(self.gpa, ctx.io, self.state.endpoint, ctx.queue);
        if (chat_start.isShown(self) or self.talking.isOn() or self.picked == .choice or self.state.allowed_tools_csv != null) chat_tools.refresh(self, ctx, chat_start.isOpen(self, .tools));
        if (chat_start.isShown(self) or self.picked == .choice) chat_folder.refresh(self, ctx, chat_start.isOpen(self, .folder));
        if (chat_start.isShown(self)) chat_kit.refresh(self, ctx);
        if (self.sessions.open or chat_start.isShown(self)) chat_sessions.refresh(self, ctx);
        chat_know.refresh(self, ctx);
        chat_models_space.clock(self, ctx);
        // Real time, not a count of ticks: a busy moment must not make the countdown late.
        const was = self.last_tick_ms orelse self.now_ms - tick_ms;
        self.last_tick_ms = self.now_ms;
        const since: u32 = @intCast(std.math.clamp(self.now_ms - was, 0, 60_000));
        if (self.approval_modal.tickCountdown(since)) ctx.markDirty();
        if (self.scroll.tick(self.tick_count)) ctx.markDirty();
        if (self.toast_len > 0 and self.now_ms >= self.toast_until_ms) {
            self.toast_len = 0;
            ctx.markDirty();
        }
        if (self.ended) |e| {
            const lasts: i64 = if (e.well) 3000 else 8000;
            if (self.now_ms - e.at_ms >= lasts) {
                self.ended = null;
                ctx.markDirty();
            }
        }

        if (chat_films.tick(self)) {
            if (self.films.playing == null and self.start_row == null and chat_start.isShown(self)) self.slide = .{};
            ctx.markDirty();
        }
        if (self.slide) |*s| {
            s.step += 1;
            if (s.step > Slide.steps) self.slide = null;
            ctx.markDirty();
        }

        chat_look.clock(self, ctx);
        chat_dictate.clock(self, ctx);
        if (self.state.talk != null and !self.talking.recalled) chat_talk.begin(self, ctx) catch |err| log.warn("no conversation: {t}", .{err});
        chat_talk.clock(self, ctx);
        const moving = self.isMoving();
        if (moving and self.tick_count % 2 == 0) {
            self.frame +%= 1;
            ctx.markDirty();
        }
        if (self.pluck_tick) |t| {
            if (self.tick_count -% t > tui.widgets.horizon.pluck_frames) self.pluck_tick = null;
            if (moving) ctx.markDirty();
        }
        if (!self.isBusy()) return;
        // The clocks change once a second, the square of the step twice.
        const second = @divTrunc(self.now_ms, 1000) != @divTrunc(was, 1000);
        const blinks = moving and self.tick_count % blink_ticks == 0;
        if (self.streaming and (second or blinks)) self.tail_version +%= 1;
        // Behind a large picture there is nothing to draw.
        if ((second or blinks) and !chat_look.isOpen(self)) ctx.markDirty();
    }

    /// The square of the step under way is off, for a moment.
    pub fn blink(self: *const ChatTuiModel) bool {
        return self.isMoving() and self.tick_count / blink_ticks % 2 == 1;
    }

    /// Recomputes the `/slash` autocomplete candidate list from current editor text.
    pub fn refreshAutocomplete(self: *ChatTuiModel) Allocator.Error!void {
        const s = self.editor.slice();
        if (s.len > 0 and s[0] == '/' and std.mem.findScalar(u8, s, ' ') == null and std.mem.findScalar(u8, s, '\n') == null) {
            try self.autocomplete.setFilter(self.gpa, &slash_catalog, s);
            self.autocomplete_open = self.autocomplete.matchCount() > 0;
        } else {
            self.autocomplete_open = false;
        }
    }

    /// Cycles the active reasoning effort preset (`default` -> `low` -> `medium` -> `high` -> `off`).
    pub fn cycleReasoning(self: *ChatTuiModel) Allocator.Error!void {
        var idx: usize = 0;
        for (reasoning_cycle, 0..) |opt, i| {
            const match = if (opt == null and self.state.reasoning == null)
                true
            else if (opt != null and self.state.reasoning != null)
                std.mem.eql(u8, opt.?, self.state.reasoning.?)
            else
                false;
            if (match) {
                idx = (i + 1) % reasoning_cycle.len;
                break;
            }
        }
        try self.state.setOwnedOpt(&self.state.reasoning, reasoning_cycle[idx]);
        var buf: [64]u8 = undefined;
        const msg = std.mem.print(&buf, "Thinks: {s}", .{self.state.reasoning orelse "as it wants"}) catch "Thinks: changed";
        self.setToast(.info, msg);
    }

    /// Toggles the Agent Inspector panel and fires an async `/tasks` refresh when opening.
    pub fn toggleAgentsPanel(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) void {
        self.agents.open = !self.agents.open;
        self.agents.focused = self.agents.open;
        if (!self.agents.open) {
            self.agents.zoomed = false;
            self.agents.steer_active = false;
            return;
        }
        if (self.enable_network) {
            if (self.gpa.dupe(u8, self.state.session_id)) |sid_copy| {
                ctx.spawn(chat_agents.fetchTasksAsync, .{
                    self.gpa, ctx.io, self.state.endpoint, sid_copy, ctx.queue,
                }) catch self.gpa.free(sid_copy);
            } else |err| {
                log.debug("agent refresh sid dupe failed: {t}", .{err});
            }
        }
    }

    /// Draws one frame, see `chat_tui_view.zig`.
    pub fn view(self: *const ChatTuiModel, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
        chat_tui_view.renderView(self, surf, theme);
    }
};

/// How far the line is on its way to its new row.
pub const Slide = struct {
    from: ?u16 = null,
    step: u16 = 1,

    const steps = 4;

    /// The row it is on now, between the one it left (the bottom one when it is not said) and `to`.
    pub fn row(self: Slide, bottom: u16, to: u16) u16 {
        const from: i32 = self.from orelse bottom;
        return @intCast(from + @divTrunc((@as(i32, to) - from) * self.step, steps));
    }
};

/// Ticks between two states of the square of the step under way.
const blink_ticks = 5;

/// How often the interface moves, in milliseconds.
pub const tick_ms: u32 = 80;

/// Terminal options of tau's own full-screen frontends: its colors, its ground, its reach.
pub fn termOptions(env: tui.term.TermEnv) tui.term.EnterOptions {
    const opts: tui.term.EnterOptions = .{
        .ground_dark = .{ 0x05, 0x05, 0x05 },
        .ground_light = .{ 0xEC, 0xEC, 0xE9 },
        .cursor_dark = .{ 0xC4, 0xFF, 0x1F },
    };
    return opts.withEnv(env);
}

/// Launches the raw-mode `tau chat` TUI on `st.io`, returning `0` on clean exit.
pub fn runInteractive(st: *chat.ChatState) u8 {
    var model = ChatTuiModel.init(st.gpa, st);
    defer model.deinit(st.io);
    if (chat_stream.fetchTelemetryOnce(st.gpa, st.io, st.endpoint)) |snap| {
        model.telemetry = snap;
    }
    chat_agents.reloadSessionHistory(&model);
    chat_perms.refreshBadge(st.gpa, st.io, st, &model.sandbox_badge);
    model.speaker.open(st.io, st.term_env.sound, st.term_env.remote);
    if (st.talk == null and chat_start.isShown(&model)) chat_films.play(&model, .opening);

    tui.app.App(ChatTuiModel).run(st.gpa, st.io, &model, .{
        .term_opts = termOptions(st.term_env),
        .tick_interval_ms = tick_ms,
        .frame_budget_ms = 16,
        .theme_light = tui.style.Theme.light,
    }) catch |err| {
        log.warn("tau chat TUI failed: {t}", .{err});
        return 1;
    };
    const asked = st.talk orelse return 0;
    if (!asked.once) return 0;
    // What tau said, for whoever called; or why it did not.
    if (model.talking.turn > 0) {
        render.writeStdout(st.io, std.mem.trim(u8, model.talking.answer.items, " \n"));
        render.writeStdout(st.io, "\n");
        return 0;
    }
    if (model.toast_len > 0) {
        render.writeStderr(st.io, model.toast_buf[0..model.toast_len]);
        render.writeStderr(st.io, "\n");
    }
    return 1;
}

test {
    _ = @import("chat_tui_test.zig");
    _ = @import("chat_shell.zig");
    _ = @import("chat_away.zig");
    _ = @import("chat_films.zig");
    _ = @import("sound.zig");
    _ = @import("sound_codec.zig");
    _ = @import("chat_imagine.zig");
    _ = @import("chat_kit.zig");
    _ = @import("chat_doing.zig");
    _ = @import("chat_facts.zig");
    _ = @import("chat_sentence.zig");
    _ = @import("chat_size.zig");
    _ = @import("chat_sessions.zig");
    _ = @import("chat_shelf.zig");
    _ = @import("chat_feed.zig");
    _ = @import("chat_notice.zig");
    _ = @import("chat_folder.zig");
    _ = @import("chat_know_test.zig");
    _ = @import("chat_lend.zig");
    _ = @import("chat_sheet.zig");
    _ = @import("chat_know_view.zig");
    _ = @import("chat_family.zig");
    _ = @import("chat_card.zig");
    _ = @import("chat_models_test.zig");
    _ = @import("chat_tools.zig");
    _ = @import("chat_spaces.zig");
    _ = @import("chat_start.zig");
    _ = @import("chat_talk_test.zig");
    _ = @import("chat_side_test.zig");
    _ = @import("chat_look_test.zig");
    _ = @import("lyrics.zig");
    _ = @import("talk.zig");
}
