//! Per-turn progress throttling (~4 Hz, immediate on stage/detail/step change)
//! and `llm.DeltaSink` -> `core.EventSink` bridge (`#100`, `neutrino#188`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const core = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Default within-stage throttle interval (~4 Hz, 250 ms) per `#100`.
pub const default_throttle_ms: i64 = 250;

/// Threshold above which tau emits a `"context"` progress event while preparing a step (`#100`).
pub const context_wait_threshold_ms: i64 = 200;

/// Zero-allocation rate limiter for `.progress` events:
/// - Always allows immediate emission on stage change, `detail` change (e.g. MCP server name),
///   or turn `step` change.
/// - Within the same `(stage, detail, step)`, throttles to `throttle_ms` (~4 Hz).
pub const ProgressGate = struct {
    throttle_ms: i64 = default_throttle_ms,
    last_emit_ns: i96 = 0,
    has_emitted: bool = false,
    last_step: u32 = 0,
    last_stage_buf: [24]u8 = @splat(0),
    last_stage_len: usize = 0,
    last_detail_buf: [64]u8 = @splat(0),
    last_detail_len: usize = 0,

    /// Resets stage/throttle state (called when advancing to a new turn step).
    pub fn reset(self: *ProgressGate) void {
        self.has_emitted = false;
        self.last_stage_len = 0;
        self.last_detail_len = 0;
    }

    /// Returns `true` if a progress snapshot for `(stage, detail, step)` at `now_ns`
    /// should be emitted now, updating gate state when returning `true`.
    pub fn shouldEmit(
        self: *ProgressGate,
        stage: []const u8,
        detail_opt: ?[]const u8,
        step_opt: ?u32,
        now_ns: i96,
    ) bool {
        const detail = detail_opt orelse "";
        const st: u32 = step_opt orelse 0;
        const prev_stage = self.last_stage_buf[0..self.last_stage_len];
        const prev_detail = self.last_detail_buf[0..self.last_detail_len];
        const changed = !self.has_emitted or
            st != self.last_step or
            !std.mem.eql(u8, prev_stage, stage) or
            !std.mem.eql(u8, prev_detail, detail);

        if (!changed) {
            const elapsed_ns = now_ns - self.last_emit_ns;
            if (elapsed_ns < @as(i96, self.throttle_ms) * std.time.ns_per_ms) return false;
        }

        self.has_emitted = true;
        self.last_emit_ns = now_ns;
        self.last_step = st;
        const sn = @min(stage.len, self.last_stage_buf.len);
        @memcpy(self.last_stage_buf[0..sn], stage[0..sn]);
        self.last_stage_len = sn;
        const dn = @min(detail.len, self.last_detail_buf.len);
        @memcpy(self.last_detail_buf[0..dn], detail[0..dn]);
        self.last_detail_len = dn;
        return true;
    }
};

/// Bridges `llm.DeltaSink` (reasoning, content, stream progress) and tau's own waits
/// (`tools`, `compact`, `context`) into `core.EventSink` with `#100` step tagging & 4 Hz throttling.
pub const SinkBridge = struct {
    sink: ?core.EventSink,
    io: std.Io,
    turn_t0_ns: i96 = 0,
    current_step: u32 = 1,
    task_id: ?[]const u8 = null,
    gate: ProgressGate = .{},
    first_reasoning_ns: ?i96 = null,
    last_reasoning_ns: ?i96 = null,

    /// Initializes a turn-scoped `SinkBridge` anchored at the current monotonic clock.
    pub fn init(sink: ?core.EventSink, io: std.Io, task_id: ?[]const u8) SinkBridge {
        return .{
            .sink = sink,
            .io = io,
            .turn_t0_ns = std.Io.Clock.awake.now(io).nanoseconds,
            .task_id = task_id,
        };
    }

    /// Resets per-step reasoning timing and records the active 1-based `step` number (`#100`).
    pub fn beginStep(self: *SinkBridge, step_num: u32) void {
        self.current_step = step_num;
        self.first_reasoning_ns = null;
        self.last_reasoning_ns = null;
        self.gate.reset();
    }

    /// Computes elapsed reasoning duration in milliseconds for the current step.
    pub fn thinkingMs(self: *const SinkBridge) u64 {
        const s = self.first_reasoning_ns orelse return 0;
        const e = self.last_reasoning_ns orelse return 0;
        if (e <= s) return 0;
        return @intCast(@divTrunc(e - s, std.time.ns_per_ms));
    }

    /// Emits a tau-originated wait stage (`"tools"`, `"compact"`, `"context"`) immediately (`#100`).
    pub fn emitStage(self: *SinkBridge, stage: []const u8, detail: ?[]const u8, stage_ms: u64) void {
        const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const elapsed_ms: u64 = if (now_ns > self.turn_t0_ns)
            @intCast(@divTrunc(now_ns - self.turn_t0_ns, std.time.ns_per_ms))
        else
            0;
        self.emitProgress(.{
            .stage = stage,
            .detail = detail,
            .stage_ms = stage_ms,
            .elapsed_ms = elapsed_ms,
            .step = self.current_step,
            .task_id = self.task_id,
        });
    }

    /// Emits a `LiveProgress` event through `ProgressGate` (immediate on stage change, ~4 Hz within stage).
    pub fn emitProgress(self: *SinkBridge, raw: protocol.LiveProgress) void {
        const s = self.sink orelse return;
        var p = raw.normalized();
        if (p.step == null) p.step = self.current_step;
        if (p.task_id == null) p.task_id = self.task_id;
        if (p.stage.len == 0) return;

        const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (!self.gate.shouldEmit(p.stage, p.detail, p.step, now_ns)) return;
        s.emit(protocol.progressTurnEvent(p));
    }

    /// `llm.DeltaSink.onReasoningFn` callback.
    pub fn onReasoning(ctx: *anyopaque, text: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (self.first_reasoning_ns == null) self.first_reasoning_ns = now;
        self.last_reasoning_ns = now;
        if (self.sink) |s| s.emit(.{ .type = .reasoning, .text = text });
    }

    /// `llm.DeltaSink.onContentFn` callback.
    pub fn onContent(ctx: *anyopaque, text: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        if (self.sink) |s| s.emit(.{ .type = .delta, .text = text });
    }

    /// `llm.DeltaSink.onProgressFn` callback.
    pub fn onProgress(ctx: *anyopaque, progress: protocol.LiveProgress) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        self.emitProgress(progress);
    }

    /// Callback adapter for `McpPool` server startup notifications (`stage = "tools"`, `#100`).
    pub fn onMcpServerStarting(ctx: *anyopaque, server_name: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        self.emitStage("tools", server_name, 0);
    }
};

/// Handles an LLM completion error during a turn: on `error.InsufficientVram` (`neutrino#208`),
/// persists a clear `.assistant` error node in the session thread so Imagine/vision failures never
/// leave an empty answer (`#127`), returning `error.VisionVramExceeded` when images were present.
pub fn handleTurnLlmError(
    st: *store.Store,
    gpa: Allocator,
    session_id: []const u8,
    target_branch: []const u8,
    model: []const u8,
    nodes: []const protocol.SessionNode,
    started_ms: i64,
    t0_ns: i96,
    err: llm.Error,
) core.Error {
    if (err != error.InsufficientVram) return err;
    var has_images = false;
    for (nodes) |n| {
        if ((n.kind == .user or n.kind == .tool or n.kind == .compact) and n.images.len > 0) {
            has_images = true;
            break;
        }
    }
    const msg = if (has_images)
        try gpa.print("{s} could not look at the picture: not enough room on the card", .{model})
    else
        try gpa.print("{s} could not answer: not enough room on the card", .{model});
    defer gpa.free(msg);
    const elapsed_ns = std.Io.Clock.awake.now(st.io).nanoseconds - t0_ns;
    const dur_ms: u64 = if (elapsed_ns > 0) @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms)) else 0;
    const node_id = try st.appendNodeOnBranch(session_id, target_branch, null, .{
        .id = "",
        .kind = .assistant,
        .content = msg,
        .started_ms = started_ms,
        .duration_ms = dur_ms,
        .step = .answer,
    });
    gpa.free(node_id);
    return if (has_images) error.VisionVramExceeded else error.InsufficientVram;
}

test "ProgressGate emits immediately on stage/detail/step change and throttles same stage at ~4 Hz (#100)" {
    var gate: ProgressGate = .{ .throttle_ms = 250 };
    const ms: i96 = std.time.ns_per_ms;

    // First stage emits immediately.
    try std.testing.expect(gate.shouldEmit("vision", null, 1, 0));
    // Same stage within 250 ms is throttled.
    try std.testing.expect(!gate.shouldEmit("vision", null, 1, 100 * ms));
    try std.testing.expect(!gate.shouldEmit("vision", null, 1, 249 * ms));
    // At >= 250 ms it emits.
    try std.testing.expect(gate.shouldEmit("vision", null, 1, 250 * ms));
    // Stage change emits immediately even 1 ms later.
    try std.testing.expect(gate.shouldEmit("prefill", null, 1, 251 * ms));
    // Detail change (e.g. MCP server name) emits immediately.
    try std.testing.expect(gate.shouldEmit("tools", "kerr", 1, 252 * ms));
    try std.testing.expect(gate.shouldEmit("tools", "searxng", 1, 253 * ms));
    // Step change emits immediately even for same stage.
    try std.testing.expect(gate.shouldEmit("prefill", null, 2, 254 * ms));
}
