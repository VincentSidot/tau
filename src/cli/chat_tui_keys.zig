//! Comptime keymap and keyboard event routing for the interactive `tau chat` TUI.

const std = @import("std");
const tui = @import("tui");
const slash = @import("slash.zig");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_perms = @import("chat_perms.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

/// A user prompt + optional pasted PNG attachments waiting in steer or queue.
pub const QueuedMessage = struct {
    text: []u8,
    images: []chat_stream.PastedImageCopy = &.{},

    /// Releases owned text and PNG copies.
    pub fn deinit(self: *QueuedMessage, gpa: Allocator) void {
        gpa.free(self.text);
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
pub fn extractQueueDirective(gpa: Allocator, raw: []const u8) Allocator.Error!QueueDirective {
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
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
                continue;
            }
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    const dup = try gpa.dupe(u8, trimmed);
    out.deinit(gpa);
    return .{ .is_queue = found, .cleaned = dup };
}

/// Searchable Command Palette catalog (displays shortcuts on the right to teach chords).
pub const palette_commands = [_]tui.widgets.command_palette.PaletteItem{
    .{ .id = "send_now", .label = "Send steer message now", .description = "Interrupt active turn and send immediately", .keybind = "Ctrl+X s" },
    .{ .id = "promote_queue", .label = "Promote queued message to steer", .description = "Move oldest /queue item into live steering", .keybind = "Ctrl+X p" },
    .{ .id = "clear_queue", .label = "Clear queued messages", .description = "Drop all pending /queue prompts", .keybind = "Ctrl+X q" },
    .{ .id = "recall_pending", .label = "Edit queued or steer message", .description = "Recall pending prompt back into composer", .keybind = "Ctrl+X e" },
    .{ .id = "cancel_turn", .label = "Cancel active turn", .description = "Stop current generation/prefill", .keybind = "Esc / Ctrl+X k" },
    .{ .id = "toggle_agents", .label = "Toggle Agent Inspector", .description = "Inspect live sub-agents & steering", .keybind = "Alt+A / Ctrl+X a" },
    .{ .id = "open_usage", .label = "Session usage & VRAM telemetry", .description = "Open live token, cache, and VRAM modal", .keybind = "/usage / Ctrl+X u" },
    .{ .id = "open_models", .label = "Switch or unload LLM model", .description = "List Neutrino presets, hot-swap, or unload VRAM", .keybind = "/model / Ctrl+X l" },
    .{ .id = "loop_status", .label = "Inspect /loop goal status", .description = "Show active /loop iteration, notes & verify state", .keybind = "/loop status" },
    .{ .id = "loop_stop", .label = "Stop active /loop", .description = "Gracefully halt running autonomous goal loop", .keybind = "/loop stop" },
    .{ .id = "list_crons", .label = "List session cron jobs", .description = "Inspect programmable persistent cron/* jobs", .keybind = "/cron" },
    .{ .id = "inspect_void", .label = "Inspect /void/ workspace", .description = "Show RAM scratch files, scripts, and groups", .keybind = "/void" },
    .{ .id = "inspect_perms", .label = "Inspect sandbox permissions", .description = "Show 3-scope grants, guard policy & AFK state", .keybind = "/perms" },
    .{ .id = "toggle_afk", .label = "Toggle AFK mode", .description = "Auto-deny interactive elevations while away", .keybind = "/afk" },
    .{ .id = "cycle_guard", .label = "Cycle permission guard mode", .description = "Switch ask / auto / strict / disabled", .keybind = "Shift+Tab / Ctrl+X g" },
    .{ .id = "guard_auto", .label = "Set guard mode: auto (judge)", .description = "Use neutrino POST /v1/judge for elevations", .keybind = "/guard auto" },
    .{ .id = "toggle_thoughts", .label = "Toggle model thoughts", .description = "Show or collapse reasoning blocks", .keybind = "Ctrl+T / Ctrl+X t" },
    .{ .id = "cycle_reasoning", .label = "Cycle reasoning effort", .description = "Switch default / low / medium / high / off", .keybind = "Alt+R / Ctrl+X r" },
    .{ .id = "cycle_math", .label = "Cycle math render mode", .description = "Switch PNG HD / Unicode 2D / LaTeX raw", .keybind = "Alt+M / Ctrl+X m" },
    .{ .id = "fork_branch", .label = "Fork session branch", .description = "Create a CoW branch from current head", .keybind = "/fork" },
    .{ .id = "compact_ctx", .label = "Compact session context", .description = "Summarize context & reclaim KV cache", .keybind = "/compact" },
    .{ .id = "paste_clip", .label = "Paste clipboard (image or text)", .description = "Attach PNG or long text chip", .keybind = "Ctrl+V" },
    .{ .id = "copy_code", .label = "Copy latest code block", .description = "Copy raw un-wrapped latest fenced code block", .keybind = "Ctrl+X c" },
};

/// Chat TUI keyboard actions compiled at `comptime` via `tui.keymap.Keymap`.
pub const ChatAction = enum {
    cancel_or_quit,
    quit_if_empty,
    escape,
    repaint,
    paste_clipboard,
    toggle_thoughts,
    toggle_agents,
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
    .{ .chord = "ctrl+t", .action = .toggle_thoughts, .label = "Thoughts" },
    .{ .chord = "alt+a", .action = .toggle_agents, .label = "Agents" },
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
    if (k.kind == .release) return;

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
                self.setToast(if (std.mem.eql(u8, sub.decision, "deny")) .warning else .success, chat_perms.decisionLabel(sub.decision));
                ctx.markDirty();
                return;
            },
        }
    }

    // 0b. Interactive `/model` picker modal takes priority when open.
    if (self.model_ui.handleKey(self, k, ctx)) return;

    // 1. VS Code-style Command Palette (`Ctrl+P` / `Alt+P` / `Ctrl+Shift+P`) has top priority when open.
    const is_palette_key = k.code == .char and (k.code.char == 'p' or k.code.char == 'P') and
        ((k.mods.ctrl and !k.mods.alt) or (k.mods.alt and !k.mods.ctrl and !k.mods.shift));
    if (is_palette_key) {
        self.leader_pending = false;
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
        self.setToast(.info, "^X: c copy-code · s send-now · p promote · q clear · e edit · a agents · l model · u usage · : palette");
        ctx.markDirty();
        return;
    }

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
            if (self.enable_network) {
                ctx.spawn(chat_stream.fetchTelemetryAsync, .{
                    self.gpa, ctx.io, self.state.endpoint, ctx.queue,
                }) catch |err| {
                    log.debug("async telemetry refresh skipped: {t}", .{err});
                };
            }
            ctx.markDirty();
            return;
        }
        if (!k.isCtrlC()) return;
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
                self.setToast(.success, "steer message queued to agent");
                ctx.markDirty();
                return;
            },
            .toast_cancelled => {
                self.setToast(.warning, "cancel requested for agent");
                ctx.markDirty();
                return;
            },
            .toast_cannot_target_main => {
                self.setToast(.info, "select a sub-agent (t-N) to steer/cancel");
                ctx.markDirty();
                return;
            },
        }
    }

    // Global comptime keymap actions first.
    if (chat_keys.match(k)) |act| {
        switch (act) {
            .cancel_or_quit => {
                if (self.shell_running) {
                    self.cancelActiveShell(ctx.io);
                    self.setToast(.warning, "shell command cancelled");
                    ctx.markDirty();
                } else if (self.streaming) {
                    self.cancelActiveTurn(ctx.io, true);
                    self.setToast(.warning, "turn cancelled");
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
                    self.setToast(.warning, "shell command cancelled");
                    ctx.markDirty();
                } else if (self.streaming) {
                    self.cancelActiveTurn(ctx.io, true);
                    self.setToast(.warning, "turn cancelled");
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
                    self.setToast(.success, "pasted from clipboard");
                    try self.refreshAutocomplete();
                    ctx.markDirty();
                } else {
                    self.setToast(.info, "clipboard empty");
                    ctx.markDirty();
                }
                return;
            },
            .toggle_thoughts => {
                self.state.show_thoughts = !self.state.show_thoughts;
                self.doc_version +%= 1;
                self.setToast(.info, if (self.state.show_thoughts) "thoughts: on" else "thoughts: off");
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
    if (k.code == .escape) {
        self.toast_len = 0;
        return;
    }
    if (k.code != .char) {
        self.setToast(.info, "chord cancelled");
        return;
    }
    const ch = std.ascii.toLower(@as(u8, @truncate(k.code.char)));
    switch (ch) {
        'c' => try executePaletteCommand(self, "copy_code", ctx),
        's' => try self.sendSteerNow(ctx),
        'p' => try self.promoteQueueToSteer(ctx),
        'q' => self.clearQueue(),
        'e' => try self.recallPendingToEditor(),
        'k' => {
            if (self.streaming) {
                self.cancelActiveTurn(ctx.io, true);
                self.setToast(.warning, "turn cancelled");
            } else {
                self.setToast(.info, "no active turn");
            }
        },
        'a' => self.toggleAgentsPanel(ctx),
        'l' => try executePaletteCommand(self, "open_models", ctx),
        'u' => try executePaletteCommand(self, "open_usage", ctx),
        't' => try executePaletteCommand(self, "toggle_thoughts", ctx),
        'g' => try executePaletteCommand(self, "cycle_guard", ctx),
        'r' => try self.cycleReasoning(),
        'm' => try executePaletteCommand(self, "cycle_math", ctx),
        ':', ' ' => self.openCommandPalette(),
        else => self.setToast(.info, "unknown ^X chord (press Ctrl+P for commands)"),
    }
}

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
    } else if (std.mem.eql(u8, cmd_id, "recall_pending")) {
        try self.recallPendingToEditor();
    } else if (std.mem.eql(u8, cmd_id, "cancel_turn")) {
        if (self.streaming) {
            self.cancelActiveTurn(ctx.io, true);
            self.setToast(.warning, "turn cancelled");
        }
    } else if (std.mem.eql(u8, cmd_id, "toggle_agents")) {
        self.toggleAgentsPanel(ctx);
    } else if (std.mem.eql(u8, cmd_id, "open_usage")) {
        try chat_agents.handleSlashTui(self, .{ .usage = {} }, ctx);
    } else if (std.mem.eql(u8, cmd_id, "open_models")) {
        try chat_agents.handleSlashTui(self, .{ .model = null }, ctx);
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
        self.setToast(.info, if (self.state.show_thoughts) "thoughts: on" else "thoughts: off");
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
    } else if (std.mem.eql(u8, cmd_id, "paste_clip")) {
        const res = try self.editor.pasteFromClipboard(self.gpa, ctx.io);
        if (res == .changed) {
            try self.ensureActivePopoverUploaded(ctx);
            self.setToast(.success, "pasted from clipboard");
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
            const tmsg = std.mem.print(&tbuf, "copied code block ({d} lines, {d} B)", .{ line_cnt, code.len }) catch "copied code block";
            self.setToast(.success, tmsg);
        } else {
            self.setToast(.info, "no code block in transcript");
        }
    } else {
        _ = slash;
    }
}
