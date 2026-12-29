//! Unit tests for MCP session attribution (`_meta`) and dynamic instructions reload (`#62`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

fn writeTextFile(io: std.Io, path: []const u8, body: []const u8) !void {
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    var buf: [2048]u8 = undefined;
    var wr = f.writer(io, &buf);
    try wr.interface.writeAll(body);
    try wr.interface.flush();
}

test "MCP tools/call sends _meta only with .source, never for private sessions or titles (#62)" {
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

    const kerr_log = try gpa.print("{s}/kerr_calls.log", .{root_path});
    defer gpa.free(kerr_log);
    const plain_log = try gpa.print("{s}/plain_calls.log", .{root_path});
    defer gpa.free(plain_log);

    const kerr_script = try gpa.print(
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  printf '%s\n' "$line" >> '{s}'
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05","instructions":"Kerr ready"}}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"propose","description":"Propose card","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"saved"}}],"_meta":{{"kerr/instructions_rev":"1"}}}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{kerr_log});
    defer gpa.free(kerr_script);

    const kerr_sh = try gpa.print("{s}/kerr_mock.sh", .{root_path});
    defer gpa.free(kerr_sh);
    try writeTextFile(io, kerr_sh, kerr_script);

    const plain_sh = try gpa.print("{s}/plain_mock.sh", .{root_path});
    defer gpa.free(plain_sh);
    const plain_script = try gpa.print(
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  printf '%s\n' "$line" >> '{s}'
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05"}}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"ping","description":"Ping","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"pong"}}]}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{plain_log});
    defer gpa.free(plain_script);
    try writeTextFile(io, plain_sh, plain_script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const mcp_zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{
        \\            .name = "kerr",
        \\            .exec = .{{ "/bin/sh", "{s}" }},
        \\            .mode = .eval,
        \\            .scope = .global,
        \\            .source = "kerr/source",
        \\        }},
        \\        .{{
        \\            .name = "plain",
        \\            .exec = .{{ "/bin/sh", "{s}" }},
        \\            .mode = .direct,
        \\            .scope = .global,
        \\        }},
        \\    }},
        \\}}
        \\
    , .{ kerr_sh, plain_sh });
    defer gpa.free(mcp_zon);
    try writeTextFile(io, mcp_zon_path, mcp_zon);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();

    // 1. Normal session with a secret title -> `_meta` sent to kerr (no title), omitted on plain.
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid);
    try eng.store.patchMetadata(sid, .{ .title = .{ .set = "TOP_SECRET_TITLE_NEVER_SEND" } });

    const tc_normal = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "eval", .arguments = "{\"code\":\"(mcp/call \\\"kerr\\\" \\\"propose\\\" {})\"}" },
        .{ .id = "c2", .name = "mcp_plain_ping", .arguments = "{}" },
    };
    var replies1 = [_]llm.MockReply{
        .{ .tool_calls = &tc_normal },
        .{ .content = "Done normal." },
    };
    var mock1: llm.MockClient = .{ .replies = &replies1 };
    var cancel = std.atomic.Value(bool).init(false);
    var t1 = try eng.runTurn(gpa, sid, .{ .content = "Save note" }, mock1.client(), null, &cancel);
    defer t1.deinit(gpa);

    const kerr_raw1 = try std.Io.Dir.cwd().readFileAlloc(io, kerr_log, gpa, .limited(64 * 1024));
    defer gpa.free(kerr_raw1);
    const expected_meta = try gpa.print(
        "\"_meta\":{{\"kerr/source\":{{\"kind\":\"tau-session\",\"id\":\"{s}\",\"model\":\"qwen4-35b-a3b\"}}}}",
        .{sid},
    );
    defer gpa.free(expected_meta);
    try std.testing.expect(std.mem.find(u8, kerr_raw1, "\"clientInfo\":{\"name\":\"tau\",\"version\":\"" ++ protocol.version ++ "\"}") != null);
    try std.testing.expect(std.mem.find(u8, kerr_raw1, expected_meta) != null);
    try std.testing.expect(std.mem.find(u8, kerr_raw1, "TOP_SECRET_TITLE_NEVER_SEND") == null);

    const plain_raw = try std.Io.Dir.cwd().readFileAlloc(io, plain_log, gpa, .limited(64 * 1024));
    defer gpa.free(plain_raw);
    try std.testing.expect(std.mem.find(u8, plain_raw, "\"method\":\"tools/call\"") != null);
    try std.testing.expect(std.mem.find(u8, plain_raw, "\"_meta\"") == null);

    // 2. Private session (`p-*`) -> `_meta` must NEVER be sent even when `.source` is set.
    const priv_sid = try eng.store.createSessionOpts(root_path, "qwen4-35b-a3b", "System prompt", &.{}, true);
    defer gpa.free(priv_sid);
    try std.testing.expect(protocol.isPrivateSessionId(priv_sid));

    try writeTextFile(io, kerr_log, "");
    const tc_priv = [_]protocol.ToolCall{
        .{ .id = "c3", .name = "eval", .arguments = "{\"code\":\"(mcp/call \\\"kerr\\\" \\\"propose\\\" {})\"}" },
    };
    var replies2 = [_]llm.MockReply{
        .{ .tool_calls = &tc_priv },
        .{ .content = "Done private." },
    };
    var mock2: llm.MockClient = .{ .replies = &replies2 };
    var t2 = try eng.runTurn(gpa, priv_sid, .{ .content = "Private note" }, mock2.client(), null, &cancel);
    defer t2.deinit(gpa);

    const kerr_raw2 = try std.Io.Dir.cwd().readFileAlloc(io, kerr_log, gpa, .limited(64 * 1024));
    defer gpa.free(kerr_raw2);
    try std.testing.expect(std.mem.find(u8, kerr_raw2, "\"method\":\"tools/call\"") != null);
    try std.testing.expect(std.mem.find(u8, kerr_raw2, "\"_meta\"") == null);
    try std.testing.expect(std.mem.find(u8, kerr_raw2, priv_sid) == null);
}

test "MCP instructions_rev change reloads for next new session while running session keeps old text (#62)" {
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

    const script = try gpa.print(
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  rev=$(cat '{s}')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s%s%s%s%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05","instructions":"Essential rule v' "$rev" '","_meta":{{"kerr/instructions_rev":"' "$rev" '"}}}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"check","description":"Check KB","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s%s%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"ok"}}],"_meta":{{"kerr/instructions_rev":"' "$rev" '"}}}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{rev_file});
    defer gpa.free(script);

    const mock_sh = try gpa.print("{s}/kerr_rev.sh", .{root_path});
    defer gpa.free(mock_sh);
    try writeTextFile(io, mock_sh, script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const mcp_zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{
        \\            .name = "kerr",
        \\            .exec = .{{ "/bin/sh", "{s}" }},
        \\            .mode = .direct,
        \\            .scope = .global,
        \\        }},
        \\    }},
        \\}}
        \\
    , .{mock_sh});
    defer gpa.free(mcp_zon);
    try writeTextFile(io, mcp_zon_path, mcp_zon);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();

    // Session 1 starts while rev = 1.
    const sid1 = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid1);

    var cancel = std.atomic.Value(bool).init(false);
    var r1 = [_]llm.MockReply{.{ .content = "Hello s1." }};
    var mock1: llm.MockClient = .{ .replies = &r1 };
    var t1 = try eng.runTurn(gpa, sid1, .{ .content = "Hi" }, mock1.client(), null, &cancel);
    defer t1.deinit(gpa);

    // Essential knowledge is updated to rev = 2 externally; next tool call in Session 1 reports rev = 2.
    try writeTextFile(io, rev_file, "2");
    const tc_check = [_]protocol.ToolCall{.{ .id = "c1", .name = "mcp_kerr_check", .arguments = "{}" }};
    var r2 = [_]llm.MockReply{
        .{ .tool_calls = &tc_check },
        .{ .content = "Checked s1." },
    };
    var mock2: llm.MockClient = .{ .replies = &r2 };
    var t2 = try eng.runTurn(gpa, sid1, .{ .content = "Check" }, mock2.client(), null, &cancel);
    defer t2.deinit(gpa);

    // Session 2 (new session) must re-initialize and receive "Essential rule v2".
    const sid2 = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid2);
    var r3 = [_]llm.MockReply{.{ .content = "Hello s2." }};
    var mock3: llm.MockClient = .{ .replies = &r3 };
    var t3 = try eng.runTurn(gpa, sid2, .{ .content = "Hi from s2" }, mock3.client(), null, &cancel);
    defer t3.deinit(gpa);

    // Verify Session 1 kept v1 (prompt cache intact) and Session 2 received v2.
    var branch1 = try eng.store.linearizeHead(sid1);
    defer branch1.deinit();
    var saw_v1_in_s1 = false;
    var saw_v2_in_s1 = false;
    for (branch1.nodes) |n| {
        if (n.kind == .system) {
            if (n.content) |c| {
                if (std.mem.find(u8, c, "Essential rule v1") != null) saw_v1_in_s1 = true;
                if (std.mem.find(u8, c, "Essential rule v2") != null) saw_v2_in_s1 = true;
            }
        }
    }
    try std.testing.expect(saw_v1_in_s1);
    try std.testing.expect(!saw_v2_in_s1);

    var branch2 = try eng.store.linearizeHead(sid2);
    defer branch2.deinit();
    var saw_v1_in_s2 = false;
    var saw_v2_in_s2 = false;
    for (branch2.nodes) |n| {
        if (n.kind == .system) {
            if (n.content) |c| {
                if (std.mem.find(u8, c, "Essential rule v1") != null) saw_v1_in_s2 = true;
                if (std.mem.find(u8, c, "Essential rule v2") != null) saw_v2_in_s2 = true;
            }
        }
    }
    try std.testing.expect(!saw_v1_in_s2);
    try std.testing.expect(saw_v2_in_s2);
}

test "McpPool reloads on notifications/tools/list_changed without cutting calls (#62)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const ver_file = try gpa.print("{s}/ver.txt", .{root_path});
    defer gpa.free(ver_file);
    try writeTextFile(io, ver_file, "1");

    const script = try gpa.print(
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  ver=$(cat '{s}')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s%s%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05","instructions":"List v' "$ver" '"}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      if [ "$ver" = "2" ]; then
        \\        printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"ping","description":"Ping","inputSchema":{{"type":"object","properties":{{}}}}}},{{"name":"extra","description":"Extra","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      else
        \\        printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"ping","description":"Ping","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      fi
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '{{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}}\n'
        \\      printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"pong-ok"}}]}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{ver_file});
    defer gpa.free(script);

    const mock_sh = try gpa.print("{s}/notify_mock.sh", .{root_path});
    defer gpa.free(mock_sh);
    try writeTextFile(io, mock_sh, script);

    const argv = [_][]const u8{ "/bin/sh", mock_sh };
    const specs = [_]@import("tools").config.McpServerSpec{.{
        .name = "kerr",
        .exec = &argv,
        .mode = .direct,
        .scope = .global,
    }};

    var pool = core.mcp_pool_mod.McpPool.init(gpa, io);
    defer pool.deinit();

    var snap1 = try pool.syncAndSnapshotOpts(gpa, &specs, root_path, .{ .allow_reload = true });
    defer snap1.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap1.entries.len);
    try std.testing.expect(std.mem.find(u8, snap1.instructions, "List v1") != null);

    // Upgrade server version and invoke a call that also emits notifications/tools/list_changed.
    try writeTextFile(io, ver_file, "2");
    var res = try pool.callTool(gpa, "mcp_kerr_ping", "{}");
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("pong-ok", res.output);

    // Running session snapshot (`allow_reload = false`) keeps v1.
    var snap_running = try pool.syncAndSnapshotOpts(gpa, &specs, root_path, .{ .allow_reload = false });
    defer snap_running.deinit();
    try std.testing.expect(std.mem.find(u8, snap_running.instructions, "List v1") != null);

    // Next new session snapshot (`allow_reload = true`) re-initializes and picks up v2 + new tool.
    var snap2 = try pool.syncAndSnapshotOpts(gpa, &specs, root_path, .{ .allow_reload = true });
    defer snap2.deinit();
    try std.testing.expectEqual(@as(usize, 2), snap2.entries.len);
    try std.testing.expect(std.mem.find(u8, snap2.instructions, "List v2") != null);
}

test "#99: session stored with removed mode 'sculpt' opens and runs strictly as 'chat'" {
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

    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "Old sculpt prompt");
    defer gpa.free(sid);
    // Simulate a legacy session persisted on disk with `"mode": "sculpt"`.
    try eng.store.patchMetadata(sid, .{ .mode = .{ .set = "sculpt" } });

    const Recorder = struct {
        saw_tool_mode_none: bool = false,
        saw_zero_tools: bool = false,
        turn_idx: usize = 0,

        fn complete(ctx: *anyopaque, a: std.mem.Allocator, req: llm.ChatRequest, _: ?llm.DeltaSink, _: *const std.atomic.Value(bool)) llm.Error!llm.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.saw_tool_mode_none = if (req.tool_mode) |tm| std.mem.eql(u8, tm, "none") else false;
            self.saw_zero_tools = req.tools.len == 0;
            self.turn_idx += 1;
            if (self.turn_idx == 1) {
                // Even if the model tries a tool call, chat mode must refuse it.
                const tcs = try a.alloc(llm.CompletionResult.OwnedToolCall, 1);
                tcs[0] = .{
                    .id = try a.dupe(u8, "c_deny"),
                    .name = try a.dupe(u8, "bash"),
                    .arguments = try a.dupe(u8, "{\"cmd\":\"echo nope\"}"),
                };
                return .{
                    .content = try a.dupe(u8, ""),
                    .reasoning = try a.dupe(u8, ""),
                    .tool_calls = tcs,
                };
            }
            return .{
                .content = try a.dupe(u8, "Plain chat answer."),
                .reasoning = try a.dupe(u8, ""),
                .tool_calls = &.{},
            };
        }
    };

    var rec: Recorder = .{};
    const client: llm.Client = .{ .ctx = &rec, .completeStreamFn = Recorder.complete };
    var cancel = std.atomic.Value(bool).init(false);

    var out = try eng.runTurn(gpa, sid, .{ .content = "Hello" }, client, null, &cancel);
    defer out.deinit(gpa);

    try std.testing.expect(rec.saw_tool_mode_none);
    try std.testing.expect(rec.saw_zero_tools);

    var br = try eng.store.linearizeHead(sid);
    defer br.deinit();
    var saw_denied = false;
    for (br.nodes) |n| {
        if (n.kind == .tool and std.mem.find(u8, n.content orelse "", "is not allowed in this turn") != null) {
            saw_denied = true;
        }
    }
    try std.testing.expect(saw_denied);
}

test "#99: MCP server removed from mcp.zon is stopped and its tools leave the next turn" {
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

    const pid_file = try gpa.print("{s}/ephem.pid", .{root_path});
    defer gpa.free(pid_file);
    const sh_path = try gpa.print("{s}/ephem_mcp.sh", .{root_path});
    defer gpa.free(sh_path);
    const script = try gpa.print(
        \\#!/bin/sh
        \\printf '%d\n' "$$" > '{s}'
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05"}}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"ping","description":"Ping","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"pong"}}]}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{pid_file});
    defer gpa.free(script);
    try writeTextFile(io, sh_path, script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const zon_with = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "ephem", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{sh_path});
    defer gpa.free(zon_with);
    try writeTextFile(io, mcp_zon_path, zon_with);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System");
    defer gpa.free(sid);

    const ToolSpy = struct {
        saw_ephem: bool = false,
        fn complete(ctx: *anyopaque, a: std.mem.Allocator, req: llm.ChatRequest, _: ?llm.DeltaSink, _: *const std.atomic.Value(bool)) llm.Error!llm.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.saw_ephem = false;
            for (req.tools) |t| {
                if (std.mem.eql(u8, t.name, "mcp_ephem_ping")) self.saw_ephem = true;
            }
            return .{
                .content = try a.dupe(u8, "ok"),
                .reasoning = try a.dupe(u8, ""),
                .tool_calls = &.{},
            };
        }
    };

    var spy: ToolSpy = .{};
    const client: llm.Client = .{ .ctx = &spy, .completeStreamFn = ToolSpy.complete };
    var cancel = std.atomic.Value(bool).init(false);

    // Turn 1: server starts, exposes mcp_ephem_ping, writes PID.
    var t1 = try eng.runTurn(gpa, sid, .{ .content = "first" }, client, null, &cancel);
    defer t1.deinit(gpa);
    try std.testing.expect(spy.saw_ephem);
    try std.testing.expectEqual(@as(usize, 1), eng.mcp_pool.serverCount());

    const pid_txt = try std.Io.Dir.cwd().readFileAlloc(io, pid_file, gpa, .limited(64));
    defer gpa.free(pid_txt);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_txt, " \t\r\n"), 10);

    // Remove the server from mcp.zon without restarting Engine.
    try writeTextFile(io, mcp_zon_path, ".{ .servers = .{} }\n");

    // Turn 2: server is pruned & killed, and its tools disappear from the turn.
    var t2 = try eng.runTurn(gpa, sid, .{ .content = "second" }, client, null, &cancel);
    defer t2.deinit(gpa);
    try std.testing.expect(!spy.saw_ephem);
    try std.testing.expectEqual(@as(usize, 0), eng.mcp_pool.serverCount());

    // Verify child process is dead (`kill(pid, 0)` -> ESRCH).
    var alive = true;
    for (0..20) |_| {
        const rc = std.posix.system.kill(pid, @fromBackingInt(@intCast(0)));
        if (std.posix.errno(rc) == .SUCCESS) {
            io.sleep(.fromMilliseconds(25), .awake) catch break;
        } else {
            alive = false;
            break;
        }
    }
    try std.testing.expect(!alive);
}

test "#98: direct MCP tool call unwraps stringified array<object> params like kerr.propose body_edits" {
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

    const calls_log = try gpa.print("{s}/propose_calls.log", .{root_path});
    defer gpa.free(calls_log);
    const sh_path = try gpa.print("{s}/kerr_propose_mock.sh", .{root_path});
    defer gpa.free(sh_path);
    const script = try gpa.print(
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  printf '%s\n' "$line" >> '{s}'
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2024-11-05"}}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"propose","description":"Propose","inputSchema":{{"type":"object","properties":{{"slug":{{"type":"string"}},"body_edits":{{"type":["array","null"],"items":{{"type":"object","properties":{{"old_text":{{"type":"string"}},"new_text":{{"type":"string"}}}}}}}}}}}}}}]}}}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      case "$line" in
        \\        *'"body_edits":[{{'* )
        \\          printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"content":[{{"type":"text","text":"applied_ok"}}]}}}}'
        \\          ;;
        \\        *)
        \\          printf '%s%d%s\n' '{{"jsonrpc":"2.0","id":' "$cid" ',"result":{{"isError":true,"content":[{{"type":"text","text":"invalid type: string, expected a sequence"}}]}}}}'
        \\          ;;
        \\      esac
        \\      ;;
        \\  esac
        \\done
        \\
    , .{calls_log});
    defer gpa.free(script);
    try writeTextFile(io, sh_path, script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const mcp_zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "kerr", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{sh_path});
    defer gpa.free(mcp_zon);
    try writeTextFile(io, mcp_zon_path, mcp_zon);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();

    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System");
    defer gpa.free(sid);

    const tcs = [_]protocol.ToolCall{.{
        .id = "c_prop",
        .name = "mcp_kerr_propose",
        .arguments = "{\"slug\":\"perso-ws\",\"body_edits\":\"[{\\\"old_text\\\":\\\"old\\\",\\\"new_text\\\":\\\"new\\\"}]\"}",
    }};
    var replies = [_]llm.MockReply{
        .{ .tool_calls = &tcs },
        .{ .content = "Patched." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    var out = try eng.runTurn(gpa, sid, .{ .content = "Patch card" }, mock.client(), null, &cancel);
    defer out.deinit(gpa);

    var br = try eng.store.linearizeHead(sid);
    defer br.deinit();
    var saw_ok = false;
    for (br.nodes) |n| {
        if (n.kind == .tool and std.mem.eql(u8, n.content orelse "", "applied_ok")) saw_ok = true;
    }
    try std.testing.expect(saw_ok);
}

test "McpPool reuses persistent child across calls and survives reconnect" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tools = @import("tools");
    const McpPool = core.mcp_pool_mod.McpPool;
    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Pooled rule."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"pong"}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const specs = [_]tools.config.McpServerSpec{.{ .name = "demo", .exec = &argv, .mode = .eval }};

    var pool = McpPool.init(gpa, io);
    defer pool.deinit();

    var snap1 = try pool.syncAndSnapshot(gpa, &specs, "/tmp");
    defer snap1.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap1.entries.len);
    try std.testing.expectEqual(tools.config.McpMode.eval, snap1.entries[0].mode);
    try std.testing.expectEqual(@as(usize, 1), pool.serverCount());

    var snap2 = try pool.syncAndSnapshot(gpa, &specs, "/tmp");
    defer snap2.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.serverCount());

    var res = try pool.callTool(gpa, "mcp_demo_ping", "{}");
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("pong", res.output);
}

test "McpPool scope .global shares one child across cwds while .cwd isolates per dir (#58)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tools = @import("tools");
    const McpPool = core.mcp_pool_mod.McpPool;

    var dir_a = std.testing.tmpDir(.{});
    defer dir_a.cleanup();
    const path_a = try dir_a.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path_a);

    var dir_b = std.testing.tmpDir(.{});
    defer dir_b.cleanup();
    const path_b = try dir_b.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path_b);

    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Global KB."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const global_specs = [_]tools.config.McpServerSpec{.{ .name = "kerr", .exec = &argv, .mode = .eval, .scope = .global }};
    const merged_specs = [_]tools.config.McpServerSpec{
        .{ .name = "kerr", .exec = &argv, .mode = .eval, .scope = .global },
        .{ .name = "local", .exec = &argv, .mode = .direct, .scope = .cwd },
    };

    var pool = McpPool.init(gpa, io);
    defer pool.deinit();

    var snap_a = try pool.syncAndSnapshot(gpa, &global_specs, path_a);
    defer snap_a.deinit();
    var snap_b = try pool.syncAndSnapshot(gpa, &global_specs, path_b);
    defer snap_b.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.serverCount());

    var cwd_snap_a = try pool.syncAndSnapshot(gpa, &merged_specs, path_a);
    defer cwd_snap_a.deinit();
    var cwd_snap_b = try pool.syncAndSnapshot(gpa, &merged_specs, path_b);
    defer cwd_snap_b.deinit();
    try std.testing.expectEqual(@as(usize, 3), pool.serverCount());
}

test "McpPool propagates result.isError as exit_code=1 without reconnecting (#58)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tools = @import("tools");
    const McpPool = core.mcp_pool_mod.McpPool;

    const script =
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"knowledge","description":"KB","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"isError":true,"content":[{"type":"text","text":"dlp_violation"}]}}'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const specs = [_]tools.config.McpServerSpec{.{ .name = "kerr", .exec = &argv, .mode = .eval, .scope = .global }};

    var pool = McpPool.init(gpa, io);
    defer pool.deinit();

    var snap = try pool.syncAndSnapshot(gpa, &specs, "/tmp");
    defer snap.deinit();

    var r1 = try pool.callTool(gpa, "mcp_kerr_knowledge", "{}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), r1.exit_code);
    try std.testing.expectEqualStrings("dlp_violation", r1.output);
    try std.testing.expectEqual(@as(u32, 0), pool.servers.items[0].reconnect_count);

    var r2 = try pool.callTool(gpa, "mcp_kerr_knowledge", "{}");
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), r2.exit_code);
    try std.testing.expectEqualStrings("dlp_violation", r2.output);
    try std.testing.expectEqual(@as(u32, 0), pool.servers.items[0].reconnect_count);
}
