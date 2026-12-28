//! Standalone `tau watch` live multi-agent & dynamic VRAM/RAM dashboard (`#19`).
//! Reuses `src/tui/widgets/agent_inspector.zig`, `usage_modal.zig` / `bars.zig`,
//! and `chat_stream` / `chat_agents` over the `tau daemon` Unix socket / HTTP API.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const chat_agents = @import("chat_agents.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.watch);

/// Async events delivered by the `tau watch` background poller & action workers.
pub const WatchEvent = union(enum) {
    snapshot: struct {
        telemetry: ?chat_stream.TelemetrySnapshot = null,
        tasks: ?chat_agents.OwnedTasksSnapshot = null,
    },
    action_toast: struct {
        ok: bool,
        msg: []u8,
    },
};

/// MVU model for standalone `tau watch` live dashboard.
pub const WatchTuiModel = struct {
    gpa: Allocator,
    endpoint: protocol.Endpoint,
    session_filter: ?[]const u8 = null,
    poll_interval_ms: u64 = 800,
    enable_network: bool = true,

    telemetry: chat_stream.TelemetrySnapshot = .{},
    tasks_owned: ?chat_agents.OwnedTasksSnapshot = null,
    selected_idx: usize = 0,
    zoomed: bool = false,
    show_vram_pane: bool = true,

    steer_active: bool = false,
    steer_buf: [256]u8 = @splat(0),
    steer_len: usize = 0,

    toast_buf: [160]u8 = @splat(0),
    toast_len: usize = 0,
    toast_level: tui.widgets.Toast.Level = .info,
    spinner: tui.widgets.Spinner = .{},

    poller_started: bool = false,
    poller_cancel: std.atomic.Value(bool) = .init(false),
    poller_future: ?std.Io.Future(void) = null,

    /// Custom async event type required by `tui.app.App`.
    pub const CustomEvent = WatchEvent;

    /// Initializes a `WatchTuiModel` bound to `endpoint`.
    pub fn init(gpa: Allocator, endpoint: protocol.Endpoint, session_filter: ?[]const u8, poll_interval_ms: u64) WatchTuiModel {
        return .{
            .gpa = gpa,
            .endpoint = endpoint,
            .session_filter = session_filter,
            .poll_interval_ms = @max(@as(u64, 250), @min(poll_interval_ms, 10_000)),
        };
    }

    /// Cancels/joins the background poller and releases owned snapshots.
    pub fn deinit(self: *WatchTuiModel, io: std.Io) void {
        self.poller_cancel.store(true, .release);
        if (self.poller_future) |*fut| {
            fut.cancel(io);
            self.poller_future = null;
        }
        if (self.tasks_owned) |*t| {
            t.deinit();
            self.tasks_owned = null;
        }
    }

    /// Sets a transient toast status message.
    pub fn setToast(self: *WatchTuiModel, level: tui.widgets.Toast.Level, msg: []const u8) void {
        const n = @min(msg.len, self.toast_buf.len);
        @memcpy(self.toast_buf[0..n], msg[0..n]);
        self.toast_len = n;
        self.toast_level = level;
    }

    /// Replaces the cached tasks snapshot and clamps selection cleanly.
    pub fn setTasks(self: *WatchTuiModel, snap: chat_agents.OwnedTasksSnapshot) void {
        if (self.tasks_owned) |*old| old.deinit();
        self.tasks_owned = snap;
        const n = self.taskSlice().len;
        if (n == 0) {
            self.selected_idx = 0;
        } else if (self.selected_idx >= n) {
            self.selected_idx = n - 1;
        }
    }

    /// Returns the current borrowed slice of tasks.
    pub fn taskSlice(self: *const WatchTuiModel) []const protocol.TaskInfo {
        return if (self.tasks_owned) |*t| t.tasks else &.{};
    }

    /// Counts currently running tasks.
    pub fn runningCount(self: *const WatchTuiModel) u32 {
        var c: u32 = 0;
        for (self.taskSlice()) |t| {
            if (t.status == .running) c += 1;
        }
        return c;
    }

    /// Handles every `AppEvent(WatchEvent)` from keyboard, resize, tick, or poller.
    pub fn update(
        self: *WatchTuiModel,
        ev: tui.app.AppEvent(WatchEvent),
        ctx: *tui.app.Context(WatchEvent),
    ) Allocator.Error!void {
        switch (ev) {
            .tick => {
                if (self.enable_network and !self.poller_started) {
                    self.poller_started = true;
                    const filter_copy: ?[]u8 = if (self.session_filter) |sf|
                        self.gpa.dupe(u8, sf) catch null
                    else
                        null;
                    self.poller_future = ctx.io.concurrent(watchPollerWorker, .{
                        self.gpa,
                        ctx.io,
                        self.endpoint,
                        filter_copy,
                        self.poll_interval_ms,
                        &self.poller_cancel,
                        ctx.queue,
                    }) catch blk: {
                        if (filter_copy) |fc| self.gpa.free(fc);
                        break :blk null;
                    };
                }
                if (self.runningCount() > 0 or self.telemetry.active_slots > 0) {
                    self.spinner.advance();
                    ctx.markDirty();
                }
            },
            .resize => ctx.markDirty(),
            .key => |k| try self.handleKey(k, ctx),
            .custom => |c| switch (c) {
                .snapshot => |snap| {
                    if (snap.telemetry) |tel| self.telemetry = tel;
                    if (snap.tasks) |ts| self.setTasks(ts);
                    ctx.markDirty();
                },
                .action_toast => |at| {
                    defer self.gpa.free(at.msg);
                    self.setToast(if (at.ok) .success else .err, at.msg);
                    ctx.markDirty();
                },
            },
            else => {},
        }
    }

    fn handleKey(
        self: *WatchTuiModel,
        k: tui.input.KeyEvent,
        ctx: *tui.app.Context(WatchEvent),
    ) Allocator.Error!void {
        if (k.kind == .release) return;
        if (k.isCtrlC()) {
            ctx.quit();
            return;
        }

        if (self.steer_active) {
            switch (k.code) {
                .escape => {
                    self.steer_active = false;
                    self.steer_len = 0;
                    ctx.markDirty();
                },
                .backspace => {
                    if (self.steer_len > 0) self.steer_len -= 1;
                    ctx.markDirty();
                },
                .enter => {
                    const msg = std.mem.trim(u8, self.steer_buf[0..self.steer_len], " \t");
                    const tasks = self.taskSlice();
                    if (msg.len > 0 and self.selected_idx < tasks.len) {
                        const t = tasks[self.selected_idx];
                        if (self.enable_network) {
                            const tid = try self.gpa.dupe(u8, t.id);
                            errdefer self.gpa.free(tid);
                            const mdup = try self.gpa.dupe(u8, msg);
                            ctx.spawn(watchSteerWorker, .{ self.gpa, ctx.io, self.endpoint, tid, mdup, ctx.queue }) catch {
                                self.gpa.free(tid);
                                self.gpa.free(mdup);
                            };
                        }
                        self.setToast(.success, "steer queued to agent");
                    }
                    self.steer_active = false;
                    self.steer_len = 0;
                    ctx.markDirty();
                },
                .char => |cp| {
                    if (!k.mods.ctrl and !k.mods.alt and cp >= 0x20 and cp <= 0x10FFFF) {
                        var ubuf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                        if (n > 0 and self.steer_len + n <= self.steer_buf.len) {
                            @memcpy(self.steer_buf[self.steer_len .. self.steer_len + n], ubuf[0..n]);
                            self.steer_len += n;
                            ctx.markDirty();
                        }
                    }
                },
                else => {},
            }
            return;
        }

        const n_tasks = self.taskSlice().len;
        switch (k.code) {
            .up => {
                if (self.selected_idx > 0) self.selected_idx -= 1;
                ctx.markDirty();
            },
            .down => {
                if (n_tasks > 0 and self.selected_idx + 1 < n_tasks) self.selected_idx += 1;
                ctx.markDirty();
            },
            .escape => {
                if (self.zoomed) {
                    self.zoomed = false;
                    ctx.markDirty();
                } else {
                    ctx.quit();
                }
            },
            .char => |cp| {
                if (k.mods.ctrl or k.mods.alt) return;
                switch (cp) {
                    'q', 'Q' => ctx.quit(),
                    'k' => {
                        if (self.selected_idx > 0) self.selected_idx -= 1;
                        ctx.markDirty();
                    },
                    'j' => {
                        if (n_tasks > 0 and self.selected_idx + 1 < n_tasks) self.selected_idx += 1;
                        ctx.markDirty();
                    },
                    'z', 'Z' => {
                        self.zoomed = !self.zoomed;
                        ctx.markDirty();
                    },
                    'v', 'V' => {
                        self.show_vram_pane = !self.show_vram_pane;
                        ctx.markDirty();
                    },
                    's', 'S' => {
                        if (self.selected_idx < n_tasks and self.taskSlice()[self.selected_idx].status == .running) {
                            self.steer_active = true;
                            self.steer_len = 0;
                            ctx.markDirty();
                        } else {
                            self.setToast(.info, "select a running agent to steer");
                            ctx.markDirty();
                        }
                    },
                    'x', 'X' => {
                        if (self.selected_idx < n_tasks and self.taskSlice()[self.selected_idx].status == .running) {
                            const tid = try self.gpa.dupe(u8, self.taskSlice()[self.selected_idx].id);
                            if (self.enable_network) {
                                ctx.spawn(watchCancelWorker, .{ self.gpa, ctx.io, self.endpoint, tid, ctx.queue }) catch self.gpa.free(tid);
                            } else {
                                self.gpa.free(tid);
                            }
                            self.setToast(.warning, "cancel requested for agent");
                            ctx.markDirty();
                        }
                    },
                    'r', 'R' => {
                        if (self.enable_network) {
                            const fc: ?[]u8 = if (self.session_filter) |sf| self.gpa.dupe(u8, sf) catch null else null;
                            ctx.spawn(watchRefreshOnceWorker, .{ self.gpa, ctx.io, self.endpoint, fc, ctx.queue }) catch {
                                if (fc) |p| self.gpa.free(p);
                            };
                        }
                        self.setToast(.info, "refreshing telemetry & agents…");
                        ctx.markDirty();
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    /// Renders header, live AgentInspector + dynamic VRAM/RAM pane, optional toast, and bottom status bar.
    pub fn view(self: *const WatchTuiModel, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
        const full: tui.buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        const avail = tui.layout.SizeLimits.fromRect(full);
        const toast: tui.widgets.Toast = .{
            .text = self.toast_buf[0..self.toast_len],
            .level = self.toast_level,
        };

        var left_buf: [160]u8 = undefined;
        const model_s = if (self.telemetry.modelSlice().len > 0) self.telemetry.modelSlice() else "unloaded";
        const left_txt = std.mem.print(
            &left_buf,
            "{s} · VRAM {d}/{d} MiB · {d:.1} t/s · running:{d}/{d}",
            .{
                model_s,
                self.telemetry.vram_used_mib,
                self.telemetry.vram_total_mib,
                self.telemetry.decode_tps,
                self.runningCount(),
                self.taskSlice().len,
            },
        ) catch "tau watch";
        const status: tui.widgets.StatusBar = .{
            .left = left_txt,
            .right = "↑↓ select · s steer · x cancel · v vram · z zoom · r refresh · q quit",
        };

        const rects = tui.layout.solveVertical(full, .{
            .header = tui.layout.SizeHint.fixedHeight(if (avail.class() == .compact) 1 else 2),
            .body = tui.layout.SizeHint.expand(1, 20, 6),
            .toast = toast.measure(avail),
            .status = status.measure(avail),
        });

        self.renderHeader(surf.sub(rects.header), theme);

        if (!rects.body.isEmpty()) {
            var views_buf: [32]tui.widgets.agent_inspector.AgentView = undefined;
            const views = self.collectViews(&views_buf);
            const insp: tui.widgets.AgentInspector = .{
                .agents = views,
                .selected_idx = self.selected_idx,
                .focused = true,
                .zoomed = self.zoomed,
                .is_modal = false,
                .steer_active = self.steer_active,
                .steer_text = self.steer_buf[0..self.steer_len],
                .spinner_glyph = self.spinner.glyph(),
            };

            if (!self.show_vram_pane or self.zoomed or rects.body.h < 10) {
                insp.render(surf.sub(rects.body), theme);
            } else if (rects.body.w >= 112) {
                const cols = tui.layout.solveHorizontal(rects.body, .{
                    .agents = tui.layout.SizeHint.expand(3, 48, rects.body.h),
                    .vram = tui.layout.SizeHint{
                        .min = .{ .w = 42, .h = rects.body.h },
                        .preferred = .{ .w = 50, .h = rects.body.h },
                        .max = .{ .w = 62, .h = rects.body.h },
                        .flex = 2,
                    },
                });
                insp.render(surf.sub(cols.agents), theme);
                self.renderVramPane(surf.sub(cols.vram), theme);
            } else {
                const rows = tui.layout.solveVertical(rects.body, .{
                    .agents = tui.layout.SizeHint.expand(2, rects.body.w, 6),
                    .vram = tui.layout.SizeHint{
                        .min = .{ .w = rects.body.w, .h = 6 },
                        .preferred = .{ .w = rects.body.w, .h = 9 },
                        .max = .{ .w = rects.body.w, .h = 11 },
                    },
                });
                insp.render(surf.sub(rows.agents), theme);
                self.renderVramPane(surf.sub(rows.vram), theme);
            }
        }

        if (!rects.toast.isEmpty()) toast.render(surf.sub(rects.toast), theme);
        if (!rects.status.isEmpty()) status.render(surf.sub(rects.status), theme);
    }

    fn renderHeader(self: *const WatchTuiModel, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
        if (surf.width() == 0 or surf.height() == 0) return;
        var x: u16 = 1;
        x += surf.putText(x, 0, "tau watch", theme.accent.merge(.{ .attrs = .{ .bold = true } }));
        x += surf.putText(x, 0, " · ", theme.muted);
        if (self.session_filter) |sf| {
            x += surf.putText(x, 0, "session:", theme.muted);
            x += surf.putText(x, 0, sf, theme.accent_soft);
        } else {
            x += surf.putText(x, 0, "all sessions", theme.accent_soft);
        }
        x += surf.putText(x, 0, " · ", theme.muted);
        if (self.runningCount() > 0 or self.telemetry.active_slots > 0) {
            surf.putChar(x, 0, self.spinner.glyph(), theme.warning);
            x += 2;
            x += surf.putText(x, 0, "live", theme.success);
        } else {
            x += surf.putText(x, 0, "idle", theme.muted);
        }
        if (surf.height() >= 2) {
            surf.drawHLine(0, 1, surf.width(), '─', theme.border);
        }
    }

    fn renderVramPane(self: *const WatchTuiModel, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
        if (surf.width() < 20 or surf.height() < 5) return;
        const rect: tui.buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.drawBox(rect, .rounded, theme.border, "live VRAM / RAM & telemetry", theme.accent_soft);
        const inner = surf.sub(.{ .x = 2, .y = 1, .w = surf.width() -| 4, .h = surf.height() -| 2 });
        if (inner.width() < 12 or inner.height() < 3) return;

        const t = self.telemetry;
        var y: u16 = 0;
        var buf: [160]u8 = undefined;

        const model_s = if (t.modelSlice().len > 0) t.modelSlice() else "unloaded";
        const mline = std.mem.print(&buf, "Model  {s}  (slots {d}/{d})", .{ model_s, t.active_slots, t.max_slots }) catch model_s;
        _ = inner.putText(0, y, mline, theme.text);
        y += 1;

        if (y < inner.height()) {
            const vram_segs = [_]tui.widgets.bars.Segment{
                .{ .color = .blue, .value = t.moe_vram_mib },
                .{ .color = .cyan, .value = t.kv_vram_mib },
                .{ .color = .magenta, .value = t.vis_vram_mib + t.img_vram_mib },
                .{ .color = .green, .value = t.stt_vram_mib + t.tts_vram_mib + t.jev_vram_mib + t.aux_vram_mib },
            };
            var suf_buf: [32]u8 = undefined;
            const suf = std.mem.print(&suf_buf, "{d}/{d}M", .{ t.vram_used_mib, t.vram_total_mib }) catch "";
            const vbar: tui.widgets.StackedBar = .{
                .label = "VRAM",
                .segments = &vram_segs,
                .total = @max(t.vram_total_mib, t.vram_used_mib),
                .ceiling = t.vram_ceiling_mib,
                .suffix = suf,
            };
            vbar.render(inner.sub(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }), theme);
            y += 1;
        }

        if (y < inner.height()) {
            const ram_segs = [_]tui.widgets.bars.Segment{
                .{ .color = .yellow, .value = t.moe_host_mib },
                .{ .color = .cyan, .value = t.kv_host_mib },
                .{ .color = .bright_black, .value = t.ram_used_mib -| (t.moe_host_mib + t.kv_host_mib) },
            };
            var suf_buf: [32]u8 = undefined;
            const suf = std.mem.print(&suf_buf, "{d}/{d}M", .{ t.ram_used_mib, t.ram_total_mib }) catch "";
            const rbar: tui.widgets.StackedBar = .{
                .label = "RAM ",
                .segments = &ram_segs,
                .total = @max(t.ram_total_mib, t.ram_used_mib),
                .suffix = suf,
            };
            rbar.render(inner.sub(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }), theme);
            y += 1;
        }

        if (y < inner.height()) {
            const kline = std.mem.print(
                &buf,
                "Speed  decode {d:.1} t/s · prefill {d:.0} t/s · kv {d}/{d}",
                .{ t.decode_tps, t.prefill_tps, t.kv_used_tokens, t.max_ctx },
            ) catch "";
            _ = inner.putText(0, y, kline, theme.muted);
            y += 1;
        }

        if (y < inner.height() and t.moePolicySlice().len > 0) {
            const moeline = std.mem.print(
                &buf,
                "MoE    policy={s} · resident {d:.0}% · hit {d:.1}%",
                .{ t.moePolicySlice(), t.moe_resident_pct, t.moe_hit_rate },
            ) catch "";
            _ = inner.putText(0, y, moeline, theme.muted);
            y += 1;
        }

        if (y < inner.height() and (t.loop_max > 0 or t.active_crons > 0)) {
            const aline = std.mem.print(
                &buf,
                "Auto   /loop {d}/{d} · crons {d} · queue {d}",
                .{ t.loop_iter, t.loop_max, t.active_crons, t.queued_requests },
            ) catch "";
            _ = inner.putText(0, y, aline, theme.accent_soft);
        }
    }

    fn collectViews(
        self: *const WatchTuiModel,
        out_buf: *[32]tui.widgets.agent_inspector.AgentView,
    ) []const tui.widgets.agent_inspector.AgentView {
        var count: usize = 0;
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
            };
            count += 1;
        }
        return out_buf[0..count];
    }
};

fn watchPollerWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_filter: ?[]u8,
    interval_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
    queue: *std.Io.Queue(tui.app.AppEvent(WatchEvent)),
) void {
    defer if (session_filter) |sf| gpa.free(sf);
    const sid = session_filter orelse "";

    // Event-driven subscriber backed by `GET /events?after=<seq>` (`#48`) so idle `tau watch`
    // uses zero polling CPU; refreshes immediately on daemon events with a backoff fallback.
    const StreamCtx = struct {
        gpa: Allocator,
        io: std.Io,
        endpoint: protocol.Endpoint,
        sid: []const u8,
        queue: *std.Io.Queue(tui.app.AppEvent(WatchEvent)),
        cursor: u64 = 0,
        epoch: u64 = 0,

        fn pushSnapshot(self: *@This()) void {
            const tel = chat_stream.fetchTelemetryOnce(self.gpa, self.io, self.endpoint);
            const tasks = chat_agents.fetchTasksOnce(self.gpa, self.io, self.endpoint, self.sid);
            if (tel != null or tasks != null) {
                self.queue.putOne(self.io, .{ .custom = .{ .snapshot = .{ .telemetry = tel, .tasks = tasks } } }) catch {
                    if (tasks) |t_val| {
                        var t = t_val;
                        t.deinit();
                    }
                };
            }
        }

        fn onLine(raw: *anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.json.parseFromSlice(protocol.notify.DaemonEvent, self.gpa, line, .{ .ignore_unknown_fields = true })) |p| {
                defer p.deinit();
                if (p.value.seq > self.cursor) self.cursor = p.value.seq;
                if (p.value.epoch > 0) self.epoch = p.value.epoch;
            } else |err| log.debug("watch /events parse skipped: {t}", .{err});
            self.pushSnapshot();
        }
    };

    var sctx: StreamCtx = .{ .gpa = gpa, .io = io, .endpoint = endpoint, .sid = sid, .queue = queue };
    sctx.pushSnapshot();

    while (!cancel_flag.load(.acquire)) {
        var path_buf: [128]u8 = undefined;
        const path = if (sctx.epoch > 0)
            std.mem.print(&path_buf, "/events?after={d}&epoch={d}", .{ sctx.cursor, sctx.epoch }) catch "/events"
        else
            std.mem.print(&path_buf, "/events?after={d}", .{sctx.cursor}) catch "/events";

        const ok = if (http.getSseCancelable(gpa, io, endpoint, path, cancel_flag, .{
            .ctx = &sctx,
            .onJsonLineFn = StreamCtx.onLine,
        })) |_| true else |_| false;
        if (cancel_flag.load(.acquire)) break;
        if (!ok) sctx.pushSnapshot();

        var slept: u64 = 0;
        const wait_ms = @max(interval_ms, 500);
        while (slept < wait_ms and !cancel_flag.load(.acquire)) {
            const step = @min(@as(u64, 100), wait_ms - slept);
            io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch break;
            slept += step;
        }
    }
}

fn watchRefreshOnceWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_filter: ?[]u8,
    queue: *std.Io.Queue(tui.app.AppEvent(WatchEvent)),
) void {
    defer if (session_filter) |sf| gpa.free(sf);
    const tel = chat_stream.fetchTelemetryOnce(gpa, io, endpoint);
    const tasks = chat_agents.fetchTasksOnce(gpa, io, endpoint, session_filter orelse "");
    queue.putOne(io, .{ .custom = .{ .snapshot = .{ .telemetry = tel, .tasks = tasks } } }) catch {
        if (tasks) |t_val| {
            var t = t_val;
            t.deinit();
        }
    };
}

fn watchSteerWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    task_id: []u8,
    msg: []u8,
    queue: *std.Io.Queue(tui.app.AppEvent(WatchEvent)),
) void {
    defer gpa.free(task_id);
    defer gpa.free(msg);
    const path = gpa.print("/tasks/{s}/message", .{task_id}) catch return;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.MessageTaskRequest{ .message = msg }, .{}) catch return;
    defer gpa.free(body);
    var ok = false;
    if (http.requestJson(gpa, io, endpoint, "POST", path, body)) |*r_val| {
        var r = r_val.*;
        ok = r.status == 200;
        r.deinit(gpa);
    } else |err| {
        log.warn("watch steer failed: {t}", .{err});
    }
    const toast = gpa.dupe(u8, if (ok) "steer delivered" else "steer failed") catch return;
    queue.putOne(io, .{ .custom = .{ .action_toast = .{ .ok = ok, .msg = toast } } }) catch gpa.free(toast);
}

fn watchCancelWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    task_id: []u8,
    queue: *std.Io.Queue(tui.app.AppEvent(WatchEvent)),
) void {
    defer gpa.free(task_id);
    const path = gpa.print("/tasks/{s}/cancel", .{task_id}) catch return;
    defer gpa.free(path);
    var ok = false;
    if (http.requestJson(gpa, io, endpoint, "POST", path, "{}")) |*r_val| {
        var r = r_val.*;
        ok = r.status == 200;
        r.deinit(gpa);
    } else |err| {
        log.warn("watch cancel failed: {t}", .{err});
    }
    const toast = gpa.dupe(u8, if (ok) "agent cancelled" else "cancel failed") catch return;
    queue.putOne(io, .{ .custom = .{ .action_toast = .{ .ok = ok, .msg = toast } } }) catch gpa.free(toast);
}

/// Runs the standalone `tau watch` live dashboard on `io`, returning `0` on clean exit.
pub fn runInteractive(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_filter: ?[]const u8,
    poll_interval_ms: u64,
    term_env: tui.term.TermEnv,
) u8 {
    var model = WatchTuiModel.init(gpa, endpoint, session_filter, poll_interval_ms);
    defer model.deinit(io);
    if (chat_stream.fetchTelemetryOnce(gpa, io, endpoint)) |snap| {
        model.telemetry = snap;
    }
    if (chat_agents.fetchTasksOnce(gpa, io, endpoint, session_filter orelse "")) |ts| {
        model.setTasks(ts);
    }
    tui.app.App(WatchTuiModel).run(gpa, io, &model, .{
        .term_opts = chat_tui.termOptions(term_env),
        .tick_interval_ms = 100,
        .frame_budget_ms = 16,
        .theme_light = tui.style.Theme.light,
    }) catch |err| {
        log.warn("tau watch TUI failed: {t}", .{err});
        return 1;
    };
    return 0;
}

test "WatchTuiModel renders multi-agent inspector + dynamic VRAM/RAM bars and handles steer/navigation (#19)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var model = WatchTuiModel.init(gpa, .{ .unix = "/tmp/nonexistent-watch.sock" }, null, 500);
    defer model.deinit(io);
    model.enable_network = false;

    model.telemetry.setModel("qwen4-35b-a3b");
    model.telemetry.setMoePolicy("elastic");
    model.telemetry.vram_used_mib = 18_400;
    model.telemetry.vram_total_mib = 24_576;
    model.telemetry.vram_ceiling_mib = 22_000;
    model.telemetry.moe_vram_mib = 14_000;
    model.telemetry.kv_vram_mib = 3_200;
    model.telemetry.ram_used_mib = 12_000;
    model.telemetry.ram_total_mib = 65_536;
    model.telemetry.decode_tps = 84.5;
    model.telemetry.max_ctx = 262_144;
    model.telemetry.kv_used_tokens = 12_400;

    const tasks_json =
        \\{"tasks":[{"id":"t-1","session_id":"s-1","goal":"Audit KV cache","status":"running","phase":"thinking","reasoning_effort":"high","steps":3,"max_steps":12,"tool_calls_executed":2,"elapsed_s":11,"current_activity":"read(src/llm/sse.zig)","live_trace":"Inspecting SSE usage delta..."},{"id":"t-2","session_id":"s-1","goal":"Run qa tests","status":"done","phase":"idle","reasoning_effort":"low","steps":4,"max_steps":10,"tool_calls_executed":3,"elapsed_s":8,"summary":"All tests green"}]}
    ;
    const snap = chat_agents.parseTasksSnapshot(gpa, tasks_json).?;
    model.setTasks(snap);

    var harness = try tui.app.TestHarness(WatchTuiModel).init(gpa, io, &model, 130, 28, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.send(.{ .tick = 1 });

    var saw_title = false;
    var saw_vram = false;
    var saw_agent = false;
    for (0..28) |y| {
        const row = try harness.rowTextAlloc(@intCast(y));
        defer gpa.free(row);
        if (std.mem.find(u8, row, "tau watch") != null) saw_title = true;
        if (std.mem.find(u8, row, "VRAM") != null and std.mem.find(u8, row, "18400/24576M") != null) saw_vram = true;
        if (std.mem.find(u8, row, "t-1") != null) saw_agent = true;
    }
    try std.testing.expect(saw_title);
    try std.testing.expect(saw_vram);
    try std.testing.expect(saw_agent);

    // Open steer prompt (`s`), type steer text, submit (`Enter`), navigate down (`j`), toggle VRAM (`v`), quit (`q`).
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 's' } } });
    try std.testing.expect(model.steer_active);
    for ("focus on OOM path") |c| {
        _ = try harness.send(.{ .key = .{ .code = .{ .char = c } } });
    }
    _ = try harness.send(.{ .key = .{ .code = .enter } });
    try std.testing.expect(!model.steer_active);
    try std.testing.expect(std.mem.find(u8, model.toast_buf[0..model.toast_len], "steer queued") != null);

    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'j' } } });
    try std.testing.expectEqual(@as(usize, 1), model.selected_idx);

    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'v' } } });
    try std.testing.expect(!model.show_vram_pane);

    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'q' } } });
    try std.testing.expect(harness.should_quit);
}
