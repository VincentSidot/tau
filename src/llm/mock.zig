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
    /// Optional `std.Io` handle used when a scripted `MockReply.delay_ms > 0`.
    io: ?std.Io = null,

    /// Returns the generic `llm.Client` handle backed by this `MockClient`.
    pub fn client(self: *MockClient) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStreamErased,
            .evictNamespaceFn = evictErased,
            .setVramFreeMibFn = vramErased,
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
        };
    }
};
