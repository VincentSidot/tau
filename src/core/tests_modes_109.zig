//! Unit tests for `#109`: conversation modes (`chat`, `writer`, `web`, `tutor`)
//! accessing `kerr` knowledge tools, private read-only enforcement, missing/broken
//! server fallback, legacy open-thread stability, and byte-for-byte KV prefix invariance.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const Allocator = std.mem.Allocator;

fn writeTextFile(io: std.Io, path: []const u8, body: []const u8) !void {
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    var buf: [2048]u8 = undefined;
    var wr = f.writer(io, &buf);
    try wr.interface.writeAll(body);
    try wr.interface.flush();
}

const CapturedCall = struct {
    tool_mode: ?[]u8 = null,
    tool_names: [][]u8 = &.{},
    allowed_tools: ?[][]u8 = null,
    encoded_body: []u8 = &.{},

    fn deinit(self: *CapturedCall, gpa: Allocator) void {
        if (self.tool_mode) |tm| gpa.free(tm);
        for (self.tool_names) |n| gpa.free(n);
        if (self.tool_names.len > 0) gpa.free(self.tool_names);
        if (self.allowed_tools) |at| {
            for (at) |n| gpa.free(n);
            gpa.free(at);
        }
        if (self.encoded_body.len > 0) gpa.free(self.encoded_body);
    }
};

const CaptureLlm = struct {
    gpa: Allocator,
    calls: std.ArrayList(CapturedCall) = .empty,
    next_tool_calls: []const protocol.ToolCall = &.{},
    sent_tool_calls: bool = false,

    fn deinit(self: *CaptureLlm) void {
        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    fn client(self: *CaptureLlm) llm.Client {
        return .{ .ctx = self, .completeStreamFn = complete };
    }

    fn complete(
        ctx: *anyopaque,
        a: Allocator,
        req: llm.ChatRequest,
        _: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        var rec: CapturedCall = .{};
        errdefer rec.deinit(self.gpa);

        if (req.tool_mode) |tm| rec.tool_mode = try self.gpa.dupe(u8, tm);
        if (req.tools.len > 0) {
            const names = try self.gpa.alloc([]u8, req.tools.len);
            var n: usize = 0;
            errdefer {
                for (names[0..n]) |item| self.gpa.free(item);
                self.gpa.free(names);
            }
            for (req.tools, 0..) |t, i| {
                names[i] = try self.gpa.dupe(u8, t.name);
                n = i + 1;
            }
            rec.tool_names = names;
        }
        if (req.allowed_tools) |at| {
            const list = try self.gpa.alloc([]u8, at.len);
            var n: usize = 0;
            errdefer {
                for (list[0..n]) |item| self.gpa.free(item);
                self.gpa.free(list);
            }
            for (at, 0..) |item, i| {
                list[i] = try self.gpa.dupe(u8, item);
                n = i + 1;
            }
            rec.allowed_tools = list;
        }
        var enc: std.ArrayList(u8) = .empty;
        errdefer enc.deinit(self.gpa);
        try llm.encode.encodeChatRequestBody(self.gpa, &enc, req);
        rec.encoded_body = try enc.toOwnedSlice(self.gpa);
        try self.calls.append(self.gpa, rec);

        if (self.next_tool_calls.len > 0 and !self.sent_tool_calls) {
            self.sent_tool_calls = true;
            const out_tcs = try a.alloc(llm.CompletionResult.OwnedToolCall, self.next_tool_calls.len);
            var n: usize = 0;
            errdefer {
                for (out_tcs[0..n]) |tc| {
                    a.free(tc.id);
                    a.free(tc.name);
                    a.free(tc.arguments);
                }
                a.free(out_tcs);
            }
            for (self.next_tool_calls, 0..) |tc, i| {
                out_tcs[i] = .{
                    .id = try a.dupe(u8, tc.id),
                    .name = try a.dupe(u8, tc.name),
                    .arguments = try a.dupe(u8, tc.arguments),
                };
                n = i + 1;
            }
            return .{
                .content = try a.dupe(u8, ""),
                .reasoning = try a.dupe(u8, ""),
                .tool_calls = out_tcs,
            };
        }
        return .{
            .content = try a.dupe(u8, "ok"),
            .reasoning = try a.dupe(u8, ""),
            .tool_calls = &.{},
        };
    }
};

fn expectStrList(expected: []const []const u8, actual_opt: ?[][]u8) !void {
    const actual = actual_opt orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |exp, act| {
        try std.testing.expectEqualStrings(exp, act);
    }
}

fn makeKerrMockScript(gpa: Allocator, rev_file: []const u8) ![]u8 {
    return gpa.print(
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  rev=$(cat '{s}')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s%s%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05","instructions":"Essential rule v' "$rev" '"}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"knowledge","description":"Search KB","inputSchema":{{"type":"object","properties":{{}}}}}},{{"name":"propose","description":"Propose entry","inputSchema":{{"type":"object","properties":{{}}}}}},{{"name":"signal","description":"Signal quality","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"kb-ok"}}]}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{rev_file});
}

fn makeSearxngMockScript() []const u8 {
    return (
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"searxng_web_search","description":"Search","inputSchema":{"type":"object","properties":{}}},{"name":"web_url_read","description":"Read","inputSchema":{"type":"object","properties":{}}},{"name":"searxng_search_suggestions","description":"Suggest","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"content":[{"type":"text","text":"web-ok"}]}}'
        \\      ;;
        \\  esac
        \\done
        \\
    );
}

test "#109: modes chat/writer/web/tutor allow kerr tools, private gets knowledge only, missing/broken kerr falls back to none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);
    const tau_dir = try gpa.print("{s}/.tau", .{root_path});
    defer gpa.free(tau_dir);
    try std.Io.Dir.cwd().createDirPath(io, tau_dir);

    const rev_file = try gpa.print("{s}/rev.txt", .{root_path});
    defer gpa.free(rev_file);
    try writeTextFile(io, rev_file, "1");

    const kerr_sh = try gpa.print("{s}/kerr.sh", .{root_path});
    defer gpa.free(kerr_sh);
    const kerr_script = try makeKerrMockScript(gpa, rev_file);
    defer gpa.free(kerr_script);
    try writeTextFile(io, kerr_sh, kerr_script);

    const searx_sh = try gpa.print("{s}/searx.sh", .{root_path});
    defer gpa.free(searx_sh);
    try writeTextFile(io, searx_sh, makeSearxngMockScript());

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);

    // 1. Both kerr + searxng configured: check every mode (normal & private).
    const zon_both = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "kerr", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\        .{{ .name = "searxng", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{ kerr_sh, searx_sh });
    defer gpa.free(zon_both);
    try writeTextFile(io, mcp_zon_path, zon_both);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();
    var cancel = std.atomic.Value(bool).init(false);

    const kerr_all = [_][]const u8{ "mcp_kerr_knowledge", "mcp_kerr_propose", "mcp_kerr_signal" };
    const kerr_priv = [_][]const u8{"mcp_kerr_knowledge"};
    const web_all = [_][]const u8{
        "mcp_searxng_searxng_web_search",
        "mcp_searxng_web_url_read",
        "mcp_searxng_searxng_search_suggestions",
        "mcp_kerr_knowledge",
        "mcp_kerr_propose",
        "mcp_kerr_signal",
    };
    const web_priv = [_][]const u8{
        "mcp_searxng_searxng_web_search",
        "mcp_searxng_web_url_read",
        "mcp_searxng_searxng_search_suggestions",
        "mcp_kerr_knowledge",
    };

    const Case = struct {
        mode: []const u8,
        private: bool,
        expected_allowed: []const []const u8,
    };
    const cases = [_]Case{
        .{ .mode = "chat", .private = false, .expected_allowed = &kerr_all },
        .{ .mode = "chat", .private = true, .expected_allowed = &kerr_priv },
        .{ .mode = "writer", .private = false, .expected_allowed = &kerr_all },
        .{ .mode = "writer", .private = true, .expected_allowed = &kerr_priv },
        .{ .mode = "web", .private = false, .expected_allowed = &web_all },
        .{ .mode = "web", .private = true, .expected_allowed = &web_priv },
        .{ .mode = "tutor", .private = false, .expected_allowed = &web_all },
        .{ .mode = "tutor", .private = true, .expected_allowed = &web_priv },
        .{ .mode = "eval_only", .private = false, .expected_allowed = &.{"eval"} },
    };

    for (cases) |c| {
        const bm = core.modes_mod.findBuiltinMode(c.mode).?;
        const sid = try eng.store.createSessionOpts(root_path, "qwen4-35b-a3b", bm.system_prompt, &.{}, c.private);
        defer gpa.free(sid);
        try eng.store.patchMetadata(sid, .{ .mode = .{ .set = c.mode } });

        var cap: CaptureLlm = .{ .gpa = gpa };
        defer cap.deinit();
        var out = try eng.runTurn(gpa, sid, .{ .content = "hello" }, cap.client(), null, &cancel);
        defer out.deinit(gpa);

        try std.testing.expectEqual(@as(usize, 1), cap.calls.items.len);
        const call = cap.calls.items[0];
        // 4 core tools + 3 kerr + 3 searxng = 10 schemas.
        try std.testing.expectEqual(@as(usize, 10), call.tool_names.len);
        try std.testing.expect(call.tool_mode == null);
        try expectStrList(c.expected_allowed, call.allowed_tools);
    }

    // Verify private chat thread blocks propose/signal at execution time while allowing knowledge.
    {
        const sid_p = try eng.store.createSessionOpts(root_path, "qwen4-35b-a3b", "chat", &.{}, true);
        defer gpa.free(sid_p);
        try eng.store.patchMetadata(sid_p, .{ .mode = .{ .set = "chat" } });
        const tcs = [_]protocol.ToolCall{
            .{ .id = "t1", .name = "mcp_kerr_knowledge", .arguments = "{}" },
            .{ .id = "t2", .name = "mcp_kerr_propose", .arguments = "{}" },
            .{ .id = "t3", .name = "mcp_kerr_signal", .arguments = "{}" },
        };
        var cap: CaptureLlm = .{ .gpa = gpa, .next_tool_calls = &tcs };
        defer cap.deinit();
        var out = try eng.runTurn(gpa, sid_p, .{ .content = "try tools" }, cap.client(), null, &cancel);
        defer out.deinit(gpa);

        var br = try eng.store.linearizeHead(sid_p);
        defer br.deinit();
        var ok_know = false;
        var blocked_prop = false;
        var blocked_sig = false;
        for (br.nodes) |n| {
            if (n.kind != .tool) continue;
            if (std.mem.eql(u8, n.tool_name orelse "", "mcp_kerr_knowledge") and (n.exit_code orelse 1) == 0) ok_know = true;
            if (std.mem.eql(u8, n.tool_name orelse "", "mcp_kerr_propose") and (n.exit_code orelse 0) == 126) blocked_prop = true;
            if (std.mem.eql(u8, n.tool_name orelse "", "mcp_kerr_signal") and (n.exit_code orelse 0) == 126) blocked_sig = true;
        }
        try std.testing.expect(ok_know);
        try std.testing.expect(blocked_prop);
        try std.testing.expect(blocked_sig);
    }

    // 2. Without kerr (searxng only): chat & writer send 0 schemas + tool_mode="none"; web & tutor keep searxng only.
    const zon_no_kerr = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "searxng", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{searx_sh});
    defer gpa.free(zon_no_kerr);
    try writeTextFile(io, mcp_zon_path, zon_no_kerr);

    for ([_][]const u8{ "chat", "writer" }) |mid| {
        for ([_]bool{ false, true }) |priv| {
            const sid = try eng.store.createSessionOpts(root_path, "qwen4-35b-a3b", "sys", &.{}, priv);
            defer gpa.free(sid);
            try eng.store.patchMetadata(sid, .{ .mode = .{ .set = mid } });
            var cap: CaptureLlm = .{ .gpa = gpa };
            defer cap.deinit();
            var out = try eng.runTurn(gpa, sid, .{ .content = "hi" }, cap.client(), null, &cancel);
            defer out.deinit(gpa);
            try std.testing.expectEqual(@as(usize, 0), cap.calls.items[0].tool_names.len);
            try std.testing.expectEqualStrings("none", cap.calls.items[0].tool_mode.?);
            try std.testing.expect(std.mem.find(u8, cap.calls.items[0].encoded_body, "\"tools\":") == null);
        }
    }
    for ([_][]const u8{ "web", "tutor" }) |mid| {
        const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
        defer gpa.free(sid);
        try eng.store.patchMetadata(sid, .{ .mode = .{ .set = mid } });
        var cap: CaptureLlm = .{ .gpa = gpa };
        defer cap.deinit();
        var out = try eng.runTurn(gpa, sid, .{ .content = "hi" }, cap.client(), null, &cancel);
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 7), cap.calls.items[0].tool_names.len);
        try expectStrList(&.{
            "mcp_searxng_searxng_web_search",
            "mcp_searxng_web_url_read",
            "mcp_searxng_searxng_search_suggestions",
        }, cap.calls.items[0].allowed_tools);
    }

    // 3. When kerr fails to start: chat & writer still send 0 schemas + tool_mode="none", zero error.
    try writeTextFile(io, mcp_zon_path,
        \\.{
        \\    .servers = .{
        \\        .{ .name = "kerr", .exec = .{ "/nonexistent/kerr-binary-109" }, .mode = .direct, .scope = .global },
        \\    },
        \\}
        \\
    );
    for ([_][]const u8{ "chat", "writer" }) |mid| {
        const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
        defer gpa.free(sid);
        try eng.store.patchMetadata(sid, .{ .mode = .{ .set = mid } });
        var cap: CaptureLlm = .{ .gpa = gpa };
        defer cap.deinit();
        var out = try eng.runTurn(gpa, sid, .{ .content = "hi" }, cap.client(), null, &cancel);
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), cap.calls.items[0].tool_names.len);
        try std.testing.expectEqualStrings("none", cap.calls.items[0].tool_mode.?);
    }
}

test "#109: legacy open chat/writer threads keep zero tools; open thread KV prefix stays byte-for-byte identical after server restart" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);
    const tau_dir = try gpa.print("{s}/.tau", .{root_path});
    defer gpa.free(tau_dir);
    try std.Io.Dir.cwd().createDirPath(io, tau_dir);

    const rev_file = try gpa.print("{s}/rev.txt", .{root_path});
    defer gpa.free(rev_file);
    try writeTextFile(io, rev_file, "1");

    const kerr_sh = try gpa.print("{s}/kerr.sh", .{root_path});
    defer gpa.free(kerr_sh);
    const kerr_script = try makeKerrMockScript(gpa, rev_file);
    defer gpa.free(kerr_script);
    try writeTextFile(io, kerr_sh, kerr_script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "kerr", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{kerr_sh});
    defer gpa.free(zon);
    try writeTextFile(io, mcp_zon_path, zon);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();
    var cancel = std.atomic.Value(bool).init(false);

    // 1. Simulate a pre-#109 open `chat` thread (old prompt, next_seq > 2, first_turn_tools == null).
    const legacy_sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "Legacy pre-109 chat prompt");
    defer gpa.free(legacy_sid);
    try eng.store.patchMetadata(legacy_sid, .{ .mode = .{ .set = "chat" } });
    const usr1 = try eng.store.appendNode(legacy_sid, .{ .id = "", .kind = .user, .content = "old q" });
    defer gpa.free(usr1);
    const asst1 = try eng.store.appendNode(legacy_sid, .{ .id = "", .kind = .assistant, .content = "old a" });
    defer gpa.free(asst1);

    var cap_legacy: CaptureLlm = .{ .gpa = gpa };
    defer cap_legacy.deinit();
    var out_leg = try eng.runTurn(gpa, legacy_sid, .{ .content = "follow-up" }, cap_legacy.client(), null, &cancel);
    defer out_leg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), cap_legacy.calls.items[0].tool_names.len);
    try std.testing.expectEqualStrings("none", cap_legacy.calls.items[0].tool_mode.?);
    try std.testing.expect(std.mem.find(u8, cap_legacy.calls.items[0].encoded_body, "Legacy pre-109 chat prompt") != null);

    // 2. Open new `chat` thread: Turn 1 runs while essential rev=1.
    const bm_chat = core.modes_mod.findBuiltinMode("chat").?;
    const open_sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", bm_chat.system_prompt);
    defer gpa.free(open_sid);
    try eng.store.patchMetadata(open_sid, .{ .mode = .{ .set = "chat" } });

    var cap_open: CaptureLlm = .{ .gpa = gpa };
    defer cap_open.deinit();
    var t1 = try eng.runTurn(gpa, open_sid, .{ .content = "turn one" }, cap_open.client(), null, &cancel);
    defer t1.deinit(gpa);

    // Essential entry changes to v2 and kerr restarts for a brand new thread.
    try writeTextFile(io, rev_file, "2");
    _ = eng.mcp_pool.markReload("kerr");
    const new_sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", bm_chat.system_prompt);
    defer gpa.free(new_sid);
    try eng.store.patchMetadata(new_sid, .{ .mode = .{ .set = "chat" } });
    var cap_new: CaptureLlm = .{ .gpa = gpa };
    defer cap_new.deinit();
    var tn = try eng.runTurn(gpa, new_sid, .{ .content = "fresh thread" }, cap_new.client(), null, &cancel);
    defer tn.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, cap_new.calls.items[0].encoded_body, "Essential rule v2") != null);

    // Turn 2 on the open thread: tools array + messages prefix through turn one MUST be byte-for-byte identical!
    var t2 = try eng.runTurn(gpa, open_sid, .{ .content = "turn two" }, cap_open.client(), null, &cancel);
    defer t2.deinit(gpa);

    const body1 = cap_open.calls.items[0].encoded_body;
    const body2 = cap_open.calls.items[1].encoded_body;
    // Everything up to the closing `]}` of body1 (including `tools` and all Turn 1 `messages`) must be an exact prefix of body2!
    try std.testing.expect(body1.len > 2 and std.mem.endsWith(u8, body1, "]}"));
    const prefix1 = body1[0 .. body1.len - 2];
    try std.testing.expect(std.mem.startsWith(u8, body2, prefix1));
    try std.testing.expect(std.mem.find(u8, body2, "Essential rule v1") != null);
    try std.testing.expect(std.mem.find(u8, body2, "Essential rule v2") == null);
}
