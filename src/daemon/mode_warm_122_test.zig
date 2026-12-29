//! Deterministic daemon unit tests for `#122` (ahead-of-time mode prefix warming,
//! fingerprint deduplication, invalidation on mode edit, immediate preemption on real
//! request, private safety, never-load-model guard) and `#123` (`thinking_budget_tokens`
//! forwarding on `POST /complete`).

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
    /// When > 0, pin/warm requests sleep in 5 ms steps up to `warm_delay_ms` checking `cancel_flag`.
    warm_delay_ms: u64 = 0,
    warm_started: std.atomic.Value(bool) = .init(false),
    warm_was_cancelled: std.atomic.Value(bool) = .init(false),
    last_warm_has_user_node: bool = false,
    last_warm_max_tokens: u32 = 0,
    last_warm_no_disk_cache: bool = false,
    last_warm_system: ?[]u8 = null,
    last_warm_has_kerr_tool: bool = false,
    last_complete_thinking_budget: ?u32 = null,
    /// Simulated prefix cache: stores warmed position-0 system prompt strings so a real
    /// turn matching a warmed prefix reports `cached_tokens == system_tokens`.
    warmed_prefixes: std.ArrayList([]u8) = .empty,

    fn deinit(self: *WarmCaptureLlm) void {
        if (self.last_warm_system) |s| self.gpa.free(s);
        for (self.warmed_prefixes.items) |p| self.gpa.free(p);
        self.warmed_prefixes.deinit(self.gpa);
    }

    fn client(self: *WarmCaptureLlm) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStream,
            .evictNamespaceFn = evictNamespace,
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

        if (is_pin) {
            self.warm_started.store(true, .release);
            var has_user = false;
            var sys_txt: []const u8 = "";
            for (req.nodes) |nd| {
                if (nd.kind == .user) has_user = true;
                if (nd.kind == .system and sys_txt.len == 0) sys_txt = nd.content orelse "";
            }
            var has_kerr = false;
            for (req.tools) |t| {
                if (std.mem.startsWith(u8, t.name, "mcp_kerr_")) has_kerr = true;
            }

            self.mu.lockUncancelable(self.io);
            self.warm_calls += 1;
            self.last_warm_has_user_node = has_user;
            self.last_warm_max_tokens = req.max_tokens;
            self.last_warm_no_disk_cache = req.no_disk_cache;
            self.last_warm_has_kerr_tool = has_kerr;
            if (self.last_warm_system) |old| self.gpa.free(old);
            self.last_warm_system = try self.gpa.dupe(u8, sys_txt);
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

        // Real request (turn or /complete): check if the first `.system` node (skipping `.meta` n0)
        // matches a warmed prefix (mirroring `llm/encode.zig` which skips `.meta` nodes).
        var cached: u32 = 0;
        self.mu.lockUncancelable(self.io);
        self.real_calls += 1;
        self.last_complete_thinking_budget = req.thinking_budget_tokens;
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

test "daemon #122 + #123: mode warm pins rules once, serves cached prefix to new threads, re-warms on rule edit, strips personal data on private, preempts on real request, and forwards thinking_budget_tokens" {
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
        .auto_warm = false,
    });
    defer d.deinit();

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

    // 1. No model loaded -> POST /modes/chat/warm returns `skipped_no_model` and NEVER calls loadModel!
    {
        const r = try test_http.postJson(gpa, io, ua, "/modes/chat/warm", "{}");
        defer gpa.free(r);
        try testing.expect(std.mem.find(u8, r, "200 OK") != null);
        try testing.expect(std.mem.find(u8, r, "\"status\":\"skipped_no_model\"") != null);
        try testing.expectEqual(@as(u32, 0), cap.load_calls);
        try testing.expectEqual(@as(u32, 0), cap.warm_calls);
    }

    // 2. Mark model loaded -> create custom mode, warm it once, verify pin + max_tokens=1 + no user node.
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
        try testing.expectEqualStrings("Rule v1 for studio-test", cap.last_warm_system.?);

        // Second warm with identical rules -> `already_warm`, 0 extra LLM calls!
        const w2 = try test_http.postJson(gpa, io, ua, "/modes/studio-test/warm", "{}");
        defer gpa.free(w2);
        try testing.expect(std.mem.find(u8, w2, "\"status\":\"already_warm\"") != null);
        try testing.expectEqual(@as(u32, 1), cap.warm_calls);
    }

    // 3. New thread in that mode gets `cached_tokens` covering the warmed rules!
    {
        const cs = try test_http.postJson(gpa, io, ua, "/sessions", "{\"mode\":\"studio-test\"}");
        defer gpa.free(cs);
        try testing.expect(std.mem.find(u8, cs, "201 Created") != null);
        const body_sep = std.mem.find(u8, cs, "\r\n\r\n").?;
        const s_parsed = try std.json.parseFromSlice(struct { id: []const u8 }, gpa, cs[body_sep + 4 ..], .{ .ignore_unknown_fields = true });
        defer s_parsed.deinit();

        const tpath = try gpa.print("/sessions/{s}/turns", .{s_parsed.value.id});
        defer gpa.free(tpath);
        const turn_resp = try test_http.postJson(gpa, io, ua, tpath, "{\"content\":\"hi\"}");
        defer gpa.free(turn_resp);
        try testing.expect(std.mem.find(u8, turn_resp, "\"cached_tokens\":256") != null);
    }

    // 4. Editing the mode invalidates and evicts the old namespace; next warm re-reads the updated rules!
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
        try testing.expect(std.mem.find(u8, put2, "200 OK") != null);
        try testing.expect(cap.evictions >= 1);

        const w3 = try test_http.postJson(gpa, io, ua, "/modes/studio-test/warm", "{}");
        defer gpa.free(w3);
        try testing.expect(std.mem.find(u8, w3, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);
        try testing.expectEqual(@as(u32, 2), cap.warm_calls);
        try testing.expectEqualStrings("Rule v2 UPDATED", cap.last_warm_system.?);
    }

    // 5. Private warm sets `no_disk_cache = true` and excludes any personal/kerr tools.
    {
        const wp = try test_http.postJson(gpa, io, ua, "/modes/chat/warm", "{\"private\":true}");
        defer gpa.free(wp);
        try testing.expect(std.mem.find(u8, wp, "\"status\":\"queued\"") != null);
        d.warmer.joinWorker(io);
        try testing.expect(cap.last_warm_no_disk_cache);
        try testing.expect(!cap.last_warm_has_kerr_tool);
    }

    // 6. Real request arriving during a slow warm immediately preempts the warm (no delay!) +
    //    `#123`: `POST /complete` forwards `thinking_budget_tokens: 600`.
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
