//! Deterministic unit tests for `#26`: 3-scope permissions, `/void/self/permissions`,
//! `POST /v1/judge` (`neutrino#141`), `guard=ask|auto|strict`, AFK structured refusal,
//! interactive `approval_required` + `PendingApprovals` (`allow_session`, `deny + reason`),
//! 1-max escalation cap, and `human_only` enforcement.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");
const judge = core.judge_mod;

test "bash elevation #26: guard=auto judge ALLOW, DENY + 1-max escalation, strict, AFK, and human_only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, root_path);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
    defer gpa.free(sid);

    var cancel = std.atomic.Value(bool).init(false);

    // 1. guard=auto + judge ALLOW -> executes command under elevated policy.
    try eng.perms.updateSettings(sid, root_path, false, .auto, null, null, false);
    var mock_allow: llm.MockClient = .{
        .replies = &.{},
        .judge_response_json = "{\"verdict\":\"ALLOW\",\"confidence\":0.91,\"reason\":\"benign echo\",\"human_only\":false,\"obfuscated\":false}",
    };
    var r_ok = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "print hello",
        "{\"cmd\":\"echo ok_elev\",\"elevation\":{\"need\":[\"net:example.com\"],\"reason\":\"test\"}}",
        mock_allow.client(),
        null,
        &cancel,
        .{},
    );
    defer r_ok.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ok.exit_code);
    try std.testing.expect(std.mem.find(u8, r_ok.output, "ok_elev") != null);
    try std.testing.expectEqual(@as(u32, 1), mock_allow.judge_calls_seen.load(.acquire));

    // 2. guard=auto + judge DENY -> structured :judge refusal.
    var mock_deny: llm.MockClient = .{
        .replies = &.{},
        .judge_response_json = "{\"verdict\":\"DENY\",\"confidence\":0.94,\"reason\":\"suspicious upload\",\"human_only\":false,\"obfuscated\":false}",
    };
    var r_deny = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "test",
        "{\"cmd\":\"echo nope\",\"elevation\":{\"need\":[\"net:bad.test\"],\"reason\":\"test\"}}",
        mock_deny.client(),
        null,
        &cancel,
        .{},
    );
    defer r_deny.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 126), r_deny.exit_code);
    try std.testing.expect(std.mem.find(u8, r_deny.output, "denied by :judge") != null);
    try std.testing.expect(std.mem.find(u8, r_deny.output, "suspicious upload") != null);

    // 3. AFK mode -> structured :afk refusal (including human_only sandbox:off in auto mode).
    try eng.perms.updateSettings(sid, root_path, true, .auto, null, null, false);
    var r_afk = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "test",
        "{\"cmd\":\"echo off\",\"elevation\":{\"need\":[\"sandbox:off\"],\"reason\":\"debug\"}}",
        mock_allow.client(),
        null,
        &cancel,
        .{},
    );
    defer r_afk.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 126), r_afk.exit_code);
    try std.testing.expect(std.mem.find(u8, r_afk.output, "denied by :afk") != null);
    // Judge must NOT be called for human_only capabilities!
    try std.testing.expectEqual(@as(u32, 1), mock_allow.judge_calls_seen.load(.acquire));

    // 4. guard=strict -> structured :policy refusal.
    try eng.perms.updateSettings(sid, root_path, false, .strict, null, null, false);
    var r_strict = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "test",
        "{\"cmd\":\"echo st\",\"elevation\":{\"need\":[\"net\"],\"reason\":\"fetch\"}}",
        mock_allow.client(),
        null,
        &cancel,
        .{},
    );
    defer r_strict.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 126), r_strict.exit_code);
    try std.testing.expect(std.mem.find(u8, r_strict.output, "denied by :policy") != null);
}

test "bash elevation #26: interactive approval_required SSE -> allow_session & deny with user reason" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, root_path);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
    defer gpa.free(sid);
    try eng.perms.updateSettings(sid, root_path, false, .ask, null, null, false);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var cancel = std.atomic.Value(bool).init(false);

    // Responder sink that immediately resolves the approval_required event asynchronously!
    const AutoResolver = struct {
        eng: *core.Engine,
        decision: judge.ApprovalDecision,
        reason: ?[]const u8,
        seen: bool = false,

        fn emit(raw: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (ev.type == .approval_required) {
                self.seen = true;
                if (ev.approval_id) |aid| {
                    _ = self.eng.approvals.resolve(aid, self.decision, self.reason) catch {};
                }
            }
        }
    };

    // A. User denies with explicit context reason -> model receives `:user: <reason>`.
    var deny_ctx: AutoResolver = .{ .eng = &eng, .decision = .deny, .reason = "use local vendor mirror instead" };
    const deny_sink: core.EventSink = .{ .ctx = &deny_ctx, .emitFn = AutoResolver.emit };
    var r_deny = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "build",
        "{\"cmd\":\"echo hi\",\"elevation\":{\"need\":[\"net:crates.io\"],\"reason\":\"download\"}}",
        mock.client(),
        deny_sink,
        &cancel,
        .{},
    );
    defer r_deny.deinit(gpa);
    try std.testing.expect(deny_ctx.seen);
    try std.testing.expectEqual(@as(i32, 126), r_deny.exit_code);
    try std.testing.expect(std.mem.find(u8, r_deny.output, "denied by :user: use local vendor mirror instead") != null);

    // B. User approves for session -> executes AND syncs /void/self/permissions!
    var allow_ctx: AutoResolver = .{ .eng = &eng, .decision = .allow_session, .reason = null };
    const allow_sink: core.EventSink = .{ .ctx = &allow_ctx, .emitFn = AutoResolver.emit };
    var r_allow = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "build",
        "{\"cmd\":\"echo granted_ok\",\"elevation\":{\"need\":[\"net:ziglang.org\"],\"reason\":\"fetch zig\"}}",
        mock.client(),
        allow_sink,
        &cancel,
        .{},
    );
    defer r_allow.deinit(gpa);
    try std.testing.expect(allow_ctx.seen);
    try std.testing.expectEqual(@as(i32, 0), r_allow.exit_code);
    try std.testing.expect(std.mem.find(u8, r_allow.output, "granted_ok") != null);

    const vfs = try eng.workspaces.getOrCreate(sid);
    const perm_ro = try vfs.readAlloc("main", "/void/self/permissions", null, null, 0);
    defer gpa.free(perm_ro);
    try std.testing.expect(std.mem.find(u8, perm_ro, "net:ziglang.org") != null);
}

test "file_guard #26: confines host read/edit to workspace and protects control-plane" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, root_path);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
    defer gpa.free(sid);
    try eng.perms.updateSettings(sid, root_path, true, .ask, null, null, false);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var cancel = std.atomic.Value(bool).init(false);

    // 1. Inside workspace -> allowed (`null`).
    const ok_in = try core.file_guard_mod.checkHostFileAccess(&eng, gpa, sid, root_path, "read", "read", "{\"path\":\"foo.zig\"}", mock.client(), null, &cancel, .{});
    try std.testing.expect(ok_in == null);

    // 2. System RO path on read -> allowed (`null`).
    const ok_sys = try core.file_guard_mod.checkHostFileAccess(&eng, gpa, sid, root_path, "read", "read", "{\"path\":\"/etc/os-release\"}", mock.client(), null, &cancel, .{});
    try std.testing.expect(ok_sys == null);

    // 3. Control-plane edit -> hard denied by :policy.
    var deny_cp = (try core.file_guard_mod.checkHostFileAccess(&eng, gpa, sid, root_path, "edit", "edit", "{\"path\":\".tau/permissions.zon\"}", mock.client(), null, &cancel, .{})).?;
    defer deny_cp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 126), deny_cp.exit_code);
    try std.testing.expect(std.mem.find(u8, deny_cp.output, "denied by :policy") != null);

    // 4. Personal home file outside workspace under AFK -> denied by :afk.
    var deny_home = (try core.file_guard_mod.checkHostFileAccess(&eng, gpa, sid, root_path, "read", "read", "{\"path\":\"/home/vsidot/.zshrc\"}", mock.client(), null, &cancel, .{})).?;
    defer deny_home.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 126), deny_home.exit_code);
    try std.testing.expect(std.mem.find(u8, deny_home.output, "denied by :afk") != null);

    // 5. guard=disabled bypasses checks & emits append-only transition notices on disabled <-> active.
    try eng.perms.updateSettings(sid, root_path, null, .disabled, null, null, false);
    const ok_dis = try core.file_guard_mod.checkHostFileAccess(&eng, gpa, sid, root_path, "edit", "edit", "{\"path\":\".tau/permissions.zon\"}", mock.client(), null, &cancel, .{});
    try std.testing.expect(ok_dis == null);

    const n_on = (try eng.perms.consumeGuardTransitionNoticeAlloc(gpa, sid, root_path)).?;
    defer gpa.free(n_on);
    try std.testing.expect(std.mem.find(u8, n_on, "DISABLED") != null);
    // Second call with unchanged state returns null (zero noise).
    try std.testing.expect((try eng.perms.consumeGuardTransitionNoticeAlloc(gpa, sid, root_path)) == null);

    // Re-enabling guard emits RE-ENABLED notice once.
    try eng.perms.updateSettings(sid, root_path, null, .ask, null, null, false);
    const n_off = (try eng.perms.consumeGuardTransitionNoticeAlloc(gpa, sid, root_path)).?;
    defer gpa.free(n_off);
    try std.testing.expect(std.mem.find(u8, n_off, "RE-ENABLED") != null);

    // 6. Default tool schema exposes only the 4 core tools (`read`, `edit`, `bash`, `eval`),
    //    omitting redundant top-level orchestration tools unless explicitly listed.
    var cfg = try eng.tools_reg.loadConfig(gpa, root_path);
    defer cfg.deinit();
    var empty_mcp: core.mcp_bridge_mod.McpBridge = .{};
    const default_schemas = try eng.buildToolSchemas(gpa, &cfg, &empty_mcp, &.{});
    defer gpa.free(default_schemas);
    try std.testing.expectEqual(@as(usize, 4), default_schemas.len);
}

test "approvals #44: deny/timeout/wait modes, cancel during wait, wrong session, double answer & pending list" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, root_path);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
    defer gpa.free(sid);
    try eng.perms.updateSettings(sid, root_path, false, .ask, null, null, false);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var cancel = std.atomic.Value(bool).init(false);

    const CaptureSink = struct {
        seen_req: bool = false,
        seen_timeout_ms: ?u32 = 999999,
        seen_resolved: bool = false,
        resolved_decider_buf: [16]u8 = @splat(0),
        resolved_decider_len: usize = 0,

        fn emit(raw: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (ev.type == .approval_required) {
                self.seen_req = true;
                self.seen_timeout_ms = ev.timeout_ms;
            } else if (ev.type == .approval_resolved) {
                self.seen_resolved = true;
                if (ev.decider) |d| {
                    const n = @min(d.len, self.resolved_decider_buf.len);
                    @memcpy(self.resolved_decider_buf[0..n], d[0..n]);
                    self.resolved_decider_len = n;
                }
            }
        }
    };

    // 1. Mode `deny`: refuses immediately without emitting approval_required.
    var deny_cap: CaptureSink = .{};
    var r_imm = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "fetch",
        "{\"cmd\":\"echo hi\",\"elevation\":{\"need\":[\"net:example.org\"],\"reason\":\"test\"}}",
        mock.client(),
        .{ .ctx = &deny_cap, .emitFn = CaptureSink.emit },
        &cancel,
        judge.ApprovalPolicy.fromRequest("deny", null),
    );
    defer r_imm.deinit(gpa);
    try std.testing.expect(!deny_cap.seen_req);
    try std.testing.expectEqual(@as(i32, 126), r_imm.exit_code);
    try std.testing.expect(std.mem.find(u8, r_imm.output, "denied by :afk") != null);

    // 2. Mode `timeout` (short 60 ms): emits timeout_ms=60, distinct timeout output, and approval_resolved(timeout).
    var to_cap: CaptureSink = .{};
    var r_to = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "fetch",
        "{\"cmd\":\"echo hi\",\"elevation\":{\"need\":[\"net:example.org\"],\"reason\":\"test\"}}",
        mock.client(),
        .{ .ctx = &to_cap, .emitFn = CaptureSink.emit },
        &cancel,
        judge.ApprovalPolicy.fromRequest("timeout", 60),
    );
    defer r_to.deinit(gpa);
    try std.testing.expect(to_cap.seen_req);
    try std.testing.expectEqual(@as(?u32, 60), to_cap.seen_timeout_ms);
    try std.testing.expect(to_cap.seen_resolved);
    try std.testing.expectEqualStrings("timeout", to_cap.resolved_decider_buf[0..to_cap.resolved_decider_len]);
    try std.testing.expect(std.mem.find(u8, r_to.output, "timed out") != null);
    try std.testing.expect(std.mem.find(u8, r_to.output, "denied by :user") == null);

    // 3. PendingApprovals session check, listForSession, double-answer rejection, and reason preservation.
    const aid1 = try eng.approvals.registerFull(sid, "curl https://x", "net:x", "need fetch", "UNCERTAIN", null);
    defer gpa.free(aid1);

    const listed = try eng.approvals.listForSession(gpa, sid);
    defer {
        for (listed) |*it| it.deinit(gpa);
        gpa.free(listed);
    }
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(aid1, listed[0].approval_id);
    try std.testing.expect(listed[0].timeout_ms == null);
    try std.testing.expect(listed[0].remaining_ms == null);

    // Wrong session -> false (404).
    try std.testing.expect(!(try eng.approvals.resolveForSession("s-wrong", aid1, .deny, "no")));
    // Right session -> true, second answer -> false (404).
    try std.testing.expect(try eng.approvals.resolveForSession(sid, aid1, .deny, "not now"));
    try std.testing.expect(!(try eng.approvals.resolveForSession(sid, aid1, .allow_once, null)));
    var rep1 = try eng.approvals.awaitDecision(gpa, aid1, null, &cancel);
    defer rep1.deinit(gpa);
    try std.testing.expectEqual(judge.ApprovalOutcome.decided, rep1.outcome);
    try std.testing.expectEqualStrings("not now", rep1.user_reason);

    // 4. Mode `wait` cancelled by cancel_flag wakes up immediately and omits timeout_ms on event.
    var wait_cap: CaptureSink = .{};
    var cancel_wait = std.atomic.Value(bool).init(false);
    const Canceller = struct {
        flag: *std.atomic.Value(bool),
        io: std.Io,
        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(40), .awake) catch return;
            self.flag.store(true, .release);
        }
    };
    const c_th = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{ .flag = &cancel_wait, .io = io }});
    defer c_th.join();

    var r_wait = try judge.executeSandboxedBash(
        &eng,
        gpa,
        sid,
        root_path,
        "fetch",
        "{\"cmd\":\"echo hi\",\"elevation\":{\"need\":[\"net:example.org\"],\"reason\":\"test\"}}",
        mock.client(),
        .{ .ctx = &wait_cap, .emitFn = CaptureSink.emit },
        &cancel_wait,
        judge.ApprovalPolicy.fromRequest("wait", null),
    );
    defer r_wait.deinit(gpa);
    try std.testing.expect(wait_cap.seen_req);
    try std.testing.expect(wait_cap.seen_timeout_ms == null);
    try std.testing.expect(wait_cap.seen_resolved);
    try std.testing.expectEqualStrings("cancel", wait_cap.resolved_decider_buf[0..wait_cap.resolved_decider_len]);
    try std.testing.expectEqual(@as(i32, 130), r_wait.exit_code);
}

test "permissions #57.2: full (session, profile, config) precedence table and strict profile refuses bash elevation without asking" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const perms = @import("tools").permissions;

    // 1. Full precedence table: strict (3) > ask (2) > auto (1) > disabled (0).
    // Session choice always wins over both profile and config.
    const t_sess = perms.resolveEffectiveGuard(.disabled, .strict, .strict);
    try std.testing.expectEqual(perms.GuardMode.disabled, t_sess.guard);
    try std.testing.expectEqual(perms.GuardSource.session, t_sess.source);
    try std.testing.expectEqual(@as(?perms.GuardMode, null), t_sess.ignored_profile_guard);

    // Profile stricter than config -> profile wins.
    const t_stricter = perms.resolveEffectiveGuard(null, .strict, .ask);
    try std.testing.expectEqual(perms.GuardMode.strict, t_stricter.guard);
    try std.testing.expectEqual(perms.GuardSource.profile, t_stricter.source);
    try std.testing.expectEqual(@as(?perms.GuardMode, null), t_stricter.ignored_profile_guard);

    // Profile equal to config -> profile wins.
    const t_equal = perms.resolveEffectiveGuard(null, .ask, .ask);
    try std.testing.expectEqual(perms.GuardMode.ask, t_equal.guard);
    try std.testing.expectEqual(perms.GuardSource.profile, t_equal.source);
    try std.testing.expectEqual(@as(?perms.GuardMode, null), t_equal.ignored_profile_guard);

    // Profile looser than config -> config wins and ignored_profile_guard is reported!
    const t_looser = perms.resolveEffectiveGuard(null, .auto, .ask);
    try std.testing.expectEqual(perms.GuardMode.ask, t_looser.guard);
    try std.testing.expectEqual(perms.GuardSource.config, t_looser.source);
    try std.testing.expectEqual(@as(?perms.GuardMode, .auto), t_looser.ignored_profile_guard);

    const t_looser2 = perms.resolveEffectiveGuard(null, .ask, .strict);
    try std.testing.expectEqual(perms.GuardMode.strict, t_looser2.guard);
    try std.testing.expectEqual(perms.GuardSource.config, t_looser2.source);
    try std.testing.expectEqual(@as(?perms.GuardMode, .ask), t_looser2.ignored_profile_guard);

    // No profile -> config wins.
    const t_none = perms.resolveEffectiveGuard(null, null, .auto);
    try std.testing.expectEqual(perms.GuardMode.auto, t_none.guard);
    try std.testing.expectEqual(perms.GuardSource.config, t_none.source);
    try std.testing.expectEqual(@as(?perms.GuardMode, null), t_none.ignored_profile_guard);

    // Profile guard parser accepts ask|auto|strict only (rejects disabled/bogus).
    try std.testing.expectEqual(@as(?perms.GuardMode, .ask), perms.GuardMode.parseProfileGuard("ask"));
    try std.testing.expectEqual(@as(?perms.GuardMode, .auto), perms.GuardMode.parseProfileGuard("auto"));
    try std.testing.expectEqual(@as(?perms.GuardMode, .strict), perms.GuardMode.parseProfileGuard("strict"));
    try std.testing.expectEqual(@as(?perms.GuardMode, null), perms.GuardMode.parseProfileGuard("disabled"));
    try std.testing.expectEqual(@as(?perms.GuardMode, null), perms.GuardMode.parseProfileGuard("bogus"));

    // 2. Live execution: under a `strict` profile (with default `ask` config), a bash elevation
    // is immediately refused by :policy WITHOUT emitting `approval_required`!
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const cfg_dir = try gpa.print("{s}/cfg", .{root_path});
    defer gpa.free(cfg_dir);

    var eng = try core.Engine.init(gpa, io, root_path, cfg_dir);
    defer eng.deinit();

    // Put strict profile & verify `disabled` is rejected by `putProfile`.
    try std.testing.expectError(error.InvalidGuard, core.modes_mod.putProfile(gpa, io, cfg_dir, "qwen4", "bad", .{ .guard = "disabled" }));
    try core.modes_mod.putProfile(gpa, io, cfg_dir, "qwen4", "lockdown", .{ .guard = "strict" });

    const sid = try eng.store.createSession(root_path, "qwen4", "sys");
    defer gpa.free(sid);
    try eng.store.patchMetadata(sid, .{ .profile = .{ .set = "lockdown" } });

    const calls = [_]protocol.ToolCall{.{
        .id = "c_net",
        .name = "bash",
        .arguments = "{\"cmd\":\"echo hi\",\"elevation\":{\"need\":[\"net:example.org\"],\"reason\":\"fetch\"}}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &calls },
        .{ .content = "refused as expected" },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);

    const Sink = struct {
        saw_approval: bool = false,
        saw_policy_deny: bool = false,
        fn emit(ctx: *anyopaque, ev: protocol.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.type == .approval_required) self.saw_approval = true;
            if (ev.type == .tool_end) {
                if (ev.output) |o| {
                    if (std.mem.find(u8, o, "guard mode is 'strict'") != null) self.saw_policy_deny = true;
                }
            }
        }
    };
    var sink: Sink = .{};
    var outcome = try eng.runTurn(gpa, sid, .{ .content = "fetch" }, mock.client(), .{ .ctx = &sink, .emitFn = Sink.emit }, &cancel);
    defer outcome.deinit(gpa);

    try std.testing.expect(!sink.saw_approval);
    try std.testing.expect(sink.saw_policy_deny);

    // Removing the profile restores `permissions.zon` (`ask`) on the next check.
    try eng.store.patchMetadata(sid, .{ .profile = .clear });
    try eng.perms.setProfileGuard(sid, root_path, null);
    const flags = try eng.perms.statusFlags(sid, root_path);
    try std.testing.expectEqual(perms.GuardMode.ask, flags.guard);
    try std.testing.expectEqual(perms.GuardSource.config, flags.guard_source);
}
