//! Async `std.Io` SSE turn worker bridging `tau daemon` turn events onto
//! `tui.app.App`'s unified `std.Io.Queue` for `tau chat`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const slash = @import("slash.zig");
const render = @import("render.zig");
const chat_agents = @import("chat_agents.zig");
const chat_models = @import("chat_models.zig");
const chat_autonomy = @import("chat_autonomy.zig");
const chat_perms = @import("chat_perms.zig");
const chat_shell = @import("chat_shell.zig");
const chat_desktop = @import("chat_desktop.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

/// Static slash command catalogue powering the fuzzy autocomplete popup.
pub const slash_catalog = [_]tui.widgets.select.Item{
    .{ .label = "/help", .detail = "show available commands" },
    .{ .label = "/thoughts", .detail = "toggle reasoning trace display" },
    .{ .label = "/reasoning ", .detail = "set effort: off|low|medium|high|auto" },
    .{ .label = "/tools", .detail = "list registered daemon tools" },
    .{ .label = "/allow ", .detail = "restrict allowed tools (csv or all|none)" },
    .{ .label = "/image ", .detail = "attach PNG/JPEG image to next turn" },
    .{ .label = "/fork ", .detail = "fork current session branch" },
    .{ .label = "/branch ", .detail = "switch active DAG branch" },
    .{ .label = "/distill ", .detail = "run isolated fork-and-distill sub-task" },
    .{ .label = "/compact", .detail = "compact session history" },
    .{ .label = "/tree", .detail = "inspect session DAG branches" },
    .{ .label = "/rollback ", .detail = "rollback branch to node id" },
    .{ .label = "/vram", .detail = "inspect neutrino VRAM budget" },
    .{ .label = "/model", .detail = "list, hot-swap (/model <id>), or unload active LLM" },
    .{ .label = "/loop ", .detail = "autonomous goal loop (--max N --verify \"cmd\" <goal> | stop | status)" },
    .{ .label = "/cron", .detail = "list, pause, resume, or cancel persistent cron jobs" },
    .{ .label = "/void", .detail = "inspect /void/ workspace or '/void promote <path> [name]'" },
    .{ .label = "/perms", .detail = "inspect, grant (/perms grant [--project] <cap>), or revoke capabilities" },
    .{ .label = "/afk ", .detail = "toggle AFK mode (on|off) — denies interactive elevations" },
    .{ .label = "/guard ", .detail = "set elevation guard policy: ask|auto|strict|disabled (Shift+Tab)" },
    .{ .label = "/usage", .detail = "session tokens, cache & dynamic VRAM popup" },
    .{ .label = "/agents", .detail = "toggle live agent inspector (Alt+A)" },
    .{ .label = "/queue ", .detail = "queue message for after current turn (usable anywhere in prompt)" },
    .{ .label = "/tasks", .detail = "list background async tasks" },
    .{ .label = "/title ", .detail = "rename current session title" },
    .{ .label = "/mode ", .detail = "list modes or switch session mode" },
    .{ .label = "/profile ", .detail = "list profiles or select model profile" },
    .{ .label = "/new", .detail = "start a fresh session" },
    .{ .label = "/quit", .detail = "exit tau chat" },
};

/// One uploaded Kitty image embedded inside a conversation feed entry.
pub const EntryImage = struct {
    image_id: u32,
    px_w: u32,
    px_h: u32,
    label: []u8,
    /// Retained PNG bytes so the image can be re-uploaded cleanly if scrolled off-screen & back on Ghostty.
    png_bytes: []u8 = &.{},
    needs_reupload: bool = false,

    /// Frees the owned label and PNG buffers.
    pub fn deinit(self: *EntryImage, gpa: Allocator) void {
        gpa.free(self.label);
        if (self.png_bytes.len > 0) gpa.free(self.png_bytes);
    }
};

/// One chronologically ordered block inside an assistant `ChatEntry`.
pub const EntryBlock = struct {
    kind: Kind,
    body: std.ArrayList(u8) = .empty,

    /// Block kind rendered in exact stream/history arrival order.
    pub const Kind = enum {
        thought,
        tool,
        text,
    };

    /// Releases owned body buffer.
    pub fn deinit(self: *EntryBlock, gpa: Allocator) void {
        self.body.deinit(gpa);
    }
};

/// One chat conversation entry stored in `ChatTuiModel`.
pub const ChatEntry = struct {
    role: Role,
    /// Flat message text for `.user` and `.system` entries.
    text: std.ArrayList(u8) = .empty,
    /// Chronologically ordered thought / text / tool blocks for `.assistant` entries.
    blocks: std.ArrayList(EntryBlock) = .empty,
    meta: std.ArrayList(u8) = .empty,
    stop_warning: std.ArrayList(u8) = .empty,
    thinking_budget_hit: bool = false,
    /// Zero or more images rendered inline inside this feed entry.
    images: std.ArrayList(EntryImage) = .empty,

    /// Message origin role.
    pub const Role = enum {
        user,
        assistant,
        system,
        shell,
    };

    /// Appends a streaming reasoning delta to the active `.thought` block or opens a new one.
    pub fn appendThought(self: *ChatEntry, gpa: Allocator, delta: []const u8) Allocator.Error!void {
        if (delta.len == 0) return;
        const blk = try self.ensureTailBlock(gpa, .thought);
        try blk.body.appendSlice(gpa, delta);
    }

    /// Appends a streaming text delta to the active `.text` block or opens a new one.
    pub fn appendText(self: *ChatEntry, gpa: Allocator, delta: []const u8) Allocator.Error!void {
        if (delta.len == 0) return;
        const blk = try self.ensureTailBlock(gpa, .text);
        try blk.body.appendSlice(gpa, delta);
    }

    /// Appends a formatted tool call/result line to the active `.tool` block or opens a new one.
    pub fn appendToolLine(self: *ChatEntry, gpa: Allocator, line: []const u8) Allocator.Error!void {
        if (line.len == 0) return;
        const blk = try self.ensureTailBlock(gpa, .tool);
        if (blk.body.items.len > 0) try blk.body.append(gpa, '\n');
        try blk.body.appendSlice(gpa, line);
    }

    fn ensureTailBlock(self: *ChatEntry, gpa: Allocator, kind: EntryBlock.Kind) Allocator.Error!*EntryBlock {
        if (self.blocks.items.len > 0) {
            const last = &self.blocks.items[self.blocks.items.len - 1];
            if (last.kind == kind) return last;
        }
        try self.blocks.append(gpa, .{ .kind = kind });
        return &self.blocks.items[self.blocks.items.len - 1];
    }

    /// Releases all owned buffers.
    pub fn deinit(self: *ChatEntry, gpa: Allocator) void {
        self.text.deinit(gpa);
        for (self.blocks.items) |*blk| blk.deinit(gpa);
        self.blocks.deinit(gpa);
        self.meta.deinit(gpa);
        self.stop_warning.deinit(gpa);
        for (self.images.items) |*img| img.deinit(gpa);
        self.images.deinit(gpa);
    }
};

/// Formats a tool invocation into syntax-highlightable transcript lines (`eval` Lisp, `bash` sh, or JSON args).
pub fn formatToolNoteAlloc(gpa: Allocator, name: []const u8, args_json: []const u8) Allocator.Error![]u8 {
    if (std.mem.eql(u8, name, "eval")) {
        const EvalPreview = struct {
            code: ?[]const u8 = null,
            file: ?[]const u8 = null,
            dry_run: ?bool = null,
        };
        if (std.json.parseFromSlice(EvalPreview, gpa, args_json, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            const dry_tag: []const u8 = if (parsed.value.dry_run orelse false) " [dry-run]" else "";
            if (parsed.value.file) |f| {
                try out.print(gpa, "▶ eval{s} {s}", .{ dry_tag, f });
                return out.toOwnedSlice(gpa);
            }
            if (parsed.value.code) |code| {
                try out.print(gpa, "▶ eval{s}\n", .{dry_tag});
                var lines = std.mem.splitScalar(u8, code, '\n');
                var count: usize = 0;
                while (lines.next()) |ln| {
                    if (count >= 8) {
                        try out.appendSlice(gpa, "  lisp| …");
                        break;
                    }
                    if (count > 0) try out.append(gpa, '\n');
                    try out.print(gpa, "  lisp| {s}", .{std.mem.trimEnd(u8, ln, "\r")});
                    count += 1;
                }
                return out.toOwnedSlice(gpa);
            }
        } else |err| {
            log.debug("eval preview json parse skipped: {t}", .{err});
        }
    }
    if (std.mem.eql(u8, name, "bash")) {
        const BashPreview = struct { cmd: []const u8 };
        if (std.json.parseFromSlice(BashPreview, gpa, args_json, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            return gpa.print("▶ bash\n  sh| {s}", .{chat.firstLineClip(parsed.value.cmd, 120)});
        } else |err| {
            log.debug("bash preview json parse skipped: {t}", .{err});
        }
    }
    return gpa.print("▶ {s}({s})", .{ name, chat.firstLineClip(args_json, 96) });
}

/// Live telemetry snapshot polled from `tau daemon` (`GET /llm/telemetry`).
pub const TelemetrySnapshot = struct {
    model_buf: [64]u8 = @splat(0),
    model_len: u8 = 0,
    moe_policy_buf: [24]u8 = @splat(0),
    moe_policy_len: u8 = 0,
    max_ctx: u64 = 0,
    kv_used_tokens: u64 = 0,
    kv_total_tokens: u64 = 0,
    shared_prefix_pages: u64 = 0,
    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,
    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    moe_hit_rate: f64 = 0.0,
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,
    vis_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    aux_vram_mib: u64 = 0,
    aux_pinned_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
    void_scratch_bytes: u64 = 0,
    void_media_bytes: u64 = 0,
    void_bindings: u32 = 0,
    void_stale_bindings: u32 = 0,
    void_groups: u32 = 0,
    loop_iter: u32 = 0,
    loop_max: u32 = 0,
    active_crons: u32 = 0,
    upstream_ok: bool = false,

    /// Returns the loaded model identifier slice (empty when not yet reported).
    pub fn modelSlice(self: *const TelemetrySnapshot) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    /// Stores a model name into the inline fixed buffer (zero allocation).
    pub fn setModel(self: *TelemetrySnapshot, name: []const u8) void {
        const n = @min(name.len, self.model_buf.len);
        @memcpy(self.model_buf[0..n], name[0..n]);
        self.model_len = @intCast(n);
    }

    /// Returns the active MoE eviction policy label slice.
    pub fn moePolicySlice(self: *const TelemetrySnapshot) []const u8 {
        return self.moe_policy_buf[0..self.moe_policy_len];
    }

    /// Stores the active MoE policy name into the inline fixed buffer.
    pub fn setMoePolicy(self: *TelemetrySnapshot, name: []const u8) void {
        const n = @min(name.len, self.moe_policy_buf.len);
        @memcpy(self.moe_policy_buf[0..n], name[0..n]);
        self.moe_policy_len = @intCast(n);
    }

    /// Projects this snapshot into `tui.widgets.usage_modal.TelemetryData`.
    pub fn toModalData(
        self: *const TelemetrySnapshot,
        fallback_model: ?[]const u8,
        session_id: []const u8,
        branch: []const u8,
        streaming: bool,
    ) tui.widgets.usage_modal.TelemetryData {
        const ms = self.modelSlice();
        return .{
            .model = if (std.mem.eql(u8, ms, "none")) "unloaded" else if (ms.len > 0) ms else (fallback_model orelse "unloaded"),
            .session_id = session_id,
            .branch = branch,
            .upstream_ok = self.upstream_ok,
            .streaming = streaming,
            .max_ctx = self.max_ctx,
            .kv_used_tokens = self.kv_used_tokens,
            .kv_total_tokens = self.kv_total_tokens,
            .shared_prefix_pages = self.shared_prefix_pages,
            .active_slots = self.active_slots,
            .max_slots = self.max_slots,
            .queued_requests = self.queued_requests,
            .running_tasks = self.running_tasks,
            .decode_tps = self.decode_tps,
            .prefill_tps = self.prefill_tps,
            .vram_used_mib = self.vram_used_mib,
            .vram_total_mib = self.vram_total_mib,
            .vram_ceiling_mib = self.vram_ceiling_mib,
            .moe_vram_mib = self.moe_vram_mib,
            .moe_host_mib = self.moe_host_mib,
            .moe_resident_pct = self.moe_resident_pct,
            .moe_hit_rate = self.moe_hit_rate,
            .moe_policy = self.moePolicySlice(),
            .kv_vram_mib = self.kv_vram_mib,
            .kv_host_mib = self.kv_host_mib,
            .vis_vram_mib = self.vis_vram_mib,
            .stt_vram_mib = self.stt_vram_mib,
            .tts_vram_mib = self.tts_vram_mib,
            .jev_vram_mib = self.jev_vram_mib,
            .img_vram_mib = self.img_vram_mib,
            .aux_vram_mib = self.aux_vram_mib,
            .aux_pinned_mib = self.aux_pinned_mib,
            .ram_used_mib = self.ram_used_mib,
            .ram_total_mib = self.ram_total_mib,
            .void_scratch_bytes = self.void_scratch_bytes,
            .void_media_bytes = self.void_media_bytes,
            .void_bindings = self.void_bindings,
            .void_stale_bindings = self.void_stale_bindings,
            .void_groups = self.void_groups,
        };
    }
};

/// Token usage & throughput reported on turn progress/completion.
pub const TurnUsageSnapshot = struct {
    prompt_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    steps: u32 = 0,
    dt_ms: u64 = 0,
    decode_tps: f64 = 0.0,
    is_final: bool = false,
    thinking_budget_hit: bool = false,
};

/// Async events pushed from background SSE turn / daemon workers onto `tui.App`'s `std.Io.Queue`.
pub const ChatAsyncEvent = union(enum) {
    reasoning_delta: []u8,
    text_delta: []u8,
    tool_note: []u8,
    steer_applied: []u8,
    turn_meta: []u8,
    stop_warning: []u8,
    turn_usage: TurnUsageSnapshot,
    live_progress: protocol.LiveProgress,
    telemetry: TelemetrySnapshot,
    tasks_snapshot: chat_agents.OwnedTasksSnapshot,
    turn_error: []u8,
    turn_finished: bool,
    system_note: []u8,
    approval_required: chat_perms.ApprovalEvent,
    approval_resolved: []u8,
    models_snapshot: chat_models.OwnedModelsSnapshot,
    model_action_done: chat_models.ModelActionEvent,
    shell_done: chat_shell.ShellResultEvent,
    image_preview: struct {
        label: []u8,
        png_bytes: []u8,
    },
};

/// Optional desktop `client_tools` callback wiring passed into `sseTurnWorker`.
pub const DesktopBridge = struct {
    session_id: []const u8,
    desktop_socket: []const u8,
};

/// Background `std.Io.concurrent` worker streaming one turn's SSE events into `queue`.
/// Takes ownership of `path` and `body` and frees them on completion or cancellation.
pub fn sseTurnWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []u8,
    body: []u8,
    cancel_flag: *std.atomic.Value(bool),
    queue: *std.Io.Queue(tui.app.AppEvent(ChatAsyncEvent)),
    desktop_opt: ?DesktopBridge,
) void {
    defer gpa.free(path);
    defer gpa.free(body);

    const Bridge = struct {
        gpa: Allocator,
        io: std.Io,
        endpoint: protocol.Endpoint,
        desktop_opt: ?DesktopBridge,
        queue: *std.Io.Queue(tui.app.AppEvent(ChatAsyncEvent)),
        start_ns: i96,

        fn onLine(raw_ctx: *anyopaque, json_line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;
            switch (ev.type) {
                .reasoning => {
                    const t = ev.text orelse return;
                    const dup = self.gpa.dupe(u8, t) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .reasoning_delta = dup } }) catch self.gpa.free(dup);
                },
                .delta => {
                    const t = ev.text orelse return;
                    const dup = self.gpa.dupe(u8, t) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .text_delta = dup } }) catch self.gpa.free(dup);
                },
                .progress => {
                    const stg = protocol.progress_wire.staticStageName(ev.stage orelse "");
                    const lp: protocol.LiveProgress = .{
                        .stage = stg,
                        .done = ev.done orelse (ev.prefill_done orelse 0),
                        .total = ev.total orelse (ev.prefill_total orelse 0),
                        .cached = ev.cached orelse (ev.cached_tokens orelse 0),
                        .tps = ev.tps orelse (ev.live_tps orelse 0.0),
                        .stage_ms = ev.stage_ms orelse 0,
                        .phase = if (stg.len > 0) protocol.LivePhase.fromStage(stg) else protocol.LivePhase.parse(ev.phase orelse "idle"),
                        .prefill_done = ev.prefill_done orelse (ev.done orelse 0),
                        .prefill_total = ev.prefill_total orelse (ev.total orelse 0),
                        .cached_tokens = ev.cached_tokens orelse @intCast(@min(ev.cached orelse 0, std.math.maxInt(u32))),
                        .elapsed_ms = ev.elapsed_ms orelse 0,
                        .live_tps = ev.live_tps orelse (ev.tps orelse 0.0),
                    };
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .live_progress = lp } }) catch |err| {
                        log.debug("live_progress push skipped: {t}", .{err});
                    };
                },
                .steer_applied => {
                    if (ev.text) |t| {
                        const copy = self.gpa.dupe(u8, t) catch return;
                        self.queue.putOneUncancelable(self.io, .{ .custom = .{ .steer_applied = copy } }) catch self.gpa.free(copy);
                    }
                },
                .tool_start, .tool_call_request => {
                    const msg = formatToolNoteAlloc(self.gpa, ev.name orelse "?", ev.arguments orelse "") catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .tool_note = msg } }) catch self.gpa.free(msg);
                    if (ev.type == .tool_call_request) {
                        if (self.desktop_opt) |db| {
                            chat_desktop.handleToolCallRequest(
                                self.gpa,
                                self.io,
                                self.endpoint,
                                db.session_id,
                                db.desktop_socket,
                                ev.call_id orelse "",
                                ev.name orelse "",
                                ev.arguments orelse "",
                            );
                        }
                    }
                },
                .approval_required => {
                    var aev = chat_perms.ApprovalEvent.fromTurnEvent(self.gpa, ev) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .approval_required = aev } }) catch aev.deinit(self.gpa);
                },
                .approval_resolved => {
                    const aid = self.gpa.dupe(u8, ev.approval_id orelse "") catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .approval_resolved = aid } }) catch self.gpa.free(aid);
                },
                .tool_end => {
                    const code = ev.exit_code orelse 0;
                    const icon = if (code == 0) "✓" else "✗";
                    const msg = self.gpa.print("{s} {s} (exit={d})", .{ icon, ev.name orelse "?", code }) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .tool_note = msg } }) catch self.gpa.free(msg);
                },
                .turn_done => {
                    const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
                    const dt_ms: u64 = if (now_ns > self.start_ns) @intCast(@divTrunc(now_ns - self.start_ns, 1_000_000)) else 0;
                    const pt = ev.prompt_tokens orelse 0;
                    const ct = ev.cached_tokens orelse 0;
                    const gen = ev.completion_tokens orelse 0;
                    const pct: u64 = if (pt > 0) @min(@as(u64, 100), (ct * 100) / pt) else 0;
                    const tps: f64 = if (dt_ms > 0 and gen > 0)
                        (@as(f64, @floatFromInt(gen)) * 1000.0) / @as(f64, @floatFromInt(dt_ms))
                    else
                        0.0;
                    _ = self.queue.putOneUncancelable(self.io, .{ .custom = .{ .turn_usage = .{
                        .prompt_tokens = pt,
                        .cached_tokens = ct,
                        .completion_tokens = gen,
                        .steps = ev.steps orelse 1,
                        .dt_ms = dt_ms,
                        .decode_tps = tps,
                        .is_final = true,
                        .thinking_budget_hit = ev.thinking_budget_hit orelse false,
                    } } }) catch |err| {
                        log.debug("turn_usage push skipped: {t}", .{err});
                    };
                    if (chat_render.formatStopWarningAlloc(self.gpa, ev.stop_reason, ev.loop_metrics, ev.max_steps_reached orelse false, ev.steps orelse 0) catch null) |wmsg| {
                        self.queue.putOneUncancelable(self.io, .{ .custom = .{ .stop_warning = wmsg } }) catch self.gpa.free(wmsg);
                    }
                    const msg = self.gpa.print(
                        "  [head={s} steps={d} prompt={d} cached={d} ({d}%) gen={d} {d}.{d}s]",
                        .{ ev.head orelse "?", ev.steps orelse 0, pt, ct, pct, gen, dt_ms / 1000, (dt_ms % 1000) / 100 },
                    ) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .turn_meta = msg } }) catch self.gpa.free(msg);
                },
                .task_progress, .task_done => {
                    const msg = self.gpa.print("[task:{s}] {s}", .{
                        ev.task_id orelse "?",
                        chat.firstLineClip(ev.text orelse ev.message orelse ev.status orelse "done", 140),
                    }) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .system_note = msg } }) catch self.gpa.free(msg);
                },
                .@"error" => {
                    const msg = self.gpa.dupe(u8, ev.message orelse "unknown error") catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .turn_error = msg } }) catch self.gpa.free(msg);
                },
                .image_stage => {
                    const stg = ev.stage orelse "working";
                    const human_stg: []const u8 = if (std.mem.eql(u8, stg, "waiting"))
                        "waiting for VRAM"
                    else
                        stg;
                    const msg = self.gpa.print("[image {d}/{d} {s}]", .{
                        (ev.image orelse 0) + 1,
                        ev.images orelse 1,
                        human_stg,
                    }) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .system_note = msg } }) catch self.gpa.free(msg);
                },
                .image_step => {
                    const step_n: u32 = if (ev.step) |sv| switch (sv) {
                        .num => |n| n,
                        .kind => 0,
                    } else 0;
                    const msg = self.gpa.print("[image {d}/{d} step {d}/{d}]", .{
                        (ev.image orelse 0) + 1,
                        ev.images orelse 1,
                        step_n,
                        ev.steps orelse 0,
                    }) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .system_note = msg } }) catch self.gpa.free(msg);
                    if (ev.preview) |pv| {
                        const raw_b64 = if (std.mem.find(u8, pv.b64, ";base64,")) |idx|
                            pv.b64[idx + ";base64,".len ..]
                        else
                            pv.b64;
                        if (std.base64.standard.Decoder.calcSizeForSlice(raw_b64) catch null) |dlen| {
                            if (dlen > 0 and dlen <= (4 << 20)) {
                                if (self.gpa.alloc(u8, dlen) catch null) |raw_png| {
                                    if (std.base64.standard.Decoder.decode(raw_png, raw_b64)) |_| {
                                        const lbl = self.gpa.print("preview step {d}/{d}", .{ step_n, ev.steps orelse 0 }) catch {
                                            self.gpa.free(raw_png);
                                            return;
                                        };
                                        self.queue.putOneUncancelable(self.io, .{ .custom = .{ .image_preview = .{
                                            .label = lbl,
                                            .png_bytes = raw_png,
                                        } } }) catch {
                                            self.gpa.free(lbl);
                                            self.gpa.free(raw_png);
                                        };
                                    } else |_| self.gpa.free(raw_png);
                                }
                            }
                        }
                    }
                },
                .image_done => {
                    const msg = self.gpa.print("[image {d}/{d} ready: {s}]", .{
                        (ev.image orelse 0) + 1,
                        ev.images orelse 1,
                        ev.media orelse "media",
                    }) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .system_note = msg } }) catch self.gpa.free(msg);
                },
                .resync, .image_plan, .image_version, .image_audit, .image_kept => {},
                .usage => {
                    const pt = ev.prompt_tokens orelse 0;
                    const gen = ev.completion_tokens orelse 0;
                    const tbh = ev.thinking_budget_hit orelse false;
                    if (pt > 0 or gen > 0 or tbh) {
                        _ = self.queue.putOneUncancelable(self.io, .{ .custom = .{ .turn_usage = .{
                            .prompt_tokens = pt,
                            .completion_tokens = gen,
                            .thinking_budget_hit = tbh,
                        } } }) catch |err| {
                            log.debug("usage push skipped: {t}", .{err});
                        };
                    }
                },
            }
        }
    };

    var bridge: Bridge = .{
        .gpa = gpa,
        .io = io,
        .endpoint = endpoint,
        .desktop_opt = desktop_opt,
        .queue = queue,
        .start_ns = std.Io.Clock.awake.now(io).nanoseconds,
    };

    http.postSseCancelable(gpa, io, endpoint, path, body, cancel_flag, .{
        .ctx = &bridge,
        .onJsonLineFn = Bridge.onLine,
    }) catch |err| {
        if (!cancel_flag.load(.acquire)) {
            const msg = gpa.print("daemon error: {t}", .{err}) catch null;
            if (msg) |m| {
                queue.putOneUncancelable(io, .{ .custom = .{ .turn_error = m } }) catch gpa.free(m);
            }
        }
    };

    const was_canceled = cancel_flag.load(.acquire);
    queue.putOneUncancelable(io, .{ .custom = .{ .turn_finished = was_canceled } }) catch |err| {
        log.debug("chat turn_finished queue closed: {t}", .{err});
    };
}

/// Cloned clipboard PNG attachment prepared for turn submission + feed display.
pub const PastedImageCopy = struct {
    png_bytes: []u8,
    kitty_id: u32,
    px_w: u32,
    px_h: u32,
    label: []u8,

    /// Releases owned PNG and label slices.
    pub fn deinit(self: *PastedImageCopy, gpa: Allocator) void {
        gpa.free(self.png_bytes);
        gpa.free(self.label);
    }
};

/// Serializes a `protocol.TurnRequest` JSON body with inline/staged file image +
/// all `Ctrl+V` pasted PNGs encoded as `data:image/...;base64,...` URIs.
pub fn buildTurnRequestBody(
    gpa: Allocator,
    io: std.Io,
    st: *chat.ChatState,
    content: []const u8,
    inline_image: ?[]const u8,
    pasted_pngs: []const PastedImageCopy,
) (Allocator.Error || error{ImageReadFailed})![]u8 {
    var owned_uris: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_uris.items) |u| gpa.free(u);
        owned_uris.deinit(gpa);
    }

    const effective_img = inline_image orelse st.staged_image;
    if (effective_img) |img_path| {
        const uri = render.encodeImageFileToDataUri(gpa, io, img_path) catch return error.ImageReadFailed;
        try owned_uris.append(gpa, uri);
        if (inline_image == null) {
            try st.setOwnedOpt(&st.staged_image, null);
        }
    }
    for (pasted_pngs) |p| {
        try owned_uris.append(gpa, try encodePngBytesToDataUri(gpa, p.png_bytes));
    }

    var imgs_const: std.ArrayList([]const u8) = .empty;
    defer imgs_const.deinit(gpa);
    for (owned_uris.items) |u| try imgs_const.append(gpa, u);

    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(gpa);
    if (st.allowed_tools_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |item| {
            const t = std.mem.trim(u8, item, " \t");
            if (t.len > 0) try allowed_list.append(gpa, t);
        }
    }

    return std.json.Stringify.valueAlloc(gpa, protocol.TurnRequest{
        .content = content,
        .images = imgs_const.items,
        .branch = st.branch,
        .tool_mode = st.tool_mode,
        .allowed_tools = if (st.allowed_tools_csv != null) allowed_list.items else null,
        .reasoning_effort = st.reasoning,
    }, .{ .emit_null_optional_fields = false });
}

/// Encodes raw PNG bytes into a `data:image/png;base64,...` URI (caller frees).
pub fn encodePngBytesToDataUri(gpa: Allocator, png_bytes: []const u8) Allocator.Error![]u8 {
    const prefix = "data:image/png;base64,";
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const out = try gpa.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], png_bytes);
    return out;
}

/// Result returned by `execDaemonSlash` for display inside `ChatTuiModel`.
pub const DaemonSlashOutcome = struct {
    toast: ?[]const u8 = null,
    toast_level: tui.widgets.Toast.Level = .info,
    system_body: ?[]u8 = null,
    reset_entries: bool = false,
};

/// Executes a daemon-backed slash command (`/new`, `/vram`, `/tasks`, `/tree`)
/// without writing raw bytes over the alt-screen.
pub fn execDaemonSlash(
    gpa: Allocator,
    io: std.Io,
    st: *chat.ChatState,
    cmd: slash.SlashCommand,
) Allocator.Error!DaemonSlashOutcome {
    switch (cmd) {
        .new_session => {
            if (chat.createSession(gpa, io, st.endpoint, st.cwd, st.system, st.persona, st.model, st.private, st.plain, st.desktop_mode != null)) |created| {
                defer gpa.free(created.id);
                defer gpa.free(created.branch);
                try st.setSession(created.id, created.branch);
                return .{ .toast = "started fresh session", .toast_level = .success, .reset_entries = true };
            }
            return .{ .toast = "failed to create new session", .toast_level = .err };
        },
        .title => |arg_opt| {
            const new_title = arg_opt orelse return .{ .toast = "usage: /title <new title>", .toast_level = .warning };
            const path = try gpa.print("/sessions/{s}", .{st.session_id});
            defer gpa.free(path);
            const body = try std.json.Stringify.valueAlloc(gpa, .{ .title = new_title }, .{});
            defer gpa.free(body);
            var resp = http.requestJson(gpa, io, st.endpoint, "PATCH", path, body) catch
                return .{ .toast = "failed to rename session", .toast_level = .err };
            defer resp.deinit(gpa);
            return if (resp.status == 200)
                .{ .toast = "session renamed", .toast_level = .success }
            else
                .{ .toast = "failed to rename session", .toast_level = .err };
        },
        .mode_cmd => |arg_opt| {
            if (arg_opt) |mid| {
                const path = try gpa.print("/sessions/{s}", .{st.session_id});
                defer gpa.free(path);
                const body = try std.json.Stringify.valueAlloc(gpa, .{ .mode = mid }, .{});
                defer gpa.free(body);
                var resp = http.requestJson(gpa, io, st.endpoint, "PATCH", path, body) catch
                    return .{ .toast = "failed to update mode", .toast_level = .err };
                defer resp.deinit(gpa);
                return if (resp.status == 200)
                    .{ .toast = "mode updated (tools/profile)", .toast_level = .success }
                else
                    .{ .toast = "failed to update mode", .toast_level = .err };
            }
            var resp = http.requestJson(gpa, io, st.endpoint, "GET", "/modes", null) catch
                return .{ .toast = "failed to query /modes", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/modes", resp);
            return .{ .system_body = try gpa.dupe(u8, resp.body) };
        },
        .profile_cmd => |arg_opt| {
            if (arg_opt) |pid| {
                const path = try gpa.print("/sessions/{s}", .{st.session_id});
                defer gpa.free(path);
                const body = try std.json.Stringify.valueAlloc(gpa, .{ .profile = pid }, .{});
                defer gpa.free(body);
                var resp = http.requestJson(gpa, io, st.endpoint, "PATCH", path, body) catch
                    return .{ .toast = "failed to update profile", .toast_level = .err };
                defer resp.deinit(gpa);
                if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/profile", resp);
                return .{ .toast = "profile updated", .toast_level = .success };
            }
            const path = try gpa.print("/profiles/{s}", .{st.model orelse "default"});
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, st.endpoint, "GET", path, null) catch
                return .{ .toast = "failed to query /profiles", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/profiles", resp);
            return .{ .system_body = try gpa.dupe(u8, resp.body) };
        },
        .vram => {
            var resp = http.requestJson(gpa, io, st.endpoint, "GET", "/vram/status", null) catch
                return .{ .toast = "failed to query /vram/status", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/vram", resp);
            return .{ .system_body = try render.formatVramStatusTable(gpa, resp.body) };
        },
        .void_cmd => |arg_opt| return try chat_perms.execVoidSlash(gpa, io, st, arg_opt),
        .tasks => {
            const path = try gpa.print("/tasks?session_id={s}", .{st.session_id});
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, st.endpoint, "GET", path, null) catch
                return .{ .toast = "failed to query tasks", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/tasks", resp);
            return .{ .system_body = try render.formatTasksTable(gpa, resp.body) };
        },
        .tree => {
            const path = try gpa.print("/sessions/{s}", .{st.session_id});
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, st.endpoint, "GET", path, null) catch
                return .{ .toast = "failed to query session tree", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/tree", resp);
            return .{ .system_body = try render.formatSessionTree(gpa, resp.body, st.branch) };
        },
        .search => |arg_opt| {
            const q = arg_opt orelse return .{ .toast = "usage: /search <words>", .toast_level = .warning };
            const enc = try protocol.urlEncode(gpa, q);
            defer gpa.free(enc);
            const path = try gpa.print("/search?q={s}", .{enc});
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, st.endpoint, "GET", path, null) catch
                return .{ .toast = "failed to query /search", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status < 200 or resp.status >= 300) return formatHttpSlashErr(gpa, "/search", resp);
            return .{ .system_body = try render.formatSearchResults(gpa, resp.body) };
        },
        else => return .{ .toast = "command executed", .toast_level = .info },
    }
}

fn formatHttpSlashErr(gpa: Allocator, cmd_label: []const u8, resp: http.HttpResponse) Allocator.Error!DaemonSlashOutcome {
    const msg = try gpa.print("error ({d}) from {s}: {s}", .{ resp.status, cmd_label, resp.body });
    return .{ .toast = "daemon returned an error", .toast_level = .err, .system_body = msg };
}

const DaemonTelemetryJson = struct {
    ok: bool = false,
    model: []const u8 = "",
    moe_policy: []const u8 = "",
    max_ctx: u64 = 0,
    kv_used_tokens: u64 = 0,
    kv_total_tokens: u64 = 0,
    shared_prefix_pages: u64 = 0,
    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,
    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    moe_hit_rate: f64 = 0.0,
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,
    vis_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    aux_vram_mib: u64 = 0,
    aux_pinned_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
};

/// Fetches one live telemetry snapshot from `tau daemon` (`GET /llm/telemetry`).
/// Asynchronous non-blocking helper sending `POST /sessions/:id/steer` to `tau daemon`.
pub fn postSteerAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    message: []u8,
) void {
    defer gpa.free(session_id);
    defer gpa.free(message);
    const path = gpa.print("/sessions/{s}/steer", .{session_id}) catch return;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.MessageTaskRequest{ .message = message }, .{}) catch return;
    defer gpa.free(body);
    var resp = http.requestJson(gpa, io, endpoint, "POST", path, body) catch |err| {
        log.debug("async steer POST failed: {t}", .{err});
        return;
    };
    resp.deinit(gpa);
}

/// Fetches a single telemetry snapshot from `tau daemon` (`GET /llm/telemetry`).
pub fn fetchTelemetryOnce(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint) ?TelemetrySnapshot {
    var resp = http.requestJson(gpa, io, endpoint, "GET", "/llm/telemetry", null) catch return null;
    defer resp.deinit(gpa);
    if (resp.status != 200) return null;
    const parsed = std.json.parseFromSlice(DaemonTelemetryJson, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const v = parsed.value;
    var snap: TelemetrySnapshot = .{
        .max_ctx = v.max_ctx,
        .kv_used_tokens = v.kv_used_tokens,
        .kv_total_tokens = v.kv_total_tokens,
        .shared_prefix_pages = v.shared_prefix_pages,
        .decode_tps = v.decode_tps,
        .prefill_tps = v.prefill_tps,
        .active_slots = v.active_slots,
        .max_slots = v.max_slots,
        .queued_requests = v.queued_requests,
        .running_tasks = v.running_tasks,
        .vram_used_mib = v.vram_used_mib,
        .vram_total_mib = v.vram_total_mib,
        .vram_ceiling_mib = v.vram_ceiling_mib,
        .moe_vram_mib = v.moe_vram_mib,
        .moe_host_mib = v.moe_host_mib,
        .moe_resident_pct = v.moe_resident_pct,
        .moe_hit_rate = v.moe_hit_rate,
        .kv_vram_mib = v.kv_vram_mib,
        .kv_host_mib = v.kv_host_mib,
        .vis_vram_mib = v.vis_vram_mib,
        .stt_vram_mib = v.stt_vram_mib,
        .tts_vram_mib = v.tts_vram_mib,
        .jev_vram_mib = v.jev_vram_mib,
        .img_vram_mib = v.img_vram_mib,
        .aux_vram_mib = v.aux_vram_mib,
        .aux_pinned_mib = v.aux_pinned_mib,
        .ram_used_mib = v.ram_used_mib,
        .ram_total_mib = v.ram_total_mib,
        .upstream_ok = v.ok,
    };
    snap.setModel(v.model);
    snap.setMoePolicy(v.moe_policy);
    return snap;
}

/// One-shot background `std.Io` refresh pushing a single `/llm/telemetry` snapshot onto `queue`.
/// Never blocks the TUI event loop even when `neutrino-serve` is mid-prefill or running agents.
pub fn fetchTelemetryAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    queue: *std.Io.Queue(tui.app.AppEvent(ChatAsyncEvent)),
) void {
    if (fetchTelemetryOnce(gpa, io, endpoint)) |snap| {
        queue.putOne(io, .{ .custom = .{ .telemetry = snap } }) catch return;
    }
}

/// Background `std.Io.concurrent` poller pushing `GET /llm/telemetry` and `/tasks` snapshots into `queue`.
pub fn telemetryPollerWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    cancel_flag: *const std.atomic.Value(bool),
    queue: *std.Io.Queue(tui.app.AppEvent(ChatAsyncEvent)),
) void {
    defer gpa.free(session_id);
    while (!cancel_flag.load(.acquire)) {
        if (fetchTelemetryOnce(gpa, io, endpoint)) |snap_val| {
            var snap = snap_val;
            chat_perms.fetchVoidStatsInto(gpa, io, endpoint, session_id, &snap);
            chat_autonomy.fetchAutonomyStatsInto(gpa, io, endpoint, session_id, &snap);
            queue.putOne(io, .{ .custom = .{ .telemetry = snap } }) catch return;
        }
        if (chat_agents.fetchTasksOnce(gpa, io, endpoint, session_id)) |tsnap| {
            queue.putOne(io, .{ .custom = .{ .tasks_snapshot = tsnap } }) catch {
                var s = tsnap;
                s.deinit();
                return;
            };
        }
        io.sleep(.fromMilliseconds(1000), .awake) catch return;
    }
}

const chat_render = @import("chat_render.zig");

/// Stack buffers backing zero-allocation status bar formatting.
pub const StatusBarBuffers = chat_render.StatusBarBuffers;
/// Formats the bottom status bar for `tau chat`.
pub const formatStatusBar = chat_render.formatStatusBar;
/// Renders the top 1-2 line session header bar for `tau chat`.
pub const renderHeader = chat_render.renderHeader;
/// Rebuilds the virtualized `ScrollView` transcript from `entries`.
pub const rebuildTranscript = chat_render.rebuildTranscript;
