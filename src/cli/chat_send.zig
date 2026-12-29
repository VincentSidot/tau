//! What leaves `tau chat`: a turn, a word for the turn under way, a local command, and their end.

const std = @import("std");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const chat = @import("chat.zig");
const slash = @import("slash.zig");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_dictate = @import("chat_dictate.zig");
const chat_imagine = @import("chat_imagine.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_shell = @import("chat_shell.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");

const Allocator = std.mem.Allocator;
const Passage = tui.widgets.passages.Passage;
const ChatTuiModel = chat_tui.ChatTuiModel;
const ChatAsyncEvent = chat_stream.ChatAsyncEvent;
const CustomEvent = ChatAsyncEvent;
const ChatEntry = chat_stream.ChatEntry;
const QueuedMessage = chat_tui_keys.QueuedMessage;
const extractQueueDirective = chat_tui_keys.extractQueueDirective;
const log = std.log.scoped(.chat);

/// Expands pasted attachments and submits either a `/slash` command or a new chat turn.
pub fn submitComposer(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
    const submitted = try self.editor.expandPromptAlloc(self.gpa);
    defer self.gpa.free(submitted);
    const trimmed = std.mem.trim(u8, submitted, " \t\r\n");
    if (trimmed.len == 0) return;
    var spoken = try self.editor.expandSpokenAlloc(self.gpa);
    defer spoken.deinit(self.gpa);
    spoken.window(@intFromPtr(trimmed.ptr) - @intFromPtr(submitted.ptr), trimmed.len);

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

    const talks = chat_shell.parseBangCommand(trimmed) == null and slash.parseSlashCommand(trimmed) == null;
    if (talks and self.imagine.on and !try chat_imagine.begin(self, ctx.io)) return;

    try self.editor.pushHistory(self.gpa);
    self.editor.clear(self.gpa);

    const qdir = try extractQueueDirective(self.gpa, trimmed, &spoken);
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
        const spoken_copy = try self.gpa.dupe(Passage, spoken.list.items);
        errdefer self.gpa.free(spoken_copy);
        const imgs_owned = try pasted_pngs.toOwnedSlice(self.gpa);
        errdefer {
            for (imgs_owned) |*im| im.deinit(self.gpa);
            self.gpa.free(imgs_owned);
        }
        if (qdir.is_queue) {
            try self.queued_messages.append(self.gpa, .{ .text = msg_copy, .spoken = spoken_copy, .images = imgs_owned });
        } else {
            try self.enqueueSteer(.{ .text = msg_copy, .spoken = spoken_copy, .images = imgs_owned }, ctx);
        }
        return;
    }

    try self.launchTurn(qdir.cleaned, spoken.list.items, null, pasted_pngs.items, ctx);
}

/// Stores `msg` as the live steering message and dispatches `POST /sessions/:id/steer` asynchronously.
pub fn enqueueSteer(self: *ChatTuiModel, msg: QueuedMessage, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
    if (self.pending_steer) |*prev| {
        const merged = try self.gpa.print("{s}\n{s}", .{ prev.text, msg.text });
        errdefer self.gpa.free(merged);
        const spoken = try self.gpa.alloc(Passage, prev.spoken.len + msg.spoken.len);
        @memcpy(spoken[0..prev.spoken.len], prev.spoken);
        const by = prev.text.len + 1;
        for (spoken[prev.spoken.len..], msg.spoken) |*to, p| to.* = .{ .start = p.start + by, .end = p.end + by };
        self.gpa.free(prev.spoken);
        prev.spoken = spoken;
        self.gpa.free(msg.spoken);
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
            const plain = try std.json.Stringify.valueAlloc(self.gpa, protocol.MessageTaskRequest{ .message = ps.text }, .{});
            const body_dup = try chat_dictate.tell(self.gpa, plain, ps.text, ps.spoken);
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
        try self.launchTurn(taken.text, taken.spoken, null, taken.images, ctx);
    }
}

/// Interrupts the active turn (if any) and sends the current composer / steer / queued message immediately (`Ctrl+X s`).
pub fn sendSteerNow(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
    const cur_raw = std.mem.trim(u8, self.editor.slice(), " \t\r\n");
    if (cur_raw.len > 0) {
        const expanded = try self.editor.expandPromptAlloc(self.gpa);
        defer self.gpa.free(expanded);
        var spoken = try self.editor.expandSpokenAlloc(self.gpa);
        defer spoken.deinit(self.gpa);
        const qdir = try extractQueueDirective(self.gpa, expanded, &spoken);
        defer self.gpa.free(qdir.cleaned);
        self.editor.clear(self.gpa);
        if (qdir.cleaned.len > 0) {
            const dup = try self.gpa.dupe(u8, qdir.cleaned);
            errdefer self.gpa.free(dup);
            const kept = try self.gpa.dupe(Passage, spoken.list.items);
            if (self.pending_steer) |*old| old.deinit(self.gpa);
            self.pending_steer = .{ .text = dup, .spoken = kept };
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
                try self.launchTurn(taken.text, taken.spoken, null, taken.images, ctx);
            }
        }
    } else {
        var taken = ps;
        defer taken.deinit(self.gpa);
        try self.launchTurn(taken.text, taken.spoken, null, taken.images, ctx);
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
        try self.editor.setWords(self.gpa, last.text, last.spoken);
        return;
    }
    if (self.pending_steer) |*ps| {
        var taken = ps.*;
        self.pending_steer = null;
        defer taken.deinit(self.gpa);
        try self.editor.setWords(self.gpa, taken.text, taken.spoken);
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
        if (att.kind == .image) {
            _ = try tui.widgets.attachments.AttachmentStore.ensureKittyUploaded(att, ctx.screen, &self.image_cache);
        }
    }
}

/// Launches a new assistant turn, `spoken` being what was dictated of `content` (public within `cli` for `chat_agents.handleSlashTui`).
pub fn launchTurn(
    self: *ChatTuiModel,
    content: []const u8,
    spoken: []const Passage,
    inline_image: ?[]const u8,
    pasted_pngs: []const chat_stream.PastedImageCopy,
    ctx: *tui.app.Context(CustomEvent),
) Allocator.Error!void {
    const first = self.entries.items.len == 0;
    self.hear(.send);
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
    self.still_ms = self.now_ms;
    self.ended = null;
    self.scroll.scrollToBottom();
    self.doc_version +%= 1;

    if (!self.enable_network) return;

    const made = if (self.state.draws)
        chat_imagine.turnBody(self, ctx.io, content, pasted_pngs, first)
    else
        chat_stream.buildTurnRequestBody(self.gpa, ctx.io, self.state, content, inline_image, pasted_pngs);
    const plain = made catch |err| switch (err) {
        error.NotSent => {
            self.setToast(.err, "This picture could not be given to tau-imagine");
            return;
        },
        error.ImageReadFailed => {
            self.setToast(.err, "This picture cannot be read");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const body = try chat_dictate.tell(self.gpa, plain, content, spoken);

    const path = self.gpa.print("/sessions/{s}/turns", .{self.state.session_id}) catch {
        self.gpa.free(body);
        return;
    };

    self.turn_cancel.store(false, .release);
    self.streaming = true;

    const desktop_bridge: ?chat_stream.DesktopBridge = if (self.state.desktop_socket) |ds| if (self.state.draws) null else .{
        .session_id = self.state.session_id,
        .desktop_socket = ds,
    } else null;
    self.turn_future = ctx.io.concurrent(chat_stream.sseTurnWorker, .{ self.gpa, ctx.io, self.state.endpoint, if (self.state.draws) self.state.doors.imagine else null, path, body, &self.turn_cancel, ctx.queue, desktop_bridge, .on_its_way }) catch {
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

/// Executes an inline `!cmd` local shell command in `self.state.folder()` without calling the LLM (`#38`).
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
        var res = try chat_shell.runLocalShellSync(self.gpa, ctx.io, self.state.folder(), cmd);
        defer res.deinit(self.gpa);
        const entry = try chat_shell.buildShellEntry(self.gpa, res.cmd, res.output, res.exit_code, res.cancelled);
        try self.entries.append(self.gpa, entry);
        self.scroll.scrollToBottom();
        self.doc_version +%= 1;
        return;
    }
    const cwd_dup = try self.gpa.dupe(u8, self.state.folder());
    errdefer self.gpa.free(cwd_dup);
    const cmd_dup = try self.gpa.dupe(u8, cmd);
    errdefer self.gpa.free(cmd_dup);

    self.shell_cancel.store(false, .release);
    self.shell_running = true;
    self.turn_ms = self.now_ms;
    self.still_ms = self.now_ms;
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
