//! Deterministic `TaskManager`, async `delegate_async`, thread reaping,
//! bidirectional `message_task`, and `report_progress` tests for `core.Engine`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const log = std.log.scoped(.core);
const Engine = core.Engine;

const StatelessTaskTestLlm = struct {
    mode: enum { ok, fail, block_until_release } = .ok,
    io: std.Io,
    release_flag: std.atomic.Value(bool) = .init(false),
    started_count: std.atomic.Value(u32) = .init(0),

    fn client(self: *StatelessTaskTestLlm) llm.Client {
        return llm.mock.callbackClient(StatelessTaskTestLlm, self, complete);
    }

    fn complete(
        self: *StatelessTaskTestLlm,
        gpa: std.mem.Allocator,
        _: llm.ChatRequest,
        _: ?llm.DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        _ = self.started_count.fetchAdd(1, .acq_rel);
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        switch (self.mode) {
            .ok => return llm.mock.textResult(gpa, "distilled ok"),
            .fail => return error.HttpError,
            .block_until_release => {
                while (!self.release_flag.load(.acquire)) {
                    if (cancel_flag.load(.acquire)) return error.Cancelled;
                    self.io.sleep(.fromMilliseconds(2), .awake) catch break;
                }
                if (cancel_flag.load(.acquire)) return error.Cancelled;
                return llm.mock.textResult(gpa, "unblocked ok");
            },
        }
    }
};

test "Engine delegate_async offloads thinking=high task while voice turn returns immediately" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-voice-async-work";
    const store_dir = "/tmp/tau-voice-async-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| try std.Io.Dir.cwd().deleteTree(io, d);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", "Tu es un assistant vocal concis.");
    defer gpa.free(sid);

    const delegate_calls = [_]protocol.ToolCall{.{
        .id = "c_del",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Analyze build logs\",\"tools_scope\":[\"read\"],\"reasoning_effort\":\"high\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &delegate_calls, .match_reasoning = "none" },
        .{ .content = "Je lance l'analyse en arriere-plan.", .match_reasoning = "none" },
        .{ .content = "Build failed in foo.zig:42.", .delay_ms = 25, .match_reasoning = "high" },
        .{ .content = "Never reached", .delay_ms = 2000, .match_reasoning = "high" },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    var t1 = try eng.runTurn(gpa, sid, .{
        .content = "Regarde pourquoi le build casse",
        .reasoning_effort = "none",
    }, mock.client(), null, &cancel);
    defer t1.deinit(gpa);

    try std.testing.expect(eng.tasks.waitUntilDone("t-1", 2000));
    try std.testing.expectEqual(@as(u32, 1), mock.high_reasoning_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock.ephemeral_calls.load(.acquire));

    var info_opt = try eng.tasks.get("t-1");
    try std.testing.expect(info_opt != null);
    defer info_opt.?.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.done, info_opt.?.info.status);
    try std.testing.expectEqualStrings("Build failed in foo.zig:42.", info_opt.?.info.summary.?);

    var evs = try eng.tasks.collectEvents(sid, 0);
    defer evs.deinit();
    try std.testing.expectEqual(@as(usize, 1), evs.events.len);
    try std.testing.expectEqual(protocol.EventKind.task_done, evs.events[0].type);
    try std.testing.expectEqualStrings("t-1", evs.events[0].task_id.?);

    const t2 = try eng.tasks.spawn(&eng, sid, "Long audit", null, "high", 4, mock.client());
    defer gpa.free(t2);
    try std.testing.expect(eng.tasks.cancel(t2));
    try std.testing.expect(eng.tasks.waitUntilDone(t2, 2000));
    var info2_opt = try eng.tasks.get(t2);
    try std.testing.expect(info2_opt != null);
    defer info2_opt.?.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.cancelled, info2_opt.?.info.status);
}

test "TaskManager reaps threads and bounds entries/events across >500 tasks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();

    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

    var fast_llm = StatelessTaskTestLlm{ .mode = .ok, .io = io };
    const total_tasks: usize = 520;
    for (0..total_tasks) |i| {
        const goal = try gpa.print("task #{d}", .{i + 1});
        defer gpa.free(goal);
        const tid = try eng.tasks.spawn(&eng, sid, goal, null, "high", 1, fast_llm.client());
        defer gpa.free(tid);
        try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    }

    _ = eng.tasks.reapFinished();
    try std.testing.expectEqual(@as(usize, 0), eng.tasks.unjoinedThreadCount());
    try std.testing.expectEqual(core.tasks_mod.default_max_completed, eng.tasks.entryCount());
    try std.testing.expectEqual(core.tasks_mod.default_max_events, eng.tasks.eventCount());
    try std.testing.expect((try eng.tasks.get("t-1")) == null);
    var latest = (try eng.tasks.get("t-520")).?;
    defer latest.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.done, latest.info.status);
    try std.testing.expectEqualStrings("distilled ok", latest.info.summary.?);

    var evs = try eng.tasks.collectEvents(sid, 0);
    defer evs.deinit();
    try std.testing.expectEqual(core.tasks_mod.default_max_events, evs.events.len);
    try std.testing.expectEqual(@as(u64, total_tasks), evs.last_seq);
}

test "TaskManager never evicts running tasks, supports cancel/error paths & Condition wait" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();
    eng.tasks.deinit();
    eng.tasks = core.tasks_mod.TaskManager.initWithLimits(gpa, io, 3, 3);

    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

    var slow_llm = StatelessTaskTestLlm{ .mode = .block_until_release, .io = io };
    const slow_id = try eng.tasks.spawn(&eng, sid, "slow task", null, "high", 1, slow_llm.client());
    defer gpa.free(slow_id);

    try std.testing.expect(!eng.tasks.waitUntilDone(slow_id, 10));
    try std.testing.expect(!eng.tasks.waitUntilDone("invalid-id", 10));

    var ok_llm = StatelessTaskTestLlm{ .mode = .ok, .io = io };
    for (0..4) |_| {
        const tid = try eng.tasks.spawn(&eng, sid, "fast", null, "high", 1, ok_llm.client());
        defer gpa.free(tid);
        try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    }

    var fail_llm = StatelessTaskTestLlm{ .mode = .fail, .io = io };
    const fail_id = try eng.tasks.spawn(&eng, sid, "failing", null, "high", 1, fail_llm.client());
    defer gpa.free(fail_id);
    try std.testing.expect(eng.tasks.waitUntilDone(fail_id, 5000));

    var fail_info = (try eng.tasks.get(fail_id)).?;
    defer fail_info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.failed, fail_info.info.status);
    try std.testing.expect(fail_info.info.@"error" != null);

    try std.testing.expectEqual(@as(usize, 4), eng.tasks.entryCount());
    try std.testing.expectEqual(@as(usize, 3), eng.tasks.eventCount());
    var slow_info = (try eng.tasks.get(slow_id)).?;
    defer slow_info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.running, slow_info.info.status);

    try std.testing.expect(eng.tasks.cancel(slow_id));
    try std.testing.expect(!eng.tasks.cancel("t-99999"));
    try std.testing.expect(eng.tasks.waitUntilDone(slow_id, 5000));

    var slow_done = (try eng.tasks.get(slow_id)).?;
    defer slow_done.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.cancelled, slow_done.info.status);
    try std.testing.expectEqual(@as(usize, 0), eng.tasks.unjoinedThreadCount());
    try std.testing.expectEqual(@as(usize, 3), eng.tasks.entryCount());
}

test "stepReasoningEffort keeps reasoning_effort constant across the entire branch" {
    const f = core.explore.stepReasoningEffort;
    try std.testing.expectEqual(@as(?[]const u8, null), f(null, 0, false, false, false, false));
    try std.testing.expectEqual(@as(?[]const u8, null), f(null, 1, true, true, true, true));
    try std.testing.expectEqualStrings("off", f("off", 0, false, false, false, false).?);
    try std.testing.expectEqualStrings("off", f("off", 1, true, true, true, true).?);
    try std.testing.expectEqualStrings("low", f("low", 0, false, false, false, false).?);
    try std.testing.expectEqualStrings("low", f("low", 1, true, false, false, false).?);
    try std.testing.expectEqualStrings("low", f("low", 2, false, true, true, true).?);
    try std.testing.expectEqualStrings("high", f("high", 0, false, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("high", 1, false, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("high", 1, true, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("high", 2, false, false, true, false).?);
}

test "sub-agent report_progress + bidirectional message_task + live task_status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();
    const sid = try eng.store.createSession(tmp_path, "mock-model", "You are tau.");
    defer gpa.free(sid);

    const BiDirLlm = struct {
        io: std.Io,
        step: std.atomic.Value(u32) = .init(0),
        gate_step1: std.atomic.Value(bool) = .init(false),
        saw_parent_msg: std.atomic.Value(bool) = .init(false),
        effort_mutated: std.atomic.Value(bool) = .init(false),

        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }

        fn complete(
            self: *@This(),
            alloc: std.mem.Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            cancel_flag: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const s = self.step.fetchAdd(1, .acq_rel);
            if (s == 0) {
                return llm.mock.singleToolCallResult(
                    alloc,
                    "rp_1",
                    "report_progress",
                    "{\"message\":\"Found branch.zig\",\"notify_parent\":true,\"escalate_thinking\":true}",
                );
            }
            if (s == 1) {
                while (!self.gate_step1.load(.acquire)) {
                    if (cancel_flag.load(.acquire)) return error.Cancelled;
                    self.io.sleep(.fromMilliseconds(2), .awake) catch break;
                }
                if (req.reasoning_effort) |re| {
                    if (!std.mem.eql(u8, re, "low")) self.effort_mutated.store(true, .release);
                } else {
                    self.effort_mutated.store(true, .release);
                }
                for (req.nodes) |n| {
                    if (n.content) |c| {
                        if (std.mem.find(u8, c, "Check rel8 relaxation too") != null) {
                            self.saw_parent_msg.store(true, .release);
                        }
                    }
                }
                return llm.mock.singleToolCallResult(alloc, "b_1", "bash", "{\"cmd\":\"echo ok\"}");
            }
            for (req.nodes) |n| {
                if (n.content) |c| {
                    if (std.mem.find(u8, c, "Check rel8 relaxation too") != null) {
                        self.saw_parent_msg.store(true, .release);
                    }
                }
            }
            return llm.mock.textResult(alloc, "Final report including rel8 relaxation.");
        }
    };

    var bidir = BiDirLlm{ .io = io };
    const tid = try eng.tasks.spawn(&eng, sid, "Inspect jumps", null, "low", 4, bidir.client());
    defer gpa.free(tid);

    var saw_progress = false;
    for (0..200) |_| {
        var evs = try eng.tasks.collectEvents(sid, 0);
        defer evs.deinit();
        if (evs.events.len > 0 and evs.events[0].type == .task_progress) {
            try std.testing.expectEqualStrings("Found branch.zig", evs.events[0].text.?);
            try std.testing.expectEqual(true, evs.events[0].notify_parent.?);
            saw_progress = true;
            break;
        }
        io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    try std.testing.expect(saw_progress);

    try std.testing.expectEqual(
        core.tasks_mod.SendMessageOutcome.delivered,
        try eng.tasks.sendMessage(tid, "Check rel8 relaxation too"),
    );

    {
        var live = (try eng.tasks.get(tid)).?;
        defer live.deinit();
        try std.testing.expectEqual(protocol.TaskStatus.running, live.info.status);
        try std.testing.expectEqual(@as(usize, 1), live.info.reports.len);
        try std.testing.expectEqualStrings("Found branch.zig", live.info.reports[0]);
    }

    bidir.gate_step1.store(true, .release);
    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    try std.testing.expect(!bidir.effort_mutated.load(.acquire));
    try std.testing.expect(bidir.saw_parent_msg.load(.acquire));
    var done_info = (try eng.tasks.get(tid)).?;
    defer done_info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.done, done_info.info.status);
}
