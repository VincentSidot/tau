//! Deterministic integration tests for `core.Engine` using `llm.MockClient`.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const log = std.log.scoped(.core);
const Allocator = std.mem.Allocator;
const Engine = core.Engine;
const ClientToolOutput = core.ClientToolOutput;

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

test "Engine executes custom .zon GPU tool with VRAM handoff and enforces pre_tool deny hook" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-m3-core-work";
    const store_dir = "/tmp/tau-m3-core-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| try std.Io.Dir.cwd().deleteTree(io, d);
    try std.Io.Dir.cwd().createDirPath(io, work_dir ++ "/.tau/tools");
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    const write_file = struct {
        fn w(io_: std.Io, path: []const u8, body: []const u8) !void {
            var f = try std.Io.Dir.cwd().createFile(io_, path, .{ .truncate = true });
            defer f.close(io_);
            var buf: [1024]u8 = undefined;
            var wr = f.writer(io_, &buf);
            try wr.interface.writeAll(body);
            try wr.interface.flush();
        }
    }.w;

    try write_file(io, work_dir ++ "/.tau/tools/gpu_echo.zon",
        \\.{
        \\    .name = "gpu_echo",
        \\    .description = "GPU test tool",
        \\    .exec = .{ "/bin/cat" },
        \\    .gpu_vram_mib = 3072,
        \\}
    );
    try write_file(io, work_dir ++ "/.tau/hooks.zon",
        \\.{
        \\    .pre_tool = .{ "grep -q '\"tool\":\"bash\"' && { echo 'bash forbidden by policy'; exit 2; } || exit 0" },
        \\}
    );

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", protocol.default_system_prompt);
    defer gpa.free(sid);

    const calls1 = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "gpu_echo", .arguments = "{\"ok\":true}" },
        .{ .id = "c2", .name = "bash", .arguments = "{\"cmd\":\"rm -rf /\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &calls1 },
        .{ .content = "Done." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var out = try eng.runTurn(gpa, sid, .{ .content = "Run tools" }, mock.client(), null, &cancel);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), mock.vram_calls_seen.load(.acquire));

    var lin = try eng.store.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 7), lin.nodes.len);
    try std.testing.expectEqualStrings("{\"ok\":true}", lin.nodes[4].content.?);
    try std.testing.expectEqual(@as(i32, 2), lin.nodes[5].exit_code.?);
    try std.testing.expect(std.mem.find(u8, lin.nodes[5].content.?, "bash forbidden by policy") != null);
}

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

test "Engine validates client_tools collisions and dispatches parallel multimodal client batch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-client-tools-core-store";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();

    {
        const bad_reserved = [_]protocol.ClientToolDef{.{ .name = "delegate_async", .description = "shadow" }};
        const r1 = (try eng.validateClientTools(gpa, "/tmp", &bad_reserved)).?;
        defer gpa.free(r1);
        try std.testing.expect(std.mem.find(u8, r1, "reserved orchestration") != null);

        const bad_host = [_]protocol.ClientToolDef{.{ .name = "bash", .description = "shadow" }};
        const r2 = (try eng.validateClientTools(gpa, "/tmp", &bad_host)).?;
        defer gpa.free(r2);
        try std.testing.expect(std.mem.find(u8, r2, "collides with host") != null);

        const bad_dup = [_]protocol.ClientToolDef{
            .{ .name = "emu_step", .description = "a" },
            .{ .name = "emu_step", .description = "b" },
        };
        const r3 = (try eng.validateClientTools(gpa, "/tmp", &bad_dup)).?;
        defer gpa.free(r3);
        try std.testing.expect(std.mem.find(u8, r3, "duplicate") != null);
    }

    const ctools = [_]protocol.ClientToolDef{
        .{ .name = "emu_step", .description = "Step emulator", .timeout_ms = 0 },
        .{ .name = "ui_note", .description = "Show note", .timeout_ms = 5000 },
    };
    try std.testing.expect((try eng.validateClientTools(gpa, "/tmp", &ctools)) == null);

    const sid = try eng.store.createSessionWithClientTools("/tmp", "mock-model", "You are tau.", &ctools);
    defer gpa.free(sid);

    const batch_calls = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "emu_step", .arguments = "{\"buttons\":[\"A\"]}" },
        .{ .id = "c2", .name = "ui_note", .arguments = "{\"msg\":\"ok\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &batch_calls },
        .{ .content = "Done stepping!" },
    };
    var mock: llm.MockClient = .{ .replies = &replies };

    const MockBridge = struct {
        registered: u32 = 0,
        requests_seen: u32 = 0,
        awaited_saw_both: bool = true,

        fn onEvent(ctx: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.type == .tool_call_request) self.requests_seen += 1;
        }

        fn reg(ctx: *anyopaque, _: []const u8, _: u32) Allocator.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.registered += 1;
        }

        fn awaitCall(
            ctx: *anyopaque,
            alloc: Allocator,
            call_id: []const u8,
            _: u32,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!ClientToolOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.registered != 2 or self.requests_seen != 2) self.awaited_saw_both = false;
            if (std.mem.eql(u8, call_id, "c1")) {
                const imgs = try alloc.alloc([]u8, 1);
                imgs[0] = try alloc.dupe(u8, "data:image/png;base64,AAAA");
                return .{ .output = try alloc.dupe(u8, "Route 101"), .images = imgs, .exit_code = 0 };
            }
            return .{ .output = try alloc.dupe(u8, "noted"), .exit_code = 0 };
        }
    };
    var mb: MockBridge = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var outcome = try eng.runTurnWithClientBridge(
        gpa,
        sid,
        .{ .content = "Press A and note it" },
        mock.client(),
        .{ .ctx = &mb, .emitFn = MockBridge.onEvent },
        &cancel,
        .{ .ctx = &mb, .registerFn = MockBridge.reg, .awaitFn = MockBridge.awaitCall },
    );
    defer outcome.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), mb.registered);
    try std.testing.expectEqual(@as(u32, 2), mb.requests_seen);
    try std.testing.expect(mb.awaited_saw_both);

    var branch = try eng.store.linearizeBranch(sid, null);
    defer branch.deinit();
    var saw_img = false;
    for (branch.nodes) |n| {
        if (n.kind == .tool and n.images.len == 1 and std.mem.eql(u8, n.images[0], "data:image/png;base64,AAAA")) {
            saw_img = true;
        }
    }
    try std.testing.expect(saw_img);
}

test "Engine enforces allowed_tools and tool_mode=none at execution time (#8)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-tool-enforce-store";
    const work_dir = "/tmp/tau-tool-enforce-work";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    try std.Io.Dir.cwd().deleteTree(io, work_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| log.warn("cleanup failed: {t}", .{err});
    defer std.Io.Dir.cwd().deleteTree(io, work_dir) catch |err| log.warn("cleanup failed: {t}", .{err});
    try std.Io.Dir.cwd().createDirPath(io, work_dir);

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "mock-model", "You are tau.");
    defer gpa.free(sid);

    // 1. allowed_tools = ["read"] must refuse a returned `bash` call, leave marker absent, and continue turn.
    const marker1 = work_dir ++ "/should_not_exist_1";
    const bad_bash1 = [_]protocol.ToolCall{.{
        .id = "c_deny_1",
        .name = "bash",
        .arguments = "{\"cmd\":\"touch " ++ marker1 ++ "\"}",
    }};
    const replies1 = [_]llm.MockReply{
        .{ .tool_calls = &bad_bash1 },
        .{ .content = "Recovered after denied bash call." },
    };
    var mock1: llm.MockClient = .{ .replies = &replies1, .io = io };
    var cancel = std.atomic.Value(bool).init(false);
    const only_read = [_][]const u8{"read"};

    var out1 = try eng.runTurn(gpa, sid, .{
        .content = "Read only please",
        .allowed_tools = &only_read,
    }, mock1.client(), null, &cancel);
    defer out1.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), out1.steps);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, marker1, .{}));

    // 2. tool_mode = "none" must refuse any returned tool call and execute nothing.
    const marker2 = work_dir ++ "/should_not_exist_2";
    const bad_bash2 = [_]protocol.ToolCall{.{
        .id = "c_deny_2",
        .name = "bash",
        .arguments = "{\"cmd\":\"touch " ++ marker2 ++ "\"}",
    }};
    const replies2 = [_]llm.MockReply{
        .{ .tool_calls = &bad_bash2 },
        .{ .content = "No tools executed." },
    };
    var mock2: llm.MockClient = .{ .replies = &replies2, .io = io };
    var out2 = try eng.runTurn(gpa, sid, .{
        .content = "Answer with no tools",
        .tool_mode = "none",
    }, mock2.client(), null, &cancel);
    defer out2.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), out2.steps);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, marker2, .{}));

    // Verify structured `.tool` error nodes with exit_code 126 exist in the session tree.
    var branch = try eng.store.linearizeBranch(sid, null);
    defer branch.deinit();
    var denied_nodes: u32 = 0;
    for (branch.nodes) |n| {
        if (n.kind == .tool and n.exit_code == 126) {
            if (n.content) |c| {
                if (std.mem.find(u8, c, "is not allowed in this turn") != null) denied_nodes += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 2), denied_nodes);
}

test "Sub-agent exploration enforces eff_allowed and pre_tool hooks (#8)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-sub-enforce-store";
    const work_dir = "/tmp/tau-sub-enforce-work";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    try std.Io.Dir.cwd().deleteTree(io, work_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| log.warn("cleanup failed: {t}", .{err});
    defer std.Io.Dir.cwd().deleteTree(io, work_dir) catch |err| log.warn("cleanup failed: {t}", .{err});
    try std.Io.Dir.cwd().createDirPath(io, work_dir ++ "/.tau");

    // Seed target file and install a pre_tool hook blocking bash (exit 2).
    const target_path = work_dir ++ "/keep.txt";
    {
        var f = try std.Io.Dir.cwd().createFile(io, target_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "original\n");
    }
    {
        var hf = try std.Io.Dir.cwd().createFile(io, work_dir ++ "/.tau/hooks.zon", .{});
        defer hf.close(io);
        try hf.writeStreamingAll(io,
            \\.{
            \\    .pre_tool = .{ "grep -q '\"tool\":\"bash\"' && { echo 'sub-agent bash blocked by hook'; exit 2; } || exit 0" },
            \\}
        );
    }

    var eng = try Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(work_dir, "mock-model", "You are tau.");
    defer gpa.free(sid);
    var refs = try eng.store.loadRefs(sid);
    defer refs.deinit();

    // 1. Default sub-agent tools (`read`, `bash`) must refuse an `edit` call without modifying keep.txt.
    const edit_call = [_]protocol.ToolCall{.{
        .id = "c_sub_edit",
        .name = "edit",
        .arguments = "{\"path\":\"keep.txt\",\"old_text\":\"original\",\"new_text\":\"pwned\"}",
    }};
    const edit_replies = [_]llm.MockReply{
        .{ .tool_calls = &edit_call },
        .{ .content = "Edit was blocked." },
    };
    var edit_mock: llm.MockClient = .{ .replies = &edit_replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    const res_edit = try eng.runBackgroundExploration(gpa, sid, refs.refs, "inspect keep.txt", null, "off", 3, edit_mock.client(), &cancel, null);
    defer gpa.free(res_edit.summary);
    try std.testing.expectEqual(@as(u32, 0), res_edit.tool_calls_executed);
    const keep_bytes = try std.Io.Dir.cwd().readFileAlloc(io, target_path, gpa, .limited(1024));
    defer gpa.free(keep_bytes);
    try std.testing.expectEqualStrings("original\n", keep_bytes);

    // 2. pre_tool hook exiting 2 must block a `bash` call made inside `fork_distill` sub-agent.
    const marker = work_dir ++ "/sub_hook_should_not_exist";
    const fork_call = [_]protocol.ToolCall{.{
        .id = "c_fork",
        .name = "fork_distill",
        .arguments = "{\"task\":\"try bash\"}",
    }};
    const sub_bash_call = [_]protocol.ToolCall{.{
        .id = "c_sub_bash",
        .name = "bash",
        .arguments = "{\"cmd\":\"touch " ++ marker ++ "\"}",
    }};
    const fork_replies = [_]llm.MockReply{
        .{ .tool_calls = &fork_call }, // parent turn invokes fork_distill
        .{ .tool_calls = &sub_bash_call }, // sub-agent tries bash -> blocked by pre_tool hook!
        .{ .content = "Sub-agent saw bash blocked." }, // sub-agent finishes
        .{ .content = "Parent done." }, // parent finishes
    };
    var fork_mock: llm.MockClient = .{ .replies = &fork_replies, .io = io };
    var out_fork = try eng.runTurn(gpa, sid, .{
        .content = "Delegate check",
    }, fork_mock.client(), null, &cancel);
    defer out_fork.deinit(gpa);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, marker, .{}));
}

const StatelessTaskTestLlm = struct {
    mode: enum { ok, fail, block_until_release } = .ok,
    io: std.Io,
    release_flag: std.atomic.Value(bool) = .init(false),
    started_count: std.atomic.Value(u32) = .init(0),

    fn client(self: *StatelessTaskTestLlm) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeErased,
            .evictNamespaceFn = noopEvict,
            .setVramFreeMibFn = noopVram,
        };
    }

    fn noopEvict(_: *anyopaque, _: std.mem.Allocator, _: []const u8) bool {
        return true;
    }

    fn noopVram(_: *anyopaque, _: std.mem.Allocator, _: ?u64, _: bool) bool {
        return true;
    }

    fn completeErased(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        _: llm.ChatRequest,
        _: ?llm.DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *StatelessTaskTestLlm = @ptrCast(@alignCast(ctx));
        _ = self.started_count.fetchAdd(1, .acq_rel);
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        switch (self.mode) {
            .ok => return .{
                .content = try gpa.dupe(u8, "distilled ok"),
                .reasoning = try gpa.dupe(u8, ""),
                .tool_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0),
            },
            .fail => return error.HttpError,
            .block_until_release => {
                while (!self.release_flag.load(.acquire)) {
                    if (cancel_flag.load(.acquire)) return error.Cancelled;
                    self.io.sleep(.fromMilliseconds(2), .awake) catch break;
                }
                if (cancel_flag.load(.acquire)) return error.Cancelled;
                return .{
                    .content = try gpa.dupe(u8, "unblocked ok"),
                    .reasoning = try gpa.dupe(u8, ""),
                    .tool_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0),
                };
            },
        }
    }
};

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

test "stepReasoningEffort adapts per-step effort and escalates on errors/escalation" {
    const f = core.explore.stepReasoningEffort;
    // Default low: step 0 = low, mechanical step 1 = off, error/escalation = high, synthesis = low
    try std.testing.expectEqualStrings("low", f("low", 0, false, false, false, false).?);
    try std.testing.expectEqualStrings("off", f("low", 1, false, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("low", 1, true, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("low", 2, false, false, false, true).?);
    try std.testing.expectEqualStrings("low", f("low", 2, false, true, false, false).?);
    try std.testing.expectEqualStrings("low", f("low", 2, false, false, true, false).?);
    // High: step 0 = high, mechanical step 1 = low, error/parent/synth = high
    try std.testing.expectEqualStrings("high", f("high", 0, false, false, false, false).?);
    try std.testing.expectEqualStrings("low", f("high", 1, false, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("high", 1, true, false, false, false).?);
    try std.testing.expectEqualStrings("high", f("high", 2, false, false, true, false).?);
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
        .{ .content = "Done checking repo.", .match_reasoning = "low" },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);

    var outcome = try eng.runTurn(gpa, sid, .{
        .content = "Check le repo",
        .reasoning_effort = "off",
    }, mock.client(), null, &cancel);
    defer outcome.deinit(gpa);
    // Exactly 1 parent step (no redundant second ack turn!).
    try std.testing.expectEqual(@as(u32, 1), outcome.steps);
    try std.testing.expect(eng.tasks.waitUntilDone("t-1", 2000));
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
        saw_escalated_high: std.atomic.Value(bool) = .init(false),

        fn client(self: *@This()) llm.Client {
            return .{
                .ctx = self,
                .completeStreamFn = completeErased,
                .evictNamespaceFn = noopEvict,
                .setVramFreeMibFn = noopVram,
            };
        }
        fn noopEvict(_: *anyopaque, _: std.mem.Allocator, _: []const u8) bool {
            return true;
        }
        fn noopVram(_: *anyopaque, _: std.mem.Allocator, _: ?u64, _: bool) bool {
            return true;
        }
        fn completeErased(
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            cancel_flag: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const s = self.step.fetchAdd(1, .acq_rel);
            if (s == 0) {
                const calls = try alloc.alloc(llm.CompletionResult.OwnedToolCall, 1);
                calls[0] = .{
                    .id = try alloc.dupe(u8, "rp_1"),
                    .name = try alloc.dupe(u8, "report_progress"),
                    .arguments = try alloc.dupe(u8, "{\"message\":\"Found branch.zig\",\"notify_parent\":true,\"escalate_thinking\":true}"),
                };
                return .{
                    .content = try alloc.dupe(u8, ""),
                    .reasoning = try alloc.dupe(u8, ""),
                    .tool_calls = calls,
                };
            }
            if (s == 1) {
                while (!self.gate_step1.load(.acquire)) {
                    if (cancel_flag.load(.acquire)) return error.Cancelled;
                    self.io.sleep(.fromMilliseconds(2), .awake) catch break;
                }
                if (req.reasoning_effort) |re| {
                    if (std.mem.eql(u8, re, "high")) self.saw_escalated_high.store(true, .release);
                }
                for (req.nodes) |n| {
                    if (n.content) |c| {
                        if (std.mem.find(u8, c, "Check rel8 relaxation too") != null) {
                            self.saw_parent_msg.store(true, .release);
                        }
                    }
                }
                const calls = try alloc.alloc(llm.CompletionResult.OwnedToolCall, 1);
                calls[0] = .{
                    .id = try alloc.dupe(u8, "b_1"),
                    .name = try alloc.dupe(u8, "bash"),
                    .arguments = try alloc.dupe(u8, "{\"cmd\":\"echo ok\"}"),
                };
                return .{
                    .content = try alloc.dupe(u8, ""),
                    .reasoning = try alloc.dupe(u8, ""),
                    .tool_calls = calls,
                };
            }
            for (req.nodes) |n| {
                if (n.content) |c| {
                    if (std.mem.find(u8, c, "Check rel8 relaxation too") != null) {
                        self.saw_parent_msg.store(true, .release);
                    }
                }
            }
            return .{
                .content = try alloc.dupe(u8, "Final report including rel8 relaxation."),
                .reasoning = try alloc.dupe(u8, ""),
                .tool_calls = try alloc.alloc(llm.CompletionResult.OwnedToolCall, 0),
            };
        }
    };

    var bidir = BiDirLlm{ .io = io };
    const tid = try eng.tasks.spawn(&eng, sid, "Inspect jumps", null, "low", 4, bidir.client());
    defer gpa.free(tid);

    // Wait briefly until step 0 calls report_progress and pushes the task_progress event.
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

    // Deliver a live parent message before step 1 unblocks.
    try std.testing.expectEqual(
        core.tasks_mod.SendMessageOutcome.delivered,
        try eng.tasks.sendMessage(tid, "Check rel8 relaxation too"),
    );

    // Verify task_status shows live preliminary report and pending message while running.
    {
        var live = (try eng.tasks.get(tid)).?;
        defer live.deinit();
        try std.testing.expectEqual(protocol.TaskStatus.running, live.info.status);
        try std.testing.expectEqual(@as(usize, 1), live.info.reports.len);
        try std.testing.expectEqualStrings("Found branch.zig", live.info.reports[0]);
    }

    // Release step 1 and verify it escalated to high AND received the parent message before step 2.
    bidir.gate_step1.store(true, .release);
    try std.testing.expect(eng.tasks.waitUntilDone(tid, 5000));
    try std.testing.expect(bidir.saw_escalated_high.load(.acquire));
    try std.testing.expect(bidir.saw_parent_msg.load(.acquire));
    var done_info = (try eng.tasks.get(tid)).?;
    defer done_info.deinit();
    try std.testing.expectEqual(protocol.TaskStatus.done, done_info.info.status);
}
