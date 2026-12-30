//! End-to-end tests for `#129` (unreadable tool calls sanitized in outbound LLM requests
//! while preserved verbatim in stored session JSONL, strict schema-aware repair, per-model
//! counters, and 3-in-a-row retry-from-last-good-state + clean stop).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");
const Engine = core.Engine;

const Allocator = std.mem.Allocator;

/// Capturing mock LLM client that encodes every incoming `ChatRequest` through
/// `llm.encodeChatRequestBody` and records the exact outbound JSON sent on each step.
const CapturingMockClient = struct {
    gpa: Allocator,
    replies: []const llm.MockReply,
    next_idx: usize = 0,
    encoded_requests: std.ArrayList([]u8) = .empty,
    request_node_counts: std.ArrayList(usize) = .empty,

    fn deinit(self: *CapturingMockClient) void {
        for (self.encoded_requests.items) |req_json| self.gpa.free(req_json);
        self.encoded_requests.deinit(self.gpa);
        self.request_node_counts.deinit(self.gpa);
    }

    fn client(self: *CapturingMockClient) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStreamErased,
        };
    }

    fn completeStreamErased(
        ctx: *anyopaque,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *CapturingMockClient = @ptrCast(@alignCast(ctx));
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.gpa);
        try llm.encodeChatRequestBody(self.gpa, &buf, req);
        const owned = try buf.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(owned);
        try self.encoded_requests.append(self.gpa, owned);
        try self.request_node_counts.append(self.gpa, req.nodes.len);

        if (self.next_idx >= self.replies.len) return error.NoMockReply;
        const rep = self.replies[self.next_idx];
        self.next_idx += 1;

        if (sink) |s| {
            if (rep.reasoning.len > 0) s.onReasoning(rep.reasoning);
            if (rep.content.len > 0) s.onContent(rep.content);
        }

        const tcs = try gpa.alloc(llm.CompletionResult.OwnedToolCall, rep.tool_calls.len);
        var built: usize = 0;
        errdefer {
            for (tcs[0..built]) |*tc| tc.deinit(gpa);
            gpa.free(tcs);
        }
        for (rep.tool_calls, 0..) |tc, i| {
            tcs[i] = .{
                .id = try gpa.dupe(u8, tc.id),
                .name = try gpa.dupe(u8, tc.name),
                .arguments = try gpa.dupe(u8, tc.arguments),
            };
            built += 1;
        }

        const content = try gpa.dupe(u8, rep.content);
        errdefer gpa.free(content);
        const reasoning = try gpa.dupe(u8, rep.reasoning);
        errdefer gpa.free(reasoning);

        return .{
            .content = content,
            .reasoning = reasoning,
            .tool_calls = tcs,
            .prompt_tokens = rep.prompt_tokens,
            .completion_tokens = rep.completion_tokens,
            .cached_tokens = rep.cached_tokens,
            .stop_reason = rep.stop_reason,
        };
    }
};

test "#129: unreadable tool call is sanitized in next outbound request while raw text stays in stored thread" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(dir_path);

    var eng = try Engine.init(gpa, io, dir_path, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(dir_path, "mistral-tekken-v15", "You are tau.");
    defer gpa.free(sid);

    const bad_calls = [_]protocol.ToolCall{
        .{ .id = "call_bad_1", .name = "bash", .arguments = "true\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &bad_calls },
        .{ .content = "Fixed and done." },
    };
    var cap: CapturingMockClient = .{ .gpa = gpa, .replies = &replies };
    defer cap.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    var out = try eng.runTurn(gpa, sid, .{ .content = "Check git status" }, cap.client(), null, &cancel);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), cap.encoded_requests.items.len);
    try std.testing.expect(out.stop_reason == null);

    // 1. Outbound request #2 MUST NOT contain the broken `true"}` in the assistant tool_call arguments;
    //    it MUST carry `"{}"` for the assistant call, while its tool result gives the 80-char received preview + valid example.
    var parsed_req2 = try std.json.parseFromSlice(std.json.Value, gpa, cap.encoded_requests.items[1], .{});
    defer parsed_req2.deinit();
    const msgs = parsed_req2.value.object.get("messages").?.array.items;
    var found_asst_call = false;
    var found_helpful_tool = false;
    for (msgs) |m| {
        const role = m.object.get("role").?.string;
        if (std.mem.eql(u8, role, "assistant")) {
            if (m.object.get("tool_calls")) |tcs| {
                const fn_obj = tcs.array.items[0].object.get("function").?.object;
                try std.testing.expectEqualStrings("bash", fn_obj.get("name").?.string);
                try std.testing.expectEqualStrings("{}", fn_obj.get("arguments").?.string);
                found_asst_call = true;
            }
        } else if (std.mem.eql(u8, role, "tool")) {
            const txt = m.object.get("content").?.string;
            try std.testing.expect(std.mem.find(u8, txt, "true\\\"}") != null);
            try std.testing.expect(std.mem.find(u8, txt, "{\"cmd\": \"git status\"}") != null);
            found_helpful_tool = true;
        }
    }
    try std.testing.expect(found_asst_call);
    try std.testing.expect(found_helpful_tool);

    // 2. Stored thread MUST still preserve the raw broken text `true"}` for human readers.
    var branch = try eng.store.linearizeHead(sid);
    defer branch.deinit();
    var found_raw_stored = false;
    for (branch.nodes) |n| {
        if (n.kind == .assistant and n.tool_calls.len == 1) {
            try std.testing.expectEqualStrings("true\"}", n.tool_calls[0].arguments);
            found_raw_stored = true;
        }
    }
    try std.testing.expect(found_raw_stored);

    // 3. Per-model counter recorded exactly 1 refused call and 0 repaired calls.
    const stats = eng.tool_call_stats.snapshot("mistral-tekken-v15");
    try std.testing.expectEqual(@as(u64, 0), stats.repaired);
    try std.testing.expectEqual(@as(u64, 1), stats.refused);
}

test "#129: 3 unreadable answers in a row trigger one retry from last good state then stop with reason" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(dir_path);

    var eng = try Engine.init(gpa, io, dir_path, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(dir_path, "mistral-tekken-v15", "You are tau.");
    defer gpa.free(sid);

    const bad1 = [_]protocol.ToolCall{.{ .id = "c1", .name = "bash", .arguments = "true\"}" }};
    const bad2 = [_]protocol.ToolCall{.{ .id = "c2", .name = "bash", .arguments = "{\"cmd\": \"rm -rf /tm" }};
    const bad3 = [_]protocol.ToolCall{.{ .id = "c3", .name = "oD2wK9wQpP:bogus", .arguments = "{}" }};
    const bad4 = [_]protocol.ToolCall{.{ .id = "c4", .name = "bash", .arguments = "true\"}" }};
    const extra_never_reached = [_]protocol.ToolCall{.{ .id = "c5", .name = "bash", .arguments = "true\"}" }};

    const replies = [_]llm.MockReply{
        .{ .tool_calls = &bad1 },
        .{ .tool_calls = &bad2 },
        .{ .tool_calls = &bad3 },
        .{ .tool_calls = &bad4 },
        .{ .tool_calls = &extra_never_reached },
    };
    var cap: CapturingMockClient = .{ .gpa = gpa, .replies = &replies };
    defer cap.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    var out = try eng.runTurn(gpa, sid, .{ .content = "Run check", .max_steps = 20 }, cap.client(), null, &cancel);
    defer out.deinit(gpa);

    // Must make exactly 4 LLM calls (3 unreadable + 1 retry from last good state), then stop cleanly.
    try std.testing.expectEqual(@as(usize, 4), cap.encoded_requests.items.len);
    try std.testing.expectEqual(@as(?protocol.StopReason, .unreadable_tool_calls), out.stop_reason);
    try std.testing.expect(!out.max_steps_reached);

    // Request #1 had [meta, system, user] = 3 nodes.
    // Request #2 had 5 nodes, Request #3 had 7 nodes.
    // Request #4 (the retry from last good state) MUST drop the 3 unreadable answers and be back at 3 nodes!
    try std.testing.expectEqual(cap.request_node_counts.items[0], cap.request_node_counts.items[3]);
    try std.testing.expect(cap.request_node_counts.items[2] > cap.request_node_counts.items[0]);

    // Stored final assistant node explains why the turn stopped.
    var branch = try eng.store.linearizeHead(sid);
    defer branch.deinit();
    const last = branch.nodes[branch.nodes.len - 1];
    try std.testing.expectEqual(protocol.NodeKind.assistant, last.kind);
    try std.testing.expectEqual(@as(?protocol.StopReason, .unreadable_tool_calls), last.stop_reason);
    try std.testing.expect(std.mem.find(u8, last.content orelse "", "unreadable tool calls") != null);

    // Per-model counter recorded all 4 refused calls.
    const stats = eng.tool_call_stats.snapshot("mistral-tekken-v15");
    try std.testing.expectEqual(@as(u64, 4), stats.refused);
}

test "#129: 3 unreadable answers recover cleanly when the retry from last good state succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(dir_path);

    var eng = try Engine.init(gpa, io, dir_path, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(dir_path, "mistral-tekken-v15", "You are tau.");
    defer gpa.free(sid);

    const bad = [_]protocol.ToolCall{.{ .id = "cb", .name = "bash", .arguments = "true\"}" }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &bad },
        .{ .tool_calls = &bad },
        .{ .tool_calls = &bad },
        .{ .content = "Recovered cleanly on retry!" },
    };
    var cap: CapturingMockClient = .{ .gpa = gpa, .replies = &replies };
    defer cap.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    var out = try eng.runTurn(gpa, sid, .{ .content = "Hello" }, cap.client(), null, &cancel);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), cap.encoded_requests.items.len);
    try std.testing.expectEqual(cap.request_node_counts.items[0], cap.request_node_counts.items[3]);
    try std.testing.expect(out.stop_reason == null);
}

test "#129: strict repair executes Tekken v15 malformed calls, counts per model, and refuses cut commands" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", gpa);
    defer gpa.free(dir_path);

    // Create a sample file in tmp dir for `read`.
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "hello-129\n" });

    var eng = try Engine.init(gpa, io, dir_path, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(dir_path, "tekken-v15-test", "You are tau.");
    defer gpa.free(sid);

    const step1_calls = [_]protocol.ToolCall{
        .{
            .id = "c_rep_read",
            .name = "read",
            .arguments = "oD2wK9wQpP:path\\\" type=\\\"string\\\"\", \"path\": \"note.txt\"}",
        },
        .{
            .id = "c_cut_bash",
            .name = "bash",
            .arguments = "{\"cmd\": \"rm -rf /tm",
        },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &step1_calls },
        .{ .content = "Read succeeded and cut bash was refused." },
    };
    var cap: CapturingMockClient = .{ .gpa = gpa, .replies = &replies };
    defer cap.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    var out = try eng.runTurn(gpa, sid, .{ .content = "Read note.txt" }, cap.client(), null, &cancel);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), cap.encoded_requests.items.len);
    try std.testing.expect(out.stop_reason == null);

    // Verify `read` actually ran (output contains "hello-129") and cut `bash` was refused with exit_code=2.
    var branch = try eng.store.linearizeHead(sid);
    defer branch.deinit();
    var read_ok = false;
    var cut_refused = false;
    for (branch.nodes) |n| {
        if (n.kind == .tool and std.mem.eql(u8, n.call_id orelse "", "c_rep_read")) {
            try std.testing.expectEqual(@as(?i32, 0), n.exit_code);
            try std.testing.expect(std.mem.find(u8, n.content orelse "", "hello-129") != null);
            read_ok = true;
        }
        if (n.kind == .tool and std.mem.eql(u8, n.call_id orelse "", "c_cut_bash")) {
            try std.testing.expectEqual(@as(?i32, 2), n.exit_code);
            try std.testing.expect(std.mem.find(u8, n.content orelse "", "rm -rf /tm") != null);
            cut_refused = true;
        }
    }
    try std.testing.expect(read_ok);
    try std.testing.expect(cut_refused);

    // Per-model stats: 1 repaired, 1 refused.
    const stats = eng.tool_call_stats.snapshot("tekken-v15-test");
    try std.testing.expectEqual(@as(u64, 1), stats.repaired);
    try std.testing.expectEqual(@as(u64, 1), stats.refused);
}
