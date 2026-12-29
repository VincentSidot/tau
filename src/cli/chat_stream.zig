//! Async `std.Io` SSE turn worker bridging `tau daemon` turn events onto
//! `tui.app.App`'s unified `std.Io.Queue` for `tau chat`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const slash = @import("slash.zig");
const render = @import("render.zig");
const chat_doing = @import("chat_doing.zig");
const chat_entry = @import("chat_entry.zig");
const chat_agents = @import("chat_agents.zig");
const chat_models = @import("chat_models.zig");
const chat_autonomy = @import("chat_autonomy.zig");
const chat_card = @import("chat_card.zig");
const chat_lend = @import("chat_lend.zig");
const chat_perms = @import("chat_perms.zig");
const chat_imagine = @import("chat_imagine.zig");
const chat_kit = @import("chat_kit.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_feed = @import("chat_feed.zig");
const chat_folder = @import("chat_folder.zig");
const chat_facts = @import("chat_facts.zig");
const chat_know = @import("chat_know.zig");
const chat_notice = @import("chat_notice.zig");
const chat_sessions = @import("chat_sessions.zig");
const chat_tools = @import("chat_tools.zig");
const chat_shelf = @import("chat_shelf.zig");
const chat_shell = @import("chat_shell.zig");
const dictation = @import("dictation.zig");
const talk = @import("talk.zig");
const chat_desktop = @import("chat_desktop.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

/// Static slash command catalogue powering the fuzzy autocomplete popup.
pub const slash_catalog = [_]tui.widgets.select.Item{
    .{ .label = "/help", .detail = "what tau understands" },
    .{ .label = "/thoughts", .detail = "open or close the steps" },
    .{ .label = "/reasoning ", .detail = "how much it thinks: off, low, medium, high, auto" },
    .{ .label = "/tools", .detail = "what tau can use" },
    .{ .label = "/allow ", .detail = "the tools it may use: names, all, none" },
    .{ .label = "/imagine", .detail = "start a picture" },
    .{ .label = "/image ", .detail = "send a picture with your next words" },
    .{ .label = "/fork ", .detail = "branch off from here" },
    .{ .label = "/branch ", .detail = "go to another branch" },
    .{ .label = "/distill ", .detail = "do this apart, keep only the result" },
    .{ .label = "/compact", .detail = "sum the thread up, free the memory" },
    .{ .label = "/tree", .detail = "the branches of this thread" },
    .{ .label = "/rollback ", .detail = "go back to a node" },
    .{ .label = "/vram", .detail = "what fills the card" },
    .{ .label = "/model", .detail = "load a model, free the card" },
    .{ .label = "/loop ", .detail = "work on a goal alone: --max N --verify \"cmd\" <goal>, stop, status" },
    .{ .label = "/cron", .detail = "timers: list, pause, resume, cancel" },
    .{ .label = "/void", .detail = "scratch files, or promote <path> [name]" },
    .{ .label = "/perms", .detail = "what is allowed: grant [--project] <cap>, revoke" },
    .{ .label = "/afk ", .detail = "you are away, it refuses instead of asking" },
    .{ .label = "/guard ", .detail = "who decides: ask, auto, strict, disabled" },
    .{ .label = "/usage", .detail = "tokens, card, memory, speed" },
    .{ .label = "/agents", .detail = "watch the agents, talk to them" },
    .{ .label = "/queue ", .detail = "say it after the answer, anywhere in your words" },
    .{ .label = "/tasks", .detail = "what runs in the background" },
    .{ .label = "/title ", .detail = "name this thread" },
    .{ .label = "/mode ", .detail = "the modes, or change it" },
    .{ .label = "/profile ", .detail = "the profiles, or change it" },
    .{ .label = "/new", .detail = "start a new thread" },
    .{ .label = "/quit", .detail = "leave" },
};

/// Re-exported conversation entry and its parts.
pub const ChatEntry = chat_entry.ChatEntry;
/// Re-exported inline feed image entry.
pub const EntryImage = chat_entry.EntryImage;
/// Re-exported block of an answer.
pub const EntryBlock = chat_entry.EntryBlock;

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
    /// Conversations by voice under way, in any window.
    voices: u32 = 0,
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
    tool_start: chat_entry.ToolCall,
    tool_end: ToolEndEvent,
    steer_applied: []u8,
    turn_meta: []u8,
    stop_warning: []u8,
    turn_usage: TurnUsageSnapshot,
    /// What the model does before its next word; `null` when nothing can be told of it.
    progress: ?chat_doing.Work,
    telemetry: TelemetrySnapshot,
    tasks_snapshot: chat_agents.OwnedTasksSnapshot,
    turn_error: []u8,
    /// tau-imagine did not take the turn, and says why.
    refused: []u8,
    turn_finished: bool,
    system_note: []u8,
    approval_required: chat_perms.ApprovalEvent,
    approval_resolved: chat_perms.ResolvedEvent,
    models_snapshot: chat_models.OwnedModelsSnapshot,
    model_action_done: chat_models.ModelActionEvent,
    /// Who sits on the card, or what became of a change.
    card: chat_card.Told,
    shell_done: chat_shell.ShellResultEvent,
    /// The daemon answers, or it does not.
    link: bool,
    /// Something was missed: the session has to be read again once the turn is over.
    stale,
    drawing: chat_pictures.Progress,
    /// What pictures can be drawn with.
    painters: chat_kit.Shelf,
    /// tau would not keep something about a LoRA.
    kit_refused: []u8,
    picture: chat_pictures.Arrival,
    /// All of the picture that is looked at.
    full_picture: chat_pictures.Full,
    sessions: chat_sessions.Snapshot,
    toolbox: chat_tools.Snapshot,
    folders: chat_folder.Listing,
    know: chat_know.Told,
    /// What is known of the picture one looks at.
    facts: chat_facts.Facts,
    /// The editor of the person gave the terminal back.
    lent: chat_lend.Back,
    /// Someone begins to talk with tau, in this window or in another program.
    conversation,
    /// The MCP servers may be others.
    servers_changed,
    /// It tells again, after a silence: anything may have changed.
    told_again,
    /// A session has a name, or another one.
    renamed: chat_feed.Renamed,
    /// What tau announces to all its windows.
    notices: chat_notice.Told,
    /// A session changed in a way that is not told.
    sessions_changed,
    /// A session was deleted, here or in another window.
    session_gone: chat_feed.Renamed,
    session_done: chat_shelf.Done,
    /// The microphone is open, and gave something.
    listening,
    /// Words that were said, for the line where one writes.
    dictated: dictation.Heard,
    /// From the conversation by voice.
    talk: talk.Told,

    /// Comes from the turn that is followed, not from the daemon in general.
    pub fn isOfTurn(self: ChatAsyncEvent) bool {
        return switch (self) {
            .telemetry, .tasks_snapshot, .models_snapshot, .model_action_done, .card, .shell_done, .full_picture, .painters, .kit_refused, .sessions, .toolbox, .folders, .know, .lent, .facts, .conversation, .servers_changed, .told_again, .renamed, .notices, .sessions_changed, .session_gone, .session_done, .listening, .dictated, .talk => false,
            // Else it is one of a session that was opened.
            .picture => |p| p.call_id.len > 0,
            else => true,
        };
    }

    /// Releases what an event nobody reads was carrying.
    pub fn deinit(self: *ChatAsyncEvent, gpa: Allocator) void {
        switch (self.*) {
            inline else => |*v| switch (@TypeOf(v.*)) {
                []u8 => gpa.free(v.*),
                chat_entry.ToolCall, ToolEndEvent, chat_perms.ApprovalEvent, chat_perms.ResolvedEvent, chat_shell.ShellResultEvent, chat_pictures.Arrival, chat_pictures.Full, dictation.Heard, talk.Told, chat_feed.Renamed, chat_shelf.Done, chat_lend.Back, chat_card.Told => v.deinit(gpa),
                chat_agents.OwnedTasksSnapshot, chat_sessions.Snapshot, chat_notice.Told, chat_tools.Snapshot, chat_folder.Listing, chat_know.Told, chat_kit.Shelf => v.deinit(),
                else => {},
            },
        }
    }
};

/// Result of an action, as the daemon reports it.
pub const ToolEndEvent = struct {
    call_id: []u8,
    output: []u8,
    exit_code: i32,

    /// Releases the owned texts.
    pub fn deinit(self: *ToolEndEvent, gpa: Allocator) void {
        gpa.free(self.call_id);
        gpa.free(self.output);
    }
};

/// Optional desktop `client_tools` callback wiring passed into `sseTurnWorker`.
pub const DesktopBridge = struct {
    session_id: []const u8,
    desktop_socket: []const u8,
};

/// What is seen of a turn that is joined: only the rest of it, or all from its first word.
pub const Joins = enum { on_its_way, from_the_start };

/// Times a lost turn is asked for again, up to 5 s apart: about a minute.
const max_tries = 15;

/// Background `std.Io.concurrent` worker streaming one turn's SSE events into `queue`.
/// Without a `body` it joins the turn that is already running. The turn goes in by `door` when it
/// is not the daemon that takes it; all the rest is asked of the daemon.
/// Takes ownership of `path` and `body` and frees them on completion or cancellation.
pub fn sseTurnWorker(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    door: ?protocol.Endpoint,
    path: []u8,
    body: ?[]u8,
    cancel_flag: *std.atomic.Value(bool),
    queue: *std.Io.Queue(tui.app.AppEvent(ChatAsyncEvent)),
    desktop_opt: ?DesktopBridge,
    joins: Joins,
) void {
    defer gpa.free(path);
    defer if (body) |b| gpa.free(b);

    const Bridge = struct {
        gpa: Allocator,
        io: std.Io,
        endpoint: protocol.Endpoint,
        desktop_opt: ?DesktopBridge,
        queue: *std.Io.Queue(tui.app.AppEvent(ChatAsyncEvent)),
        start_ns: i96,
        /// `/sessions/<id>`, where the pictures are.
        session_path: []const u8,
        /// Pictures of the drawing under way that were shown already.
        sent: std.ArrayList([]u8) = .empty,
        /// Last event that came, and whether the turn told that it was over.
        seq: u64 = 0,
        joins: Joins,
        heard: bool = false,
        over: bool = false,
        /// Why it was refused, as it is told.
        reason: ?[]u8 = null,

        fn forget(self: *@This()) void {
            for (self.sent.items) |s| self.gpa.free(s);
            self.sent.clearAndFree(self.gpa);
            if (self.reason) |r| self.gpa.free(r);
            self.reason = null;
        }

        fn onRefused(raw_ctx: *anyopaque, status: u16, said: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            if (status != 400 or self.reason != null) return;
            const why = chat_kit.refusal(self.gpa, said, "");
            if (why.len > 0) self.reason = self.gpa.dupe(u8, why) catch null;
        }

        fn onSeq(raw_ctx: *anyopaque, seq: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.seq = seq;
        }

        /// Asks for the rest of the turn until it ends, waiting longer each time.
        fn follow(self: *@This(), cancel: *std.atomic.Value(bool), cb: http.LineCallback) void {
            const run_path = self.gpa.print("{s}/run", .{self.session_path}) catch return;
            defer self.gpa.free(run_path);
            var tries: u32 = 0;
            while (tries < max_tries and !self.over and !cancel.load(.acquire)) : (tries += 1) {
                if (tries > 0) {
                    self.tellLink(false);
                    self.io.sleep(.fromMilliseconds(@min(@as(u32, 250) << @intCast(tries), 5000)), .awake) catch return;
                }
                var resp = http.requestJson(self.gpa, self.io, self.endpoint, "GET", run_path, null) catch continue;
                defer resp.deinit(self.gpa);
                if (resp.status != 200) return;
                const parsed = std.json.parseFromSlice(protocol.RunInfo, self.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
                defer parsed.deinit();
                const running = parsed.value.status == .running;
                // A turn joined on its way is seen from now on; what came before is in the session.
                if (self.seq == 0 and self.joins == .on_its_way) self.seq = parsed.value.last_seq;
                if (self.seq > parsed.value.last_seq) return;
                self.tellLink(true);
                tries = 0;
                const before = self.seq;
                const rest = self.gpa.print("{s}/run/events?after={d}", .{ self.session_path, self.seq }) catch return;
                defer self.gpa.free(rest);
                http.getSseCancelable(self.gpa, self.io, self.endpoint, rest, cancel, cb) catch |err| log.debug("the turn is lost again: {t}", .{err});
                if (!running and self.seq == before) {
                    // It ended while nobody listened: the session has the whole of it.
                    self.over = true;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .stale }) catch return;
                }
            }
        }

        fn tellLink(self: *@This(), up: bool) void {
            self.queue.putOneUncancelable(self.io, .{ .custom = .{ .link = up } }) catch |err| log.debug("link state skipped: {t}", .{err});
        }

        fn onLine(raw_ctx: *anyopaque, json_line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;
            self.heard = true;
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
                // Those of an agent are not about this answer.
                .progress => if (ev.task_id == null) {
                    const how = chat_doing.Work.of(ev);
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .progress = how } }) catch |err| log.debug("progress not told: {t}", .{err});
                },
                .steer_applied => {
                    if (ev.text) |t| {
                        const copy = self.gpa.dupe(u8, t) catch return;
                        self.queue.putOneUncancelable(self.io, .{ .custom = .{ .steer_applied = copy } }) catch self.gpa.free(copy);
                    }
                },
                .tool_start, .tool_call_request => {
                    const kind: protocol.StepKind = if (ev.step) |v| switch (v) {
                        .kind => |k| k,
                        .num => .other,
                    } else .other;
                    var call = chat_entry.ToolCall.init(self.gpa, ev.call_id orelse "", ev.name orelse "?", ev.arguments orelse "", kind) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .tool_start = call } }) catch call.deinit(self.gpa);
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
                    var done = chat_perms.ResolvedEvent.fromTurnEvent(self.gpa, ev) catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .approval_resolved = done } }) catch done.deinit(self.gpa);
                },
                .tool_end => {
                    const cid = self.gpa.dupe(u8, ev.call_id orelse "") catch return;
                    const out = self.gpa.dupe(u8, ev.output orelse "") catch return self.gpa.free(cid);
                    var end: ToolEndEvent = .{ .call_id = cid, .output = out, .exit_code = ev.exit_code orelse 0 };
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .tool_end = end } }) catch end.deinit(self.gpa);
                    const step: protocol.StepKind = if (ev.step) |v| switch (v) {
                        .kind => |k| k,
                        .num => .other,
                    } else .other;
                    const act = chat_entry.ToolCall.classify(ev.name orelse "", step, "");
                    if (act == .keep and end.exit_code == 0) {
                        var buf: [64]u8 = undefined;
                        chat_pictures.sendKept(self.gpa, self.io, self.endpoint, self.session_path, ev.call_id orelse "", chat_imagine.keptPicture(ev.output orelse "", &buf), self.queue);
                    } else if (act.draws()) {
                        chat_pictures.sendDrawn(self.gpa, self.io, self.endpoint, self.session_path, ev.call_id orelse "", self.sent.items, self.queue);
                    }
                    self.forget();
                },
                .turn_done => {
                    self.over = true;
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
                        "Node {s}, {d} steps, {d} tokens read, {d}% of them known already, {d} written, {d}.{d} s",
                        .{ ev.head orelse "?", ev.steps orelse 0, pt, pct, gen, dt_ms / 1000, (dt_ms % 1000) / 100 },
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
                    self.over = true;
                    const msg = self.gpa.dupe(u8, ev.message orelse "unknown error") catch return;
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .turn_error = msg } }) catch self.gpa.free(msg);
                },
                .image_stage, .image_step => {
                    const how: chat_pictures.Progress = .fromEvent(ev);
                    self.queue.putOneUncancelable(self.io, .{ .custom = .{ .drawing = how } }) catch return;
                    if (ev.type == .image_step) chat_pictures.sendPreview(self.gpa, self.io, self.queue, ev);
                },
                .image_done => if (chat_pictures.sendDone(self.gpa, self.io, self.endpoint, self.session_path, self.queue, ev)) |src| {
                    const own = self.gpa.dupe(u8, src) catch return;
                    self.sent.append(self.gpa, own) catch self.gpa.free(own);
                },
                .resync => self.queue.putOneUncancelable(self.io, .{ .custom = .stale }) catch return,
                .notice => {
                    if (ev.notice) |kind| {
                        if (std.mem.eql(u8, kind, protocol.mcp_notice.notice_mcp_changed)) {
                            if (ev.mcp_changed) |mc| {
                                const msg = protocol.mcp_notice.formatCompactNoticeAlloc(self.gpa, mc) catch return;
                                self.queue.putOneUncancelable(self.io, .{ .custom = .{ .system_note = msg } }) catch self.gpa.free(msg);
                            }
                        }
                    }
                },
                .image_plan, .image_version, .image_audit, .image_kept => {},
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
        .joins = joins,
        .start_ns = std.Io.Clock.awake.now(io).nanoseconds,
        .session_path = path[0 .. std.mem.findLast(u8, path, "/") orelse path.len],
    };
    defer bridge.forget();

    const cb: http.LineCallback = .{ .ctx = &bridge, .onJsonLineFn = Bridge.onLine, .onSeqFn = Bridge.onSeq, .onRefusedFn = Bridge.onRefused };
    var trouble: ?http.ClientError = null;
    if (body) |b| http.postSseCancelable(gpa, io, door orelse endpoint, path, b, cancel_flag, cb) catch |err| {
        trouble = err;
    };
    // The daemon owns the turn: when only the link was lost, the rest is still there.
    const refused = if (trouble) |t| t == error.HttpError else false;
    const never_sent = body != null and !bridge.heard;
    // Without a number one cannot tell what was missed.
    if (body != null and bridge.heard and !bridge.over and bridge.seq == 0) queue.putOneUncancelable(io, .{ .custom = .stale }) catch return;
    if (!bridge.over and !refused and !never_sent and !cancel_flag.load(.acquire)) bridge.follow(cancel_flag, cb);
    if (door != null and refused and bridge.reason != null) {
        const why = bridge.reason.?;
        bridge.reason = null;
        queue.putOneUncancelable(io, .{ .custom = .{ .refused = why } }) catch gpa.free(why);
    } else if (!bridge.over and !cancel_flag.load(.acquire)) {
        const why: []const u8 = if (door != null and refused)
            "tau-imagine refused it. It may still be drawing for this session."
        else if (door != null and never_sent)
            "tau-imagine is not running. Start it with `tau-imagine studio`, then say it again."
        else if (refused)
            "The daemon refused it. This session may already be at work somewhere else."
        else if (never_sent)
            "The daemon does not answer. Start it with `tau daemon`, then say it again."
        else
            "The daemon does not answer any more. What is above is kept.";
        if (gpa.dupe(u8, why)) |m| {
            queue.putOneUncancelable(io, .{ .custom = .{ .turn_error = m } }) catch gpa.free(m);
        } else |err| log.warn("the end of a turn could not be told: {t}", .{err});
    }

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
        // A lost link must not end the turn: quitting does, on purpose.
        .detach = true,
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
};

/// Executes a daemon-backed slash command (`/vram`, `/tasks`, `/tree`)
/// without writing raw bytes over the alt-screen.
pub fn execDaemonSlash(
    gpa: Allocator,
    io: std.Io,
    st: *chat.ChatState,
    cmd: slash.SlashCommand,
) Allocator.Error!DaemonSlashOutcome {
    switch (cmd) {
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
    voice: []const []const u8 = &.{},
};

/// Fetches one live telemetry snapshot from `tau daemon` (`GET /llm/telemetry`).
/// Asynchronous non-blocking helper sending `POST /sessions/:id/steer` to `tau daemon`.
pub fn postSteerAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    body: []u8,
) void {
    defer gpa.free(session_id);
    defer gpa.free(body);
    const path = gpa.print("/sessions/{s}/steer", .{session_id}) catch return;
    defer gpa.free(path);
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
        .voices = @intCast(v.voice.len),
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
