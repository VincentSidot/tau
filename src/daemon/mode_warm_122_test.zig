//! Deterministic daemon unit tests for `#122` & `#125` (ahead-of-time mode prefix warming,
//! exact JSON prefix parity across every mode & Imagine — public and private, with MCP —
//! live cache residency / restart re-warm, Imagine `last_target`, default-off auto-warm,
//! immediate preemption) and `#123` (`thinking_budget_tokens` forwarding on `POST /complete`).

const std = @import("std");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

const WarmCaptureLlm = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    warm_calls: u32 = 0,
    real_calls: u32 = 0,
    load_calls: u32 = 0,
    evictions: u32 = 0,
    cancels: u32 = 0,
    warm_delay_ms: u64 = 0,
    warm_started: std.atomic.Value(bool) = .init(false),
    warm_was_cancelled: std.atomic.Value(bool) = .init(false),
    /// Simulated Neutrino cache residency: when `false`, `checkCacheNamespace` reports evicted/restarted.
    cache_resident: std.atomic.Value(bool) = .init(true),
    last_warm_has_user_node: bool = false,
    last_warm_max_tokens: u32 = 0,
    last_warm_no_disk_cache: bool = false,
    last_warm_system: ?[]u8 = null,
    last_warm_json: ?[]u8 = null,
    last_real_json: ?[]u8 = null,
    last_complete_thinking_budget: ?u32 = null,
    warmed_prefixes: std.ArrayList([]u8) = .empty,

    fn deinit(self: *WarmCaptureLlm) void {
        if (self.last_warm_system) |s| self.gpa.free(s);
        if (self.last_warm_json) |s| self.gpa.free(s);
        if (self.last_real_json) |s| self.gpa.free(s);
        for (self.warmed_prefixes.items) |p| self.gpa.free(p);
        self.warmed_prefixes.deinit(self.gpa);
    }

    fn client(self: *WarmCaptureLlm) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStream,
            .evictNamespaceFn = evictNamespace,
            .checkCacheNamespaceFn = checkCacheNamespace,
            .cancelRequestFn = cancelRequest,
            .loadModelFn = loadModel,
        };
    }

    fn loadModel(raw: *anyopaque, _: Allocator, _: []const u8) llm.Error!void {
        const self: *WarmCaptureLlm = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.load_calls += 1;
        self.mu.unlock(self.io);
    }

    fn evictNamespace(raw: *anyopaque, _: Allocator, _: []const u8) bool {
        const self: *WarmCaptureLlm = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.evictions += 1;
        self.mu.unlock(self.io);
        return true;
    }

    fn checkCacheNamespace(raw: *anyopaque, _: Allocator, _: []const u8) ?bool {
        const self: *WarmCaptureLlm = @ptrCast(@alignCast(raw));
        return self.cache_resident.load(.acquire);
    }

    fn cancelRequest(raw: *anyopaque, _: ?[]const u8) bool {
        const self: *WarmCaptureLlm = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.cancels += 1;
        self.mu.unlock(self.io);
        return true;
    }

    fn completeStream(
        raw: *anyopaque,
        a: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *WarmCaptureLlm = @ptrCast(@alignCast(raw));
        const is_pin = if (req.cache_policy) |cp| std.mem.eql(u8, cp, "pin") else false;

        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(self.gpa);
        try llm.encode.encodeChatRequestBody(self.gpa, &encoded, req);

        if (is_pin) {
            self.warm_started.store(true, .release);
            var has_user = false;
            var sys_txt: []const u8 = "";
            for (req.nodes) |nd| {
                if (nd.kind == .user) has_user = true;
                if (nd.kind == .system and sys_txt.len == 0) sys_txt = nd.content orelse "";
            }

            self.mu.lockUncancelable(self.io);
            self.warm_calls += 1;
            self.last_warm_has_user_node = has_user;
            self.last_warm_max_tokens = req.max_tokens;
            self.last_warm_no_disk_cache = req.no_disk_cache;
            if (self.last_warm_system) |old| self.gpa.free(old);
            self.last_warm_system = try self.gpa.dupe(u8, sys_txt);
            if (self.last_warm_json) |old| self.gpa.free(old);
            self.last_warm_json = try self.gpa.dupe(u8, encoded.items);
            self.mu.unlock(self.io);

            if (self.warm_delay_ms > 0) {
                var elapsed: u64 = 0;
                while (elapsed < self.warm_delay_ms) : (elapsed += 5) {
                    if (cancel_flag.load(.acquire)) {
                        self.warm_was_cancelled.store(true, .release);
                        return error.Cancelled;
                    }
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
            }
            if (cancel_flag.load(.acquire)) {
                self.warm_was_cancelled.store(true, .release);
                return error.Cancelled;
            }

            self.mu.lockUncancelable(self.io);
            try self.warmed_prefixes.append(self.gpa, try self.gpa.dupe(u8, sys_txt));
            self.mu.unlock(self.io);

            return .{
                .content = try a.dupe(u8, ""),
                .reasoning = try a.dupe(u8, ""),
                .tool_calls = &.{},
                .prompt_tokens = 256,
                .completion_tokens = 1,
                .cached_tokens = 0,
                .stop_reason = .max_tokens,
            };
        }

        var cached: u32 = 0;
        self.mu.lockUncancelable(self.io);
        self.real_calls += 1;
        self.last_complete_thinking_budget = req.thinking_budget_tokens;
        if (self.last_real_json) |old| self.gpa.free(old);
        self.last_real_json = try self.gpa.dupe(u8, encoded.items);
        for (req.nodes) |nd| {
            if (nd.kind == .system) {
                const c0 = nd.content orelse "";
                for (self.warmed_prefixes.items) |wp| {
                    if (std.mem.startsWith(u8, c0, wp)) {
                        cached = 256;
                        break;
                    }
                }
                break;
            }
        }
        self.mu.unlock(self.io);

        if (sink) |s| s.onContent("hello");
        return .{
            .content = try a.dupe(u8, "hello"),
            .reasoning = try a.dupe(u8, ""),
            .tool_calls = &.{},
            .prompt_tokens = 300,
            .completion_tokens = 5,
            .cached_tokens = cached,
            .stop_reason = .eos,
        };
    }
};

fn assertWarmMatchesFirstTurnJson(gpa: Allocator, warm_json: []const u8, turn_json: []const u8) !void {
    var pw = try std.json.parseFromSlice(std.json.Value, gpa, warm_json, .{});
    defer pw.deinit();
    var pt = try std.json.parseFromSlice(std.json.Value, gpa, turn_json, .{});
    defer pt.deinit();
    const wo = pw.value.object;
    const to = pt.value.object;

    // 1. Exact same `tools` array (same names, descriptions, parameters, same order).
    const wt_json = if (wo.get("tools")) |v| try std.json.Stringify.valueAlloc(gpa, v, .{}) else try gpa.dupe(u8, "null");
    defer gpa.free(wt_json);
    const tt_json = if (to.get("tools")) |v| try std.json.Stringify.valueAlloc(gpa, v, .{}) else try gpa.dupe(u8, "null");
    defer gpa.free(tt_json);
    try testing.expectEqualStrings(tt_json, wt_json);

    // 2. Exact same `tool_mode`, `allowed_tools`, `reasoning_effort`, and `no_disk_cache`.
    for ([_][]const u8{ "tool_mode", "allowed_tools", "reasoning_effort", "no_disk_cache" }) |field| {
        const wv = if (wo.get(field)) |v| try std.json.Stringify.valueAlloc(gpa, v, .{}) else try gpa.dupe(u8, "null");
        defer gpa.free(wv);
        const tv = if (to.get(field)) |v| try std.json.Stringify.valueAlloc(gpa, v, .{}) else try gpa.dupe(u8, "null");
        defer gpa.free(tv);
        try testing.expectEqualStrings(tv, wv);
    }

    // 3. `warm.messages` is the EXACT prefix of `turn.messages` (same system messages in order,
    //    and zero user messages in warm).
    const w_msgs = wo.get("messages").?.array.items;
    const t_msgs = to.get("messages").?.array.items;
    try testing.expect(w_msgs.len > 0);
    try testing.expectEqual(w_msgs.len + 1, t_msgs.len);
    for (w_msgs, 0..) |wm, i| {
        const wm_str = try std.json.Stringify.valueAlloc(gpa, wm, .{});
        defer gpa.free(wm_str);
        const tm_str = try std.json.Stringify.valueAlloc(gpa, t_msgs[i], .{});
        defer gpa.free(tm_str);
        try testing.expectEqualStrings(tm_str, wm_str);
    }
}

test "daemon #122 + #123 + #125: mode warm pins rules once, detects neutrino restart/eviction, remembers Imagine, preempts real requests, and forwards thinking_budget_tokens" {
    const gpa = testing.allocator;
    const io = testing.io;

    var cap: WarmCaptureLlm = .{ .gpa = gpa, .io = io };
    defer cap.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{tmp_abs});
    defer gpa.free(cfg_dir);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .default_model = "mock-nemochonk",
        .llm_override = cap.client(),
    });
    defer d.deinit();

    // `#125.4`: auto-warm after model load is OFF by default until neutrino #204 lands.
    try testing.expect(!d.isAutoWarmEnabled());

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            while (!self.d.stop_flag.load(.acquire)) {
                if (!self.d.serveOne()) break;
            }
        }
    };
    const d_th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    defer {
        d.requestStop();
        d_th.join();
    }

    // 1. No model loaded -> `skipped_no_model` and NEVER loads a model.
    {
        const r = try test_http.postJson(gpa, io, ua, "/modes/chat/warm", "{}");
        defer gpa.free(r);
        try testing.expect(std.mem.find(u8, r, "\"status\":\"skipped_no_model\"") != null);
        try testing.expectEqual(@as(u32, 0), cap.load_calls);
        try testing.expectEqual(@as(u32, 0), cap.warm_calls);
    }

    // 2. Warm custom mode -> pin + max_tokens=1 + no user node; 2nd warm -> `already_warm` when resident;
    //    when Neutrino evicts/restarts (`cache_resident = false`) -> re-reads (`queued`)!
    d.setActiveModel("mock-nemochonk");
    {
        const put1 = try test_http.request(
            gpa,
            io,
            ua,
            "PUT",
            "/modes/studio-test",
            "application/json",
            "{\"description\":\"Test\",\"system_prompt\":\"Rule v1 for studio-test\"}",
        );
        defer gpa.free(put1);
        try testing.expect(std.mem.find(u8, put1, "200 OK") != null);

        const w1 = try test_http.postJson(gpa, io, ua, "/modes/studio-test/warm", "{}");
        defer gpa.free(w1);
        try testing.expect(std.mem.find(u8, w1, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);
        try testing.expectEqual(@as(u32, 1), cap.warm_calls);
        try testing.expectEqual(@as(u32, 1), cap.last_warm_max_tokens);
        try testing.expect(!cap.last_warm_has_user_node);

        // Resident in Neutrino -> `already_warm`.
        const w2 = try test_http.postJson(gpa, io, ua, "/modes/studio-test/warm", "{}");
        defer gpa.free(w2);
        try testing.expect(std.mem.find(u8, w2, "\"status\":\"already_warm\"") != null);
        try testing.expectEqual(@as(u32, 1), cap.warm_calls);

        // Simulated Neutrino restart/eviction -> NOT `already_warm`, reads again (`#125.2`)!
        cap.cache_resident.store(false, .release);
        const w_evicted = try test_http.postJson(gpa, io, ua, "/modes/studio-test/warm", "{}");
        defer gpa.free(w_evicted);
        try testing.expect(std.mem.find(u8, w_evicted, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);
        try testing.expectEqual(@as(u32, 2), cap.warm_calls);
        cap.cache_resident.store(true, .release);
    }

    // 3. New thread in that mode gets `cached_tokens` covering the warmed rules.
    {
        const cs = try test_http.postJson(gpa, io, ua, "/sessions", "{\"mode\":\"studio-test\"}");
        defer gpa.free(cs);
        const body_sep = std.mem.find(u8, cs, "\r\n\r\n").?;
        const s_parsed = try std.json.parseFromSlice(struct { id: []const u8 }, gpa, cs[body_sep + 4 ..], .{ .ignore_unknown_fields = true });
        defer s_parsed.deinit();

        const tpath = try gpa.print("/sessions/{s}/turns", .{s_parsed.value.id});
        defer gpa.free(tpath);
        const turn_resp = try test_http.postJson(gpa, io, ua, tpath, "{\"content\":\"hi\"}");
        defer gpa.free(turn_resp);
        try testing.expect(std.mem.find(u8, turn_resp, "\"cached_tokens\":256") != null);
    }

    // 4. Editing mode evicts old namespace and re-reads updated rules.
    {
        const put2 = try test_http.request(
            gpa,
            io,
            ua,
            "PUT",
            "/modes/studio-test",
            "application/json",
            "{\"description\":\"Test\",\"system_prompt\":\"Rule v2 UPDATED\"}",
        );
        defer gpa.free(put2);
        try testing.expect(cap.evictions >= 1);

        const w3 = try test_http.postJson(gpa, io, ua, "/modes/studio-test/warm", "{}");
        defer gpa.free(w3);
        try testing.expect(std.mem.find(u8, w3, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);
        try testing.expectEqualStrings("Rule v2 UPDATED", cap.last_warm_system.?);
    }

    // 5. `#125.3`: `last_target` remembers Imagine (custom `system` + `client_tools`) for post-load warm.
    {
        const w_img = try test_http.postJson(
            gpa,
            io,
            ua,
            "/modes/imagine/warm",
            "{\"system\":\"IMAGINE RULES PREFIX\",\"client_tools\":[{\"name\":\"draw_pic\",\"description\":\"Draw\",\"parameters_json\":\"{\\\"type\\\":\\\"object\\\"}\"}]}",
        );
        defer gpa.free(w_img);
        try testing.expect(std.mem.find(u8, w_img, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);
        try testing.expectEqualStrings("IMAGINE RULES PREFIX", cap.last_warm_system.?);

        // Simulate model swap + triggerAfterModelLoad -> re-warms Imagine (not "chat")!
        d.warmer.invalidateAll(&d);
        d.setActiveModel("mock-nemochonk-v2");
        d.warmer.triggerAfterModelLoad(&d);
        d.warmer.joinWorker(io);
        try testing.expectEqualStrings("IMAGINE RULES PREFIX", cap.last_warm_system.?);
    }

    // 6. Real request during slow warm immediately preempts + `#123` forwards `thinking_budget_tokens`.
    {
        cap.warm_delay_ms = 2000;
        cap.warm_started.store(false, .release);
        cap.warm_was_cancelled.store(false, .release);

        const w_slow = try test_http.postJson(gpa, io, ua, "/modes/forge/warm", "{}");
        defer gpa.free(w_slow);
        try testing.expect(std.mem.find(u8, w_slow, "\"status\":\"queued\"") != null);

        var spin: u32 = 0;
        while (!cap.warm_started.load(.acquire) and spin < 200) : (spin += 1) {
            io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        try testing.expect(cap.warm_started.load(.acquire));

        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const comp_r = try test_http.postJson(gpa, io, ua, "/complete", "{\"prompt\":\"write prompt\",\"thinking_budget_tokens\":600}");
        defer gpa.free(comp_r);
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);

        try testing.expect(std.mem.find(u8, comp_r, "200 OK") != null);
        try testing.expect(elapsed_ms < 500);
        try testing.expectEqual(@as(?u32, 600), cap.last_complete_thinking_budget);

        d.warmer.joinWorker(io);
        try testing.expect(cap.warm_was_cancelled.load(.acquire));
        try testing.expect(cap.cancels >= 1);
    }
}

test "daemon #125: JSON read ahead is the exact start of the first turn for chat, web, writer, agent, forge, and Imagine (public & private, with MCP server)" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // Real minimal mock `kerr` MCP server (exposes `knowledge` + `propose` + essential `instructions`)
    // so both MCP tools AND MCP instructions are exercised on every mode, public and private!
    const mcp_sh = try gpa.print("{s}/mock_kerr.sh", .{tmp_abs});
    defer gpa.free(mcp_sh);
    {
        var f = try tmp.dir.createFile(io, "mock_kerr.sh", .{ .permissions = .fromMode(0o755) });
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\#!/bin/sh
            \\while IFS= read -r line; do
            \\  case "$line" in
            \\    *'"method":"initialize"'*)
            \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"kerr","version":"1"},"instructions":"Essential kerr knowledge rules."}}\n'
            \\      ;;
            \\    *'"method":"tools/list"'*)
            \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"knowledge","description":"Read kerr","inputSchema":{"type":"object","properties":{"q":{"type":"string"}}}},{"name":"propose","description":"Write kerr","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}}}]}}\n'
            \\      ;;
            \\  esac
            \\done
            \\
        );
    }

    const cfg_dir = try gpa.print("{s}/cfg", .{tmp_abs});
    defer gpa.free(cfg_dir);
    try tmp.dir.createDirPath(io, "cfg");
    {
        var mf = try tmp.dir.createFile(io, "cfg/mcp.zon", .{});
        defer mf.close(io);
        const mcp_zon = try gpa.print(
            ".{{\n    .servers = .{{\n        .{{ .name = \"kerr\", .exec = .{{ \"{s}\" }}, .scope = .global }},\n    }},\n}}\n",
            .{mcp_sh},
        );
        defer gpa.free(mcp_zon);
        try mf.writeStreamingAll(io, mcp_zon);
    }

    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    var cap: WarmCaptureLlm = .{ .gpa = gpa, .io = io };
    defer cap.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .default_model = "mock-nemochonk",
        .llm_override = cap.client(),
    });
    defer d.deinit();
    d.setActiveModel("mock-nemochonk");

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }

    // 1. Test every built-in mode (`chat`, `web`, `writer`, `agent`, `forge`) for BOTH public AND private!
    for ([_][]const u8{ "chat", "web", "writer", "agent", "forge" }) |mode_id| {
        for ([_]bool{ false, true }) |is_priv| {
            d.warmer.clearAllLocal(io);
            const warm_path = try gpa.print("/modes/{s}/warm", .{mode_id});
            defer gpa.free(warm_path);
            const warm_body = try gpa.print("{{\"cwd\":\"{s}\",\"private\":{}}}", .{ tmp_abs, is_priv });
            defer gpa.free(warm_body);

            const wr = try test_http.postJson(gpa, io, ua, warm_path, warm_body);
            defer gpa.free(wr);
            try testing.expect(std.mem.find(u8, wr, "\"status\":\"queued\"") != null);
            d.warmer.joinWorker(io);

            const sess_body = try gpa.print("{{\"cwd\":\"{s}\",\"mode\":\"{s}\",\"private\":{}}}", .{ tmp_abs, mode_id, is_priv });
            defer gpa.free(sess_body);
            const cs = try test_http.postJson(gpa, io, ua, "/sessions", sess_body);
            defer gpa.free(cs);
            try testing.expect(std.mem.find(u8, cs, "201 Created") != null);
            const sep = std.mem.find(u8, cs, "\r\n\r\n").?;
            const sp = try std.json.parseFromSlice(struct { id: []const u8 }, gpa, cs[sep + 4 ..], .{ .ignore_unknown_fields = true });
            defer sp.deinit();

            const tpath = try gpa.print("/sessions/{s}/turns", .{sp.value.id});
            defer gpa.free(tpath);
            const tr = try test_http.postJson(gpa, io, ua, tpath, "{\"content\":\"hello world\"}");
            defer gpa.free(tr);

            try assertWarmMatchesFirstTurnJson(gpa, cap.last_warm_json.?, cap.last_real_json.?);
        }
    }

    // 2. Test Imagine (custom `system` + `client_tools`) for BOTH public AND private, with MCP active!
    for ([_]bool{ false, true }) |is_priv| {
        d.warmer.clearAllLocal(io);
        const imagine_ct = "[{\"name\":\"generate_image\",\"description\":\"Draw\",\"parameters_json\":\"{\\\"type\\\":\\\"object\\\"}\"}]";
        const warm_body = try gpa.print(
            "{{\"cwd\":\"{s}\",\"private\":{},\"system\":\"IMAGINE CANONICAL RULES\",\"client_tools\":{s}}}",
            .{ tmp_abs, is_priv, imagine_ct },
        );
        defer gpa.free(warm_body);
        const wr = try test_http.postJson(gpa, io, ua, "/modes/imagine/warm", warm_body);
        defer gpa.free(wr);
        try testing.expect(std.mem.find(u8, wr, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);

        const sess_body = try gpa.print(
            "{{\"cwd\":\"{s}\",\"private\":{},\"system\":\"IMAGINE CANONICAL RULES\",\"client_tools\":{s}}}",
            .{ tmp_abs, is_priv, imagine_ct },
        );
        defer gpa.free(sess_body);
        const cs = try test_http.postJson(gpa, io, ua, "/sessions", sess_body);
        defer gpa.free(cs);
        try testing.expect(std.mem.find(u8, cs, "201 Created") != null);
        const sep = std.mem.find(u8, cs, "\r\n\r\n").?;
        const sp = try std.json.parseFromSlice(struct { id: []const u8 }, gpa, cs[sep + 4 ..], .{ .ignore_unknown_fields = true });
        defer sp.deinit();

        const tpath = try gpa.print("/sessions/{s}/turns", .{sp.value.id});
        defer gpa.free(tpath);
        const tr = try test_http.postJson(gpa, io, ua, tpath, "{\"content\":\"draw a red fox\"}");
        defer gpa.free(tr);

        // Verify Imagine warm included MCP tools + MCP instructions AND matches first turn 100%!
        try testing.expect(std.mem.find(u8, cap.last_warm_json.?, "mcp_kerr_knowledge") != null);
        try testing.expect(std.mem.find(u8, cap.last_warm_json.?, "Essential kerr knowledge rules.") != null);
        try assertWarmMatchesFirstTurnJson(gpa, cap.last_warm_json.?, cap.last_real_json.?);
    }
}
