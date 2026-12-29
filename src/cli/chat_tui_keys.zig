//! Comptime keymap and keyboard event routing for the interactive `tau chat` TUI.

const std = @import("std");
const tui = @import("tui");
const slash = @import("slash.zig");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_dictate = @import("chat_dictate.zig");
const chat_films = @import("chat_films.zig");
const chat_know = @import("chat_know.zig");
const chat_lend = @import("chat_lend.zig");
const chat_look = @import("chat_look.zig");
const chat_models_space = @import("chat_models_space.zig");
const chat_perms = @import("chat_perms.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_shelf = @import("chat_shelf.zig");
const chat_spaces = @import("chat_spaces.zig");
const chat_start = @import("chat_start.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Passage = tui.widgets.passages.Passage;
const Passages = tui.widgets.passages.Passages;

/// A user prompt + optional pasted PNG attachments waiting in steer or queue.
pub const QueuedMessage = struct {
    text: []u8,
    /// Which of the text was dictated.
    spoken: []Passage = &.{},
    images: []chat_stream.PastedImageCopy = &.{},

    /// Releases owned text and PNG copies.
    pub fn deinit(self: *QueuedMessage, gpa: Allocator) void {
        gpa.free(self.text);
        gpa.free(self.spoken);
        for (self.images) |*img| img.deinit(gpa);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// Result of scanning a submitted prompt for an inline `/queue` directive.
pub const QueueDirective = struct {
    is_queue: bool,
    cleaned: []u8,
};

/// Detects a standalone `/queue` token anywhere in `raw` and returns the cleaned prompt text.
/// The passages `spoken` of `raw` become those of that text.
pub fn extractQueueDirective(gpa: Allocator, raw: []const u8, spoken: *Passages) Allocator.Error!QueueDirective {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var found = false;
    var i: usize = 0;
    while (i < raw.len) {
        if (std.mem.startsWith(u8, raw[i..], "/queue")) {
            const before_ok = i == 0 or raw[i - 1] == ' ' or raw[i - 1] == '\t' or raw[i - 1] == '\n';
            const after_idx = i + "/queue".len;
            const after_ok = after_idx == raw.len or raw[after_idx] == ' ' or raw[after_idx] == '\t' or raw[after_idx] == '\n' or raw[after_idx] == '\r';
            if (before_ok and after_ok) {
                found = true;
                i = after_idx;
                const from = after_idx - "/queue".len;
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
                spoken.cut(out.items.len, out.items.len + i - from);
                continue;
            }
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len > 0) spoken.window(@intFromPtr(trimmed.ptr) - @intFromPtr(out.items.ptr), trimmed.len);
    const dup = try gpa.dupe(u8, trimmed);
    out.deinit(gpa);
    return .{ .is_queue = found, .cleaned = dup };
}

/// Every command, with its key on the right so that one learns it.
pub const palette_commands = [_]tui.widgets.command_palette.PaletteItem{
    .{ .id = "start_thread", .label = "Chat", .description = "back to the thread", .keybind = "F1" },
    .{ .id = "start_picture", .label = "Imagine", .description = "say what to draw, watch it appear", .keybind = "F2" },
    .{ .id = "open_sessions", .label = "Sessions", .description = "find an old one, open it", .keybind = "F3" },
    .{ .id = "session_pin", .label = "Pin a session", .description = "keeps it first, or lets it go", .keybind = "F3 ctrl+f" },
    .{ .id = "session_name", .label = "Rename a session", .keybind = "F3 ctrl+r" },
    .{ .id = "session_away", .label = "Archive a session", .description = "ctrl+z brings it back", .keybind = "F3 ctrl+a" },
    .{ .id = "sessions_old", .label = "Archived sessions", .description = "see them, take one out", .keybind = "F3 tab" },
    .{ .id = "session_delete", .label = "Delete a session", .description = "for good, asks first", .keybind = "F3 ctrl+d" },
    .{ .id = "open_models", .label = "Models", .description = "load one, see who is on the card", .keybind = "F4" },
    .{ .id = "open_usage", .label = "Usage", .description = "tokens, card, memory, speed", .keybind = "F5" },
    .{ .id = "open_knowledge", .label = "Knowledge", .description = "what tau knows, what it proposes", .keybind = "F6" },
    .{ .id = "start_new", .label = "New", .description = "an empty thread, or picture in Imagine", .keybind = "F7" },
    .{ .id = "talk", .label = "Talk", .description = "tau hears you and answers aloud", .keybind = "ctrl+o" },
    .{ .id = "dictate", .label = "Dictate", .description = "hold space, or this key, and speak", .keybind = "ctrl+n" },
    .{ .id = "toggle_thoughts", .label = "Open the steps", .description = "thoughts, commands, results", .keybind = "ctrl+t" },
    .{ .id = "toggle_agents", .label = "Agents", .description = "watch them, talk to them", .keybind = "alt+a" },
    .{ .id = "pick_picture", .label = "Pictures", .description = "go to them, see one large", .keybind = "alt+i" },
    .{ .id = "behaviour", .label = "How tau behaves", .description = "tools, servers, folder, for this thread", .keybind = "tab" },
    .{ .id = "cycle_reasoning", .label = "How much it thinks", .description = "low, medium, high, off", .keybind = "alt+r" },
    .{ .id = "cycle_guard", .label = "Who decides", .description = "ask, a judge, strict, nobody", .keybind = "ctrl+x g" },
    .{ .id = "toggle_afk", .label = "I am away", .description = "refuses instead of asking", .keybind = "/afk" },
    .{ .id = "inspect_perms", .label = "Permissions", .description = "what was allowed, and where", .keybind = "/perms" },
    .{ .id = "send_now", .label = "Say it now", .description = "stops tau and sends what waits", .keybind = "ctrl+x s" },
    .{ .id = "promote_queue", .label = "Say it at the next step", .description = "instead of after the answer", .keybind = "ctrl+x p" },
    .{ .id = "recall_pending", .label = "Edit what waits", .keybind = "ctrl+x e" },
    .{ .id = "own_editor", .label = "Write in your editor", .description = "the line, in $EDITOR or vim", .keybind = "ctrl+x v" },
    .{ .id = "clear_queue", .label = "Drop what waits", .keybind = "ctrl+x q" },
    .{ .id = "cancel_turn", .label = "Stop tau", .keybind = "esc" },
    .{ .id = "copy_code", .label = "Copy the last code", .keybind = "ctrl+x c" },
    .{ .id = "paste_clip", .label = "Paste", .description = "text or picture", .keybind = "ctrl+v" },
    .{ .id = "fork_branch", .label = "Branch off here", .keybind = "/fork" },
    .{ .id = "compact_ctx", .label = "Make the thread shorter", .description = "sums it up, frees the memory", .keybind = "/compact" },
    .{ .id = "loop_status", .label = "Loop", .description = "where the running goal is", .keybind = "/loop status" },
    .{ .id = "loop_stop", .label = "Stop the loop", .keybind = "/loop stop" },
    .{ .id = "list_crons", .label = "Timers", .description = "what this session does by itself", .keybind = "/cron" },
    .{ .id = "inspect_void", .label = "Scratch space", .description = "files and variables in /void", .keybind = "/void" },
    .{ .id = "guard_auto", .label = "Let a judge decide", .keybind = "/guard auto" },
    .{ .id = "cycle_math", .label = "How formulas look", .description = "picture, text, source", .keybind = "alt+m" },
};

/// What follows ctrl+x.
pub const leader_keys = [_][2][]const u8{
    .{ "s", "say it now" },
    .{ "p", "say it at the next step" },
    .{ "e", "edit what waits" },
    .{ "v", "write in your editor" },
    .{ "q", "drop what waits" },
    .{ "k", "stop tau" },
    .{ "c", "copy the last code" },
    .{ "n", "a new thread" },
    .{ "a", "agents" },
    .{ "o", "sessions" },
    .{ "i", "start a picture" },
    .{ "l", "models" },
    .{ "u", "usage" },
    .{ "w", "what tau knows" },
    .{ "t", "open the steps" },
    .{ "r", "how much it thinks" },
    .{ "g", "who decides" },
    .{ "m", "how formulas look" },
    .{ ":", "everything" },
};

/// Chat TUI keyboard actions compiled at `comptime` via `tui.keymap.Keymap`.
pub const ChatAction = enum {
    cancel_or_quit,
    quit_if_empty,
    escape,
    repaint,
    paste_clipboard,
    dictate,
    talk,
    toggle_thoughts,
    toggle_agents,
    pick_picture,
    cycle_math_mode,
    cycle_guard,
    cycle_reasoning,
    scroll_page_up,
    scroll_page_down,
    scroll_top,
    scroll_bottom,
};

/// Comptime-verified keymap and auto-generated footer legend for `tau chat`.
pub const chat_keys = tui.keymap.Keymap(ChatAction, &.{
    .{ .chord = "ctrl+c", .action = .cancel_or_quit, .label = "Cancel/Quit" },
    .{ .chord = "ctrl+d", .action = .quit_if_empty },
    .{ .chord = "esc", .action = .escape },
    .{ .chord = "ctrl+l", .action = .repaint },
    .{ .chord = "ctrl+v", .action = .paste_clipboard, .label = "Paste Img" },
    .{ .chord = "ctrl+o", .action = .talk, .label = "Talk" },
    .{ .chord = "ctrl+n", .action = .dictate, .label = "Dictate" },
    .{ .chord = "ctrl+t", .action = .toggle_thoughts, .label = "Thoughts" },
    .{ .chord = "alt+a", .action = .toggle_agents, .label = "Agents" },
    .{ .chord = "alt+i", .action = .pick_picture, .label = "Pictures" },
    .{ .chord = "alt+m", .action = .cycle_math_mode, .label = "Math" },
    .{ .chord = "shift+tab", .action = .cycle_guard, .label = "Guard" },
    .{ .chord = "alt+r", .action = .cycle_reasoning, .label = "Think" },
    .{ .chord = "page_up", .action = .scroll_page_up, .label = "Scroll" },
    .{ .chord = "page_down", .action = .scroll_page_down },
    .{ .chord = "ctrl+home", .action = .scroll_top },
    .{ .chord = "ctrl+end", .action = .scroll_bottom },
});

/// Routes a keyboard event through modals, agent inspector, global keymap, autocomplete, and editor.
pub fn handleKey(
    self: *chat_tui.ChatTuiModel,
    k: tui.input.KeyEvent,
    ctx: *tui.app.Context(chat_tui.ChatAsyncEvent),
) Allocator.Error!void {
    if (chat_look.handleKey(self, k, ctx)) return;
    if (try chat_dictate.first(self, k, ctx)) return;
    if (self.talking.isOn() and try chat_talk.handleKey(self, k, ctx)) return;
    if (k.kind == .release) return;

    if (chat_films.endByKey(self)) return ctx.markDirty();

    if (try chat_spaces.handleKey(self, k, ctx)) return;

    // 0. Interactive Shell Elevation Approval Modal (`1..5` + inline deny reason) takes absolute priority.
    if (self.approval_modal.open) {
        const apr_id_copy = try self.gpa.dupe(u8, self.approval_modal.approvalId());
        defer self.gpa.free(apr_id_copy);
        switch (self.approval_modal.handleKey(k)) {
            .none => {},
            .consumed => {
                ctx.markDirty();
                return;
            },
            .submit => |sub| {
                if (self.enable_network) {
                    const sid = self.gpa.dupe(u8, self.state.session_id) catch null;
                    const aid = self.gpa.dupe(u8, apr_id_copy) catch null;
                    const dec = self.gpa.dupe(u8, sub.decision) catch null;
                    const rsn = self.gpa.dupe(u8, sub.reason) catch null;
                    if (sid != null and aid != null and dec != null and rsn != null) {
                        ctx.spawn(chat_perms.postApprovalAsync, .{
                            self.gpa, ctx.io, self.state.endpoint, sid.?, aid.?, dec.?, rsn.?,
                        }) catch {
                            self.gpa.free(sid.?);
                            self.gpa.free(aid.?);
                            self.gpa.free(dec.?);
                            self.gpa.free(rsn.?);
                        };
                    } else {
                        if (sid) |p| self.gpa.free(p);
                        if (aid) |p| self.gpa.free(p);
                        if (dec) |p| self.gpa.free(p);
                        if (rsn) |p| self.gpa.free(p);
                    }
                }
                self.hear(if (std.mem.eql(u8, sub.decision, "deny")) .refuse else .press);
                self.setToast(if (std.mem.eql(u8, sub.decision, "deny")) .warning else .success, chat_perms.decisionLabel(sub.decision));
                ctx.markDirty();
                return;
            },
        }
    }

    // 1. VS Code-style Command Palette (`Ctrl+P` / `Alt+P` / `Ctrl+Shift+P`) has top priority when open.
    const is_palette_key = k.code == .char and (k.code.char == 'p' or k.code.char == 'P') and
        ((k.mods.ctrl and !k.mods.alt) or (k.mods.alt and !k.mods.ctrl and !k.mods.shift));
    if (is_palette_key) {
        self.leader_pending = false;
        self.menu.open = false;
        if (self.palette.open) {
            self.palette.close();
        } else {
            self.openCommandPalette();
        }
        ctx.markDirty();
        return;
    }
    if (self.palette.open) {
        switch (self.palette.handleKey(k)) {
            .ignored => {},
            .updated, .dismissed => ctx.markDirty(),
            .execute => |cmd_id| {
                try executePaletteCommand(self, cmd_id, ctx);
                ctx.markDirty();
            },
        }
        return;
    }

    // 2. tmux-style leader chord (`Ctrl+X` followed by action key).
    if (self.leader_pending) {
        self.leader_pending = false;
        try handleLeaderSecondKey(self, k, ctx);
        ctx.markDirty();
        return;
    }
    if (k.code == .char and k.mods.ctrl and !k.mods.alt and !k.mods.shift and (k.code.char == 'x' or k.code.char == 'X')) {
        self.leader_pending = true;
        self.menu.open = false;
        ctx.markDirty();
        return;
    }

    if (k.isCtrlC() and chat_spaces.isOver(self)) {
        chat_spaces.close(self);
        ctx.markDirty();
        return;
    }

    // 3. The models take every key while they are open.
    if (chat_models_space.handleKey(self, k, ctx)) return;

    // 4. The list of the sessions, then the start screen.
    if (try chat_sessions.handleKey(self, k, ctx)) return;
    if (try chat_know.handleKey(self, k, ctx)) return;

    // While the `/usage` modal popup is open, Esc/Enter/q dismisses it and `r` refreshes.
    if (self.usage_modal_open) {
        if (k.code == .escape or k.code == .enter or
            (k.code == .char and !k.mods.ctrl and !k.mods.alt and (k.code.char == 'q' or k.code.char == 'Q')))
        {
            self.usage_modal_open = false;
            ctx.markDirty();
            return;
        }
        if (k.code == .char and !k.mods.ctrl and !k.mods.alt and (k.code.char == 'r' or k.code.char == 'R')) {
            self.askCard(ctx);
            ctx.markDirty();
            return;
        }
        return;
    }

    // When the Agent Inspector panel is open and focused, route navigation/steer/cancel keys to it.
    if (self.agents.open and self.agents.focused and !k.isCtrlC() and chat_keys.match(k) != .toggle_agents) {
        switch (self.agents.handleKey(
            k,
            self.streaming,
            self.gpa,
            ctx.io,
            self.state.endpoint,
            self.state.session_id,
            self.enable_network,
            ctx.tasks,
            ctx.queue,
        )) {
            .unhandled => {},
            .consumed => {
                ctx.markDirty();
                return;
            },
            .toggle_focus => {
                self.agents.focused = false;
                ctx.markDirty();
                return;
            },
            .toast_steered => {
                self.setToast(.success, "It will hear it at its next step");
                ctx.markDirty();
                return;
            },
            .toast_cancelled => {
                self.setToast(.warning, "Stopping it");
                ctx.markDirty();
                return;
            },
            .toast_cannot_target_main => {
                self.setToast(.info, "This one is tau itself, talk to it below");
                ctx.markDirty();
                return;
            },
        }
    }

    if (try chat_start.handleKey(self, k, ctx)) return;

    // Global comptime keymap actions first.
    if (chat_keys.match(k)) |act| {
        switch (act) {
            .cancel_or_quit => {
                if (self.shell_running) {
                    self.cancelActiveShell(ctx.io);
                    self.setToast(.warning, "Stopped");
                    ctx.markDirty();
                } else if (self.streaming) {
                    self.cancelActiveTurn(ctx.io, true);
                    ctx.markDirty();
                } else {
                    ctx.quit();
                }
                return;
            },
            .quit_if_empty => {
                if (self.editor.slice().len == 0) ctx.quit();
                return;
            },
            .escape => {
                if (self.autocomplete_open) {
                    self.autocomplete_open = false;
                    ctx.markDirty();
                } else if (self.shell_running) {
                    self.cancelActiveShell(ctx.io);
                    self.setToast(.warning, "Stopped");
                    ctx.markDirty();
                } else if (self.streaming) {
                    self.cancelActiveTurn(ctx.io, true);
                    ctx.markDirty();
                }
                return;
            },
            .repaint => {
                ctx.invalidate();
                return;
            },
            .paste_clipboard => {
                const res = try self.editor.pasteFromClipboard(self.gpa, ctx.io);
                if (res == .changed) {
                    try self.ensureActivePopoverUploaded(ctx);
                    try self.refreshAutocomplete();
                    ctx.markDirty();
                } else {
                    self.setToast(.info, "There is nothing to paste");
                    ctx.markDirty();
                }
                return;
            },
            .dictate => return chat_dictate.toggle(self, ctx),
            .talk => return chat_talk.toggle(self, ctx),
            .toggle_thoughts => {
                self.state.show_thoughts = !self.state.show_thoughts;
                self.doc_version +%= 1;
                ctx.markDirty();
                return;
            },
            .pick_picture => {
                chat_look.pick(self);
                ctx.markDirty();
                return;
            },
            .toggle_agents => {
                self.toggleAgentsPanel(ctx);
                ctx.markDirty();
                return;
            },
            .cycle_math_mode => {
                self.math_mode = self.math_mode.next();
                self.math_cache.overrides.clear();
                self.doc_version +%= 1;
                self.setToast(.info, self.math_mode.label());
                ctx.markDirty();
                return;
            },
            .cycle_guard => {
                const next_g = self.sandbox_badge.nextGuardMode();
                try chat_agents.handleSlashTui(self, .{ .guard = next_g }, ctx);
                ctx.markDirty();
                return;
            },
            .cycle_reasoning => {
                try self.cycleReasoning();
                ctx.markDirty();
                return;
            },
            .scroll_page_up => {
                self.scroll.scrollUp(@max(@as(usize, 4), self.scroll.last_viewport_rows / 2));
                ctx.markDirty();
                return;
            },
            .scroll_page_down => {
                self.scroll.scrollDown(@max(@as(usize, 4), self.scroll.last_viewport_rows / 2));
                ctx.markDirty();
                return;
            },
            .scroll_top => {
                self.scroll.scrollToTop();
                ctx.markDirty();
                return;
            },
            .scroll_bottom => {
                self.scroll.scrollToBottom();
                ctx.markDirty();
                return;
            },
        }
    }

    // Autocomplete popup navigation when open.
    if (self.autocomplete_open and self.autocomplete.matchCount() > 0) {
        if (k.code == .up) {
            self.autocomplete.moveUp();
            ctx.markDirty();
            return;
        }
        if (k.code == .down) {
            self.autocomplete.moveDown();
            ctx.markDirty();
            return;
        }
        if (k.code == .tab) {
            if (self.autocomplete.selected()) |sel| {
                try self.editor.setText(self.gpa, sel.label);
                self.autocomplete_open = false;
                ctx.markDirty();
            }
            return;
        }
    }

    // Tab switches keyboard focus to the open Agent Inspector when autocomplete is closed.
    if (k.code == .tab and !k.mods.shift and self.agents.open and !self.autocomplete_open) {
        self.agents.focused = true;
        ctx.markDirty();
        return;
    }

    if (try chat_dictate.hold(self, k, ctx)) return;
    const outcome = try self.editor.handleKey(self.gpa, k);
    switch (outcome) {
        .ignored => {},
        .changed => {
            self.toast_len = 0;
            try self.ensureActivePopoverUploaded(ctx);
            try self.refreshAutocomplete();
            ctx.markDirty();
        },
        .submit => {
            if (self.autocomplete_open and self.autocomplete.matchCount() > 0) {
                if (self.autocomplete.selected()) |sel| {
                    const cur = std.mem.trim(u8, self.editor.slice(), " \t");
                    if (!std.mem.eql(u8, cur, std.mem.trim(u8, sel.label, " \t"))) {
                        try self.editor.setText(self.gpa, sel.label);
                        if (std.mem.endsWith(u8, sel.label, " ")) {
                            self.autocomplete_open = false;
                            ctx.markDirty();
                            return;
                        }
                    }
                }
            }
            self.autocomplete_open = false;
            try self.submitComposer(ctx);
            ctx.markDirty();
        },
    }
}

fn handleLeaderSecondKey(
    self: *chat_tui.ChatTuiModel,
    k: tui.input.KeyEvent,
    ctx: *tui.app.Context(chat_tui.ChatAsyncEvent),
) Allocator.Error!void {
    if (k.code != .char) return;
    const ch = std.ascii.toLower(@as(u8, @truncate(k.code.char)));
    switch (ch) {
        'c' => try executePaletteCommand(self, "copy_code", ctx),
        's' => try self.sendSteerNow(ctx),
        'p' => try self.promoteQueueToSteer(ctx),
        'v' => try executePaletteCommand(self, "own_editor", ctx),
        'q' => self.clearQueue(),
        'e' => try self.recallPendingToEditor(),
        'k' => {
            if (self.streaming) {
                self.cancelActiveTurn(ctx.io, true);
            } else {
                self.setToast(.info, "tau is not working");
            }
        },
        'a' => self.toggleAgentsPanel(ctx),
        'n' => try chat_spaces.startNew(self, ctx),
        'o' => try executePaletteCommand(self, "open_sessions", ctx),
        'i' => try executePaletteCommand(self, "start_picture", ctx),
        'l' => try executePaletteCommand(self, "open_models", ctx),
        'u' => try executePaletteCommand(self, "open_usage", ctx),
        'w' => try executePaletteCommand(self, "open_knowledge", ctx),
        't' => try executePaletteCommand(self, "toggle_thoughts", ctx),
        'g' => try executePaletteCommand(self, "cycle_guard", ctx),
        'r' => try self.cycleReasoning(),
        'm' => try executePaletteCommand(self, "cycle_math", ctx),
        ':', ' ' => self.openCommandPalette(),
        else => self.setToast(.info, "No such key, ctrl+p shows everything"),
    }
}

/// What the commands of the sessions are in their list, with ctrl.
const session_ids = std.StaticStringMap(u21).initComptime(.{
    .{ "session_pin", 'f' },
    .{ "session_name", 'r' },
    .{ "session_away", 'a' },
    .{ "session_delete", 'd' },
});

const space_ids: std.StaticStringMap(chat_spaces.Space) = .initComptime(.{
    .{ "start_thread", .chat },
    .{ "start_picture", .imagine },
    .{ "open_sessions", .sessions },
    .{ "open_models", .models },
    .{ "open_usage", .usage },
    .{ "open_knowledge", .knowledge },
});

/// Executes one Command Palette action ID.
pub fn executePaletteCommand(
    self: *chat_tui.ChatTuiModel,
    cmd_id: []const u8,
    ctx: *tui.app.Context(chat_tui.ChatAsyncEvent),
) Allocator.Error!void {
    if (std.mem.eql(u8, cmd_id, "send_now")) {
        try self.sendSteerNow(ctx);
    } else if (std.mem.eql(u8, cmd_id, "promote_queue")) {
        try self.promoteQueueToSteer(ctx);
    } else if (std.mem.eql(u8, cmd_id, "clear_queue")) {
        self.clearQueue();
    } else if (std.mem.eql(u8, cmd_id, "own_editor")) {
        if (chat_spaces.isOver(self) or self.talking.isOn() or self.dictate.isOn()) self.setToast(.info, "There is no line to write here") else try chat_lend.editLine(self, ctx);
    } else if (std.mem.eql(u8, cmd_id, "recall_pending")) {
        try self.recallPendingToEditor();
    } else if (std.mem.eql(u8, cmd_id, "cancel_turn")) {
        if (self.streaming) {
            self.cancelActiveTurn(ctx.io, true);
        }
    } else if (std.mem.eql(u8, cmd_id, "behaviour")) {
        if (!self.state.draws or chat_start.isShown(self)) self.picked = .{ .choice = 0 };
    } else if (std.mem.eql(u8, cmd_id, "pick_picture")) {
        chat_look.pick(self);
    } else if (std.mem.eql(u8, cmd_id, "toggle_agents")) {
        self.toggleAgentsPanel(ctx);
    } else if (std.mem.eql(u8, cmd_id, "start_new")) {
        try chat_spaces.startNew(self, ctx);
    } else if (std.mem.eql(u8, cmd_id, "sessions_old")) {
        try chat_shelf.openArchive(self, ctx);
    } else if (session_ids.get(cmd_id)) |letter| {
        try chat_shelf.command(self, letter, ctx);
    } else if (space_ids.get(cmd_id)) |space| {
        try chat_spaces.open(self, space, ctx);
    } else if (std.mem.eql(u8, cmd_id, "loop_status")) {
        try chat_agents.handleSlashTui(self, .{ .loop = "status" }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "loop_stop")) {
        try chat_agents.handleSlashTui(self, .{ .loop = "stop" }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "list_crons")) {
        try chat_agents.handleSlashTui(self, .{ .cron = null }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "inspect_void")) {
        try chat_agents.handleSlashTui(self, .{ .void_cmd = null }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "inspect_perms")) {
        try chat_agents.handleSlashTui(self, .{ .perms = null }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "toggle_afk")) {
        try chat_agents.handleSlashTui(self, .{ .afk = null }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "cycle_guard")) {
        const next_g = self.sandbox_badge.nextGuardMode();
        try chat_agents.handleSlashTui(self, .{ .guard = next_g }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "guard_auto")) {
        try chat_agents.handleSlashTui(self, .{ .guard = "auto" }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "toggle_thoughts")) {
        self.state.show_thoughts = !self.state.show_thoughts;
        self.doc_version +%= 1;
    } else if (std.mem.eql(u8, cmd_id, "cycle_reasoning")) {
        try self.cycleReasoning();
    } else if (std.mem.eql(u8, cmd_id, "cycle_math")) {
        self.math_mode = self.math_mode.next();
        self.math_cache.overrides.clear();
        self.doc_version +%= 1;
        self.setToast(.info, self.math_mode.label());
    } else if (std.mem.eql(u8, cmd_id, "fork_branch")) {
        try chat_agents.handleSlashTui(self, .{ .fork = null }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "compact_ctx")) {
        try chat_agents.handleSlashTui(self, .{ .compact = null }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "talk")) {
        try chat_talk.toggle(self, ctx);
    } else if (std.mem.eql(u8, cmd_id, "dictate")) {
        try chat_dictate.toggle(self, ctx);
    } else if (std.mem.eql(u8, cmd_id, "paste_clip")) {
        const res = try self.editor.pasteFromClipboard(self.gpa, ctx.io);
        if (res == .changed) {
            try self.ensureActivePopoverUploaded(ctx);
        }
    } else if (std.mem.eql(u8, cmd_id, "copy_code")) {
        if (self.scroll.latestCodeBlock()) |code| {
            try ctx.screen.queueOsc52Copy(code);
            _ = self.editor.clipboard_provider.writeText(ctx.io, code);
            var line_cnt: usize = 1;
            for (code) |b| {
                if (b == '\n') line_cnt += 1;
            }
            var tbuf: [64]u8 = undefined;
            const tmsg = std.mem.print(&tbuf, "Copied, {d} lines", .{line_cnt}) catch "Copied";
            self.setToast(.success, tmsg);
        } else {
            self.setToast(.info, "No code in this thread");
        }
    } else {
        _ = slash;
    }
}
