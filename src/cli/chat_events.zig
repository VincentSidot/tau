//! What the workers of `tau chat` bring back (turns, pictures, sessions, models), put in the model.

const std = @import("std");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_films = @import("chat_films.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_shell = @import("chat_shell.zig");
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
    for (self.entries.items) |*e| e.settle(self.now_ms);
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
        .sessions => |snap| {
            self.sessions.apply(snap);
            ctx.markDirty();
        },
        .painters => |got| {
            self.imagine.apply(got);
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
            if (self.streaming and out < self.agents.running()) self.hear(.land);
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
    if (got.call_id.len > 0) std.mem.swap([]u8, &img.src, &got.src);
    // The last preview is not the drawing: that one has a place of its own.
    if (got.call_id.len > 0 and img.src.len > 0 and (!self.state.draws or img.isKept())) if (img.mosaic) |small| chat_films.pictureReady(self, small);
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
    if (!running) return self.gpa.free(path);
    self.turn_cancel.store(false, .release);
    self.turn_future = ctx.io.concurrent(chat_stream.sseTurnWorker, .{ self.gpa, ctx.io, self.state.endpoint, null, path, null, &self.turn_cancel, ctx.queue, null }) catch return error.OutOfMemory;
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
