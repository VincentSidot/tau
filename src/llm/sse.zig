//! Streaming OpenAI/neutrino SSE line parser and chunk accumulator.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Streaming callback receiving text, reasoning, and live prefill progress deltas.
pub const DeltaSink = struct {
    ctx: *anyopaque,
    onReasoningFn: *const fn (ctx: *anyopaque, text: []const u8) void,
    onContentFn: *const fn (ctx: *anyopaque, text: []const u8) void,
    /// Optional callback invoked with live prefill snapshots from `GET /v1/metrics`.
    onProgressFn: ?*const fn (ctx: *anyopaque, progress: protocol.LiveProgress) void = null,

    /// Emits a reasoning token delta.
    pub fn onReasoning(self: DeltaSink, text: []const u8) void {
        if (text.len > 0) self.onReasoningFn(self.ctx, text);
    }

    /// Emits a content token delta.
    pub fn onContent(self: DeltaSink, text: []const u8) void {
        if (text.len > 0) self.onContentFn(self.ctx, text);
    }

    /// Emits a live prefill progress snapshot when a progress handler is attached.
    pub fn onProgress(self: DeltaSink, progress: protocol.LiveProgress) void {
        if (self.onProgressFn) |f| f(self.ctx, progress);
    }
};

/// Mutable builder for one streamed tool call indexed by `delta.tool_calls[].index`.
const PartialToolCall = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *PartialToolCall, gpa: Allocator) void {
        self.id.deinit(gpa);
        self.name.deinit(gpa);
        self.arguments.deinit(gpa);
    }
};

/// Completed assistant message assembled from an SSE stream.
pub const CompletionResult = struct {
    content: []u8,
    reasoning: []u8,
    tool_calls: []OwnedToolCall,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    thinking_tokens: u32 = 0,
    first_step_entropy: ?f32 = null,
    mean_entropy: ?f32 = null,
    stop_reason: ?protocol.StopReason = null,
    thinking_budget_hit: bool = false,
    loop_metrics: ?protocol.LoopMetrics = null,
    /// Set to `true` when upstream Neutrino returned `X-Neutrino-Kv-Key-Status: missing` (`#160`).
    kv_key_missing: bool = false,

    /// Owned heap copy of a tool call.
    pub const OwnedToolCall = struct {
        id: []u8,
        name: []u8,
        arguments: []u8,

        /// Releases strings for one tool call.
        pub fn deinit(self: *OwnedToolCall, gpa: Allocator) void {
            gpa.free(self.id);
            gpa.free(self.name);
            gpa.free(self.arguments);
        }
    };

    /// Releases all buffers owned by this completion.
    pub fn deinit(self: *CompletionResult, gpa: Allocator) void {
        gpa.free(self.content);
        gpa.free(self.reasoning);
        for (self.tool_calls) |*tc| tc.deinit(gpa);
        gpa.free(self.tool_calls);
    }
};

/// Minimal typed schema for OpenAI/neutrino SSE chunk payloads so `feedLine`
/// parses directly on the stack with zero `std.json.Value` HashMap churn.
const SseFunctionDelta = struct {
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const SseToolCallDelta = struct {
    index: ?i64 = null,
    id: ?[]const u8 = null,
    function: ?SseFunctionDelta = null,
};

const SseDelta = struct {
    reasoning_content: ?[]const u8 = null,
    content: ?[]const u8 = null,
    tool_calls: ?[]const SseToolCallDelta = null,
};

const SseChoice = struct {
    delta: ?SseDelta = null,
    finish_reason: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
};

const SseLoopMetrics = struct {
    window_tokens: ?i64 = null,
    unique_ngram_ratio: ?f64 = null,
    period_tokens: ?i64 = null,
    mean_entropy: ?f64 = null,
};

const SseUsage = struct {
    prompt_tokens: ?i64 = null,
    completion_tokens: ?i64 = null,
    thinking_tokens: ?i64 = null,
    first_step_entropy: ?f64 = null,
    mean_entropy: ?f64 = null,
    thinking_budget_hit: ?bool = null,
    loop_metrics: ?SseLoopMetrics = null,
};

const SseTimings = struct {
    cached_tokens: ?i64 = null,
};

/// Per-request progress payload streamed inside SSE chunks by `neutrino#188`.
const SseProgress = struct {
    stage: ?[]const u8 = null,
    done: ?u64 = null,
    total: ?u64 = null,
    unit: ?[]const u8 = null,
    cached: ?u64 = null,
    elapsed_ms: ?u64 = null,
    stage_ms: ?u64 = null,
    tps: ?f64 = null,
    detail: ?[]const u8 = null,
};

const SseDeltaFrame = struct {
    usage: ?SseUsage = null,
    timings: ?SseTimings = null,
    progress: ?SseProgress = null,
    choices: ?[]const SseChoice = null,
};

/// Incremental OpenAI/neutrino SSE stream accumulator.
pub const StreamAccumulator = struct {
    gpa: Allocator,
    /// Fallback arena used only when a single SSE line exceeds the 4 KiB stack
    /// parser buffer; reset with `.retain_capacity` after every line.
    line_arena: std.heap.ArenaAllocator,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(PartialToolCall) = .empty,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    thinking_tokens: u32 = 0,
    first_step_entropy: ?f32 = null,
    mean_entropy: ?f32 = null,
    stop_reason: ?protocol.StopReason = null,
    thinking_budget_hit: bool = false,
    loop_metrics: ?protocol.LoopMetrics = null,
    /// Set to `true` when upstream Neutrino returned `X-Neutrino-Kv-Key-Status: missing` (`#160`).
    kv_key_missing: bool = false,
    done: bool = false,

    /// Creates an empty accumulator.
    pub fn init(gpa: Allocator) StreamAccumulator {
        return .{
            .gpa = gpa,
            .line_arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    /// Releases intermediate buffers on error/abort.
    pub fn deinit(self: *StreamAccumulator) void {
        self.line_arena.deinit();
        self.content.deinit(self.gpa);
        self.reasoning.deinit(self.gpa);
        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    /// Consumes one SSE line (without trailing `\n`). Returns `true` on `[DONE]`.
    pub fn feedLine(self: *StreamAccumulator, raw_line: []const u8, sink: ?DeltaSink) Allocator.Error!bool {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == ':') return false;
        if (!std.mem.startsWith(u8, line, "data:")) return false;

        const payload = std.mem.trim(u8, line["data:".len..], " \t");
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.done = true;
            return true;
        }

        // Fast path: parse into typed struct using a 4 KiB stack buffer (0 heap
        // allocations for typical token deltas); oversized lines spill into
        // `self.line_arena` which is reset immediately on return.
        var stack_buf: [4096]u8 = undefined;
        var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, self.line_arena.allocator());
        defer _ = self.line_arena.reset(.retain_capacity);

        const frame = std.json.parseFromSliceLeaky(SseDeltaFrame, bfa.allocator(), payload, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_if_needed,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };

        if (frame.usage) |u| {
            if (u.prompt_tokens) |v| {
                if (v >= 0) self.prompt_tokens = @intCast(v);
            }
            if (u.completion_tokens) |v| {
                if (v >= 0) self.completion_tokens = @intCast(v);
            }
            if (u.thinking_tokens) |v| {
                if (v >= 0) self.thinking_tokens = @intCast(v);
            }
            if (u.first_step_entropy) |v| {
                self.first_step_entropy = @floatCast(v);
            }
            if (u.mean_entropy) |v| {
                self.mean_entropy = @floatCast(v);
            }
            if (u.thinking_budget_hit) |hit| {
                if (hit) self.thinking_budget_hit = true;
            }
            if (u.loop_metrics) |lm| {
                self.loop_metrics = .{
                    .window_tokens = if (lm.window_tokens) |w| (if (w >= 0) @intCast(w) else 0) else 0,
                    .unique_ngram_ratio = if (lm.unique_ngram_ratio) |r| @floatCast(r) else 0.0,
                    .period_tokens = if (lm.period_tokens) |p| (if (p >= 0) @intCast(p) else 0) else 0,
                    .mean_entropy = if (lm.mean_entropy) |h| @floatCast(h) else 0.0,
                };
            }
        }
        if (frame.timings) |t| {
            if (t.cached_tokens) |v| {
                if (v >= 0) self.cached_tokens = @intCast(v);
            }
        }
        if (frame.progress) |pr| {
            if (pr.stage) |stg| {
                if (stg.len > 0) {
                    if (sink) |s| {
                        const raw_tps = pr.tps orelse 0.0;
                        const tps = if (std.math.isFinite(raw_tps) and raw_tps >= 0.0) raw_tps else 0.0;
                        const done = pr.done orelse 0;
                        const total = pr.total orelse 0;
                        const cached = pr.cached orelse 0;
                        const canonical = protocol.progress_wire.staticStageName(stg);
                        const eff_stage = if (canonical.len > 0) canonical else stg;
                        const is_prefill = std.mem.eql(u8, eff_stage, "prefill");
                        const is_decode = std.mem.eql(u8, eff_stage, "decode");
                        s.onProgress(.{
                            .stage = eff_stage,
                            .done = done,
                            .total = total,
                            .unit = pr.unit orelse "",
                            .cached = cached,
                            .tps = tps,
                            .stage_ms = pr.stage_ms orelse 0,
                            .elapsed_ms = pr.elapsed_ms orelse 0,
                            .detail = pr.detail,
                            .phase = protocol.LivePhase.fromStage(eff_stage),
                            .prefill_done = if (is_prefill) done else 0,
                            .prefill_total = if (is_prefill) total else 0,
                            .cached_tokens = cached,
                            .decode_tokens = if (is_decode) done else 0,
                            .live_tps = tps,
                        });
                    }
                }
            }
        }

        const choices = frame.choices orelse return false;
        if (choices.len == 0) return false;
        if (choices[0].stop_reason) |sr| {
            if (protocol.StopReason.parseStopReason(sr)) |parsed_sr| {
                self.stop_reason = parsed_sr;
            }
        } else if (choices[0].finish_reason) |fr| {
            if (self.stop_reason == null) {
                if (protocol.StopReason.parseFinishReason(fr)) |parsed_fr| {
                    self.stop_reason = parsed_fr;
                }
            }
        }
        const delta = choices[0].delta orelse return false;

        if (delta.reasoning_content) |rc| {
            if (rc.len > 0) {
                try self.reasoning.appendSlice(self.gpa, rc);
                if (sink) |s| s.onReasoning(rc);
            }
        }
        if (delta.content) |cv| {
            if (cv.len > 0) {
                try self.content.appendSlice(self.gpa, cv);
                if (sink) |s| s.onContent(cv);
            }
        }
        if (delta.tool_calls) |tcs| {
            for (tcs) |item| {
                const idx: usize = if (item.index) |iv| (if (iv >= 0) @intCast(iv) else 0) else 0;
                while (self.calls.items.len <= idx) {
                    try self.calls.append(self.gpa, .{});
                }
                const dst = &self.calls.items[idx];
                if (item.id) |idv| {
                    if (idv.len > 0 and dst.id.items.len == 0) {
                        try dst.id.appendSlice(self.gpa, idv);
                    }
                }
                if (item.function) |fv| {
                    if (fv.name) |nv| {
                        if (nv.len > 0) try dst.name.appendSlice(self.gpa, nv);
                    }
                    if (fv.arguments) |av| {
                        if (av.len > 0) try dst.arguments.appendSlice(self.gpa, av);
                    }
                }
            }
        }
        return false;
    }

    /// Finalizes accumulated buffers into an owned `CompletionResult`.
    pub fn finish(self: *StreamAccumulator) Allocator.Error!CompletionResult {
        var out_calls: std.ArrayList(CompletionResult.OwnedToolCall) = .empty;
        errdefer {
            for (out_calls.items) |*c| c.deinit(self.gpa);
            out_calls.deinit(self.gpa);
        }
        for (self.calls.items, 0..) |*c, idx| {
            if (c.name.items.len == 0) continue;
            const id = if (c.id.items.len > 0)
                try c.id.toOwnedSlice(self.gpa)
            else
                try self.gpa.print("call_{d}", .{idx + 1});
            errdefer self.gpa.free(id);
            const raw_name = c.name.items;
            const raw_args = std.mem.trim(u8, c.arguments.items, " \t\r\n");
            const repaired = repairMalformedToolCall(raw_name, raw_args);
            const name = try self.gpa.dupe(u8, repaired.name);
            errdefer self.gpa.free(name);
            const args = if (repaired.prepend_open_brace_quote)
                try self.gpa.print("{{\"{s}", .{repaired.arguments})
            else if (repaired.arguments.len > 0)
                try self.gpa.dupe(u8, repaired.arguments)
            else
                try self.gpa.dupe(u8, "{}");
            errdefer self.gpa.free(args);
            try out_calls.append(self.gpa, .{ .id = id, .name = name, .arguments = args });
        }
        const content = try self.content.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(content);
        const reasoning = try self.reasoning.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(reasoning);
        const tool_calls = try out_calls.toOwnedSlice(self.gpa);

        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.clearAndFree(self.gpa);

        return .{
            .content = content,
            .reasoning = reasoning,
            .tool_calls = tool_calls,
            .prompt_tokens = self.prompt_tokens,
            .completion_tokens = self.completion_tokens,
            .cached_tokens = self.cached_tokens,
            .thinking_tokens = self.thinking_tokens,
            .first_step_entropy = self.first_step_entropy,
            .mean_entropy = self.mean_entropy,
            .stop_reason = self.stop_reason,
            .thinking_budget_hit = self.thinking_budget_hit,
            .loop_metrics = self.loop_metrics,
        };
    }
};

/// Defensively recovers malformed tool calls where a model glues JSON arguments
/// onto the tool name (e.g. `bash{"cmd":"..."}`, `bash":{"cmd":"..."}`, `eval?call_1`)
/// or prepends junk / drops `{"` at the start of `arguments` (`nowcall_1{"cmd":"..."}`, `cmd": "..."}`).
pub fn repairMalformedToolCall(raw_name: []const u8, raw_args: []const u8) struct {
    name: []const u8,
    arguments: []const u8,
    prepend_open_brace_quote: bool = false,
} {
    var name = std.mem.trim(u8, raw_name, " \t\r\n");
    var args = std.mem.trim(u8, raw_args, " \t\r\n");
    const empty_args = args.len == 0 or std.mem.eql(u8, args, "{}");
    if (empty_args) {
        if (std.mem.findScalar(u8, name, '{')) |brace| {
            const candidate = std.mem.trimEnd(u8, name[0..brace], " \t:\"?");
            const json_part = std.mem.trim(u8, name[brace..], " \t\r\n");
            if (isSimpleToolIdent(candidate) and json_part.len >= 2 and json_part[json_part.len - 1] == '}') {
                return .{ .name = candidate, .arguments = json_part };
            }
        }
    }
    if (std.mem.findScalar(u8, name, '?')) |q| {
        const candidate = name[0..q];
        if (isSimpleToolIdent(candidate)) name = candidate;
    }
    if (args.len >= 2 and args[0] != '{' and args[args.len - 1] == '}') {
        // Recover `nowcall_1{"cmd": "..."}` where an identifier/prefix precedes the JSON object.
        if (std.mem.findScalar(u8, args, '{')) |brace| {
            if (brace <= 32 and isSimpleToolIdent(std.mem.trimEnd(u8, args[0..brace], " \t:\"?"))) {
                return .{ .name = name, .arguments = args[brace..] };
            }
        }
        // Recover missing `{"` prefix: `cmd": "..."}` / `path": "..."}` / `code": "..."}`.
        if (std.mem.find(u8, args, "\":")) |colon| {
            if (colon > 0 and colon <= 32 and isSimpleToolIdent(args[0..colon])) {
                return .{ .name = name, .arguments = args, .prepend_open_brace_quote = true };
            }
        }
    }
    return .{ .name = name, .arguments = args };
}

fn isSimpleToolIdent(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// Helper converting `OwnedToolCall` slices to `protocol.ToolCall` views.
pub fn asProtocolCalls(gpa: Allocator, calls: []const CompletionResult.OwnedToolCall) Allocator.Error![]protocol.ToolCall {
    const out = try gpa.alloc(protocol.ToolCall, calls.len);
    for (calls, 0..) |c, i| {
        out[i] = .{ .id = c.id, .name = c.name, .arguments = c.arguments };
    }
    return out;
}

test "StreamAccumulator parses reasoning, content, tool calls, usage, and timings" {
    const gpa = std.testing.allocator;
    var acc = StreamAccumulator.init(gpa);
    defer acc.deinit();

    const lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"think \"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"Checking file.\"}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"build.zig\\\"}\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":18},\"timings\":{\"cached_tokens\":64}}",
        "data: [DONE]",
    };
    var saw_done = false;
    for (lines) |l| {
        if (try acc.feedLine(l, null)) saw_done = true;
    }
    try std.testing.expect(saw_done);

    var res = try acc.finish();
    defer res.deinit(gpa);
    try std.testing.expectEqualStrings("think ", res.reasoning);
    try std.testing.expectEqualStrings("Checking file.", res.content);
    try std.testing.expectEqual(@as(usize, 1), res.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", res.tool_calls[0].id);
    try std.testing.expectEqualStrings("read", res.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"build.zig\"}", res.tool_calls[0].arguments);
    try std.testing.expectEqual(@as(u32, 120), res.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 18), res.completion_tokens);
    try std.testing.expectEqual(@as(u32, 64), res.cached_tokens);
}

test "StreamAccumulator.feedLine performs zero steady-state heap allocations" {
    const Counting = struct {
        backing: Allocator,
        allocs: usize = 0,
        resizes: usize = 0,
        remaps: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.resizes += 1;
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.remaps += 1;
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var counter: Counting = .{ .backing = std.testing.allocator };
    var acc = StreamAccumulator.init(counter.allocator());
    defer acc.deinit();

    // Warm up content & reasoning output buffers once.
    try acc.content.ensureTotalCapacity(acc.gpa, 4096);
    try acc.reasoning.ensureTotalCapacity(acc.gpa, 4096);
    counter.allocs = 0;
    counter.resizes = 0;
    counter.remaps = 0;

    for (0..100) |_| {
        _ = try acc.feedLine("data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"step \",\"content\":\"tok \"}}]}", null);
    }
    _ = try acc.feedLine("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":42,\"completion_tokens\":100}}", null);
    try std.testing.expect(try acc.feedLine("data: [DONE]", null));

    try std.testing.expectEqual(@as(usize, 0), counter.allocs);
    try std.testing.expectEqual(@as(usize, 0), counter.resizes);
    try std.testing.expectEqual(@as(usize, 0), counter.remaps);
    try std.testing.expectEqual(@as(usize, 400), acc.content.items.len);
    try std.testing.expectEqual(@as(usize, 500), acc.reasoning.items.len);
    try std.testing.expectEqual(@as(u32, 42), acc.prompt_tokens);
}

test "repairMalformedToolCall recovers glued JSON arguments and trailing call suffixes" {
    const r1 = repairMalformedToolCall("bash{\"cmd\": \"cat ~/.zshrc\", \"timeout_ms\": 30000}", "{}");
    try std.testing.expectEqualStrings("bash", r1.name);
    try std.testing.expectEqualStrings("{\"cmd\": \"cat ~/.zshrc\", \"timeout_ms\": 30000}", r1.arguments);

    const r2 = repairMalformedToolCall("bash\":{\"cmd\":\"ls\"}", "");
    try std.testing.expectEqualStrings("bash", r2.name);
    try std.testing.expectEqualStrings("{\"cmd\":\"ls\"}", r2.arguments);

    const r3 = repairMalformedToolCall("eval?call_1", "{\"code\":\"(+ 1 2)\"}");
    try std.testing.expectEqualStrings("eval", r3.name);
    try std.testing.expectEqualStrings("{\"code\":\"(+ 1 2)\"}", r3.arguments);

    const r4 = repairMalformedToolCall("read", "{\"path\":\"a.zig\"}");
    try std.testing.expectEqualStrings("read", r4.name);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", r4.arguments);
    try std.testing.expect(!r4.prepend_open_brace_quote);

    const r5 = repairMalformedToolCall("bash", "nowcall_1{\"cmd\": \"ls\"}");
    try std.testing.expectEqualStrings("bash", r5.name);
    try std.testing.expectEqualStrings("{\"cmd\": \"ls\"}", r5.arguments);
    try std.testing.expect(!r5.prepend_open_brace_quote);

    const r6 = repairMalformedToolCall("bash", "cmd\": \"pwd\"}");
    try std.testing.expectEqualStrings("bash", r6.name);
    try std.testing.expectEqualStrings("cmd\": \"pwd\"}", r6.arguments);
    try std.testing.expect(r6.prepend_open_brace_quote);
}

test "StreamAccumulator parses Neutrino stop_reason variants, thinking_budget_hit, loop_metrics, and finish_reason fallback" {
    const gpa = std.testing.allocator;

    // 1. repetition_loop + loop_metrics + thinking_budget_hit
    {
        var acc = StreamAccumulator.init(gpa);
        defer acc.deinit();
        _ = try acc.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"looping\"}}]}", null);
        _ = try acc.feedLine(
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\",\"stop_reason\":\"repetition_loop\"}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":512,\"thinking_budget_hit\":true,\"loop_metrics\":{\"window_tokens\":256,\"unique_ngram_ratio\":0.14,\"period_tokens\":38,\"mean_entropy\":0.012}}}",
            null,
        );
        try std.testing.expect(try acc.feedLine("data: [DONE]", null));
        var res = try acc.finish();
        defer res.deinit(gpa);
        try std.testing.expectEqual(protocol.StopReason.repetition_loop, res.stop_reason.?);
        try std.testing.expect(res.thinking_budget_hit);
        const lm = res.loop_metrics orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u32, 256), lm.window_tokens);
        try std.testing.expectEqual(@as(u32, 38), lm.period_tokens);
        try std.testing.expectApproxEqAbs(@as(f32, 0.14), lm.unique_ngram_ratio, 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.012), lm.mean_entropy, 0.001);
    }

    // 2. Graceful fallback when stop_reason is omitted (older OpenAI/Neutrino server)
    {
        var acc = StreamAccumulator.init(gpa);
        defer acc.deinit();
        _ = try acc.feedLine("data: {\"choices\":[{\"delta\":null,\"finish_reason\":\"length\"}]}", null);
        var res = try acc.finish();
        defer res.deinit(gpa);
        try std.testing.expectEqual(protocol.StopReason.max_tokens, res.stop_reason.?);
        try std.testing.expect(!res.thinking_budget_hit);
        try std.testing.expect(res.loop_metrics == null);
    }

    // 3. Explicit eos, stop_sequence, tool_calls, max_tokens, cancelled
    const cases = [_]struct { raw: []const u8, want: protocol.StopReason }{
        .{ .raw = "eos", .want = .eos },
        .{ .raw = "stop_sequence", .want = .stop_sequence },
        .{ .raw = "tool_calls", .want = .tool_calls },
        .{ .raw = "max_tokens", .want = .max_tokens },
        .{ .raw = "cancelled", .want = .cancelled },
    };
    for (cases) |c| {
        var acc = StreamAccumulator.init(gpa);
        defer acc.deinit();
        var lbuf: [160]u8 = undefined;
        const line = std.mem.print(&lbuf, "data: {{\"choices\":[{{\"delta\":{{}},\"stop_reason\":\"{s}\"}}]}}", .{c.raw}) catch unreachable;
        _ = try acc.feedLine(line, null);
        var res = try acc.finish();
        defer res.deinit(gpa);
        try std.testing.expectEqual(c.want, res.stop_reason.?);
    }
}
