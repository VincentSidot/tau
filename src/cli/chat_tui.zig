//! Raw-mode interactive TUI frontend for `tau chat`, built on `tui.app.App`
//! (`std.Io`-native async SSE streaming, 2-pass widget-driven responsive layout,
//! multiline auto-grow `Editor`, `/slash` fuzzy autocomplete popup, streaming
//! Markdown, collapsible thoughts/tools, and Kitty Graphics image previews).

const std = @import("std");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const slash = @import("slash.zig");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_models = @import("chat_models.zig");
const chat_perms = @import("chat_perms.zig");
const chat_shell = @import("chat_shell.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");
const chat_tui_view = @import("chat_tui_view.zig");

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
    autocomplete: tui.widgets.SelectList = .{ .title = "commands", .max_visible = 7 },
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
    spinner: tui.widgets.Spinner = .{},
    tick_count: u64 = 0,
    /// When the last tick came, for everything that counts real time.
    last_tick: ?std.Io.Timestamp = null,

    toast_buf: [192]u8 = @splat(0),
    toast_len: usize = 0,
    toast_level: tui.widgets.Toast.Level = .info,

    streaming: bool = false,
    autocomplete_open: bool = false,
    /// When `false` (used in mock-only tests), skips daemon HTTP calls.
    enable_network: bool = true,
    next_placement_id: u32 = 1,

    /// Active cancel flag for the running SSE turn worker.
    turn_cancel: std.atomic.Value(bool) = .init(false),
    /// Active SSE turn future (canceled on `Esc` / `Ctrl+C` / exit).
    turn_future: ?std.Io.Future(void) = null,
    /// Inline `!cmd` local shell execution state (`#38`).
    shell_running: bool = false,
    shell_cancel: std.atomic.Value(bool) = .init(false),
    shell_future: ?std.Io.Future(void) = null,
    /// Reusable document layout tracking so `view()` stays zero-alloc when unchanged.
    doc_version: u64 = 1,
    rendered_version: u64 = 0,
    rendered_width: u16 = 0,
    rendered_kitty: bool = false,

    /// Custom async event type required by `tui.app.App`.
    pub const CustomEvent = ChatAsyncEvent;

    /// Initializes a `ChatTuiModel` bound to an existing `ChatState`.
    pub fn init(gpa: Allocator, state: *chat.ChatState) ChatTuiModel {
        return .{
            .gpa = gpa,
            .state = state,
        };
    }

    /// Cancels any active turn/telemetry workers and releases all owned UI buffers.
    pub fn deinit(self: *ChatTuiModel, io: std.Io) void {
        self.telemetry_cancel.store(true, .release);
        if (self.telemetry_future) |*fut| {
            fut.cancel(io);
            self.telemetry_future = null;
        }
        self.cancelActiveShell(io);
        self.cancelActiveTurn(io, false);
        if (self.pending_steer) |*ps| ps.deinit(self.gpa);
        if (self.pending_immediate) |*pi| pi.deinit(self.gpa);
        for (self.queued_messages.items) |*qm| qm.deinit(self.gpa);
        self.queued_messages.deinit(self.gpa);
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.editor.deinit(self.gpa);
        self.scroll.deinit(self.gpa);
        self.autocomplete.deinit(self.gpa);
        self.math_cache.deinit(self.gpa);
        self.approval_modal.deinit(self.gpa);
        self.model_ui.deinit();
        self.agents.deinit();
    }

    /// Sets a transient toast banner message.
    pub fn setToast(self: *ChatTuiModel, level: tui.widgets.Toast.Level, msg: []const u8) void {
        const n = @min(msg.len, self.toast_buf.len);
        @memcpy(self.toast_buf[0..n], msg[0..n]);
        self.toast_len = n;
        self.toast_level = level;
    }

    /// Appends a system notice card to the transcript.
    pub fn pushSystem(self: *ChatTuiModel, msg: []const u8) Allocator.Error!void {
        var entry: ChatEntry = .{ .role = .system };
        errdefer entry.deinit(self.gpa);
        try entry.text.appendSlice(self.gpa, msg);
        try self.entries.append(self.gpa, entry);
        self.doc_version +%= 1;
    }

    /// Stages a PNG/image preview into the Kitty graphics cache and queues its upload on `ctx.screen`.
    pub fn stageImagePreview(
        self: *ChatTuiModel,
        ctx: *tui.app.Context(CustomEvent),
        label: []const u8,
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
        _ = label;
        return slot.image_id;
    }

    /// Handles every `tui.app.AppEvent(ChatAsyncEvent)` delivered by the `std.Io` runtime.
    pub fn update(
        self: *ChatTuiModel,
        ev: tui.app.AppEvent(CustomEvent),
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        switch (ev) {
            .tick => {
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
                // Real time, not a count of ticks: a busy moment must not make the countdown late.
                const now = std.Io.Timestamp.now(ctx.io, .awake);
                const since: i64 = if (self.last_tick) |t| t.durationTo(now).toMilliseconds() else tick_ms;
                self.last_tick = now;
                if (self.approval_modal.tickCountdown(@intCast(std.math.clamp(since, 0, 60_000)))) ctx.markDirty();
                if (self.scroll.tick(self.tick_count)) ctx.markDirty();
                if (self.streaming or self.shell_running or self.telemetry.running_tasks > 0 or self.model_ui.isLoading()) {
                    self.spinner.advance();
                    ctx.markDirty();
                }
            },
            .resize => {
                self.rendered_width = 0;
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
            .key => |k| try chat_tui_keys.handleKey(self, k, ctx),
            .custom => |c| try self.handleAsyncEvent(c, ctx),
            .focus_gained, .focus_lost => {},
        }
    }

    fn handleAsyncEvent(
        self: *ChatTuiModel,
        ev: ChatAsyncEvent,
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        switch (ev) {
            .reasoning_delta => |txt| {
                defer self.gpa.free(txt);
                self.agents.recordMainDelta(.thinking, txt, false);
                const entry = try self.ensureActiveAssistant();
                try entry.appendThought(self.gpa, txt);
                self.doc_version +%= 1;
                ctx.markDirty();
            },
            .text_delta => |txt| {
                defer self.gpa.free(txt);
                self.agents.recordMainDelta(.generating, txt, false);
                const entry = try self.ensureActiveAssistant();
                try entry.appendText(self.gpa, txt);
                self.doc_version +%= 1;
                ctx.markDirty();
            },
            .tool_note => |txt| {
                defer self.gpa.free(txt);
                self.agents.recordMainDelta(.tool_call, txt, true);
                const entry = try self.ensureActiveAssistant();
                try entry.appendToolLine(self.gpa, txt);
                self.doc_version +%= 1;
                ctx.markDirty();
            },
            .steer_applied => |txt| {
                defer self.gpa.free(txt);
                if (self.pending_steer) |*ps| {
                    ps.deinit(self.gpa);
                    self.pending_steer = null;
                }
                var u_entry: ChatEntry = .{ .role = .user };
                errdefer u_entry.deinit(self.gpa);
                try u_entry.text.print(self.gpa, "↪ {s}", .{txt});
                try self.entries.append(self.gpa, u_entry);
                self.doc_version +%= 1;
                self.setToast(.success, "steer applied mid-turn");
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
                self.setToast(.warning, txt);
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
                self.agents.setTasks(tsnap);
                ctx.markDirty();
            },
            .turn_error => |msg| {
                defer self.gpa.free(msg);
                self.setToast(.err, msg);
                try self.pushSystem(msg);
                ctx.markDirty();
            },
            .image_preview => |pv| {
                defer self.gpa.free(pv.label);
                defer self.gpa.free(pv.png_bytes);
                if (ctx.caps.kitty_graphics) {
                    const kid = try self.stageImagePreview(ctx, pv.label, pv.png_bytes);
                    if (kid > 0 and self.entries.items.len > 0) {
                        const info = tui.graphics.parsePngInfo(pv.png_bytes) catch null;
                        if (info) |inf| {
                            const last = &self.entries.items[self.entries.items.len - 1];
                            try last.images.append(self.gpa, .{
                                .label = try self.gpa.dupe(u8, pv.label),
                                .image_id = kid,
                                .px_w = inf.width,
                                .px_h = inf.height,
                            });
                        }
                    }
                }
                ctx.markDirty();
            },
            .turn_finished => |was_canceled| {
                self.streaming = false;
                self.agents.finishMainTurn();
                if (self.turn_future) |*fut| {
                    fut.await(ctx.io);
                    self.turn_future = null;
                }
                if (self.pending_immediate) |*imm| {
                    var taken = imm.*;
                    self.pending_immediate = null;
                    defer taken.deinit(self.gpa);
                    try self.launchTurn(taken.text, null, taken.images, ctx);
                    ctx.markDirty();
                    return;
                }
                if (was_canceled) {
                    try self.pushSystem("[cancelled]");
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
                ctx.markDirty();
            },
            .approval_resolved => |aid| {
                defer self.gpa.free(aid);
                if (self.approval_modal.open and std.mem.eql(u8, self.approval_modal.approvalId(), aid)) {
                    self.approval_modal.close();
                    ctx.markDirty();
                }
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
                var tbuf: [64]u8 = undefined;
                if (sev.cancelled) {
                    self.setToast(.warning, "shell command cancelled");
                } else {
                    const tmsg = std.mem.print(&tbuf, "! exited {d}", .{sev.exit_code}) catch "! finished";
                    self.setToast(if (sev.exit_code == 0) .success else .warning, tmsg);
                }
                ctx.markDirty();
            },
        }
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
        const msg = std.mem.print(&buf, "reasoning: {s}", .{self.state.reasoning orelse "default"}) catch "reasoning updated";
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
            self.setToast(.info, "message empty after /queue");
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
                var tbuf: [96]u8 = undefined;
                const tmsg = std.mem.print(&tbuf, "queued ({d}) · Ctrl+X p promote · Ctrl+X s send now", .{self.queued_messages.items.len}) catch "queued";
                self.setToast(.info, tmsg);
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
        self.setToast(.info, "steer pending for next step · Ctrl+X s send now");
    }

    /// Promotes the oldest `/queue` message into live steering (`Ctrl+X p`).
    pub fn promoteQueueToSteer(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
        if (self.queued_messages.items.len == 0) {
            self.setToast(.info, "queue is empty");
            return;
        }
        const first = self.queued_messages.orderedRemove(0);
        if (self.streaming) {
            try self.enqueueSteer(first, ctx);
            self.setToast(.success, "promoted queued message -> steer · Ctrl+X s send now");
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
            self.setToast(.info, "no steer or queued message to send now");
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
                self.setToast(.warning, "interrupting turn to send now…");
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
        self.setToast(.info, "queue cleared");
    }

    /// Recalls the latest queued or steer message back into the editor for editing (`Ctrl+X e`).
    pub fn recallPendingToEditor(self: *ChatTuiModel) Allocator.Error!void {
        if (self.queued_messages.items.len > 0) {
            var last = self.queued_messages.pop().?;
            defer last.deinit(self.gpa);
            try self.editor.setText(self.gpa, last.text);
            self.setToast(.info, "recalled queued message to editor");
            return;
        }
        if (self.pending_steer) |*ps| {
            var taken = ps.*;
            self.pending_steer = null;
            defer taken.deinit(self.gpa);
            try self.editor.setText(self.gpa, taken.text);
            self.setToast(.info, "recalled steer message to editor");
            return;
        }
        self.setToast(.info, "no pending steer or queued message");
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

        // Attach pasted `[Image #N]` previews directly inside the user feed bubble.
        for (pasted_pngs) |p| {
            try user_entry.images.append(self.gpa, .{
                .image_id = p.kitty_id,
                .px_w = p.px_w,
                .px_h = p.px_h,
                .label = try self.gpa.dupe(u8, p.label),
                .png_bytes = try self.gpa.dupe(u8, p.png_bytes),
            });
        }

        // Also preview `/image <path> <prompt>` PNG directly in the user feed bubble.
        if (inline_image) |img_path| {
            if (std.Io.Dir.cwd().readFileAlloc(ctx.io, img_path, self.gpa, .limited(8 << 20))) |bytes| {
                defer self.gpa.free(bytes);
                if (tui.graphics.parsePngInfo(bytes)) |info| {
                    const id = try self.stageImagePreview(ctx, img_path, bytes);
                    try user_entry.images.append(self.gpa, .{
                        .image_id = id,
                        .px_w = info.width,
                        .px_h = info.height,
                        .label = try self.gpa.dupe(u8, img_path),
                        .png_bytes = try self.gpa.dupe(u8, bytes),
                    });
                } else |err| {
                    log.debug("inline image preview skipped: {t}", .{err});
                }
            } else |err| {
                log.debug("inline image read skipped: {t}", .{err});
            }
        }

        try self.entries.append(self.gpa, user_entry);
        try self.entries.append(self.gpa, .{ .role = .assistant });
        self.agents.beginMainTurn(content);
        self.scroll.scrollToBottom();
        self.doc_version +%= 1;

        if (!self.enable_network) return;

        const body = chat_stream.buildTurnRequestBody(self.gpa, ctx.io, self.state, content, inline_image, pasted_pngs) catch |err| switch (err) {
            error.ImageReadFailed => {
                self.setToast(.err, "failed to read image file");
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
            self.setToast(.err, "concurrency unavailable for turn stream");
            return;
        };
    }

    /// Executes an inline `!cmd` local shell command in `self.state.cwd` without calling the LLM (`#38`).
    pub fn launchLocalShell(
        self: *ChatTuiModel,
        cmd: []const u8,
        ctx: *tui.app.Context(CustomEvent),
    ) Allocator.Error!void {
        if (cmd.len == 0) {
            self.setToast(.info, "usage: !<command> (runs locally in session cwd)");
            return;
        }
        if (self.shell_running) {
            self.setToast(.warning, "shell command already running (Esc / Ctrl+C to cancel)");
            return;
        }
        if (!self.enable_network) {
            var res = try chat_shell.runLocalShellSync(self.gpa, ctx.io, self.state.cwd, cmd);
            defer res.deinit(self.gpa);
            const entry = try chat_shell.buildShellEntry(self.gpa, res.cmd, res.output, res.exit_code, res.cancelled);
            try self.entries.append(self.gpa, entry);
            self.scroll.scrollToBottom();
            self.doc_version +%= 1;
            var tbuf: [64]u8 = undefined;
            const tmsg = std.mem.print(&tbuf, "! exited {d}", .{res.exit_code}) catch "! finished";
            self.setToast(if (res.exit_code == 0) .success else .warning, tmsg);
            return;
        }
        const cwd_dup = try self.gpa.dupe(u8, self.state.cwd);
        errdefer self.gpa.free(cwd_dup);
        const cmd_dup = try self.gpa.dupe(u8, cmd);
        errdefer self.gpa.free(cmd_dup);

        self.shell_cancel.store(false, .release);
        self.shell_running = true;
        self.setToast(.info, "running local shell command…");
        self.shell_future = ctx.io.concurrent(chat_shell.runLocalShellWorker, .{
            self.gpa, ctx.io, cwd_dup, cmd_dup, &self.shell_cancel, ctx.queue,
        }) catch {
            self.gpa.free(cwd_dup);
            self.gpa.free(cmd_dup);
            self.shell_running = false;
            self.setToast(.err, "concurrency unavailable for shell command");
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
        self.streaming = false;
        self.agents.finishMainTurn();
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

    /// 2-pass responsive view rendering (`Header` + `ScrollView` + `Toast` + auto-grow `Editor` + `StatusBar` + overlays).
    pub fn view(self: *const ChatTuiModel, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
        chat_tui_view.renderView(self, surf, theme);
    }
};

/// How often the interface moves, in milliseconds.
pub const tick_ms: u32 = 80;

/// Terminal options of tau's own full-screen frontends: its colors, its ground, its reach.
pub fn termOptions(env: tui.term.TermEnv) tui.term.EnterOptions {
    const opts: tui.term.EnterOptions = .{
        .ground_dark = .{ 0x05, 0x05, 0x05 },
        .ground_light = .{ 0xEC, 0xEC, 0xE9 },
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
    if (chat_agents.loadSessionHistory(st.gpa, st.io, st.endpoint, st.session_id, st.branch, &model.entries)) |loaded| {
        if (loaded and model.entries.items.len > 0) model.doc_version +%= 1;
    } else |err| {
        log.warn("session history load skipped: {t}", .{err});
    }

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
}
