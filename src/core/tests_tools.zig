//! Deterministic tool execution, VRAM handoff, `pre_tool` deny hook,
//! `client_tools` batch dispatch, and allow-list enforcement tests for `core.Engine`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const core = @import("root.zig");

const log = std.log.scoped(.core);
const Allocator = std.mem.Allocator;
const Engine = core.Engine;
const ClientToolOutput = core.ClientToolOutput;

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
    var saw_ref = false;
    for (branch.nodes) |n| {
        if (n.kind == .tool and n.images.len == 1 and store.media.isMediaRef(n.images[0])) {
            saw_ref = true;
        }
    }
    try std.testing.expect(saw_ref);

    var resolved = try eng.resolveNodesForLlm(gpa, sid, branch.nodes, mock.client());
    defer resolved.deinit();
    var saw_img = false;
    for (resolved.nodes) |n| {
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
        .{ .tool_calls = &fork_call },
        .{ .tool_calls = &sub_bash_call },
        .{ .content = "Sub-agent saw bash blocked." },
        .{ .content = "Parent done." },
    };
    var fork_mock: llm.MockClient = .{ .replies = &fork_replies, .io = io };
    var out_fork = try eng.runTurn(gpa, sid, .{
        .content = "Delegate check",
    }, fork_mock.client(), null, &cancel);
    defer out_fork.deinit(gpa);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, marker, .{}));

    // Inline `fork_distill` must be visible in `TaskManager` for the Agents panel without emitting wakeup events.
    var listed = try eng.tasks.list(sid);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqual(protocol.TaskStatus.done, listed.items[0].status);
    try std.testing.expectEqualStrings("try bash", listed.items[0].goal);
    try std.testing.expectEqual(@as(u32, 2), listed.items[0].steps);
    try std.testing.expectEqual(@as(usize, 0), eng.tasks.eventCount());
}

test "#83: ClientToolDef.step classifies custom client tools in timeline without changing LLM tool schemas" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const store_dir = "/tmp/tau-client-step-83";
    try std.Io.Dir.cwd().deleteTree(io, store_dir);
    defer std.Io.Dir.cwd().deleteTree(io, store_dir) catch |err| log.warn("cleanup failed: {t}", .{err});

    var eng = try core.Engine.init(gpa, io, store_dir, null);
    defer eng.deinit();

    const ctools = [_]protocol.ClientToolDef{
        .{ .name = "leave_defect", .description = "Accept defect", .step = "image" },
        .{ .name = "taste_memory", .description = "Taste memory", .step = "image" },
    };
    const sid = try eng.store.createSessionWithClientTools(".", "mock", "sys", &ctools);
    defer gpa.free(sid);

    const calls = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "leave_defect", .arguments = "{\"id\":\"c2\"}" },
    };
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &calls },
        .{ .content = "Done." },
    };
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };
    var cancel = std.atomic.Value(bool).init(false);
    var out = try eng.runTurn(gpa, sid, .{ .content = "Leave c2" }, mock.client(), null, &cancel);
    defer out.deinit(gpa);

    var branch = try eng.store.linearizeBranch(sid, null);
    defer branch.deinit();
    var saw_image_step = false;
    for (branch.nodes) |n| {
        if (n.kind == .tool and std.mem.eql(u8, n.tool_name orelse "", "leave_defect")) {
            try std.testing.expectEqual(@as(?protocol.StepKind, .image), n.step);
            saw_image_step = true;
        }
    }
    try std.testing.expect(saw_image_step);
}
