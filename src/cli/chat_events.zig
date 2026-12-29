//! What the workers of `tau chat` bring back (turns, pictures, sessions, models), put in the model.

const std = @import("std");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_dictate = @import("chat_dictate.zig");
const chat_films = @import("chat_films.zig");
const chat_folder = @import("chat_folder.zig");
const chat_imagine = @import("chat_imagine.zig");
const chat_know = @import("chat_know.zig");
const chat_lend = @import("chat_lend.zig");
const chat_perms = @import("chat_perms.zig");
const chat_look = @import("chat_look.zig");
const chat_models_space = @import("chat_models_space.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_notice = @import("chat_notice.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_shelf = @import("chat_shelf.zig");
const chat_shell = @import("chat_shell.zig");
const chat_start = @import("chat_start.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tools = @import("chat_tools.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const ChatTuiModel = chat_tui.ChatTuiModel;
const ChatAsyncEvent = chat_stream.ChatAsyncEvent;
const CustomEvent = ChatAsyncEvent;
const ChatEntry = chat_stream.ChatEntry;

/// Ends the turn on the screen: nothing in it is under way any more.
pub fn settleTurn(self: *ChatTuiModel) void {
    self.streaming = false;
    self.drawing = null;
    self.work = null;
    for (self.entries.items) |*e| {
        e.settle(self.now_ms);
        e.dropPlaces(self.gpa);
    }
    self.doc_version +%= 1;
    self.agents.finishMainTurn();
}

/// Takes what a worker brought back.
pub fn handleAsyncEvent(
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
        // The model is past what it was reading. The speed of its writing goes on.
        .reasoning_delta, .text_delta, .tool_start, .tool_end => {
            if (self.work) |w| if (w.stage != .decode or ev == .tool_start or ev == .tool_end) {
                self.work = null;
            };
            self.still_ms = self.now_ms;
        },
        else => {},
    }
    switch (ev) {
        .sessions => |snap| {
            chat_sessions.arrived(self, snap);
            ctx.markDirty();
        },
        .toolbox => |snap| {
            try chat_tools.take(self, snap);
            ctx.markDirty();
        },
        .folders => |got| {
            try chat_folder.take(self, got, chat_start.isOpen(self, .folder));
            ctx.markDirty();
        },
        .know => |told| {
            try chat_know.take(self, told, ctx);
            ctx.markDirty();
        },
        .facts => |told| {
            if (told.ticket == self.look.ticket) self.look.facts = told;
            ctx.markDirty();
        },
        .lent => |told| {
            var back = told;
            defer back.deinit(self.gpa);
            chat_lend.returned(self);
            switch (back.what) {
                .line => try chat_lend.takeLine(self, &back),
                .knowledge => try chat_know.takeBack(self, &back, ctx),
            }
            ctx.markDirty();
        },
        .conversation => {
            // When it ends is told by the figures of the daemon.
            self.telemetry.voices = @max(1, self.telemetry.voices);
            self.speaker.hush(false);
        },
        .servers_changed => self.toolbox.fresh = false,
        .told_again => {
            self.toolbox.fresh = false;
            chat_sessions.askAgain(self, ctx);
        },
        .renamed => |told| {
            var own = told;
            defer own.deinit(self.gpa);
            try chat_sessions.renamed(self, own.id, own.title);
            ctx.markDirty();
        },
        .notices => |told| chat_notice.take(self, told, ctx),
        .sessions_changed => self.sessions.asked_ms = null,
        .session_gone => |told| {
            var own = told;
            defer own.deinit(self.gpa);
            self.sessions.remove(own.id);
            if (std.mem.eql(u8, own.id, self.state.session_id)) try chat_shelf.gone(self, own.id, ctx.io);
            ctx.markDirty();
        },
        .session_done => |told| {
            try chat_shelf.take(self, told, ctx);
            ctx.markDirty();
        },
        .listening => chat_dictate.clock(self, ctx),
        .dictated => |heard| try chat_dictate.take(self, heard, ctx),
        .talk => |told| try chat_talk.take(self, told, ctx),
        .painters => |got| {
            self.imagine.kit.apply(got);
            ctx.markDirty();
        },
        .kit_refused => |why| {
            defer self.gpa.free(why);
            self.setToast(.err, why);
            self.imagine.kit.asked_ms = null;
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
            try chat_talk.wrote(self, txt);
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
            if (end.exit_code != 0 and end.call_id.len > 0) entry.dropDrawing(self.gpa, end.call_id);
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
        .progress => |how| {
            var work = how;
            if (work) |*w| w.follow(self.work, self.now_ms);
            self.work = work;
            ctx.markDirty();
        },
        .telemetry => |snap| {
            self.telemetry = snap;
            if (snap.voices > 0) self.speaker.hush(false);
            ctx.markDirty();
        },
        .tasks_snapshot => |tsnap| {
            const out = tsnap.running();
            if (self.streaming and out > 0 and self.agents.running() == 0) chat_films.agentsOut(self, out);
            if (self.streaming and out < self.agents.running()) self.hear(.land);
            self.agents.setTasks(tsnap);
            ctx.markDirty();
        },
        .refused => |why| {
            defer self.gpa.free(why);
            try chat_imagine.refused(self, why);
            ctx.markDirty();
        },
        .turn_error => |msg| {
            defer self.gpa.free(msg);
            const entry = try self.ensureActiveAssistant();
            entry.trouble.clearRetainingCapacity();
            try entry.trouble.print(self.gpa, "It stopped there\n{s}", .{msg});
            self.ended = .{ .at_ms = self.now_ms, .well = false };
            chat_films.play(self, .halt);
            // A server that is gone may be why.
            self.toolbox.fresh = false;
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
            const e = try self.ensureActiveAssistant();
            const had = e.images.items.len;
            try e.keepPlaces(self.gpa, how.images, .parse(self.imagine.given));
            if (e.images.items.len != had) self.doc_version +%= 1;
            ctx.markDirty();
        },
        .picture => |arrival| {
            var got = arrival;
            defer got.deinit(self.gpa);
            try placePicture(self, &got, ctx);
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
            if (was_canceled and self.pending_immediate == null) {
                const entry = try self.ensureActiveAssistant();
                entry.stop_warning.clearRetainingCapacity();
                try entry.stop_warning.appendSlice(self.gpa, "You stopped it there");
            } else try sendWaiting(self, ctx);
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
            if (try ask(self, aev)) chat_films.play(self, .ask);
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
        .full_picture => |full| {
            var own = full;
            defer own.deinit(self.gpa);
            chat_look.arrived(self, &own, ctx);
        },
        .models_snapshot => |snap| {
            chat_models_space.listed(self, snap);
            ctx.markDirty();
        },
        .card => |told| {
            chat_models_space.told(self, told);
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
    // It is sent when it is on the screen: see `uploadImages`.
    img.needs_reupload = true;
    if (ctx.caps.kitty_graphics and old != 0) try ctx.screen.queueImageDelete(old);
    std.mem.swap([]u8, &img.png_bytes, &p.png);
    std.mem.swap(?protocol.png.RgbImage, &img.mosaic, &p.mosaic);
    img.image_id = self.next_picture_id;
    img.px_w = p.w;
    img.px_h = p.h;
    img.state = .ready;
    if (got.call_id.len > 0) std.mem.swap([]u8, &img.src, &got.src);
    // The last preview is not the drawing: that one has a place of its own.
    if (got.last and got.call_id.len > 0 and img.src.len > 0 and (!self.state.draws or img.isKept())) if (img.mosaic) |small| chat_films.pictureReady(self, small);
}

/// Shows a question. Returns `false` when it is on the screen already.
fn ask(self: *ChatTuiModel, ev: chat_perms.ApprovalEvent) Allocator.Error!bool {
    const modal = &self.approval_modal;
    if (modal.open and std.mem.eql(u8, modal.approvalId(), ev.approval_id)) return false;
    try modal.showWithDeadline(self.gpa, ev.approval_id, ev.cmd, ev.needs, ev.reason, ev.judge_verdict, ev.timeout_ms);
    try (try self.ensureActiveAssistant()).startAsk(self.gpa, self.now_ms);
    self.tail_version +%= 1;
    return true;
}

/// Sends the first message that waited for the end of the turn.
fn sendWaiting(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
    var next = self.pending_immediate orelse self.pending_steer orelse
        if (self.queued_messages.items.len > 0) self.queued_messages.orderedRemove(0) else return;
    if (self.pending_immediate != null) self.pending_immediate = null else self.pending_steer = null;
    defer next.deinit(self.gpa);
    try self.launchTurn(next.text, next.spoken, null, next.images, ctx);
}

/// Follows the turn that already runs in the session that was just opened.
pub fn joinTurn(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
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
    if (!running) {
        self.gpa.free(path);
        // The page was away when the turn ended.
        return sendWaiting(self, ctx);
    }
    self.turn_cancel.store(false, .release);
    self.turn_future = ctx.io.concurrent(chat_stream.sseTurnWorker, .{ self.gpa, ctx.io, self.state.endpoint, null, path, null, &self.turn_cancel, ctx.queue, null, .on_its_way }) catch return error.OutOfMemory;
    self.streaming = true;
    self.stale = true;
    self.joined = true;
    self.turn_ms = self.now_ms;
    self.still_ms = self.now_ms;
    _ = try self.ensureActiveAssistant();
    self.agents.beginMainTurn("");
    // What it asked while nobody watched is still to be answered.
    if (try chat_perms.waiting(self.gpa, ctx.io, self.state)) |found| {
        var ev = found;
        defer ev.deinit(self.gpa);
        _ = try ask(self, ev);
    }
    self.doc_version +%= 1;
    ctx.markDirty();
}

/// Fetches the pictures of the session that was just opened.
pub fn fetchPictures(self: *ChatTuiModel, ctx: *tui.app.Context(CustomEvent)) Allocator.Error!void {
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

/// The answer under way, begun if there is none.
pub fn ensureActiveAssistant(self: *ChatTuiModel) Allocator.Error!*ChatEntry {
    if (self.entries.items.len > 0 and self.entries.items[self.entries.items.len - 1].role == .assistant) {
        return &self.entries.items[self.entries.items.len - 1];
    }
    try self.entries.append(self.gpa, .{ .role = .assistant });
    return &self.entries.items[self.entries.items.len - 1];
}
