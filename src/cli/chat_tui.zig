//! Raw-mode interactive TUI frontend for `tau chat`, built on `tui.app.App`
//! (`std.Io`-native async SSE streaming, 2-pass widget-driven responsive layout,
//! multiline auto-grow `Editor`, `/slash` fuzzy autocomplete popup, streaming
//! Markdown, collapsible thoughts/tools, and Kitty Graphics image previews).

const std = @import("std");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const chat = @import("chat.zig");
const slash = @import("slash.zig");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_films = @import("chat_films.zig");
const chat_models = @import("chat_models.zig");
const chat_perms = @import("chat_perms.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_shell = @import("chat_shell.zig");
const chat_start = @import("chat_start.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");
const chat_tui_view = @import("chat_tui_view.zig");
const chat_reel = @import("chat_reel.zig");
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
    math_mode: tui.widgets.math_png.MathRenderMode = .png_hd,
    telemetry: chat_stream.TelemetrySnapshot = .{},
    agents: chat_agents.AgentPanelState = .{},
    session_stats: tui.widgets.usage_modal.SessionStats = .{},
    ctx_used_tokens: u64 = 0,
    last_turn_tps: f64 = 0.0,
    usage_modal_open: bool = false,
    usage_modal_rect: tui.buffer.Rect = .empty,
    model_ui: chat_models.ModelUiState = .{},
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
    motion: chat_motion.Motion = .all,
    last_key_ms: i64 = 0,
    /// When the last letter was written: it plucks the line.
    pluck_tick: ?u64 = null,
    /// When the turn under way began, and how the last one ended.
    turn_ms: i64 = 0,
    ended: ?struct { at_ms: i64, well: bool } = null,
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
    /// An old session was opened: tau may be at work in it.
    join_wanted: bool = false,
    /// An old session was opened: its pictures are still to be fetched.
    pictures_wanted: bool = false,
    pictures_future: ?std.Io.Future(void) = null,
    /// The other sessions, and what is picked on the start screen.
    sessions: chat_sessions.SessionsUi = .{},
    picked: chat_start.Picked = .nothing,
    /// Turns left on their way whose last events are still in the queue.
    left_turns: u32 = 0,
    films: chat_films.Player = .{},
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
        self.telemetry_cancel.store(true, .release);
        if (self.telemetry_future) |*fut| {
            fut.cancel(io);
            self.telemetry_future = null;
        }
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
        self.films.deinit(self.gpa);
    }

    /// Goes away from this session, which keeps working if it was: nobody watches it any more.
    pub fn leaveSession(self: *ChatTuiModel, io: std.Io) void {
        chat_start.dropEmpty(self, io);
        self.clearThread(io);
    }

    /// Empties the page for another session.
    pub fn clearThread(self: *ChatTuiModel, io: std.Io) void {
        if (self.turn_future != null) {
            self.left_turns += 1;
            self.cancelActiveTurn(io, false);
        }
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
        self.films.playing = null;
        self.doc_version +%= 1;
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
        if (self.streaming) {
            if (self.reel.turn.current()) |s| return s.kind.state();
            return if (self.reel.turn.answer != null) .write else .think;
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
        if (self.motion == .off or self.state.term_env.remote or !self.focus) return false;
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
                if (m.kind == .press and m.row == 0 and chat_start.isShown(self)) {
                    if (chat_start.spaceAt(m.col)) |id| try chat_tui_keys.executePaletteCommand(self, id, ctx);
                    ctx.markDirty();
                    return;
                }
                if (m.kind == .scroll) {
                    if (m.button == .wheel_up) {
                        self.scroll.scrollUp(3);
                        ctx.markDirty();
                    } else if (m.button == .wheel_down) {
                        self.scroll.scrollDown(3);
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
                self.focus = true;
                self.last_key_ms = self.now_ms;
                ctx.markDirty();
            },
            .focus_lost => {
                self.focus = false;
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
        if (self.sessions.open or chat_start.isShown(self)) chat_sessions.refresh(self, ctx);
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

        if (self.films.tick()) {
            if (self.films.playing == null and self.start_row == null and chat_start.isShown(self)) self.slide = .{};
            ctx.markDirty();
        }
        if (self.slide) |*s| {
            s.step += 1;
            if (s.step > Slide.steps) self.slide = null;
            ctx.markDirty();
        }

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
        if (second or blinks) ctx.markDirty();
    }

    /// The square of the step under way is off, for a moment.
    pub fn blink(self: *const ChatTuiModel) bool {
        return self.isMoving() and self.tick_count / blink_ticks % 2 == 1;
    }

    /// Ends the turn on the screen: nothing in it is under way any more.
    fn settleTurn(self: *ChatTuiModel) void {
        self.streaming = false;
        self.drawing = null;
        for (self.entries.items) |*e| e.settle(self.now_ms);
        self.doc_version +%= 1;
        self.agents.finishMainTurn();
    }

    fn handleAsyncEvent(
        self: *ChatTuiModel,
        ev: ChatAsyncEvent,
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        if (self.left_turns > 0 and ev.isOfTurn()) {
            if (ev == .turn_finished) self.left_turns -= 1;
            var lost = ev;
            lost.deinit(self.gpa);
            return;
        }
        switch (ev) {
            .sessions => |snap| {
                self.sessions.apply(snap);
                ctx.markDirty();
            },
            .reasoning_delta => |txt| {
                defer self.gpa.free(txt);
                self.agents.recordMainDelta(.thinking, txt, false);
                const entry = try self.ensureActiveAssistant();
                try entry.appendThought(self.gpa, txt, self.now_ms);
                self.tail_version +%= 1;
                ctx.markDirty();
            },
            .text_delta => |txt| {
                defer self.gpa.free(txt);
                self.agents.recordMainDelta(.generating, txt, false);
                const entry = try self.ensureActiveAssistant();
                try entry.appendText(self.gpa, txt, self.now_ms);
                self.tail_version +%= 1;
                ctx.markDirty();
            },
            .tool_start => |call_val| {
                var call = call_val;
                self.agents.recordMainDelta(.tool_call, call.target, true);
                const entry = self.ensureActiveAssistant() catch |err| {
                    call.deinit(self.gpa);
                    return err;
                };
                try entry.startTool(self.gpa, call, self.now_ms);
                self.tail_version +%= 1;
                ctx.markDirty();
            },
            .tool_end => |end_val| {
                var end = end_val;
                defer end.deinit(self.gpa);
                const entry = try self.ensureActiveAssistant();
                self.drawing = null;
                try entry.endTool(self.gpa, end.call_id, end.output, end.exit_code, self.now_ms);
                self.tail_version +%= 1;
                ctx.markDirty();
            },
            .steer_applied => |txt| {
                defer self.gpa.free(txt);
                if (self.pending_steer) |*ps| {
                    ps.deinit(self.gpa);
                    self.pending_steer = null;
                }
                const entry = try self.ensureActiveAssistant();
                try entry.addNote(self.gpa, txt, self.now_ms);
                self.tail_version +%= 1;
                ctx.markDirty();
            },
            .turn_meta => |txt| {
                defer self.gpa.free(txt);
                const entry = try self.ensureActiveAssistant();
                entry.meta.clearRetainingCapacity();
                try entry.meta.appendSlice(self.gpa, txt);
                self.doc_version +%= 1;
                ctx.markDirty();
            },
            .stop_warning => |txt| {
                defer self.gpa.free(txt);
                const entry = try self.ensureActiveAssistant();
                entry.stop_warning.clearRetainingCapacity();
                try entry.stop_warning.appendSlice(self.gpa, txt);
                self.doc_version +%= 1;
                ctx.markDirty();
            },
            .turn_usage => |u| {
                const total = @as(u64, u.prompt_tokens) + @as(u64, u.completion_tokens);
                if (total > 0) self.ctx_used_tokens = total;
                if (u.decode_tps > 0.1) self.last_turn_tps = u.decode_tps;
                if (u.thinking_budget_hit) {
                    const entry = try self.ensureActiveAssistant();
                    entry.thinking_budget_hit = true;
                    self.doc_version +%= 1;
                }
                if (u.is_final) {
                    self.session_stats.recordTurn(u.prompt_tokens, u.cached_tokens, u.completion_tokens, u.steps, u.dt_ms, u.decode_tps);
                }
                ctx.markDirty();
            },
            .live_progress => |lp| {
                self.agents.recordPrefill(lp);
                ctx.markDirty();
            },
            .telemetry => |snap| {
                self.telemetry = snap;
                ctx.markDirty();
            },
            .tasks_snapshot => |tsnap| {
                const out = tsnap.running();
                if (self.streaming and out > 0 and self.agents.running() == 0) chat_films.agentsOut(self, out);
                self.agents.setTasks(tsnap);
                ctx.markDirty();
            },
            .turn_error => |msg| {
                defer self.gpa.free(msg);
                const entry = try self.ensureActiveAssistant();
                entry.trouble.clearRetainingCapacity();
                try entry.trouble.print(self.gpa, "It stopped there\n{s}", .{msg});
                self.ended = .{ .at_ms = self.now_ms, .well = false };
                chat_films.play(self, .halt);
                self.doc_version +%= 1;
                ctx.markDirty();
            },
            .link => |up| {
                self.link_lost = !up;
                ctx.markDirty();
            },
            .stale => self.stale = true,
            .drawing => |how| {
                self.drawing = how;
                ctx.markDirty();
            },
            .picture => |arrival| {
                var got = arrival;
                defer got.deinit(self.gpa);
                try self.placePicture(&got, ctx);
                ctx.markDirty();
            },
            .turn_finished => |was_canceled| {
                if (!was_canceled and self.ended == null) {
                    self.ended = .{ .at_ms = self.now_ms, .well = true };
                    if (self.now_ms - self.turn_ms >= chat_films.long_turn_ms) chat_films.turnDone(self);
                }
                self.settleTurn();
                if (self.turn_future) |*fut| {
                    fut.await(ctx.io);
                    self.turn_future = null;
                }
                self.link_lost = false;
                if (self.stale) {
                    // Why it ended is not in the session.
                    var why = (try self.ensureActiveAssistant()).trouble;
                    (try self.ensureActiveAssistant()).trouble = .empty;
                    defer why.deinit(self.gpa);
                    chat_agents.reloadSessionHistory(self);
                    if (why.items.len > 0) try (try self.ensureActiveAssistant()).trouble.appendSlice(self.gpa, why.items);
                }
                self.stale = false;
                self.joined = false;
                if (self.pending_immediate) |*imm| {
                    var taken = imm.*;
                    self.pending_immediate = null;
                    defer taken.deinit(self.gpa);
                    try self.launchTurn(taken.text, null, taken.images, ctx);
                    ctx.markDirty();
                    return;
                }
                if (was_canceled) {
                    const entry = try self.ensureActiveAssistant();
                    entry.stop_warning.clearRetainingCapacity();
                    try entry.stop_warning.appendSlice(self.gpa, "You stopped it there");
                } else if (self.pending_steer) |*ps| {
                    var taken = ps.*;
                    self.pending_steer = null;
                    defer taken.deinit(self.gpa);
                    try self.launchTurn(taken.text, null, taken.images, ctx);
                } else if (self.queued_messages.items.len > 0) {
                    var next_q = self.queued_messages.orderedRemove(0);
                    defer next_q.deinit(self.gpa);
                    try self.launchTurn(next_q.text, null, next_q.images, ctx);
                }
                ctx.markDirty();
            },
            .system_note => |msg| {
                defer self.gpa.free(msg);
                try self.pushSystem(msg);
                ctx.markDirty();
            },
            .approval_required => |aev_val| {
                var aev = aev_val;
                defer aev.deinit(self.gpa);
                try self.approval_modal.showWithDeadline(self.gpa, aev.approval_id, aev.cmd, aev.needs, aev.reason, aev.judge_verdict, aev.timeout_ms);
                const entry = try self.ensureActiveAssistant();
                try entry.startAsk(self.gpa, self.now_ms);
                chat_films.play(self, .ask);
                self.tail_version +%= 1;
                ctx.markDirty();
            },
            .approval_resolved => |done_val| {
                var done = done_val;
                defer done.deinit(self.gpa);
                if (self.approval_modal.open and std.mem.eql(u8, self.approval_modal.approvalId(), done.approval_id)) {
                    self.approval_modal.close();
                }
                if (self.streaming) {
                    const entry = try self.ensureActiveAssistant();
                    try entry.endAsk(self.gpa, done.decision, done.why, self.now_ms);
                    self.tail_version +%= 1;
                }
                ctx.markDirty();
            },
            .models_snapshot => |snap| {
                self.model_ui.applySnapshot(snap);
                ctx.markDirty();
            },
            .model_action_done => |mev| {
                self.model_ui.applyActionDone(self, mev);
                ctx.markDirty();
            },
            .shell_done => |sev_val| {
                var sev = sev_val;
                defer sev.deinit(self.gpa);
                self.shell_running = false;
                if (self.shell_future) |*fut| {
                    fut.await(ctx.io);
                    self.shell_future = null;
                }
                const entry = try chat_shell.buildShellEntry(self.gpa, sev.cmd, sev.output, sev.exit_code, sev.cancelled);
                try self.entries.append(self.gpa, entry);
                self.scroll.scrollToBottom();
                self.doc_version +%= 1;
                if (sev.cancelled) self.setToast(.warning, "Stopped");
                ctx.markDirty();
            },
        }
    }

    /// Puts a picture where it belongs: a drawing takes the place of its last preview.
    fn placePicture(self: *ChatTuiModel, got: *chat_pictures.Arrival, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        const img = if (got.call_id.len > 0)
            try (try self.ensureActiveAssistant()).drawingPlace(self.gpa, got.call_id, got.index)
        else for (self.entries.items) |*e| {
            const found = for (e.images.items) |*img| {
                if (img.state == .coming and std.mem.eql(u8, img.src, got.src)) break img;
            } else continue;
            break found;
        } else return;

        self.doc_version +%= 1;
        const p = if (got.picture) |*p| p else {
            img.state = .lost;
            return;
        };
        // A new id each time: the terminal drops the places of an image that is sent again.
        const old = img.image_id;
        self.next_picture_id += 1;
        if (ctx.caps.kitty_graphics) {
            try ctx.screen.queueImageUploadDirect(self.next_picture_id, .png, p.w, p.h, p.png);
            if (old != 0) try ctx.screen.queueImageDelete(old);
        }
        std.mem.swap([]u8, &img.png_bytes, &p.png);
        std.mem.swap(?protocol.png.RgbImage, &img.mosaic, &p.mosaic);
        img.image_id = self.next_picture_id;
        img.px_w = p.w;
        img.px_h = p.h;
        img.state = .ready;
        // The last preview is not the drawing: that one has a place of its own.
        if (got.call_id.len > 0 and got.src.len > 0) if (img.mosaic) |small| chat_films.pictureReady(self, small);
    }

    /// Follows the turn that already runs in the session that was just opened.
    fn joinTurn(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        self.join_wanted = false;
        if (self.streaming) return;
        const path = try self.gpa.print("/sessions/{s}/run", .{self.state.session_id});
        errdefer self.gpa.free(path);
        const running = blk: {
            var resp = http.requestJson(self.gpa, ctx.io, self.state.endpoint, "GET", path, null) catch break :blk false;
            defer resp.deinit(self.gpa);
            const parsed = std.json.parseFromSlice(protocol.RunInfo, self.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch break :blk false;
            defer parsed.deinit();
            break :blk resp.status == 200 and parsed.value.status == .running;
        };
        if (!running) return self.gpa.free(path);
        self.turn_cancel.store(false, .release);
        self.turn_future = ctx.io.concurrent(chat_stream.sseTurnWorker, .{ self.gpa, ctx.io, self.state.endpoint, path, null, &self.turn_cancel, ctx.queue, null }) catch return error.OutOfMemory;
        self.streaming = true;
        self.stale = true;
        self.joined = true;
        self.turn_ms = self.now_ms;
        _ = try self.ensureActiveAssistant();
        self.agents.beginMainTurn("");
        self.doc_version +%= 1;
        ctx.markDirty();
    }

    /// Fetches the pictures of the session that was just opened.
    fn fetchPictures(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        self.pictures_wanted = false;
        if (self.pictures_future) |*f| f.cancel(ctx.io);
        self.pictures_future = null;
        const srcs = try chat_pictures.wanted(self.gpa, self.entries.items);
        errdefer {
            for (srcs) |s| self.gpa.free(s);
            self.gpa.free(srcs);
        }
        if (srcs.len == 0) return self.gpa.free(srcs);
        const path = try self.gpa.print("/sessions/{s}", .{self.state.session_id});
        errdefer self.gpa.free(path);
        self.pictures_future = ctx.io.concurrent(chat_pictures.oldPicturesWorker, .{ self.gpa, ctx.io, self.state.endpoint, path, srcs, ctx.queue }) catch return error.OutOfMemory;
    }

    fn ensureActiveAssistant(self: *ChatTuiModel) Allocator.Error!*ChatEntry {
        if (self.entries.items.len > 0 and self.entries.items[self.entries.items.len - 1].role == .assistant) {
            return &self.entries.items[self.entries.items.len - 1];
        }
        try self.entries.append(self.gpa, .{ .role = .assistant });
        return &self.entries.items[self.entries.items.len - 1];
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

    /// Expands pasted attachments and submits either a `/slash` command or a new chat turn.
    pub fn submitComposer(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        const submitted = try self.editor.expandPromptAlloc(self.gpa);
        defer self.gpa.free(submitted);
        const trimmed = std.mem.trim(u8, submitted, " \t\r\n");
        if (trimmed.len == 0) return;

        // Collect all inline `[Image #N]` PNG payloads before clearing the editor.
        var pasted_pngs: std.ArrayList(chat_stream.PastedImageCopy) = .empty;
        defer {
            for (pasted_pngs.items) |*p| p.deinit(self.gpa);
            pasted_pngs.deinit(self.gpa);
        }
        for (self.editor.attachments.items.items) |*att| {
            switch (att.kind) {
                .image => |img| {
                    const kid = try tui.widgets.attachments.AttachmentStore.ensureKittyUploaded(att, ctx.screen, &self.image_cache);
                    const png_dup = try self.gpa.dupe(u8, img.png_bytes);
                    errdefer self.gpa.free(png_dup);
                    const lbl_dup = try self.gpa.dupe(u8, att.token);
                    errdefer self.gpa.free(lbl_dup);
                    try pasted_pngs.append(self.gpa, .{
                        .png_bytes = png_dup,
                        .kitty_id = kid,
                        .px_w = img.px_w,
                        .px_h = img.px_h,
                        .label = lbl_dup,
                    });
                },
                .pasted_text => {},
            }
        }

        try self.editor.pushHistory(self.gpa, self.editor.slice());
        self.editor.clear(self.gpa);

        const qdir = try extractQueueDirective(self.gpa, trimmed);
        defer self.gpa.free(qdir.cleaned);

        if (!qdir.is_queue) {
            if (chat_shell.parseBangCommand(trimmed)) |bang_cmd| {
                try self.launchLocalShell(bang_cmd, ctx);
                return;
            }
            if (slash.parseSlashCommand(trimmed)) |cmd| {
                try chat_agents.handleSlashTui(self, cmd, ctx);
                return;
            }
        }
        if (qdir.cleaned.len == 0) {
            self.setToast(.info, "Nothing to say after /queue");
            return;
        }

        if (self.streaming) {
            const msg_copy = try self.gpa.dupe(u8, qdir.cleaned);
            errdefer self.gpa.free(msg_copy);
            const imgs_owned = try pasted_pngs.toOwnedSlice(self.gpa);
            errdefer {
                for (imgs_owned) |*im| im.deinit(self.gpa);
                self.gpa.free(imgs_owned);
            }
            if (qdir.is_queue) {
                try self.queued_messages.append(self.gpa, .{ .text = msg_copy, .images = imgs_owned });
            } else {
                try self.enqueueSteer(.{ .text = msg_copy, .images = imgs_owned }, ctx);
            }
            return;
        }

        try self.launchTurn(qdir.cleaned, null, pasted_pngs.items, ctx);
    }

    /// Stores `msg` as the live steering message and dispatches `POST /sessions/:id/steer` asynchronously.
    pub fn enqueueSteer(self: *ChatTuiModel, msg: QueuedMessage, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        if (self.pending_steer) |*prev| {
            const merged = try self.gpa.print("{s}\n{s}", .{ prev.text, msg.text });
            self.gpa.free(prev.text);
            prev.text = merged;
            self.gpa.free(msg.text);
            if (msg.images.len > 0) {
                for (prev.images) |*im| im.deinit(self.gpa);
                if (prev.images.len > 0) self.gpa.free(prev.images);
                prev.images = msg.images;
            }
        } else {
            self.pending_steer = msg;
        }
        if (self.enable_network) {
            if (self.pending_steer) |ps| {
                const sid_dup = try self.gpa.dupe(u8, self.state.session_id);
                errdefer self.gpa.free(sid_dup);
                const body_dup = try self.gpa.dupe(u8, ps.text);
                errdefer self.gpa.free(body_dup);
                ctx.spawn(chat_stream.postSteerAsync, .{
                    self.gpa, ctx.io, self.state.endpoint, sid_dup, body_dup,
                }) catch |err| {
                    self.gpa.free(sid_dup);
                    self.gpa.free(body_dup);
                    log.debug("async steer spawn skipped: {t}", .{err});
                };
            }
        }
    }

    /// Promotes the oldest `/queue` message into live steering (`Ctrl+X p`).
    pub fn promoteQueueToSteer(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        if (self.queued_messages.items.len == 0) {
            self.setToast(.info, "Nothing waits");
            return;
        }
        const first = self.queued_messages.orderedRemove(0);
        if (self.streaming) {
            try self.enqueueSteer(first, ctx);
            self.setToast(.success, "It will hear it at the next step");
        } else {
            var taken = first;
            defer taken.deinit(self.gpa);
            try self.launchTurn(taken.text, null, taken.images, ctx);
        }
    }

    /// Interrupts the active turn (if any) and sends the current composer / steer / queued message immediately (`Ctrl+X s`).
    pub fn sendSteerNow(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        const cur_raw = std.mem.trim(u8, self.editor.slice(), " \t\r\n");
        if (cur_raw.len > 0) {
            const expanded = try self.editor.expandPromptAlloc(self.gpa);
            defer self.gpa.free(expanded);
            const qdir = try extractQueueDirective(self.gpa, expanded);
            defer self.gpa.free(qdir.cleaned);
            self.editor.clear(self.gpa);
            if (qdir.cleaned.len > 0) {
                const dup = try self.gpa.dupe(u8, qdir.cleaned);
                if (self.pending_steer) |*old| old.deinit(self.gpa);
                self.pending_steer = .{ .text = dup };
            }
        } else if (self.pending_steer == null and self.queued_messages.items.len > 0) {
            self.pending_steer = self.queued_messages.orderedRemove(0);
        }

        const ps = self.pending_steer orelse {
            self.setToast(.info, "Nothing waits");
            return;
        };
        self.pending_steer = null;

        if (self.streaming) {
            if (self.pending_immediate) |*old| old.deinit(self.gpa);
            self.pending_immediate = ps;
            if (self.enable_network and self.turn_future != null) {
                // Request clean server-side cancel without aborting the SSE worker mid-flight;
                // `.turn_finished` will launch `pending_immediate` once the daemon unwinds cleanly.
                self.turn_cancel.store(true, .release);
                const sid_copy = try self.gpa.dupe(u8, self.state.session_id);
                ctx.spawn(chat_agents.postCancelAsync, .{
                    self.gpa, ctx.io, self.state.endpoint, sid_copy,
                }) catch |err| {
                    self.gpa.free(sid_copy);
                    log.debug("async cancel spawn skipped: {t}", .{err});
                };
                self.setToast(.warning, "Stopping, then sending");
            } else {
                // Local/mock turn without a live SSE worker: interrupt synchronously & launch immediately.
                self.cancelActiveTurn(ctx.io, false);
                if (self.pending_immediate) |*imm| {
                    var taken = imm.*;
                    self.pending_immediate = null;
                    defer taken.deinit(self.gpa);
                    try self.launchTurn(taken.text, null, taken.images, ctx);
                }
            }
        } else {
            var taken = ps;
            defer taken.deinit(self.gpa);
            try self.launchTurn(taken.text, null, taken.images, ctx);
        }
    }

    /// Clears all pending `/queue` messages (`Ctrl+X q`).
    pub fn clearQueue(self: *ChatTuiModel) void {
        for (self.queued_messages.items) |*qm| qm.deinit(self.gpa);
        self.queued_messages.clearRetainingCapacity();
        self.setToast(.info, "Nothing waits any more");
    }

    /// Recalls the latest queued or steer message back into the editor for editing (`Ctrl+X e`).
    pub fn recallPendingToEditor(self: *ChatTuiModel) Allocator.Error!void {
        if (self.queued_messages.items.len > 0) {
            var last = self.queued_messages.pop().?;
            defer last.deinit(self.gpa);
            try self.editor.setText(self.gpa, last.text);
            return;
        }
        if (self.pending_steer) |*ps| {
            var taken = ps.*;
            self.pending_steer = null;
            defer taken.deinit(self.gpa);
            try self.editor.setText(self.gpa, taken.text);
            return;
        }
        self.setToast(.info, "Nothing waits");
    }

    /// Opens the VS Code-style searchable Command Palette (`Ctrl+Shift+P`).
    pub fn openCommandPalette(self: *ChatTuiModel) void {
        self.palette.openWith(&chat_tui_keys.palette_commands);
    }

    /// Uploads the currently hovered/focused image attachment chip to Kitty Graphics if needed.
    pub fn ensureActivePopoverUploaded(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        if (self.editor.activePreviewAttachmentMut()) |att| {
            if (att.kind == .image and att.kind.image.kitty_image_id == 0) {
                _ = try tui.widgets.attachments.AttachmentStore.ensureKittyUploaded(att, ctx.screen, &self.image_cache);
            }
        }
    }

    /// Launches a new assistant turn (public within `cli` for `chat_agents.handleSlashTui`).
    pub fn launchTurn(
        self: *ChatTuiModel,
        content: []const u8,
        inline_image: ?[]const u8,
        pasted_pngs: []const chat_stream.PastedImageCopy,
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        var user_entry: ChatEntry = .{ .role = .user };
        errdefer user_entry.deinit(self.gpa);
        try user_entry.text.appendSlice(self.gpa, content);

        // Pasted pictures, then the one of `/image <path> <prompt>`.
        for (pasted_pngs) |p| try self.addSent(&user_entry, p.kitty_id, p.label, p.png_bytes, ctx);
        if (inline_image) |img_path| {
            if (std.Io.Dir.cwd().readFileAlloc(ctx.io, img_path, self.gpa, .limited(8 << 20))) |bytes| {
                defer self.gpa.free(bytes);
                const id = try self.stageImagePreview(ctx, bytes);
                try self.addSent(&user_entry, id, img_path, bytes, ctx);
            } else |err| {
                log.debug("inline image read skipped: {t}", .{err});
            }
        }

        try self.entries.append(self.gpa, user_entry);
        try self.entries.append(self.gpa, .{ .role = .assistant });
        self.agents.beginMainTurn(content);
        self.turn_ms = self.now_ms;
        self.ended = null;
        self.scroll.scrollToBottom();
        self.doc_version +%= 1;

        if (!self.enable_network) return;

        const body = chat_stream.buildTurnRequestBody(self.gpa, ctx.io, self.state, content, inline_image, pasted_pngs) catch |err| switch (err) {
            error.ImageReadFailed => {
                self.setToast(.err, "This picture cannot be read");
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };

        const path = self.gpa.print("/sessions/{s}/turns", .{self.state.session_id}) catch {
            self.gpa.free(body);
            return;
        };

        self.turn_cancel.store(false, .release);
        self.streaming = true;

        const desktop_bridge: ?chat_stream.DesktopBridge = if (self.state.desktop_socket) |ds| .{
            .session_id = self.state.session_id,
            .desktop_socket = ds,
        } else null;
        self.turn_future = ctx.io.concurrent(chat_stream.sseTurnWorker, .{ self.gpa, ctx.io, self.state.endpoint, path, body, &self.turn_cancel, ctx.queue, desktop_bridge }) catch {
            self.gpa.free(path);
            self.gpa.free(body);
            self.streaming = false;
            self.setToast(.err, "Too much at once, try again");
            return;
        };
    }

    /// Shows a picture the person sent with their words. `id` is the one the terminal has.
    pub fn addSent(self: *ChatTuiModel, entry: *ChatEntry, id: u32, label: []const u8, png: []const u8, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        const info = tui.graphics.parsePngInfo(png) catch return;
        const own_label = try self.gpa.dupe(u8, label);
        errdefer self.gpa.free(own_label);
        const own_png = try self.gpa.dupe(u8, png);
        errdefer self.gpa.free(own_png);
        var mosaic: ?protocol.png.RgbImage = null;
        if (!ctx.caps.kitty_graphics) {
            if (chat_pictures.Picture.fromFile(self.gpa, png)) |made| {
                self.gpa.free(made.png);
                mosaic = made.mosaic;
            } else |err| log.debug("no small copy of a picture: {t}", .{err});
        }
        errdefer if (mosaic) |*m| m.deinit(self.gpa);
        try entry.images.append(self.gpa, .{ .image_id = id, .px_w = info.width, .px_h = info.height, .label = own_label, .png_bytes = own_png, .mosaic = mosaic });
    }

    /// Executes an inline `!cmd` local shell command in `self.state.cwd` without calling the LLM (`#38`).
    pub fn launchLocalShell(
        self: *ChatTuiModel,
        cmd: []const u8,
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        if (cmd.len == 0) {
            self.setToast(.info, "Write a command after the !");
            return;
        }
        if (self.shell_running) {
            self.setToast(.warning, "One command at a time, esc stops it");
            return;
        }
        if (!self.enable_network) {
            var res = try chat_shell.runLocalShellSync(self.gpa, ctx.io, self.state.cwd, cmd);
            defer res.deinit(self.gpa);
            const entry = try chat_shell.buildShellEntry(self.gpa, res.cmd, res.output, res.exit_code, res.cancelled);
            try self.entries.append(self.gpa, entry);
            self.scroll.scrollToBottom();
            self.doc_version +%= 1;
            return;
        }
        const cwd_dup = try self.gpa.dupe(u8, self.state.cwd);
        errdefer self.gpa.free(cwd_dup);
        const cmd_dup = try self.gpa.dupe(u8, cmd);
        errdefer self.gpa.free(cmd_dup);

        self.shell_cancel.store(false, .release);
        self.shell_running = true;
        self.turn_ms = self.now_ms;
        self.shell_future = ctx.io.concurrent(chat_shell.runLocalShellWorker, .{
            self.gpa, ctx.io, cwd_dup, cmd_dup, &self.shell_cancel, ctx.queue,
        }) catch {
            self.gpa.free(cwd_dup);
            self.gpa.free(cmd_dup);
            self.shell_running = false;
            self.setToast(.err, "Too much at once, try again");
            return;
        };
    }

    /// Cancels any active `!cmd` local shell execution (`#38`).
    pub fn cancelActiveShell(self: *ChatTuiModel, io: std.Io) void {
        self.shell_cancel.store(true, .release);
        if (self.shell_future) |*fut| {
            fut.cancel(io);
            self.shell_future = null;
        }
        self.shell_running = false;
    }

    /// Cancels any active streaming turn and optionally notifies `POST /sessions/:id/cancel`.
    pub fn cancelActiveTurn(self: *ChatTuiModel, io: std.Io, notify_daemon: bool) void {
        self.turn_cancel.store(true, .release);
        if (self.state.desktop_socket) |ds| {
            chat.chat_desktop.abortDesktop(self.gpa, io, ds);
        }
        if (notify_daemon and self.enable_network) {
            const path = self.gpa.print("/sessions/{s}/cancel", .{self.state.session_id}) catch null;
            if (path) |p| {
                defer self.gpa.free(p);
                if (http.requestJson(self.gpa, io, self.state.endpoint, "POST", p, "{}")) |*r_const| {
                    var r = r_const.*;
                    r.deinit(self.gpa);
                } else |err| {
                    log.warn("chat cancel notify failed: {t}", .{err});
                }
            }
        }
        if (self.turn_future) |*fut| {
            fut.cancel(io);
            self.turn_future = null;
        }
        self.settleTurn();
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
    if (chat_start.isShown(&model)) chat_films.play(&model, .opening);

    tui.app.App(ChatTuiModel).run(st.gpa, st.io, &model, .{
        .term_opts = termOptions(st.term_env),
        .tick_interval_ms = tick_ms,
        .frame_budget_ms = 16,
        .theme_light = tui.style.Theme.light,
    }) catch |err| {
        log.warn("tau chat TUI failed: {t}", .{err});
        return 1;
    };
    return 0;
}

test {
    _ = @import("chat_tui_test.zig");
    _ = @import("chat_shell.zig");
    _ = @import("chat_films.zig");
    _ = @import("chat_sessions.zig");
    _ = @import("chat_start.zig");
}
