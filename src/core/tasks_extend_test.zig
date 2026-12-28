//! Unit tests for `TaskManager.extend` (`#50`, `#64`) verifying that extending a
//! finished/exhausted task continues from its actual prior sub-agent tool history.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");
const tasks = @import("tasks.zig");

const Allocator = std.mem.Allocator;

test "TaskManager extend continues from prior tool-call history and rejects running/cancelled (#50, #64)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "mock", "System");
    defer gpa.free(sid);

    // Custom LLM client:
    // Call 0 (initial run, max_steps=1): issues bash tool `echo SECRET_HISTORY_TOKEN_64`
    // Call 1 (forced synthesis on step-budget hit): returns short summary without the raw tool token
    // Call 2 (extended run): asserts it receives the ACTUAL prior `.tool` node containing
    //        `SECRET_HISTORY_TOKEN_64`, proving it resumed from task history!
    const HistoryInspector = struct {
        calls: u32 = 0,
        extend_saw_prior_tool_node: bool = false,

        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }

        fn complete(
            self: *@This(),
            alloc: Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const idx = self.calls;
            self.calls += 1;
            if (idx == 0) {
                return llm.mock.singleToolCallResult(alloc, "tc-hist-1", "bash", "{\"cmd\":\"echo SECRET_HISTORY_TOKEN_64\"}");
            }
            if (idx == 1) {
                return llm.mock.textResult(alloc, "Initial partial summary.");
            }
            for (req.nodes) |n| {
                if (n.kind == .tool and n.content != null and std.mem.find(u8, n.content.?, "SECRET_HISTORY_TOKEN_64") != null) {
                    self.extend_saw_prior_tool_node = true;
                }
            }
            return llm.mock.textResult(alloc, "Extended findings from history.");
        }
    };

    var insp = HistoryInspector{};
    const tid = try eng.tasks.spawn(&eng, sid, "Investigate KV cache hits", null, "low", 1, insp.client());
    defer gpa.free(tid);

    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    {
        var done_info = (try eng.tasks.get(tid)).?;
        defer done_info.deinit();
        try std.testing.expectEqual(protocol.TaskStatus.done, done_info.info.status);
        try std.testing.expectEqualStrings("Investigate KV cache", done_info.info.name.?);
        try std.testing.expectEqual(@as(u8, 1), done_info.info.depth);
    }

    // Extend finished task -> succeeds, increases `max_steps`, and resumes from actual prior history!
    try std.testing.expectEqual(tasks.ExtendOutcome.extended, try eng.tasks.extend(&eng, tid, 3, insp.client()));
    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    {
        var ext_info = (try eng.tasks.get(tid)).?;
        defer ext_info.deinit();
        try std.testing.expectEqual(@as(u32, 4), ext_info.info.max_steps);
        try std.testing.expectEqualStrings("Extended findings from history.", ext_info.info.summary.?);
    }
    try std.testing.expect(insp.extend_saw_prior_tool_node);

    // Unknown task -> not_found.
    try std.testing.expectEqual(tasks.ExtendOutcome.not_found, try eng.tasks.extend(&eng, "t-9999", 2, insp.client()));

    // Running -> already_running; cancelled -> cannot_extend.
    var slow_replies = [_]llm.MockReply{.{ .content = "Slow", .delay_ms = 500 }};
    var slow_mock: llm.MockClient = .{ .io = io, .replies = &slow_replies };
    const tid2 = try eng.tasks.spawn(&eng, sid, "Slow cancelled job", null, "low", 2, slow_mock.client());
    defer gpa.free(tid2);
    try std.testing.expectEqual(tasks.ExtendOutcome.already_running, try eng.tasks.extend(&eng, tid2, 2, slow_mock.client()));
    try std.testing.expect(eng.tasks.cancel(tid2));
    try std.testing.expect(eng.tasks.waitUntilDone(tid2, 5000));
    try std.testing.expectEqual(tasks.ExtendOutcome.cannot_extend, try eng.tasks.extend(&eng, tid2, 2, slow_mock.client()));
}
