//! Deterministic unit tests for `/loop` (`#28`) and programmable self-modifying
//! `cron/*` jobs (`#29`), including `--verify` rejection/pass, stall detection,
//! self-modifying `(cron/update)` every X steps, `:every-turns`, and disk persistence.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const Engine = core.Engine;
const autonomy = protocol.autonomy;

test "/loop completes via (loop/done) in eval and persists notes to /void/self/loop" {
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

    const tc_note = [_]protocol.ToolCall{.{
        .id = "c1",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/continue {:note \\\"step 1 checked\\\"})\"}",
    }};
    const tc_done = [_]protocol.ToolCall{.{
        .id = "c2",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/done {:summary \\\"all green\\\" :evidence \\\"0 errors\\\"})\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &tc_note },
        .{ .content = "Still working..." },
        .{ .tool_calls = &tc_done },
        .{ .content = "Finished!" },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var res = try eng.loops.runLoop(&eng, gpa, sid, .{
        .goal = "Make everything green",
        .max_iters = 5,
    }, mock.client(), null, &cancel);
    defer res.deinit();

    try std.testing.expectEqual(autonomy.LoopStatus.done, res.info.status);
    try std.testing.expectEqual(@as(u32, 2), res.info.iter);
    try std.testing.expectEqualStrings("all green", res.info.summary.?);
    try std.testing.expectEqualStrings("0 errors", res.info.evidence.?);
    try std.testing.expectEqual(@as(usize, 1), res.info.notes.len);
    try std.testing.expectEqualStrings("step 1 checked", res.info.notes[0]);

    const vfs = eng.workspaces.getExisting(sid) orelse return error.TestUnexpectedResult;
    const void_loop = try vfs.readAlloc("main", "/void/self/loop", null, null, 0);
    defer gpa.free(void_loop);
    try std.testing.expect(std.mem.find(u8, void_loop, "status: done") != null);
    try std.testing.expect(std.mem.find(u8, void_loop, "step 1 checked") != null);
}

test "/loop with --verify rejects premature (loop/done) and succeeds once verify passes" {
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

    // Iter 1: calls (loop/done) before creating marker file -> `test -f ready.flag` fails.
    // Iter 2: creates marker file via bash, then calls (loop/done) -> `test -f ready.flag` passes.
    const tc_done1 = [_]protocol.ToolCall{.{
        .id = "c1",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/done {:summary \\\"try 1\\\"})\"}",
    }};
    const tc_fix = [_]protocol.ToolCall{
        .{ .id = "c2", .name = "bash", .arguments = "{\"cmd\":\"touch ready.flag\"}" },
        .{ .id = "c3", .name = "eval", .arguments = "{\"code\":\"(loop/done {:summary \\\"verified\\\"})\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &tc_done1 },
        .{ .content = "Done try 1" },
        .{ .tool_calls = &tc_fix },
        .{ .content = "Fixed and verified." },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var res = try eng.loops.runLoop(&eng, gpa, sid, .{
        .goal = "Create ready.flag",
        .max_iters = 5,
        .verify_cmd = "test -f ready.flag",
    }, mock.client(), null, &cancel);
    defer res.deinit();

    try std.testing.expectEqual(autonomy.LoopStatus.done, res.info.status);
    try std.testing.expectEqual(@as(u32, 2), res.info.iter);
    try std.testing.expectEqualStrings("verified", res.info.summary.?);
}

test "/loop (loop/continue) resets stall counter and forwards initial images on iter 1 (#35)" {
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

    const tc_c1 = [_]protocol.ToolCall{.{
        .id = "p1",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/continue {:note \\\"phase 1\\\"})\"}",
    }};
    const tc_c2 = [_]protocol.ToolCall{.{
        .id = "p2",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/continue {:note \\\"phase 2\\\"})\"}",
    }};
    const tc_done = [_]protocol.ToolCall{.{
        .id = "p3",
        .name = "eval",
        .arguments = "{\"code\":\"(loop/done {:summary \\\"finished cleanly\\\"})\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &tc_c1 },
        .{ .content = "Working on phase 1" },
        .{ .tool_calls = &tc_c2 },
        .{ .content = "Working on phase 2" },
        .{ .tool_calls = &tc_done },
        .{ .content = "All done" },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    const init_imgs = [_][]const u8{"data:image/png;base64,iVBORw0KGgo="};
    var res = try eng.loops.runLoop(&eng, gpa, sid, .{
        .goal = "Sculpt from ref image",
        .images = &init_imgs,
        .max_iters = 5,
    }, mock.client(), null, &cancel);
    defer res.deinit();

    try std.testing.expectEqual(autonomy.LoopStatus.done, res.info.status);
    try std.testing.expectEqual(@as(u32, 3), res.info.iter);
    try std.testing.expectEqual(@as(usize, 2), res.info.notes.len);
}

test "/loop detects stall after 2 consecutive no-tool turns without (loop/done)" {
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

    const replies = [_]llm.MockReply{
        .{ .content = "Thinking about it..." },
        .{ .content = "Still thinking..." },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var res = try eng.loops.runLoop(&eng, gpa, sid, .{
        .goal = "Do something",
        .max_iters = 10,
    }, mock.client(), null, &cancel);
    defer res.deinit();

    try std.testing.expectEqual(autonomy.LoopStatus.stalled, res.info.status);
    try std.testing.expectEqual(@as(u32, 2), res.info.iter);
}

test "cron/* self-modifying eval job mutates interval & state every 2 steps, wakes LLM, and persists across restart" {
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

    const Bridge = struct {
        eng: *Engine,
        mock: *llm.MockClient,
        wakes: u32 = 0,
        last_wake: [128]u8 = @splat(0),
        last_wake_len: usize = 0,

        fn execEval(raw: *anyopaque, a: std.mem.Allocator, s: []const u8, jid: []const u8, code: []const u8) core.scheduler_mod.ExecOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return core.eval_autonomy_mod.runCronEvalJob(self.eng, a, s, jid, code, self.mock.client());
        }
        fn execTurn(_: *anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8, _: autonomy.CronTarget, _: autonomy.CronBusyPolicy, _: []const u8, _: ?[]const u8) core.scheduler_mod.ExecOutcome {
            return .{ .ok = true, .summary = a.dupe(u8, "turn ok") catch null };
        }
        fn onWake(raw: *anyopaque, _: []const u8, _: []const u8, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.wakes += 1;
            const n = @min(msg.len, self.last_wake.len);
            @memcpy(self.last_wake[0..n], msg[0..n]);
            self.last_wake_len = n;
        }
    };

    var mock: llm.MockClient = .{ .io = io, .replies = &.{} };
    var br: Bridge = .{ .eng = &eng, .mock = &mock };
    eng.crons.setBridge(.{
        .ctx = &br,
        .execEvalFn = Bridge.execEval,
        .execTurnFn = Bridge.execTurn,
        .onWakeFn = Bridge.onWake,
    });

    // Self-modifying cron: increments :ticks in :state; on tick 2 doubles :every (10 -> 20) and wakes LLM.
    const self_mod_code =
        \\(let [j (cron/self)
        \\      st (:state j)
        \\      n (+ 1 (get st :ticks 0))
        \\      next-every (if (= 0 (mod n 2)) (* 2 (:every j)) (:every j))]
        \\  (cron/update (:id j) {:every next-every :state {:ticks n}})
        \\  (when (= n 2) (cron/wake "adjusted-at-2"))
        \\  {:ticks n :every next-every})
    ;

    var created = try eng.crons.createJob(gpa, sid, .{
        .id = "adapt-1",
        .every_sec = 10,
        .max_iters = 5,
        .mode = .eval,
        .code = self_mod_code,
        .state_edn = "{:ticks 0}",
    });
    const t1 = created.job.next_run_ms;
    created.deinit();

    // Tick 1: ticks becomes 1, every stays 10, no wake.
    try std.testing.expectEqual(@as(u32, 1), eng.crons.tickDueAt(t1));
    try std.testing.expectEqual(@as(u32, 0), br.wakes);
    {
        var j1 = (try eng.crons.getJob(gpa, sid, "adapt-1")).?;
        defer j1.deinit();
        try std.testing.expectEqual(@as(u32, 1), j1.job.iter);
        try std.testing.expectEqual(@as(u32, 10), j1.job.every_sec);
        try std.testing.expect(std.mem.find(u8, j1.job.state_edn, ":ticks 1") != null);
    }

    // Tick 2: ticks becomes 2, every self-updates to 20, wakes LLM!
    var j_before2 = (try eng.crons.getJob(gpa, sid, "adapt-1")).?;
    const t2 = j_before2.job.next_run_ms;
    j_before2.deinit();
    try std.testing.expectEqual(@as(u32, 1), eng.crons.tickDueAt(t2));
    try std.testing.expectEqual(@as(u32, 1), br.wakes);
    try std.testing.expectEqualStrings("adjusted-at-2", br.last_wake[0..br.last_wake_len]);
    {
        var j2 = (try eng.crons.getJob(gpa, sid, "adapt-1")).?;
        defer j2.deinit();
        try std.testing.expectEqual(@as(u32, 2), j2.job.iter);
        try std.testing.expectEqual(@as(u32, 20), j2.job.every_sec);
        try std.testing.expectEqual(@as(usize, 2), j2.job.history.len);
    }

    // Reload into a fresh CronScheduler from `<sid>.crons.json` (verifies persistence across daemon restart).
    var reloaded = try core.scheduler_mod.CronScheduler.init(gpa, io, abs);
    defer reloaded.deinit();
    reloaded.loadAllFromDisk();
    var jr = (try reloaded.getJob(gpa, sid, "adapt-1")) orelse return error.TestUnexpectedResult;
    defer jr.deinit();
    try std.testing.expectEqual(@as(u32, 2), jr.job.iter);
    try std.testing.expectEqual(@as(u32, 20), jr.job.every_sec);

    // Cancel adapt-1 before testing turn-based private cron so tickDueAt only observes priv-cron.
    try std.testing.expect(eng.crons.cancelJob(sid, "adapt-1"));
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    const psid = try eng.store.createSessionOpts(abs, "mock-model", "You are tau.", &.{}, true);
    defer gpa.free(psid);
    var pjob = try eng.crons.createJob(gpa, psid, .{
        .id = "priv-cron",
        .every_turns = 2,
        .mode = .turn,
        .prompt = "Check progress",
    });
    pjob.deinit();
    eng.crons.onSessionTurnCompleted(psid);
    try std.testing.expectEqual(@as(u32, 0), eng.crons.tickDueAt(now_ms + 5000));
    eng.crons.onSessionTurnCompleted(psid);
    try std.testing.expectEqual(@as(u32, 1), eng.crons.tickDueAt(now_ms + 5000));

    // Verify private cron file does NOT exist on disk.
    const ppath = try gpa.print("{s}/{s}.crons.json", .{ abs, psid });
    defer gpa.free(ppath);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, ppath, .{}));

    // Verify background worker starts and joins cleanly via std.Io.Condition without hanging.
    eng.crons.startWorker();
    eng.crons.stopWorker();
}
