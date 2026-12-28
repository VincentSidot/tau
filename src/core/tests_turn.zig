//! Deterministic turn, distill, compact, wakeup, and live prefill progress tests
//! for `core.Engine`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const log = std.log.scoped(.core);
const Engine = core.Engine;

test "Engine.runTurn, runDistill (zero parent pollution), and runCompact (namespace eviction)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-m2-core-work";
    const store_dir = "/tmp/tau-m2-core-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| {
        try std.Io.Dir.cwd().deleteTree(io, d);
    }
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

    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", protocol.default_system_prompt);
    defer gpa.free(sid);

    const edit_calls = [_]protocol.ToolCall{.{
        .id = "c1",
        .name = "edit",
        .arguments = "{\"path\":\"log.txt\",\"old_text\":\"\",\"new_text\":\"NOISY_1\\nROOT_CAUSE=42\\nNOISY_2\\n\"}",
    }};
    const read_calls = [_]protocol.ToolCall{.{
        .id = "c2",
        .name = "read",
        .arguments = "{\"path\":\"log.txt\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &edit_calls },
        .{ .content = "Wrote log.txt." },
        .{ .tool_calls = &read_calls },
        .{ .content = "Root cause is 42." },
        .{ .content = "State: log.txt created, root cause = 42." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var t1 = try eng.runTurn(gpa, sid, .{ .content = "Write log" }, mock.client(), null, &cancel);
    defer t1.deinit(gpa);

    var dist = try eng.runDistill(gpa, sid, .{ .task = "Find root cause in log.txt" }, mock.client(), &cancel);
    defer dist.deinit(gpa);
    try std.testing.expectEqualStrings("Root cause is 42.", dist.summary);
    try std.testing.expectEqual(@as(u32, 2), dist.steps);

    var after_dist = try eng.store.linearizeHead(sid);
    defer after_dist.deinit();
    try std.testing.expectEqual(@as(usize, 7), after_dist.nodes.len);
    try std.testing.expect(std.mem.find(u8, after_dist.nodes[6].content.?, "Root cause is 42.") != null);

    var cmp = try eng.runCompact(gpa, sid, .{}, mock.client(), &cancel);
    defer cmp.deinit(gpa);
    try std.testing.expect(cmp.evicted_cache);
    try std.testing.expectEqual(@as(u32, 1), mock.evictions_seen.load(.acquire));

    var after_cmp = try eng.store.linearizeHead(sid);
    defer after_cmp.deinit();
    try std.testing.expectEqual(@as(usize, 3), after_cmp.nodes.len);
    try std.testing.expectEqual(protocol.NodeKind.compact, after_cmp.nodes[2].kind);
}

test "Engine source=task wakeup persists result, blocks re-delegation loop, and is visible in follow-up turns (#76)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-wakeup-work";
    const store_dir = "/tmp/tau-wakeup-store";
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
    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", "Tu es tau.");
    defer gpa.free(sid);

    const re_del_calls = [_]protocol.ToolCall{.{
        .id = "c_loop",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Analyze build logs again\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &re_del_calls },
        .{ .content = "L'analyse est terminee : erreur dans foo.zig ligne 42." },
        .{ .content = "Oui, c'etait bien foo.zig ligne 42." },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    var wake = try eng.runTurn(gpa, sid, .{
        .content = "Build failed in foo.zig:42.",
        .reasoning_effort = "off",
        .source = "task",
        .task_id = "t-1",
    }, mock.client(), null, &cancel);
    defer wake.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), wake.steps);

    var task_list = try eng.tasks.list(sid);
    defer task_list.deinit();
    try std.testing.expectEqual(@as(usize, 0), task_list.items.len);

    var follow = try eng.runTurn(gpa, sid, .{
        .content = "C'etait quel fichier deja ?",
        .reasoning_effort = "off",
    }, mock.client(), null, &cancel);
    defer follow.deinit(gpa);

    var branch = try eng.store.linearizeBranch(sid, null);
    defer branch.deinit();
    var found_task_node = false;
    var found_guard_tool = false;
    for (branch.nodes) |n| {
        if (n.content) |c| {
            if (std.mem.find(u8, c, "[async task t-1 completed") != null and std.mem.find(u8, c, "foo.zig:42") != null) {
                found_task_node = true;
            }
            if (n.kind == .tool and std.mem.find(u8, c, "delegate_async is disabled") != null) {
                found_guard_tool = true;
            }
        }
    }
    try std.testing.expect(found_task_node);
    try std.testing.expect(found_guard_tool);
}

test "delegate_async avoids redundant second ack turn when announcement was already spoken" {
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

    const del_calls = [_]protocol.ToolCall{.{
        .id = "c_del_ack",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Check repo\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .content = "Ok, je regarde en arrière-plan.", .tool_calls = &del_calls, .match_reasoning = "off" },
        .{ .content = "Done checking repo.", .match_reasoning = "high" },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    var outcome = try eng.runTurn(gpa, sid, .{
        .content = "Check le repo",
        .reasoning_effort = "off",
    }, mock.client(), null, &cancel);
    defer outcome.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), outcome.steps);
    try std.testing.expect(eng.tasks.waitUntilDone("t-1", 2000));
}

test "runTurn forwards live prefill progress snapshots through EventSink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var eng = try Engine.init(gpa, io, tmp_path, tmp_path);
    defer eng.deinit();
    const sid = try eng.store.createSession(tmp_path, "nemochonk-nano-95b-a7b", "You are tau.");
    defer gpa.free(sid);

    const ProgressLlm = struct {
        calls: u32 = 0,
        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }
        fn complete(
            self: *@This(),
            alloc: std.mem.Allocator,
            _: llm.ChatRequest,
            sink: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            self.calls += 1;
            if (sink) |s| {
                s.onProgress(.{
                    .phase = .prefilling,
                    .prefill_done = 12288,
                    .prefill_total = 40419,
                    .cached_tokens = 938,
                    .elapsed_ms = 11200,
                    .live_tps = 1097.14,
                });
                s.onContent("Ready.");
            }
            return llm.mock.textResult(alloc, "Ready.");
        }
    };

    const Collector = struct {
        saw_progress: bool = false,
        saw_done: u64 = 0,
        saw_total: u64 = 0,
        saw_cached: u32 = 0,

        fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.type == .progress) {
                self.saw_progress = true;
                self.saw_done = ev.prefill_done orelse 0;
                self.saw_total = ev.prefill_total orelse 0;
                self.saw_cached = ev.cached_tokens orelse 0;
            }
        }
    };

    var pllm: ProgressLlm = .{};
    var col: Collector = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var outcome = try eng.runTurn(
        gpa,
        sid,
        .{ .content = "Hello" },
        pllm.client(),
        .{ .ctx = &col, .emitFn = Collector.emit },
        &cancel,
    );
    defer outcome.deinit(gpa);

    try std.testing.expect(col.saw_progress);
    try std.testing.expectEqual(@as(u64, 12288), col.saw_done);
    try std.testing.expectEqual(@as(u64, 40419), col.saw_total);
    try std.testing.expectEqual(@as(u32, 938), col.saw_cached);
}

test "Engine clears stale unconsumed steer inbox between turns so messages are never duplicated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(abs);

    var eng = try Engine.init(gpa, io, abs, abs);
    defer eng.deinit();

    const sid = try eng.store.createSession(abs, "mock-model", "You are tau.");
    defer gpa.free(sid);

    // Simulate a steer message left unconsumed in `/void/agents/main/inbox` from a prior 1-step turn.
    const vfs = try eng.workspaces.getOrCreate(sid);
    var w = try vfs.editAlloc("user", "/void/agents/main/inbox", "", "tu es dans quel dossier ?");
    w.deinit(gpa);

    // Next turn carries the same prompt as a regular turn and runs 2 steps (tool call -> final reply).
    const calls = [_]protocol.ToolCall{.{
        .id = "c1",
        .name = "bash",
        .arguments = "{\"cmd\":\"pwd\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &calls },
        .{ .content = "Done." },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };

    const SteerWatch = struct {
        steer_count: u32 = 0,
        fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.type == .steer_applied) self.steer_count += 1;
        }
    };

    var watch: SteerWatch = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var outcome = try eng.runTurn(
        gpa,
        sid,
        .{ .content = "tu es dans quel dossier ?" },
        mock.client(),
        .{ .ctx = &watch, .emitFn = SteerWatch.emit },
        &cancel,
    );
    defer outcome.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), outcome.steps);
    try std.testing.expectEqual(@as(u32, 0), watch.steer_count);
}

test "Engine persists stop_reason/loop_metrics/thinking_budget_hit, recovers truncated <tool_call> once, and flags max_steps_reached" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(abs);

    var eng = try Engine.init(gpa, io, abs, abs);
    defer eng.deinit();

    const sid = try eng.store.createSession(abs, "mock-model", "You are tau.");
    defer gpa.free(sid);

    // 1. repetition_loop + thinking_budget_hit persisted on assistant node & emitted on turn_done.
    {
        const replies = [_]llm.MockReply{.{
            .content = "repeating...",
            .reasoning = "deep thought",
            .stop_reason = .repetition_loop,
            .thinking_budget_hit = true,
            .loop_metrics = .{ .window_tokens = 256, .unique_ngram_ratio = 0.14, .period_tokens = 38, .mean_entropy = 0.012 },
        }};
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        const Watch = struct {
            stop_reason: ?protocol.StopReason = null,
            budget_hit: bool = false,
            period: u32 = 0,
            fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (ev.type == .turn_done) {
                    self.stop_reason = ev.stop_reason;
                    self.budget_hit = ev.thinking_budget_hit orelse false;
                    if (ev.loop_metrics) |lm| self.period = lm.period_tokens;
                }
            }
        };
        var watch: Watch = .{};
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurn(gpa, sid, .{ .content = "Run" }, mock.client(), .{ .ctx = &watch, .emitFn = Watch.emit }, &cancel);
        defer out.deinit(gpa);
        try std.testing.expectEqual(protocol.StopReason.repetition_loop, out.stop_reason.?);
        try std.testing.expect(out.thinking_budget_hit);
        try std.testing.expectEqual(@as(u32, 38), watch.period);
        try std.testing.expect(watch.budget_hit);

        var nodes = try eng.store.loadAllNodes(sid);
        defer nodes.deinit();
        const last = nodes.nodes[nodes.nodes.len - 1];
        try std.testing.expectEqual(protocol.StopReason.repetition_loop, last.stop_reason.?);
        try std.testing.expect(last.thinking_budget_hit.?);
        try std.testing.expectEqual(@as(u32, 38), last.loop_metrics.?.period_tokens);
    }

    // 2. Truncated unclosed `<tool_call>` triggers 1 bounded recovery nudge and succeeds.
    {
        const replies = [_]llm.MockReply{
            .{ .content = "Writing file...\n<tool_call><function=edit><parameter=path>x.zig", .stop_reason = .max_tokens },
            .{ .content = "Recovered cleanly.", .stop_reason = .eos },
        };
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurn(gpa, sid, .{ .content = "Edit big file" }, mock.client(), null, &cancel);
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 2), out.steps);
        try std.testing.expectEqual(protocol.StopReason.eos, out.stop_reason.?);
    }

    // 3. Hitting max_steps with pending tool calls sets `max_steps_reached = true`.
    {
        const calls = [_]protocol.ToolCall{.{ .id = "c1", .name = "bash", .arguments = "{\"cmd\":\"true\"}" }};
        const replies = [_]llm.MockReply{.{ .tool_calls = &calls, .stop_reason = .tool_calls }};
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurn(gpa, sid, .{ .content = "Keep running", .max_steps = 1 }, mock.client(), null, &cancel);
        defer out.deinit(gpa);
        try std.testing.expect(out.max_steps_reached);
    }
}

test "Engine #59: text + client tool / disallowed tool / mixed delegate continues turn; text + delegate_async alone ends early" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try Engine.init(gpa, io, root_path, null);
    defer eng.deinit();

    const ct_defs = [_]protocol.ClientToolDef{.{
        .name = "audit_image",
        .description = "audit",
        .parameters_json = "{}",
    }};
    const sid = try eng.store.createSessionWithMode(root_path, "qwen4", "sys", &ct_defs, .plain);
    defer gpa.free(sid);

    const DummyBridge = struct {
        calls: u32 = 0,
        fn reg(_: *anyopaque, _: []const u8, _: u32) std.mem.Allocator.Error!void {
            // No-op mock registration for synchronous client tool bridge test.
        }
        fn awaitFn(ctx: *anyopaque, a: std.mem.Allocator, cid: []const u8, _: u32, _: *const std.atomic.Value(bool)) std.mem.Allocator.Error!core.ClientToolOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{ .output = try a.print("audit_ok:{s}", .{cid}), .exit_code = 0 };
        }
    };

    // 1. Text + one client tool: model is called again with the result, stop_reason is last answer's (`eos`).
    {
        const calls = [_]protocol.ToolCall{.{ .id = "ct1", .name = "audit_image", .arguments = "{}" }};
        const replies = [_]llm.MockReply{
            .{ .content = "I check the draft now.", .tool_calls = &calls, .stop_reason = .tool_calls },
            .{ .content = "All checks passed.", .stop_reason = .eos },
        };
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var bridge: DummyBridge = .{};
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurnWithClientBridge(gpa, sid, .{ .content = "Draw" }, mock.client(), null, &cancel, .{
            .ctx = &bridge,
            .registerFn = DummyBridge.reg,
            .awaitFn = DummyBridge.awaitFn,
        });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 1), bridge.calls);
        try std.testing.expectEqual(@as(u32, 2), out.steps);
        try std.testing.expectEqual(protocol.StopReason.eos, out.stop_reason.?);
    }

    // 2. Text + two client tools: model is called again after both complete.
    {
        const calls = [_]protocol.ToolCall{
            .{ .id = "ct2a", .name = "audit_image", .arguments = "{}" },
            .{ .id = "ct2b", .name = "audit_image", .arguments = "{}" },
        };
        const replies = [_]llm.MockReply{
            .{ .content = "I check the two best.", .tool_calls = &calls, .stop_reason = .tool_calls },
            .{ .content = "Draft 2 wins.", .stop_reason = .eos },
        };
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var bridge: DummyBridge = .{};
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurnWithClientBridge(gpa, sid, .{ .content = "Compare" }, mock.client(), null, &cancel, .{
            .ctx = &bridge,
            .registerFn = DummyBridge.reg,
            .awaitFn = DummyBridge.awaitFn,
        });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 2), bridge.calls);
        try std.testing.expectEqual(@as(u32, 2), out.steps);
        try std.testing.expectEqual(protocol.StopReason.eos, out.stop_reason.?);
    }

    // 3. Text + one disallowed tool: model is called again with the refusal.
    {
        const calls = [_]protocol.ToolCall{.{ .id = "bad1", .name = "bash", .arguments = "{\"cmd\":\"ls\"}" }};
        const replies = [_]llm.MockReply{
            .{ .content = "Let me check.", .tool_calls = &calls, .stop_reason = .tool_calls },
            .{ .content = "Understood, bash is disallowed.", .stop_reason = .eos },
        };
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var cancel = std.atomic.Value(bool).init(false);
        const allow = [_][]const u8{"read"};
        var out = try eng.runTurn(gpa, sid, .{ .content = "Check", .allowed_tools = &allow }, mock.client(), null, &cancel);
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 2), out.steps);
        try std.testing.expectEqual(protocol.StopReason.eos, out.stop_reason.?);
    }

    // 4. Text + one `delegate_async` that succeeds + one client tool: model is called again.
    {
        const calls = [_]protocol.ToolCall{
            .{ .id = "d_mix", .name = "delegate_async", .arguments = "{\"goal\":\"bg work\"}" },
            .{ .id = "ct_mix", .name = "audit_image", .arguments = "{}" },
        };
        const replies = [_]llm.MockReply{
            .{ .content = "Starting background work and auditing.", .tool_calls = &calls, .stop_reason = .tool_calls, .match_reasoning = "off" },
            .{ .content = "Audit finished while background task runs.", .stop_reason = .eos, .match_reasoning = "off" },
            .{ .content = "bg summary", .match_reasoning = "high" },
        };
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var bridge: DummyBridge = .{};
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurnWithClientBridge(gpa, sid, .{ .content = "Mixed", .reasoning_effort = "off" }, mock.client(), null, &cancel, .{
            .ctx = &bridge,
            .registerFn = DummyBridge.reg,
            .awaitFn = DummyBridge.awaitFn,
        });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 1), bridge.calls);
        try std.testing.expectEqual(@as(u32, 2), out.steps);
        try std.testing.expectEqual(protocol.StopReason.eos, out.stop_reason.?);
    }

    // 5. Text + one `delegate_async` that succeeds alone: turn ends early (1 step), as today.
    {
        const calls = [_]protocol.ToolCall{
            .{ .id = "d_only", .name = "delegate_async", .arguments = "{\"goal\":\"solo bg\"}" },
        };
        const replies = [_]llm.MockReply{
            .{ .content = "Launched background task.", .tool_calls = &calls, .stop_reason = .tool_calls, .match_reasoning = "off" },
            .{ .content = "solo summary", .match_reasoning = "high" },
        };
        var mock: llm.MockClient = .{ .io = io, .replies = &replies };
        var cancel = std.atomic.Value(bool).init(false);
        var out = try eng.runTurn(gpa, sid, .{ .content = "Delegate", .reasoning_effort = "off" }, mock.client(), null, &cancel);
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 1), out.steps);
    }
}
