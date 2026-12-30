//! Deterministic thread-safe in-memory LLM stub (`MockClient`) for unit-testing
//! `core.Engine`, `TaskManager`, and `daemon` without GPU or network.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("root.zig");

const log = std.log.scoped(.llm);
const Allocator = std.mem.Allocator;

/// Scripted reply returned by `MockClient` in unit tests.
pub const MockReply = struct {
    content: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const protocol.ToolCall = &.{},
    prompt_tokens: u32 = 32,
    completion_tokens: u32 = 12,
    cached_tokens: u32 = 16,
    /// Optional artificial delay (ms) used to simulate slow background thinking tasks in tests.
    delay_ms: u64 = 0,
    /// Optional `reasoning_effort` filter (e.g. `"high"` or `"none"`) so concurrent
    /// foreground/background turns claim deterministic replies without races.
    match_reasoning: ?[]const u8 = null,
    /// Optional mock step-0 entropy reported when `include_entropy = true`.
    first_step_entropy: ?f32 = null,
    /// Optional mock mean entropy reported when `include_entropy = true`.
    mean_entropy: ?f32 = null,
    /// Optional scripted Neutrino `#156` stop reason.
    stop_reason: ?protocol.StopReason = null,
    /// Optional scripted thinking budget hit flag.
    thinking_budget_hit: bool = false,
    /// Optional scripted repetition loop diagnostics.
    loop_metrics: ?protocol.LoopMetrics = null,
    /// Optional forced LLM error returned instead of completing this reply (`#127`).
    complete_err: ?llm.Error = null,
};

/// Deterministic thread-safe in-memory LLM stub for testing `core.AgentLoop` and async tasks.
pub const MockClient = struct {
    replies: []const MockReply,
    used_mask: std.atomic.Value(u64) = .init(0),
    calls_seen: std.atomic.Value(u32) = .init(0),
    evictions_seen: std.atomic.Value(u32) = .init(0),
    vram_calls_seen: std.atomic.Value(u32) = .init(0),
    high_reasoning_calls: std.atomic.Value(u32) = .init(0),
    ephemeral_calls: std.atomic.Value(u32) = .init(0),
    structured_calls: std.atomic.Value(u32) = .init(0),
    latent_calls: std.atomic.Value(u32) = .init(0),
    cancel_requests_seen: std.atomic.Value(u32) = .init(0),
    image_calls_seen: std.atomic.Value(u32) = .init(0),
    vision_score_calls_seen: std.atomic.Value(u32) = .init(0),
    workflow_calls_seen: std.atomic.Value(u32) = .init(0),
    judge_calls_seen: std.atomic.Value(u32) = .init(0),
    fork_calls_seen: std.atomic.Value(u32) = .init(0),
    model_loads_seen: std.atomic.Value(u32) = .init(0),
    model_unloads_seen: std.atomic.Value(u32) = .init(0),
    /// Optional scripted JSON returned by `fetchCapabilities`.
    capabilities_json: ?[]const u8 = null,
    /// Optional scripted JSON returned by `listModels` (`GET /v1/models`).
    models_json: ?[]const u8 = null,
    /// Optional forced error returned by `loadModel` (e.g. `error.ModelBusy` or `error.ModelNotFound`).
    load_model_err: ?llm.Error = null,
    /// Optional scripted JSON returned by `postImage`.
    image_response_json: ?[]const u8 = null,
    /// Optional scripted JSON returned by `postVisionScore`.
    vision_score_json: ?[]const u8 = null,
    /// Optional scripted JSON returned by `postJudge`.
    judge_response_json: ?[]const u8 = null,
    /// Optional `std.Io` handle used when a scripted `MockReply.delay_ms > 0`.
    io: ?std.Io = null,

    /// Returns the generic `llm.Client` handle backed by this `MockClient`.
    pub fn client(self: *MockClient) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStreamErased,
            .evictNamespaceFn = evictErased,
            .setVramFreeMibFn = vramErased,
            .fetchCapabilitiesFn = capabilitiesErased,
            .postImageFn = postImageErased,
            .postVisionScoreFn = postVisionScoreErased,
            .cancelUpstreamFn = cancelUpstreamErased,
            .cancelRequestFn = cancelRequestErased,
            .forkSessionFn = forkSessionErased,
            .mergeSessionsFn = mergeSessionsErased,
            .postVramWorkflowsFn = postVramWorkflowsErased,
            .postJudgeFn = postJudgeErased,
            .listModelsFn = listModelsErased,
            .loadModelFn = loadModelErased,
            .unloadModelFn = unloadModelErased,
        };
    }

    fn claimReplyIndex(self: *MockClient, reasoning_effort: ?[]const u8) ?usize {
        const limit = @min(self.replies.len, 64);
        while (true) {
            const mask = self.used_mask.load(.acquire);
            var chosen: ?usize = null;
            // First pass: exact `match_reasoning` match if available.
            if (reasoning_effort) |re| {
                for (self.replies[0..limit], 0..) |rep, i| {
                    if ((mask & (@as(u64, 1) << @intCast(i))) != 0) continue;
                    if (rep.match_reasoning) |mr| {
                        if (std.mem.eql(u8, mr, re)) {
                            chosen = i;
                            break;
                        }
                    }
                }
            }
            // Second pass: first unclaimed wildcard reply (`match_reasoning == null`).
            if (chosen == null) {
                for (self.replies[0..limit], 0..) |rep, i| {
                    if ((mask & (@as(u64, 1) << @intCast(i))) != 0) continue;
                    if (rep.match_reasoning == null) {
                        chosen = i;
                        break;
                    }
                }
            }
            const idx = chosen orelse return null;
            const next_mask = mask | (@as(u64, 1) << @intCast(idx));
            if (self.used_mask.cmpxchgWeak(mask, next_mask, .acq_rel, .acquire) == null) {
                return idx;
            }
        }
    }

    fn evictErased(ctx: *anyopaque, _: Allocator, _: []const u8) bool {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.evictions_seen.fetchAdd(1, .acq_rel);
        return true;
    }

    fn vramErased(ctx: *anyopaque, _: Allocator, _: ?u64, _: bool) bool {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.vram_calls_seen.fetchAdd(1, .acq_rel);
        return true;
    }

    fn capabilitiesErased(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        const raw = self.capabilities_json orelse return null;
        return gpa.dupe(u8, raw) catch null;
    }

    fn postImageErased(ctx: *anyopaque, gpa: Allocator, _: bool, _: []const u8) llm.Error![]u8 {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.image_calls_seen.fetchAdd(1, .acq_rel);
        const raw = self.image_response_json orelse return error.HttpError;
        return try gpa.dupe(u8, raw);
    }

    fn postVisionScoreErased(ctx: *anyopaque, gpa: Allocator, _: []const u8) llm.Error![]u8 {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.vision_score_calls_seen.fetchAdd(1, .acq_rel);
        const raw = self.vision_score_json orelse return error.HttpError;
        return try gpa.dupe(u8, raw);
    }

    fn cancelUpstreamErased(ctx: *anyopaque) bool {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.cancel_requests_seen.fetchAdd(1, .acq_rel);
        return true;
    }

    fn cancelRequestErased(ctx: *anyopaque, _: ?[]const u8) bool {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.cancel_requests_seen.fetchAdd(1, .acq_rel);
        return true;
    }

    fn forkSessionErased(ctx: *anyopaque, _: Allocator, session_id: u64) llm.Error!u64 {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        const n = self.fork_calls_seen.fetchAdd(1, .acq_rel) + 1;
        return session_id * 100 + n;
    }

    fn mergeSessionsErased(_: *anyopaque, _: Allocator, session_ids: []const u64, _: ?[]const u8) llm.Error!u64 {
        return if (session_ids.len > 0) session_ids[0] + 1000 else 1000;
    }

    fn postVramWorkflowsErased(ctx: *anyopaque, gpa: Allocator, _: []const u8) llm.Error![]u8 {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.workflow_calls_seen.fetchAdd(1, .acq_rel);
        return try gpa.dupe(u8, "{\"ok\":true}");
    }

    fn postJudgeErased(ctx: *anyopaque, gpa: Allocator, _: []const u8) llm.Error![]u8 {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.judge_calls_seen.fetchAdd(1, .acq_rel);
        const raw = self.judge_response_json orelse return error.HttpError;
        return try gpa.dupe(u8, raw);
    }

    fn listModelsErased(ctx: *anyopaque, gpa: Allocator) llm.Error!llm.models.OwnedModelList {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        const raw = self.models_json orelse
            "{\"object\":\"list\",\"data\":[{\"id\":\"qwen4-35b-a3b\",\"architecture\":\"qwen4-moe\",\"max_model_len\":262144,\"capabilities\":{\"vision\":true},\"status\":{\"value\":\"loaded\"}}]}";
        return llm.models.parseModelsJson(gpa, raw);
    }

    fn loadModelErased(ctx: *anyopaque, _: Allocator, _: []const u8) llm.Error!void {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.model_loads_seen.fetchAdd(1, .acq_rel);
        if (self.load_model_err) |err| return err;
    }

    fn unloadModelErased(ctx: *anyopaque, _: Allocator, _: ?[]const u8, _: bool) llm.Error!void {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        _ = self.model_unloads_seen.fetchAdd(1, .acq_rel);
    }

    fn completeStreamErased(
        ctx: *anyopaque,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        if (cancel_flag.load(.acquire)) return error.Cancelled;
        const idx = self.claimReplyIndex(req.reasoning_effort) orelse return error.NoMockReply;
        const r = self.replies[idx];
        _ = self.calls_seen.fetchAdd(1, .acq_rel);
        if (r.complete_err) |err| return err;

        if (req.reasoning_effort) |re| {
            if (std.mem.eql(u8, re, "high")) {
                _ = self.high_reasoning_calls.fetchAdd(1, .acq_rel);
            }
        }
        if (req.cache_policy) |cp| {
            if (std.mem.eql(u8, cp, "ephemeral")) {
                _ = self.ephemeral_calls.fetchAdd(1, .acq_rel);
            }
        }
        if (req.response_format_json != null) {
            _ = self.structured_calls.fetchAdd(1, .acq_rel);
        }
        if (req.latent_steps) |ls| {
            if (ls > 0) _ = self.latent_calls.fetchAdd(1, .acq_rel);
        }

        if (r.delay_ms > 0) {
            if (self.io) |io_inst| {
                var elapsed: u64 = 0;
                while (elapsed < r.delay_ms) : (elapsed += 5) {
                    if (cancel_flag.load(.acquire)) return error.Cancelled;
                    const step = @min(@as(u64, 5), r.delay_ms - elapsed);
                    io_inst.sleep(.fromMilliseconds(@intCast(step)), .awake) catch |err| {
                        log.warn("mock sleep interrupted: {t}", .{err});
                        break;
                    };
                }
            }
        }
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        if (sink) |s| {
            if (r.reasoning.len > 0) s.onReasoning(r.reasoning);
            if (r.content.len > 0) s.onContent(r.content);
        }

        const out_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, r.tool_calls.len);
        errdefer gpa.free(out_calls);
        var built: usize = 0;
        errdefer {
            for (out_calls[0..built]) |*c| c.deinit(gpa);
        }
        for (r.tool_calls, 0..) |tc, i| {
            out_calls[i] = .{
                .id = try gpa.dupe(u8, tc.id),
                .name = try gpa.dupe(u8, tc.name),
                .arguments = try gpa.dupe(u8, tc.arguments),
            };
            built = i + 1;
        }
        return .{
            .content = try gpa.dupe(u8, r.content),
            .reasoning = try gpa.dupe(u8, r.reasoning),
            .tool_calls = out_calls,
            .prompt_tokens = r.prompt_tokens,
            .completion_tokens = r.completion_tokens,
            .cached_tokens = r.cached_tokens,
            .first_step_entropy = r.first_step_entropy,
            .mean_entropy = r.mean_entropy,
            .stop_reason = r.stop_reason,
            .thinking_budget_hit = r.thinking_budget_hit,
            .loop_metrics = r.loop_metrics,
        };
    }
};

/// No-op namespace eviction hook for test `llm.Client` implementations.
pub fn noopEvict(_: *anyopaque, _: Allocator, _: []const u8) bool {
    return true;
}

/// No-op VRAM handoff hook for test `llm.Client` implementations.
pub fn noopVram(_: *anyopaque, _: Allocator, _: ?u64, _: bool) bool {
    return true;
}

/// Builds a type-erased `llm.Client` around any test stub `ctx: *T` implementing `completeFn`,
/// wiring `noopEvict` and `noopVram` automatically.
pub fn callbackClient(
    T: type,
    ctx: *T,
    comptime completeFn: fn (
        *T,
        Allocator,
        llm.ChatRequest,
        ?llm.DeltaSink,
        *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult,
) llm.Client {
    const wrapper = struct {
        fn call(
            raw: *anyopaque,
            gpa: Allocator,
            req: llm.ChatRequest,
            sink: ?llm.DeltaSink,
            cancel_flag: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const self: *T = @ptrCast(@alignCast(raw));
            return completeFn(self, gpa, req, sink, cancel_flag);
        }
    };
    return .{
        .ctx = ctx,
        .completeStreamFn = wrapper.call,
        .evictNamespaceFn = noopEvict,
        .setVramFreeMibFn = noopVram,
    };
}

/// Builds a plain-text `CompletionResult` with zero tool calls for unit tests.
pub fn textResult(gpa: Allocator, content: []const u8) Allocator.Error!llm.CompletionResult {
    const c = try gpa.dupe(u8, content);
    errdefer gpa.free(c);
    const r = try gpa.dupe(u8, "");
    errdefer gpa.free(r);
    const calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0);
    return .{ .content = c, .reasoning = r, .tool_calls = calls };
}

/// Builds a single-tool-call `CompletionResult` for unit tests.
pub fn singleToolCallResult(
    gpa: Allocator,
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
) Allocator.Error!llm.CompletionResult {
    const c = try gpa.dupe(u8, "");
    errdefer gpa.free(c);
    const r = try gpa.dupe(u8, "");
    errdefer gpa.free(r);
    const calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 1);
    errdefer gpa.free(calls);
    const id_d = try gpa.dupe(u8, id);
    errdefer gpa.free(id_d);
    const name_d = try gpa.dupe(u8, name);
    errdefer gpa.free(name_d);
    const args_d = try gpa.dupe(u8, arguments);
    calls[0] = .{ .id = id_d, .name = name_d, .arguments = args_d };
    return .{ .content = c, .reasoning = r, .tool_calls = calls };
}
