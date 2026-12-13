//! Pure agent loop (`Store` + `Llm` + `Tools` -> `TurnEvent`s).
//! Knows neither HTTP/sockets nor terminal I/O so every agent behavior is
//! deterministically unit-testable in milliseconds using `llm.MockClient`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const tools = @import("tools");

const Allocator = std.mem.Allocator;

/// Callback receiving structured `TurnEvent`s emitted during an agent turn.
pub const EventSink = struct {
    ctx: *anyopaque,
    emitFn: *const fn (ctx: *anyopaque, event: protocol.TurnEvent) void,

    /// Delivers one `TurnEvent` to the caller (e.g. daemon SSE writer or test collector).
    pub fn emit(self: EventSink, event: protocol.TurnEvent) void {
        self.emitFn(self.ctx, event);
    }
};

/// Errors returned while executing an agent turn.
pub const Error = error{
    OutOfMemory,
    Cancelled,
} || store.Error || llm.Error;

/// Summary returned after `Engine.runTurn` completes.
pub const TurnOutcome = struct {
    head: []u8,
    steps: u32,
    prompt_tokens: u32,
    completion_tokens: u32,
    cached_tokens: u32,

    /// Releases the owned `head` node ID string.
    pub fn deinit(self: *TurnOutcome, gpa: Allocator) void {
        gpa.free(self.head);
    }
};

/// Stateful core engine orchestrating `store.Store`, `tools.Registry`, and an `llm.Client`.
pub const Engine = struct {
    store: store.Store,
    tools_reg: tools.Registry,

    /// Initializes the engine over a session store directory.
    pub fn init(gpa: Allocator, io: std.Io, sessions_dir: []const u8) store.Error!Engine {
        return .{
            .store = try store.Store.init(gpa, io, sessions_dir),
            .tools_reg = tools.Registry.init(io),
        };
    }

    /// Releases store resources.
    pub fn deinit(self: *Engine) void {
        self.store.deinit();
    }

    /// Returns active stored session count.
    pub fn sessionCount(self: *const Engine) u32 {
        return self.store.count();
    }

    /// Returns total registered tool count.
    pub fn toolCount(_: *const Engine) u32 {
        return @intCast(tools.core_tools.len);
    }

    /// Runs one full user turn on `session_id`: appends the `user` node, loops
    /// LLM calls + tool executions up to `max_steps` (default 16), persists every
    /// `assistant` and `tool` node to JSONL, and emits `TurnEvent`s to `sink`.
    pub fn runTurn(
        self: *Engine,
        gpa: Allocator,
        session_id: []const u8,
        req: protocol.TurnRequest,
        client: llm.Client,
        sink: ?EventSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!TurnOutcome {
        var owned_refs = try self.store.loadRefs(session_id);
        defer owned_refs.deinit();

        // 1. Append the user message node.
        var last_head = try self.store.appendNode(session_id, .{
            .id = "",
            .kind = .user,
            .content = req.content,
        });
        errdefer gpa.free(last_head);

        // Build LLM tool schema slice from the active registry.
        const defs = self.tools_reg.definitions();
        const schemas = try gpa.alloc(llm.ToolSchema, defs.len);
        defer gpa.free(schemas);
        for (defs, 0..) |d, i| {
            schemas[i] = .{
                .name = d.name,
                .description = d.description,
                .parameters_json = d.parameters_json,
            };
        }

        const max_steps: u32 = @min(req.max_steps orelse 16, 64);
        var steps: u32 = 0;
        var last_prompt_toks: u32 = 0;
        var total_completion_toks: u32 = 0;
        var last_cached_toks: u32 = 0;

        var bridge: SinkBridge = .{ .sink = sink };
        const delta_sink: ?llm.DeltaSink = if (sink != null) .{
            .ctx = &bridge,
            .onReasoningFn = SinkBridge.onReasoning,
            .onContentFn = SinkBridge.onContent,
        } else null;

        while (steps < max_steps) : (steps += 1) {
            if (cancel_flag.load(.acquire)) return error.Cancelled;

            var branch = try self.store.linearizeHead(session_id);
            defer branch.deinit();

            var completion = try client.completeStream(gpa, .{
                .model = owned_refs.refs.model,
                .nodes = branch.nodes,
                .tools = schemas,
                .tool_mode = req.tool_mode,
                .allowed_tools = req.allowed_tools,
                .reasoning_effort = req.reasoning_effort,
                .cache_namespace = owned_refs.refs.neutrino_ns,
            }, delta_sink, cancel_flag);
            defer completion.deinit(gpa);

            last_prompt_toks = completion.prompt_tokens;
            total_completion_toks += completion.completion_tokens;
            last_cached_toks = completion.cached_tokens;

            const proto_calls = try llm.sse.asProtocolCalls(gpa, completion.tool_calls);
            defer gpa.free(proto_calls);

            const asst_id = try self.store.appendNode(session_id, .{
                .id = "",
                .kind = .assistant,
                .content = if (completion.content.len > 0) completion.content else null,
                .reasoning = if (completion.reasoning.len > 0) completion.reasoning else null,
                .tool_calls = proto_calls,
            });
            gpa.free(last_head);
            last_head = asst_id;

            if (completion.tool_calls.len == 0) {
                steps += 1;
                break;
            }

            // Execute each requested tool call in order and persist its output node.
            for (completion.tool_calls) |tc| {
                if (cancel_flag.load(.acquire)) return error.Cancelled;
                if (sink) |s| {
                    s.emit(.{
                        .type = .tool_start,
                        .call_id = tc.id,
                        .name = tc.name,
                        .arguments = tc.arguments,
                    });
                }

                var tr = try self.tools_reg.execute(gpa, owned_refs.refs.cwd, tc.name, tc.arguments);
                defer tr.deinit(gpa);

                const tool_node_id = try self.store.appendNode(session_id, .{
                    .id = "",
                    .kind = .tool,
                    .call_id = tc.id,
                    .tool_name = tc.name,
                    .content = tr.output,
                    .exit_code = tr.exit_code,
                });
                gpa.free(last_head);
                last_head = tool_node_id;

                if (sink) |s| {
                    s.emit(.{
                        .type = .tool_end,
                        .call_id = tc.id,
                        .name = tc.name,
                        .output = tr.output,
                        .exit_code = tr.exit_code,
                    });
                }
            }
        }

        if (sink) |s| {
            s.emit(.{
                .type = .turn_done,
                .head = last_head,
                .steps = steps,
                .prompt_tokens = last_prompt_toks,
                .completion_tokens = total_completion_toks,
                .cached_tokens = last_cached_toks,
            });
        }

        return .{
            .head = last_head,
            .steps = steps,
            .prompt_tokens = last_prompt_toks,
            .completion_tokens = total_completion_toks,
            .cached_tokens = last_cached_toks,
        };
    }
};

const SinkBridge = struct {
    sink: ?EventSink,

    fn onReasoning(ctx: *anyopaque, text: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        if (self.sink) |s| s.emit(.{ .type = .reasoning, .text = text });
    }

    fn onContent(ctx: *anyopaque, text: []const u8) void {
        const self: *SinkBridge = @ptrCast(@alignCast(ctx));
        if (self.sink) |s| s.emit(.{ .type = .delta, .text = text });
    }
};

test "Engine.runTurn executes multi-step edit -> read -> final reply deterministically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const work_dir = "/tmp/tau-m1-core-work";
    const store_dir = "/tmp/tau-m1-core-store";
    for ([_][]const u8{ work_dir, store_dir }) |d| {
        try std.Io.Dir.cwd().deleteTree(io, d);
    }
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    defer {
        for ([_][]const u8{ work_dir, store_dir }) |d| {
            std.Io.Dir.cwd().deleteTree(io, d) catch |err| {
                std.log.warn("cleanup {s} failed: {t}", .{ d, err });
            };
        }
    }

    var eng = try Engine.init(gpa, io, store_dir);
    defer eng.deinit();

    const sid = try eng.store.createSession(work_dir, "qwen4-35b-a3b", protocol.default_system_prompt);
    defer gpa.free(sid);

    const step1_calls = [_]protocol.ToolCall{.{
        .id = "call_1",
        .name = "edit",
        .arguments = "{\"path\":\"note.txt\",\"old_text\":\"\",\"new_text\":\"tau works!\\n\"}",
    }};
    const step2_calls = [_]protocol.ToolCall{.{
        .id = "call_2",
        .name = "read",
        .arguments = "{\"path\":\"note.txt\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .reasoning = "Create note.txt", .tool_calls = &step1_calls },
        .{ .reasoning = "Verify note.txt", .tool_calls = &step2_calls },
        .{ .content = "Created and verified note.txt." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };

    const Collector = struct {
        events: u32 = 0,
        tool_ends: u32 = 0,
        saw_done: bool = false,

        fn onEvent(ctx: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events += 1;
            if (ev.type == .tool_end) self.tool_ends += 1;
            if (ev.type == .turn_done) self.saw_done = true;
        }
    };
    var col: Collector = .{};
    var cancel_flag = std.atomic.Value(bool).init(false);

    var outcome = try eng.runTurn(gpa, sid, .{ .content = "Write note.txt and read it back." }, mock.client(), .{
        .ctx = &col,
        .emitFn = Collector.onEvent,
    }, &cancel_flag);
    defer outcome.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 3), mock.calls_seen);
    try std.testing.expectEqual(@as(u32, 3), outcome.steps);
    try std.testing.expectEqual(@as(u32, 2), col.tool_ends);
    try std.testing.expect(col.saw_done);

    // Verify full persisted chain: n0(meta), n1(system), n2(user), n3(asst), n4(tool), n5(asst), n6(tool), n7(asst).
    var lin = try eng.store.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 8), lin.nodes.len);
    try std.testing.expectEqual(protocol.NodeKind.tool, lin.nodes[6].kind);
    try std.testing.expect(std.mem.find(u8, lin.nodes[6].content.?, "1: tau works!") != null);
    try std.testing.expectEqualStrings("Created and verified note.txt.", lin.nodes[7].content.?);
}
