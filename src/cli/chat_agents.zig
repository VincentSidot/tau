//! Live agent phase tracker, async `/tasks` poller/actions (`steer` & `cancel`),
//! and 3-tier adaptive layout (`side-by-side` >= 116 cols -> `stacked above chat`
//! on narrow terminals -> centered modal on tiny terminals) for `tau chat`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const slash = @import("slash.zig");
const chat_stream = @import("chat_stream.zig");
const chat_perms = @import("chat_perms.zig");
const chat_autonomy = @import("chat_autonomy.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

/// Owned snapshot of all session tasks returned by `GET /tasks?session_id=...`.
pub const OwnedTasksSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    tasks: []const protocol.TaskInfo,

    /// Releases the arena owning all task slices.
    pub fn deinit(self: *OwnedTasksSnapshot) void {
        self.arena.deinit();
    }
};

/// Result returned by `AgentPanelState.handleKey`.
pub const PanelKeyAction = enum {
    unhandled,
    consumed,
    toggle_focus,
    toast_steered,
    toast_cancelled,
    toast_cannot_target_main,
};

/// State for `LiveAgentStrip` + `AgentInspector` inside `ChatTuiModel`.
pub const AgentPanelState = struct {
    open: bool = false,
    focused: bool = false,
    zoomed: bool = false,
    selected_idx: usize = 0,

    steer_active: bool = false,
    steer_buf: [256]u8 = @splat(0),
    steer_len: usize = 0,

    /// Live phase and rolling 256-byte tail for the main turn (`IDLE`/`THINKING`/`GENERATING`/`TOOL CALL`).
    main_phase: protocol.TaskPhase = .idle,
    main_live_buf: [1024]u8 = @splat(0),
    main_live_len: usize = 0,
    main_goal_buf: [128]u8 = @splat(0),
    main_goal_len: usize = 0,
    /// Live upstream prefill progress (`GET /v1/metrics` -> `"live"`), cleared on first token.
    live_prefill: protocol.LiveProgress = .{},

    /// Latest async snapshot of background `delegate_async` tasks for this session.
    tasks_snap: ?OwnedTasksSnapshot = null,

    /// Releases any retained tasks arena.
    pub fn deinit(self: *AgentPanelState) void {
        if (self.tasks_snap) |*s| {
            s.deinit();
            self.tasks_snap = null;
        }
    }

    /// Replaces the current tasks snapshot with a freshly fetched one.
    pub fn setTasks(self: *AgentPanelState, snap: OwnedTasksSnapshot) void {
        if (self.tasks_snap) |*old| old.deinit();
        self.tasks_snap = snap;
        const n = self.taskSlice().len;
        if (n > 0 and self.selected_idx > n) self.selected_idx = n;
    }

    /// Returns the slice of tracked background sub-agent tasks.
    pub fn taskSlice(self: *const AgentPanelState) []const protocol.TaskInfo {
        return if (self.tasks_snap) |*s| s.tasks else &.{};
    }

    /// Records the user's current turn goal for display on the `"main"` agent row.
    pub fn beginMainTurn(self: *AgentPanelState, goal: []const u8) void {
        const n = @min(goal.len, self.main_goal_buf.len);
        @memcpy(self.main_goal_buf[0..n], goal[0..n]);
        self.main_goal_len = n;
        self.main_phase = .thinking;
        self.main_live_len = 0;
        self.live_prefill = .{};
    }

    /// Updates or clears the live upstream prefill progress bar.
    pub fn recordPrefill(self: *AgentPanelState, progress: protocol.LiveProgress) void {
        if (progress.phase == .prefilling) {
            self.live_prefill = progress;
        } else {
            self.live_prefill = .{};
        }
    }

    /// Updates main turn live phase and rolling 256-byte streaming tail (zero alloc).
    pub fn recordMainDelta(self: *AgentPanelState, phase: protocol.TaskPhase, chunk: []const u8, reset: bool) void {
        self.live_prefill = .{};
        if (reset or self.main_phase != phase) self.main_live_len = 0;
        self.main_phase = phase;
        if (chunk.len == 0) return;
        const cap = self.main_live_buf.len;
        const keep = if (chunk.len > cap) chunk[chunk.len - cap ..] else chunk;
        const overflow = (self.main_live_len + keep.len) -| cap;
        if (overflow >= self.main_live_len) {
            self.main_live_len = 0;
        } else if (overflow > 0) {
            const rem = self.main_live_len - overflow;
            std.mem.copyForwards(u8, self.main_live_buf[0..rem], self.main_live_buf[overflow .. overflow + rem]);
            self.main_live_len = rem;
        }
        @memcpy(self.main_live_buf[self.main_live_len .. self.main_live_len + keep.len], keep);
        self.main_live_len += keep.len;
    }

    /// Marks the main turn idle after completion or cancellation.
    pub fn finishMainTurn(self: *AgentPanelState) void {
        self.main_phase = .idle;
        self.main_live_len = 0;
        self.live_prefill = .{};
    }

    /// Returns the current headline phase across main turn + running sub-agents (for bottom status bar).
    pub fn activePhase(self: *const AgentPanelState, main_streaming: bool) protocol.TaskPhase {
        if (main_streaming and self.main_phase != .idle) return self.main_phase;
        for (self.taskSlice()) |t| {
            if (t.status == .running) return t.phase;
        }
        return .idle;
    }

    /// Builds the 1-row `LiveAgentStrip` showing active phase + live tokens/tool call.
    pub fn buildLiveStrip(
        self: *const AgentPanelState,
        main_streaming: bool,
        spinner_glyph: u21,
        show_thoughts: bool,
    ) tui.widgets.LiveAgentStrip {
        var running_subs: u32 = 0;
        var first_running: ?protocol.TaskInfo = null;
        for (self.taskSlice()) |t| {
            if (t.status == .running) {
                running_subs += 1;
                if (first_running == null) first_running = t;
            }
        }
        if (main_streaming) {
            return .{
                .active = true,
                .agent_id = "main",
                .phase = if (self.main_phase == .idle) .thinking else self.main_phase,
                .live_tail = self.main_live_buf[0..self.main_live_len],
                .running_subagents = running_subs,
                .spinner_glyph = spinner_glyph,
                .show_thoughts = show_thoughts,
                .prefill = self.live_prefill,
            };
        }
        if (first_running) |sub| {
            const tail = sub.live_trace orelse sub.current_activity orelse sub.goal;
            return .{
                .active = true,
                .agent_id = sub.id,
                .phase = sub.phase,
                .live_tail = tail,
                .running_subagents = running_subs,
                .spinner_glyph = spinner_glyph,
                .show_thoughts = true,
            };
        }
        return .{};
    }

    /// Populates `out_buf` with unified views (`main` when active/recent + all session sub-agents).
    pub fn collectViews(
        self: *const AgentPanelState,
        out_buf: *[32]tui.widgets.agent_inspector.AgentView,
        main_streaming: bool,
    ) []const tui.widgets.agent_inspector.AgentView {
        var count: usize = 0;
        if (main_streaming or self.main_goal_len > 0) {
            out_buf[count] = .{
                .id = "main",
                .goal = self.main_goal_buf[0..self.main_goal_len],
                .status = if (main_streaming) .running else .done,
                .phase = if (main_streaming) self.main_phase else .idle,
                .current_activity = if (main_streaming) self.main_phase.label() else "idle",
                .live_trace = self.main_live_buf[0..self.main_live_len],
                .is_main = true,
            };
            count += 1;
        }
        for (self.taskSlice()) |t| {
            if (count >= out_buf.len) break;
            out_buf[count] = .{
                .id = t.id,
                .goal = t.goal,
                .status = t.status,
                .phase = t.phase,
                .reasoning_effort = t.reasoning_effort,
                .steps = t.steps,
                .max_steps = t.max_steps,
                .tool_calls = t.tool_calls_executed,
                .elapsed_s = t.elapsed_s,
                .pending_messages = t.pending_messages,
                .current_activity = t.current_activity orelse "",
                .live_trace = t.live_trace orelse "",
                .recent_actions = t.recent_actions,
                .reports = t.reports,
                .summary = t.summary orelse "",
                .err_msg = t.@"error" orelse "",
                .is_main = false,
            };
            count += 1;
        }
        return out_buf[0..count];
    }

    /// Computes adaptive split rects (`side-by-side` >= 116 cols, `stacked above chat`
    /// on narrow terminals >= 14 rows, or floating modal on tiny terminals).
    pub fn computeBodyRects(
        self: *const AgentPanelState,
        body: tui.buffer.Rect,
    ) struct { chat_rect: tui.buffer.Rect, panel_rect: tui.buffer.Rect, is_modal: bool } {
        if (!self.open or body.isEmpty()) {
            return .{ .chat_rect = body, .panel_rect = .empty, .is_modal = false };
        }
        if (self.zoomed) {
            return .{ .chat_rect = .empty, .panel_rect = body, .is_modal = false };
        }
        // Wide terminal: side-by-side drawer on the right.
        if (body.w >= 116) {
            const panel_w: u16 = @min(@as(u16, 56), @max(@as(u16, 42), (body.w * 38) / 100));
            const chat_w: u16 = body.w -| (panel_w + 1);
            return .{
                .chat_rect = .{ .x = body.x, .y = body.y, .w = chat_w, .h = body.h },
                .panel_rect = .{ .x = body.x + chat_w + 1, .y = body.y, .w = panel_w, .h = body.h },
                .is_modal = false,
            };
        }
        // Narrow/medium terminal: stacked directly ABOVE the main chat transcript!
        if (body.h >= 14) {
            const panel_h: u16 = @min(@as(u16, 12), @max(@as(u16, 7), (body.h * 42) / 100));
            const chat_h: u16 = body.h -| panel_h;
            return .{
                .chat_rect = .{ .x = body.x, .y = body.y + panel_h, .w = body.w, .h = chat_h },
                .panel_rect = .{ .x = body.x, .y = body.y, .w = body.w, .h = panel_h },
                .is_modal = false,
            };
        }
        // Ultra-short terminal: centered floating modal over the chat body.
        return .{
            .chat_rect = body,
            .panel_rect = tui.layout.centeredModal(body, body.w -| 2, body.h),
            .is_modal = true,
        };
    }

    /// Handles keyboard input when `self.open and self.focused`.
    pub fn handleKey(
        self: *AgentPanelState,
        k: tui.input.KeyEvent,
        main_streaming: bool,
        gpa: Allocator,
        io: std.Io,
        endpoint: protocol.Endpoint,
        session_id: []const u8,
        enable_network: bool,
        ctx_tasks: *std.Io.Group,
        queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
    ) PanelKeyAction {
        var views_buf: [32]tui.widgets.agent_inspector.AgentView = undefined;
        const views = self.collectViews(&views_buf, main_streaming);

        // Inline steer prompt editing mode (`m`).
        if (self.steer_active) {
            switch (k.code) {
                .escape => {
                    self.steer_active = false;
                    self.steer_len = 0;
                    return .consumed;
                },
                .backspace => {
                    if (self.steer_len > 0) self.steer_len -= 1;
                    return .consumed;
                },
                .enter => {
                    const msg = std.mem.trim(u8, self.steer_buf[0..self.steer_len], " \t");
                    self.steer_active = false;
                    if (msg.len > 0 and self.selected_idx < views.len and !views[self.selected_idx].is_main) {
                        if (enable_network) {
                            spawnSteerTask(gpa, io, endpoint, session_id, views[self.selected_idx].id, msg, ctx_tasks, queue);
                        }
                        self.steer_len = 0;
                        return .toast_steered;
                    }
                    self.steer_len = 0;
                    return .consumed;
                },
                .char => |cp| {
                    if (!k.mods.ctrl and !k.mods.alt and cp >= 0x20 and cp <= 0x10FFFF) {
                        var ubuf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                        if (n > 0 and self.steer_len + n <= self.steer_buf.len) {
                            @memcpy(self.steer_buf[self.steer_len .. self.steer_len + n], ubuf[0..n]);
                            self.steer_len += n;
                        }
                    }
                    return .consumed;
                },
                else => return .consumed,
            }
        }

        switch (k.code) {
            .tab => return .toggle_focus,
            .escape => {
                if (self.zoomed) {
                    self.zoomed = false;
                } else {
                    self.open = false;
                    self.focused = false;
                }
                return .consumed;
            },
            .up => {
                if (self.selected_idx > 0) self.selected_idx -= 1;
                return .consumed;
            },
            .down => {
                if (views.len > 0 and self.selected_idx + 1 < views.len) self.selected_idx += 1;
                return .consumed;
            },
            .enter => {
                if (views.len > 0) self.zoomed = !self.zoomed;
                return .consumed;
            },
            .char => |cp| {
                if (k.mods.ctrl or k.mods.alt) return .unhandled;
                switch (cp) {
                    'f', 'F' => {
                        if (views.len > 0) self.zoomed = !self.zoomed;
                        return .consumed;
                    },
                    'q', 'Q' => {
                        self.open = false;
                        self.focused = false;
                        self.zoomed = false;
                        return .consumed;
                    },
                    'm', 'M' => {
                        if (self.selected_idx >= views.len or views[self.selected_idx].is_main) {
                            return .toast_cannot_target_main;
                        }
                        self.steer_active = true;
                        self.steer_len = 0;
                        return .consumed;
                    },
                    'x', 'X' => {
                        if (self.selected_idx >= views.len or views[self.selected_idx].is_main) {
                            return .toast_cannot_target_main;
                        }
                        if (enable_network) {
                            spawnCancelTask(gpa, io, endpoint, session_id, views[self.selected_idx].id, ctx_tasks, queue);
                        }
                        return .toast_cancelled;
                    },
                    else => return .unhandled,
                }
            },
            else => return .unhandled,
        }
    }
};

/// Parses a `TasksListResponse` JSON body into a self-contained arena-owned snapshot.
/// Uses `.allocate = .alloc_always` so no strings borrow from the transient HTTP response buffer.
pub fn parseTasksSnapshot(gpa: Allocator, body: []const u8) ?OwnedTasksSnapshot {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(
        protocol.TasksListResponse,
        arena.allocator(),
        body,
        .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        },
    ) catch {
        arena.deinit();
        return null;
    };
    return .{ .arena = arena, .tasks = parsed.tasks };
}

/// Fetches `GET /tasks` (or `GET /tasks?session_id=<sid>` when non-empty) and returns an arena-owned snapshot.
pub fn fetchTasksOnce(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_id: []const u8) ?OwnedTasksSnapshot {
    const path = if (session_id.len > 0)
        (gpa.print("/tasks?session_id={s}", .{session_id}) catch return null)
    else
        (gpa.dupe(u8, "/tasks") catch return null);
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch return null;
    defer resp.deinit(gpa);
    if (resp.status != 200) return null;
    return parseTasksSnapshot(gpa, resp.body);
}

/// One-shot async background fetch of session tasks pushed onto `queue`.
pub fn fetchTasksAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    defer gpa.free(session_id);
    if (fetchTasksOnce(gpa, io, endpoint, session_id)) |snap| {
        queue.putOne(io, .{ .custom = .{ .tasks_snapshot = snap } }) catch {
            var s = snap;
            s.deinit();
        };
    }
}

fn spawnSteerTask(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []const u8,
    task_id: []const u8,
    msg: []const u8,
    tasks: *std.Io.Group,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    const tid = gpa.dupe(u8, task_id) catch return;
    const body = std.json.Stringify.valueAlloc(gpa, protocol.MessageTaskRequest{ .message = msg }, .{}) catch {
        gpa.free(tid);
        return;
    };
    const sid = gpa.dupe(u8, session_id) catch {
        gpa.free(tid);
        gpa.free(body);
        return;
    };
    tasks.concurrent(io, steerWorker, .{ gpa, io, endpoint, sid, tid, body, queue }) catch {
        gpa.free(tid);
        gpa.free(body);
        gpa.free(sid);
    };
}

fn steerWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    task_id: []u8,
    body: []u8,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    defer gpa.free(session_id);
    defer gpa.free(task_id);
    defer gpa.free(body);
    const path = gpa.print("/tasks/{s}/message", .{task_id}) catch return;
    defer gpa.free(path);
    if (http.requestJson(gpa, io, endpoint, "POST", path, body)) |*r_const| {
        var r = r_const.*;
        r.deinit(gpa);
    } else |err| {
        log.warn("task steer POST failed: {t}", .{err});
    }
    if (fetchTasksOnce(gpa, io, endpoint, session_id)) |snap| {
        queue.putOne(io, .{ .custom = .{ .tasks_snapshot = snap } }) catch {
            var s = snap;
            s.deinit();
        };
    }
}

fn spawnCancelTask(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []const u8,
    task_id: []const u8,
    tasks: *std.Io.Group,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    const tid = gpa.dupe(u8, task_id) catch return;
    const sid = gpa.dupe(u8, session_id) catch {
        gpa.free(tid);
        return;
    };
    tasks.concurrent(io, cancelWorker, .{ gpa, io, endpoint, sid, tid, queue }) catch {
        gpa.free(tid);
        gpa.free(sid);
    };
}

fn cancelWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    task_id: []u8,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    defer gpa.free(session_id);
    defer gpa.free(task_id);
    const path = gpa.print("/tasks/{s}/cancel", .{task_id}) catch return;
    defer gpa.free(path);
    if (http.requestJson(gpa, io, endpoint, "POST", path, "{}")) |*r_const| {
        var r = r_const.*;
        r.deinit(gpa);
    } else |err| {
        log.warn("task cancel POST failed: {t}", .{err});
    }
    if (fetchTasksOnce(gpa, io, endpoint, session_id)) |snap| {
        queue.putOne(io, .{ .custom = .{ .tasks_snapshot = snap } }) catch {
            var s = snap;
            s.deinit();
        };
    }
}

/// Handles mouse hover & click interactions on embedded math blocks inside `ScrollView`.
pub fn handleScrollMathMouse(
    model: *chat_tui.ChatTuiModel,
    m: tui.input.MouseEvent,
    ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
) Allocator.Error!void {
    switch (model.scroll.handleMouse(m, model.tick_count)) {
        .none => {},
        .hover_changed, .selection_changed => ctx.markDirty(),
        .copy_selection => {
            if (try model.scroll.extractSelectedTextAlloc(model.gpa)) |sel| {
                defer model.gpa.free(sel);
                try ctx.screen.queueOsc52Copy(sel);
                _ = model.editor.clipboard_provider.writeText(ctx.io, sel);
                var tbuf: [64]u8 = undefined;
                const tmsg = std.mem.print(&tbuf, "copied {d} chars to clipboard", .{sel.len}) catch "copied to clipboard";
                model.setToast(.success, tmsg);
            }
            model.scroll.clearSelection();
            ctx.markDirty();
        },
        .copy_code => |code| {
            try ctx.screen.queueOsc52Copy(code);
            _ = model.editor.clipboard_provider.writeText(ctx.io, code);
            var line_cnt: usize = 1;
            for (code) |b| {
                if (b == '\n') line_cnt += 1;
            }
            var tbuf: [64]u8 = undefined;
            const tmsg = std.mem.print(&tbuf, "copied code block ({d} lines, {d} B)", .{ line_cnt, code.len }) catch "copied code block";
            model.setToast(.success, tmsg);
            ctx.markDirty();
        },
        .copy_latex => |latex| {
            try ctx.screen.queueOsc52Copy(latex);
            _ = model.editor.clipboard_provider.writeText(ctx.io, latex);
            model.setToast(.success, "copied LaTeX to clipboard");
            ctx.markDirty();
        },
        .copy_png => |latex| {
            if (model.math_cache.renderTransparentPngAlloc(model.gpa, ctx.io, latex)) |png| {
                defer model.gpa.free(png);
                _ = model.editor.clipboard_provider.writePng(ctx.io, png);
                model.setToast(.success, "copied math PNG to clipboard");
            } else |err| {
                log.warn("math PNG clipboard render failed: {t}", .{err});
                model.setToast(.err, "math PNG export failed");
            }
            ctx.markDirty();
        },
        .cycle_mode => |block_hash| {
            const next_m = model.math_cache.overrides.cycle(block_hash, model.math_mode);
            model.doc_version +%= 1;
            model.setToast(.info, next_m.label());
            ctx.markDirty();
        },
    }
}

/// Executes an interactive `/slash` command inside `ChatTuiModel`.
pub fn handleSlashTui(
    model: *chat_tui.ChatTuiModel,
    cmd: slash.SlashCommand,
    ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
) Allocator.Error!void {
    switch (cmd) {
        .quit => ctx.quit(),
        .help => try model.pushSystem(
            "Commands: /model [<id>|unload], /loop [--max N] <goal>, /cron [pause|resume|cancel], /usage, /agents (Alt+A), /thoughts, /reasoning <off|low|medium|high|auto>, /tools, /allow <csv|all|none>, /image <path> [prompt], /fork [name], /branch [name], /distill <task>, /compact [instr], /tree, /rollback <node>, /vram, /tasks, /new, /quit",
        ),
        .model => |arg_opt| model.model_ui.handleSlash(model, arg_opt, ctx),
        .loop => |arg_opt| try chat_autonomy.handleLoopTui(model, arg_opt, ctx),
        .cron => |arg_opt| try chat_autonomy.handleCronTui(model, arg_opt, ctx),
        .usage => {
            model.autocomplete_open = false;
            model.usage_modal_open = true;
            if (model.enable_network) {
                ctx.spawn(chat_stream.fetchTelemetryAsync, .{
                    model.gpa, ctx.io, model.state.endpoint, ctx.queue,
                }) catch |err| {
                    log.debug("async /usage telemetry refresh skipped: {t}", .{err});
                };
            }
        },
        .agents => {
            model.autocomplete_open = false;
            model.toggleAgentsPanel(ctx);
        },
        .thoughts => {
            model.state.show_thoughts = !model.state.show_thoughts;
            model.doc_version +%= 1;
            model.setToast(.info, if (model.state.show_thoughts) "thoughts: on" else "thoughts: off");
        },
        .reasoning => |arg_opt| {
            if (arg_opt) |v| {
                if (std.mem.eql(u8, v, "default")) {
                    try model.state.setOwnedOpt(&model.state.reasoning, null);
                } else {
                    try model.state.setOwnedOpt(&model.state.reasoning, v);
                }
            }
            var buf: [64]u8 = undefined;
            const msg = std.mem.print(&buf, "reasoning: {s}", .{model.state.reasoning orelse "default"}) catch "reasoning";
            model.setToast(.info, msg);
        },
        .allow => |arg_opt| {
            const a = arg_opt orelse {
                model.setToast(.info, model.state.allowed_tools_csv orelse model.state.tool_mode orelse "all");
                return;
            };
            if (std.mem.eql(u8, a, "all")) {
                try model.state.setOwnedOpt(&model.state.tool_mode, null);
                try model.state.setOwnedOpt(&model.state.allowed_tools_csv, null);
            } else if (std.mem.eql(u8, a, "none")) {
                try model.state.setOwnedOpt(&model.state.tool_mode, "none");
                try model.state.setOwnedOpt(&model.state.allowed_tools_csv, null);
            } else {
                try model.state.setOwnedOpt(&model.state.tool_mode, null);
                try model.state.setOwnedOpt(&model.state.allowed_tools_csv, a);
            }
            model.setToast(.success, "tool policy updated");
        },
        .image => |img| {
            if (img.prompt) |prompt| {
                try model.launchTurn(prompt, img.path, &.{}, ctx);
            } else {
                try model.state.setOwnedOpt(&model.state.staged_image, img.path);
                model.setToast(.success, "image staged for next turn");
                if (std.Io.Dir.cwd().readFileAlloc(ctx.io, img.path, model.gpa, .limited(8 << 20))) |bytes| {
                    defer model.gpa.free(bytes);
                    if (tui.graphics.parsePngInfo(bytes)) |info| {
                        const id = try model.stageImagePreview(ctx, img.path, bytes);
                        var entry: chat_stream.ChatEntry = .{ .role = .system };
                        errdefer entry.deinit(model.gpa);
                        try entry.text.print(model.gpa, "staged image: {s} ({d}x{d})", .{ img.path, info.width, info.height });
                        try entry.images.append(model.gpa, .{
                            .image_id = id,
                            .px_w = info.width,
                            .px_h = info.height,
                            .label = try model.gpa.dupe(u8, img.path),
                        });
                        try model.entries.append(model.gpa, entry);
                        model.doc_version +%= 1;
                    } else |err| {
                        log.debug("non-PNG staged image preview skipped: {t}", .{err});
                    }
                } else |err| {
                    log.debug("staged image preview read skipped: {t}", .{err});
                }
            }
        },
        .unknown => |name| {
            var buf: [128]u8 = undefined;
            const msg = std.mem.print(&buf, "unknown command '/{s}' (try /help)", .{name}) catch "unknown command";
            model.setToast(.warning, msg);
        },
        .branch => |name_opt| {
            if (name_opt) |b| {
                try model.state.setBranch(b);
                if (model.enable_network) {
                    reloadSessionHistory(model);
                }
                model.setToast(.success, "branch switched");
            } else {
                model.setToast(.info, model.state.branch);
            }
        },
        .perms => |arg_opt| {
            if (model.enable_network) {
                const out = try chat_perms.execPermissionsSlash(model.gpa, ctx.io, model.state, &model.sandbox_badge, .perms, arg_opt);
                if (out.system_body) |body| {
                    defer model.gpa.free(body);
                    try model.pushSystem(body);
                }
                if (out.toast) |msg| model.setToast(out.toast_level, msg);
            } else {
                try model.pushSystem("profile: workspace\nguard: ask\nafk: false");
            }
        },
        .afk => |arg_opt| {
            if (model.enable_network) {
                const out = try chat_perms.execPermissionsSlash(model.gpa, ctx.io, model.state, &model.sandbox_badge, .afk, arg_opt);
                if (out.toast) |msg| model.setToast(out.toast_level, msg);
            } else {
                model.sandbox_badge.afk = !model.sandbox_badge.afk;
                model.setToast(.info, if (model.sandbox_badge.afk) "AFK: on" else "AFK: off");
            }
        },
        .guard => |arg_opt| {
            if (model.enable_network) {
                const out = try chat_perms.execPermissionsSlash(model.gpa, ctx.io, model.state, &model.sandbox_badge, .guard, arg_opt);
                if (out.toast) |msg| model.setToast(out.toast_level, msg);
            } else {
                model.sandbox_badge.update("workspace", arg_opt orelse "ask", model.sandbox_badge.afk);
                model.setToast(.info, arg_opt orelse "ask");
            }
        },
        .tools, .fork, .distill, .compact, .tree, .rollback, .vram, .void_cmd, .tasks, .title, .mode_cmd, .profile_cmd, .search, .new_session => {
            if (model.enable_network) {
                const out = try chat_stream.execDaemonSlash(model.gpa, ctx.io, model.state, cmd);
                if (out.reset_entries) {
                    for (model.entries.items) |*e| e.deinit(model.gpa);
                    model.entries.clearRetainingCapacity();
                    model.doc_version +%= 1;
                } else if (cmd == .rollback or cmd == .compact) {
                    reloadSessionHistory(model);
                }
                if (out.system_body) |body| {
                    defer model.gpa.free(body);
                    try model.pushSystem(body);
                }
                if (out.toast) |msg| model.setToast(out.toast_level, msg);
            } else {
                try model.pushSystem("daemon command queued (mock mode)");
            }
        },
    }
}

/// Non-blocking `POST /sessions/:id/cancel` worker used by `Ctrl+X s` immediate interrupt+resend.
pub fn postCancelAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
) void {
    defer gpa.free(session_id);
    const path = gpa.print("/sessions/{s}/cancel", .{session_id}) catch return;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "POST", path, "{}") catch |err| {
        log.debug("async cancel POST failed: {t}", .{err});
        return;
    };
    resp.deinit(gpa);
}

const chat_history = @import("chat_history.zig");

/// Fetches `GET /sessions/<sid>` and populates `entries` with the linearized history of `branch`.
pub const loadSessionHistory = chat_history.loadSessionHistory;

/// Linearizes `branch` from `detail.nodes` and appends reconstructed entries.
pub const populateHistoryFromDetail = chat_history.populateHistoryFromDetail;

const reloadSessionHistory = chat_history.reloadSessionHistory;

test "parseTasksSnapshot owns all strings after HTTP response buffer is poisoned and freed" {
    const gpa = std.testing.allocator;
    const raw = try gpa.dupe(u8,
        \\{"tasks":[{"id":"t-1","session_id":"s-1","goal":"Inspect repo","status":"running","phase":"thinking","reasoning_effort":"high","steps":2,"max_steps":8,"tool_calls_executed":4,"current_activity":"step 2/8 (high)","live_trace":"reading STATE.md","recent_actions":["read({\"path\":\"docs/STATE.md\"})"],"created_ts":1}]}
    );
    var raw_freed = false;
    errdefer if (!raw_freed) gpa.free(raw);
    var snap = parseTasksSnapshot(gpa, raw) orelse return error.TestUnexpectedResult;
    defer snap.deinit();

    // Poison and free the transient HTTP response buffer to verify zero dangling slices.
    @memset(raw, 0xAA);
    gpa.free(raw);
    raw_freed = true;

    try std.testing.expectEqual(@as(usize, 1), snap.tasks.len);
    try std.testing.expectEqualStrings("t-1", snap.tasks[0].id);
    try std.testing.expectEqualStrings("Inspect repo", snap.tasks[0].goal);
    try std.testing.expectEqualStrings("step 2/8 (high)", snap.tasks[0].current_activity.?);
    try std.testing.expectEqualStrings("reading STATE.md", snap.tasks[0].live_trace.?);
    try std.testing.expectEqualStrings("read({\"path\":\"docs/STATE.md\"})", snap.tasks[0].recent_actions[0]);
}
