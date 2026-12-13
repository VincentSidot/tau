//! Streaming OpenAI/neutrino SSE line parser and chunk accumulator.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Streaming callback receiving text and reasoning deltas as tokens arrive.
pub const DeltaSink = struct {
    ctx: *anyopaque,
    onReasoningFn: *const fn (ctx: *anyopaque, text: []const u8) void,
    onContentFn: *const fn (ctx: *anyopaque, text: []const u8) void,

    /// Emits a reasoning token delta.
    pub fn onReasoning(self: DeltaSink, text: []const u8) void {
        if (text.len > 0) self.onReasoningFn(self.ctx, text);
    }

    /// Emits a content token delta.
    pub fn onContent(self: DeltaSink, text: []const u8) void {
        if (text.len > 0) self.onContentFn(self.ctx, text);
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

/// Incremental OpenAI/neutrino SSE stream accumulator.
pub const StreamAccumulator = struct {
    gpa: Allocator,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(PartialToolCall) = .empty,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    done: bool = false,

    /// Creates an empty accumulator.
    pub fn init(gpa: Allocator) StreamAccumulator {
        return .{ .gpa = gpa };
    }

    /// Releases intermediate buffers on error/abort.
    pub fn deinit(self: *StreamAccumulator) void {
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

        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const root = parsed.value.object;

        if (root.get("usage")) |u| {
            if (u == .object) {
                if (u.object.get("prompt_tokens")) |v| {
                    if (v == .integer and v.integer >= 0) self.prompt_tokens = @intCast(v.integer);
                }
                if (u.object.get("completion_tokens")) |v| {
                    if (v == .integer and v.integer >= 0) self.completion_tokens = @intCast(v.integer);
                }
            }
        }
        if (root.get("timings")) |t| {
            if (t == .object) {
                if (t.object.get("cached_tokens")) |v| {
                    if (v == .integer and v.integer >= 0) self.cached_tokens = @intCast(v.integer);
                }
            }
        }

        const choices_val = root.get("choices") orelse return false;
        if (choices_val != .array or choices_val.array.items.len == 0) return false;
        const choice = choices_val.array.items[0];
        if (choice != .object) return false;
        const delta_val = choice.object.get("delta") orelse return false;
        if (delta_val != .object) return false;
        const delta = delta_val.object;

        if (delta.get("reasoning_content")) |rc| {
            if (rc == .string and rc.string.len > 0) {
                try self.reasoning.appendSlice(self.gpa, rc.string);
                if (sink) |s| s.onReasoning(rc.string);
            }
        }
        if (delta.get("content")) |cv| {
            if (cv == .string and cv.string.len > 0) {
                try self.content.appendSlice(self.gpa, cv.string);
                if (sink) |s| s.onContent(cv.string);
            }
        }
        if (delta.get("tool_calls")) |tcs| {
            if (tcs == .array) {
                for (tcs.array.items) |item| {
                    if (item != .object) continue;
                    const idx: usize = if (item.object.get("index")) |iv|
                        (if (iv == .integer and iv.integer >= 0) @intCast(iv.integer) else 0)
                    else
                        0;
                    while (self.calls.items.len <= idx) {
                        try self.calls.append(self.gpa, .{});
                    }
                    const dst = &self.calls.items[idx];
                    if (item.object.get("id")) |idv| {
                        if (idv == .string and idv.string.len > 0 and dst.id.items.len == 0) {
                            try dst.id.appendSlice(self.gpa, idv.string);
                        }
                    }
                    if (item.object.get("function")) |fv| {
                        if (fv == .object) {
                            if (fv.object.get("name")) |nv| {
                                if (nv == .string and nv.string.len > 0) {
                                    try dst.name.appendSlice(self.gpa, nv.string);
                                }
                            }
                            if (fv.object.get("arguments")) |av| {
                                if (av == .string and av.string.len > 0) {
                                    try dst.arguments.appendSlice(self.gpa, av.string);
                                }
                            }
                        }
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
            const name = try c.name.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(name);
            const args = if (c.arguments.items.len > 0)
                try c.arguments.toOwnedSlice(self.gpa)
            else
                try self.gpa.dupe(u8, "{}");
            try out_calls.append(self.gpa, .{ .id = id, .name = name, .arguments = args });
        }
        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.clearAndFree(self.gpa);

        return .{
            .content = try self.content.toOwnedSlice(self.gpa),
            .reasoning = try self.reasoning.toOwnedSlice(self.gpa),
            .tool_calls = try out_calls.toOwnedSlice(self.gpa),
            .prompt_tokens = self.prompt_tokens,
            .completion_tokens = self.completion_tokens,
            .cached_tokens = self.cached_tokens,
        };
    }
};

/// Appends `s` as a valid RFC 8259 JSON string literal (including quotes).
pub fn appendJsonString(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try out.print(gpa, "\\u{x:0>4}", .{c}),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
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
