//! End-to-end tests for `#110`: generic MCP `resources.subscribe`, open-thread
//! one-line notices on essential resource changes, deduplication across multiple
//! changes and `tau` restarts, byte-for-byte KV prefix invariance, and suppression
//! on new threads, compacted threads, and threads without server tools/instructions.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const Allocator = std.mem.Allocator;

fn writeTextFile(io: std.Io, path: []const u8, body: []const u8) !void {
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var wr = f.writer(io, &buf);
    try wr.interface.writeAll(body);
    try wr.interface.flush();
}

fn pushNotificationAndWait(io: std.Io, gpa: Allocator, push_path: []const u8, json_line: []const u8) !void {
    const tmp_path = try gpa.print("{s}.tmp", .{push_path});
    defer gpa.free(tmp_path);
    try writeTextFile(io, tmp_path, json_line);
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), push_path, io);
    for (0..200) |_| {
        if (std.Io.Dir.cwd().access(io, push_path, .{})) |_| {
            io.sleep(.fromMilliseconds(10), .awake) catch break;
        } else |_| {
            // Watcher consumed and printed the notification; give kernel pipe a tiny slice.
            try io.sleep(.fromMilliseconds(15), .awake);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

const RecordLlm = struct {
    gpa: Allocator,
    bodies: std.ArrayList([]u8) = .empty,

    fn deinit(self: *RecordLlm) void {
        for (self.bodies.items) |b| self.gpa.free(b);
        self.bodies.deinit(self.gpa);
    }

    fn client(self: *RecordLlm) llm.Client {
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
        var enc: std.ArrayList(u8) = .empty;
        errdefer enc.deinit(self.gpa);
        try llm.encode.encodeChatRequestBody(self.gpa, &enc, req);
        try self.bodies.append(self.gpa, try enc.toOwnedSlice(self.gpa));
        return .{
            .content = try a.dupe(u8, "noted"),
            .reasoning = try a.dupe(u8, ""),
            .tool_calls = &.{},
        };
    }
};

const NoticeCollector = struct {
    gpa: Allocator,
    count: usize = 0,
    last_server: ?[]u8 = null,
    last_notice: ?[]u8 = null,
    last_text: ?[]u8 = null,
    last_entries_len: usize = 0,

    fn deinit(self: *NoticeCollector) void {
        if (self.last_server) |s| self.gpa.free(s);
        if (self.last_notice) |n| self.gpa.free(n);
        if (self.last_text) |t| self.gpa.free(t);
    }

    fn sink(self: *NoticeCollector) core.EventSink {
        return .{ .ctx = self, .emitFn = emit };
    }

    fn emit(raw: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (ev.type != .notice) return;
        self.count += 1;
        if (ev.notice) |n| {
            if (self.last_notice) |old| self.gpa.free(old);
            self.last_notice = self.gpa.dupe(u8, n) catch null;
        }
        if (ev.text) |t| {
            if (self.last_text) |old| self.gpa.free(old);
            self.last_text = self.gpa.dupe(u8, t) catch null;
        }
        if (ev.mcp_changed) |mc| {
            if (self.last_server) |old| self.gpa.free(old);
            self.last_server = self.gpa.dupe(u8, mc.server) catch null;
            self.last_entries_len = mc.entries.len;
        }
    }
};

fn buildSubscribingServerScript(
    gpa: Allocator,
    inst_file: []const u8,
    res_file: []const u8,
    push_file: []const u8,
    sub_log: []const u8,
) ![]u8 {
    return gpa.print(
        \\#!/bin/sh
        \\# Background async notification pusher driven by push_file
        \\(
        \\  while kill -0 "$$" 2>/dev/null; do
        \\    if [ -f '{s}' ]; then
        \\      msg=$(cat '{s}')
        \\      rm -f '{s}'
        \\      printf '%s\n' "$msg"
        \\    fi
        \\    sleep 0.01
        \\  done
        \\) &
        \\watcher=$!
        \\trap 'kill "$watcher" 2>/dev/null' EXIT
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      inst=$(cat '{s}')
        \\      printf '%s%s%s%s%s\n' '{{"jsonrpc":"2.0","id":' "$id" ',"result":{{"protocolVersion":"2024-11-05","capabilities":{{"resources":{{"subscribe":true,"listChanged":true}}}},"instructions":"' "$inst" '"}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s%s%s\n' '{{"jsonrpc":"2.0","id":' "$id" ',"result":{{"tools":[{{"name":"read_doc","description":"Read doc","inputSchema":{{"type":"object","properties":{{}}}}}}]}}}}'
        \\      ;;
        \\    *'"method":"resources/list"'*)
        \\      res=$(cat '{s}')
        \\      printf '%s%s%s%s%s\n' '{{"jsonrpc":"2.0","id":' "$id" ',"result":{{"resources":' "$res" '}}}}'
        \\      ;;
        \\    *'"method":"resources/subscribe"'*)
        \\      printf '%s\n' "$line" >> '{s}'
        \\      printf '%s%s%s\n' '{{"jsonrpc":"2.0","id":' "$id" ',"result":{{}}}}'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '%s%s%s\n' '{{"jsonrpc":"2.0","id":' "$id" ',"result":{{"content":[{{"type":"text","text":"doc-body"}}]}}}}'
        \\      ;;
        \\  esac
        \\done
        \\
    , .{ push_file, push_file, push_file, inst_file, res_file, sub_log });
}

fn countMcpNoticeNodes(nodes: []const protocol.SessionNode) usize {
    var n: usize = 0;
    for (nodes) |node| {
        if (node.kind == .system and node.notice != null and std.mem.eql(u8, node.notice.?, protocol.mcp_notice.notice_mcp_changed)) {
            n += 1;
        }
    }
    return n;
}

test "#110: open thread gets one-line notice once, collapses double changes, emits again on later change, preserves KV prefix byte-for-byte, and handles removals" {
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

    const inst_file = try gpa.print("{s}/inst.txt", .{root_path});
    defer gpa.free(inst_file);
    const res_file = try gpa.print("{s}/res.json", .{root_path});
    defer gpa.free(res_file);
    const push_file = try gpa.print("{s}/push.json", .{root_path});
    defer gpa.free(push_file);
    const sub_log = try gpa.print("{s}/sub.log", .{root_path});
    defer gpa.free(sub_log);
    const srv_sh = try gpa.print("{s}/docs_mcp.sh", .{root_path});
    defer gpa.free(srv_sh);

    try writeTextFile(io, inst_file, "Essential doc v1 SECRET_CONTENT_NEVER_IN_NOTICE");
    try writeTextFile(
        io,
        res_file,
        "[{\"uri\":\"docs://entry/engineering-principles\",\"name\":\"engineering-principles\",\"title\":\"Engineering principles\",\"annotations\":{\"lastModified\":\"2026-12-29T10:00:00Z\"}}]",
    );
    const script = try buildSubscribingServerScript(gpa, inst_file, res_file, push_file, sub_log);
    defer gpa.free(script);
    try writeTextFile(io, srv_sh, script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "docs", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{srv_sh});
    defer gpa.free(zon);
    try writeTextFile(io, mcp_zon_path, zon);

    var eng = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng.deinit();
    var cancel = std.atomic.Value(bool).init(false);

    // 1. Turn 1 (first turn): receives instructions v1, NO notice!
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid);
    var rec: RecordLlm = .{ .gpa = gpa };
    defer rec.deinit();
    var col: NoticeCollector = .{ .gpa = gpa };
    defer col.deinit();

    var t1 = try eng.runTurn(gpa, sid, .{ .content = "Hello" }, rec.client(), col.sink(), &cancel);
    defer t1.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), col.count);

    // Verify client subscribed to the resource URI on connect.
    const sub_txt = try std.Io.Dir.cwd().readFileAlloc(io, sub_log, gpa, .limited(16 * 1024));
    defer gpa.free(sub_txt);
    try std.testing.expect(std.mem.find(u8, sub_txt, "docs://entry/engineering-principles") != null);

    // 2. Entry changes TWICE between Turn 1 and Turn 2 (t1 -> t2 -> t3): must produce ONE notice line!
    try writeTextFile(io, inst_file, "Essential doc v2");
    try writeTextFile(
        io,
        res_file,
        "[{\"uri\":\"docs://entry/engineering-principles\",\"name\":\"engineering-principles\",\"title\":\"Engineering principles\",\"annotations\":{\"lastModified\":\"2026-12-29T11:00:00Z\"}}]",
    );
    try pushNotificationAndWait(io, gpa, push_file, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"uri\":\"docs://entry/engineering-principles\"}}");

    try writeTextFile(io, inst_file, "Essential doc v3");
    try writeTextFile(
        io,
        res_file,
        "[{\"uri\":\"docs://entry/engineering-principles\",\"name\":\"engineering-principles\",\"title\":\"Engineering principles\",\"annotations\":{\"lastModified\":\"2026-12-29T12:00:00Z\"}}]",
    );
    try pushNotificationAndWait(io, gpa, push_file, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"uri\":\"docs://entry/engineering-principles\"}}");

    var t2 = try eng.runTurn(gpa, sid, .{ .content = "Second message" }, rec.client(), col.sink(), &cancel);
    defer t2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), col.count);
    try std.testing.expectEqualStrings("mcp_changed", col.last_notice.?);
    try std.testing.expectEqualStrings("docs", col.last_server.?);
    try std.testing.expectEqual(@as(usize, 1), col.last_entries_len);
    try std.testing.expectEqualStrings(
        "[MCP:docs] Changed since this conversation began: \"Engineering principles\" (engineering-principles). The version above is the old one; read it again only if it matters here.",
        col.last_text.?,
    );
    try std.testing.expect(std.mem.find(u8, col.last_text.?, "SECRET_CONTENT") == null);

    // Byte-for-byte prefix check: everything sent on Turn 1 (tools + messages) is an exact prefix of Turn 2!
    const b1 = rec.bodies.items[0];
    const b2 = rec.bodies.items[1];
    try std.testing.expect(std.mem.startsWith(u8, b2, b1[0 .. b1.len - 2]));

    // 3. Turn 3 with NO new change -> NO second notice!
    var t3 = try eng.runTurn(gpa, sid, .{ .content = "Third message" }, rec.client(), col.sink(), &cancel);
    defer t3.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), col.count);

    // 4. Entry changes AGAIN (t3 -> t4) -> ONE NEW notice!
    try writeTextFile(
        io,
        res_file,
        "[{\"uri\":\"docs://entry/engineering-principles\",\"name\":\"engineering-principles\",\"title\":\"Engineering principles\",\"annotations\":{\"lastModified\":\"2026-12-29T13:00:00Z\"}}]",
    );
    try pushNotificationAndWait(io, gpa, push_file, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"uri\":\"docs://entry/engineering-principles\"}}");
    var t4 = try eng.runTurn(gpa, sid, .{ .content = "Fourth message" }, rec.client(), col.sink(), &cancel);
    defer t4.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), col.count);

    // 5. Entry is REMOVED (no longer essential) via list_changed -> ONE notice naming removal!
    try writeTextFile(io, res_file, "[]");
    try pushNotificationAndWait(io, gpa, push_file, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/list_changed\"}");
    var t5 = try eng.runTurn(gpa, sid, .{ .content = "Fifth message" }, rec.client(), col.sink(), &cancel);
    defer t5.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), col.count);
    try std.testing.expect(std.mem.find(u8, col.last_text.?, "Removed or no longer essential") != null);
    try std.testing.expect(std.mem.find(u8, col.last_text.?, "Engineering principles") != null);

    // Turn 6 with empty list still empty -> NO repeat removal notice!
    var t6 = try eng.runTurn(gpa, sid, .{ .content = "Sixth message" }, rec.client(), col.sink(), &cancel);
    defer t6.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), col.count);

    // 6. New thread created after notifications -> server restarts and gets fresh instructions v3, ZERO notices!
    const sid_new = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid_new);
    var rec_new: RecordLlm = .{ .gpa = gpa };
    defer rec_new.deinit();
    var col_new: NoticeCollector = .{ .gpa = gpa };
    defer col_new.deinit();
    var tn = try eng.runTurn(gpa, sid_new, .{ .content = "Brand new" }, rec_new.client(), col_new.sink(), &cancel);
    defer tn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), col_new.count);
    try std.testing.expect(std.mem.find(u8, rec_new.bodies.items[0], "Essential doc v3") != null);
}

test "#110: notice arrives once after tau restart; suppressed on compacted thread, no-tools thread, and no-instructions thread" {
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

    const inst_file = try gpa.print("{s}/inst.txt", .{root_path});
    defer gpa.free(inst_file);
    const res_file = try gpa.print("{s}/res.json", .{root_path});
    defer gpa.free(res_file);
    const push_file = try gpa.print("{s}/push.json", .{root_path});
    defer gpa.free(push_file);
    const sub_log = try gpa.print("{s}/sub.log", .{root_path});
    defer gpa.free(sub_log);
    const srv_sh = try gpa.print("{s}/docs_mcp.sh", .{root_path});
    defer gpa.free(srv_sh);

    try writeTextFile(io, inst_file, "Guide v1");
    try writeTextFile(
        io,
        res_file,
        "[{\"uri\":\"docs://entry/guide\",\"name\":\"guide\",\"title\":\"Style guide\",\"annotations\":{\"lastModified\":\"2026-12-29T10:00:00Z\"}}]",
    );
    const script = try buildSubscribingServerScript(gpa, inst_file, res_file, push_file, sub_log);
    defer gpa.free(script);
    try writeTextFile(io, srv_sh, script);

    const mcp_zon_path = try gpa.print("{s}/mcp.zon", .{tau_dir});
    defer gpa.free(mcp_zon_path);
    const zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "docs", .exec = .{{ "/bin/sh", "{s}" }}, .mode = .direct, .scope = .global }},
        \\    }},
        \\}}
        \\
    , .{srv_sh});
    defer gpa.free(zon);
    try writeTextFile(io, mcp_zon_path, zon);

    var cancel = std.atomic.Value(bool).init(false);

    // Phase 1: Start tau (Engine 1) and run Turn 1 on three sessions:
    // - sid_restart: normal session (will survive restart and see change)
    // - sid_compact: will compact after change (must NOT emit notice after compact)
    // - sid_notools: runs with allowed_tools=["read"] (must NOT emit notice)
    var sid_restart: []u8 = undefined;
    var sid_compact: []u8 = undefined;
    var sid_notools: []u8 = undefined;
    var sid_noinst: []u8 = undefined;
    {
        var eng1 = try core.Engine.init(gpa, io, sessions_dir, null);
        defer eng1.deinit();

        sid_restart = try eng1.store.createSession(root_path, "qwen4-35b-a3b", "Sys");
        errdefer gpa.free(sid_restart);
        sid_compact = try eng1.store.createSession(root_path, "qwen4-35b-a3b", "Sys");
        errdefer gpa.free(sid_compact);
        sid_notools = try eng1.store.createSession(root_path, "qwen4-35b-a3b", "Sys");
        errdefer gpa.free(sid_notools);

        var rec1: RecordLlm = .{ .gpa = gpa };
        defer rec1.deinit();
        var o1 = try eng1.runTurn(gpa, sid_restart, .{ .content = "hi 1" }, rec1.client(), null, &cancel);
        o1.deinit(gpa);
        var o2 = try eng1.runTurn(gpa, sid_compact, .{ .content = "hi 2" }, rec1.client(), null, &cancel);
        o2.deinit(gpa);
        var o3 = try eng1.runTurn(gpa, sid_notools, .{ .content = "hi 3", .allowed_tools = &.{"read"} }, rec1.client(), null, &cancel);
        o3.deinit(gpa);

        // Create a session whose initial turn had empty instructions (no snapshot recorded).
        sid_noinst = try eng1.store.createSession(root_path, "qwen4-35b-a3b", "Sys");
        errdefer gpa.free(sid_noinst);
        const u_id = try eng1.store.appendNode(sid_noinst, .{ .id = "", .kind = .user, .content = "manual" });
        gpa.free(u_id);
        const a_id = try eng1.store.appendNode(sid_noinst, .{ .id = "", .kind = .assistant, .content = "reply" });
        gpa.free(a_id);
    }
    defer gpa.free(sid_restart);
    defer gpa.free(sid_compact);
    defer gpa.free(sid_notools);
    defer gpa.free(sid_noinst);

    // Essential entry changes while tau is stopped!
    try writeTextFile(io, inst_file, "Guide v2");
    try writeTextFile(
        io,
        res_file,
        "[{\"uri\":\"docs://entry/guide\",\"name\":\"guide\",\"title\":\"Style guide\",\"annotations\":{\"lastModified\":\"2026-12-29T15:00:00Z\"}}]",
    );

    // Phase 2: Restart tau (brand new Engine 2 over same sessions_dir).
    var eng2 = try core.Engine.init(gpa, io, sessions_dir, null);
    defer eng2.deinit();

    // 1. sid_restart: notice MUST arrive ONCE on Turn 2, NOT on Turn 3!
    var rec2: RecordLlm = .{ .gpa = gpa };
    defer rec2.deinit();
    var col2: NoticeCollector = .{ .gpa = gpa };
    defer col2.deinit();
    var r2 = try eng2.runTurn(gpa, sid_restart, .{ .content = "after restart" }, rec2.client(), col2.sink(), &cancel);
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), col2.count);
    try std.testing.expect(std.mem.find(u8, col2.last_text.?, "\"Style guide\" (guide)") != null);

    var r3 = try eng2.runTurn(gpa, sid_restart, .{ .content = "next after notice" }, rec2.client(), col2.sink(), &cancel);
    defer r3.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), col2.count);

    var br_restart = try eng2.store.linearizeHead(sid_restart);
    defer br_restart.deinit();
    try std.testing.expectEqual(@as(usize, 1), countMcpNoticeNodes(br_restart.nodes));

    // 2. sid_compact: compacting refreshes instructions v2 + fresh snapshot -> next turn emits NO notice!
    var cmp = try eng2.runCompact(gpa, sid_compact, .{}, rec2.client(), &cancel);
    defer cmp.deinit(gpa);
    var col_cmp: NoticeCollector = .{ .gpa = gpa };
    defer col_cmp.deinit();
    var rc = try eng2.runTurn(gpa, sid_compact, .{ .content = "after compact" }, rec2.client(), col_cmp.sink(), &cancel);
    defer rc.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), col_cmp.count);

    // 3. sid_notools: thread may not use docs' tools -> NO notice!
    var col_nt: NoticeCollector = .{ .gpa = gpa };
    defer col_nt.deinit();
    var rnt = try eng2.runTurn(gpa, sid_notools, .{ .content = "still no tools", .allowed_tools = &.{"read"} }, rec2.client(), col_nt.sink(), &cancel);
    defer rnt.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), col_nt.count);

    // 4. sid_noinst: thread never had docs' instructions -> NO notice!
    var col_ni: NoticeCollector = .{ .gpa = gpa };
    defer col_ni.deinit();
    var rni = try eng2.runTurn(gpa, sid_noinst, .{ .content = "no instructions" }, rec2.client(), col_ni.sink(), &cancel);
    defer rni.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), col_ni.count);
}
