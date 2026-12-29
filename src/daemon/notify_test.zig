//! Unit & integration tests for daemon-wide `/events`, notifications (`#48`, `#56`),
//! and `#64` follow-up fixes (full lifecycle event sequence, `GET /vram` silence,
//! per-frame SSE `id:` + `Last-Event-ID`, `after > latest` resync, UTF-8 safe cuts,
//! regex `\D`/`\W`/`\S` + `kind` 400 validation, and client tool timelines).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("core");
const daemon_mod = @import("root.zig");
const notify_mod = @import("notify.zig");
const test_http = @import("test_http.zig");

const testing = std.testing;
const NotificationManager = notify_mod.NotificationManager;

test "notify #56: fake-clock thresholds, quiet hours, dedup on reconnect, neutral locked text, seen broadcast, deleted session crons" {
    const gpa = testing.allocator;
    const io = testing.io;

    var mgr = NotificationManager.init(gpa, io);
    defer mgr.deinit();
    mgr.tz = .{ .fixed_offset_sec = 0 };

    mgr.updateSettings(.{
        .quiet_start_hour = 22,
        .quiet_end_hour = 7,
        .min_duration_s = 60,
    });

    const noon_utc: i64 = 12 * 3600;
    const midnight_utc: i64 = 23 * 3600;

    try testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-1", "Secret prompt", 10, false, noon_utc, false));
    try testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-2", "Secret prompt", 120, true, midnight_utc, false));

    const id1 = (try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-3", "Quarterly financial analysis", 120, true, noon_utc, false)).?;
    defer gpa.free(id1);
    try testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .answer_ready, "s-1", "run-3", "Quarterly financial analysis", 120, true, noon_utc, false));

    const id2 = (try mgr.maybeEmitAt(gpa, .approval_needed, "s-2", "run-4", "rm -rf /tmp/foo", 1, false, noon_utc, true)).?;
    defer gpa.free(id2);
    var list_locked = try mgr.listNotifications(gpa, true);
    defer list_locked.deinit();
    try testing.expectEqual(@as(usize, 2), list_locked.items.len);
    try testing.expectEqualStrings("tau has finished", list_locked.items[0].title);
    try testing.expectEqual(@as(?[]const u8, null), list_locked.items[0].private_title);
    try testing.expectEqualStrings("tau needs your approval", list_locked.items[1].title);
    try testing.expectEqual(@as(?[]const u8, null), list_locked.items[1].private_title);

    try testing.expect(mgr.markSeen(id1));
    var resync = false;
    var last_seq: u64 = 0;
    const replay = try mgr.collectReplay(gpa, 0, false, &resync, &last_seq);
    defer {
        for (replay) |r| gpa.free(r.json);
        gpa.free(replay);
    }
    try testing.expect(!resync);
    var saw_id1_notify = false;
    var saw_id1_seen = false;
    var saw_id2_notify = false;
    for (replay) |f| {
        if (std.mem.find(u8, f.json, "\"type\":\"notify\"") != null and std.mem.find(u8, f.json, id1) != null) saw_id1_notify = true;
        if (std.mem.find(u8, f.json, "\"type\":\"notification_seen\"") != null and std.mem.find(u8, f.json, id1) != null) saw_id1_seen = true;
        if (std.mem.find(u8, f.json, "\"type\":\"notify\"") != null and std.mem.find(u8, f.json, id2) != null) saw_id2_notify = true;
    }
    try testing.expect(!saw_id1_notify);
    try testing.expect(saw_id1_seen);
    try testing.expect(saw_id2_notify);

    mgr.scrubOnVaultLock();
    var list_after_scrub = try mgr.listNotifications(gpa, false);
    defer list_after_scrub.deinit();
    try testing.expectEqual(@as(?[]const u8, null), list_after_scrub.items[0].private_title);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const sdir = try std.Io.Dir.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp_dir.sub_path });
    defer gpa.free(sdir);
    var sched = try core.scheduler_mod.CronScheduler.init(gpa, io, sdir);
    defer sched.deinit();
    var j1 = try sched.createJob(gpa, "s-keep", .{ .id = "job-keep", .every_sec = 60, .mode = .eval, .code = "1" });
    j1.deinit();
    var j2 = try sched.createJob(gpa, "s-del", .{ .id = "job-del", .every_sec = 60, .mode = .eval, .code = "2" });
    j2.deinit();
    sched.deleteSession("s-del");
    var all = try sched.listAllJobs(gpa);
    defer all.deinit();
    try testing.expectEqual(@as(usize, 1), all.jobs.len);
    try testing.expectEqualStrings("job-keep", all.jobs[0].id);
}

test "daemon events #48/#64: per-frame SSE id, Last-Event-ID, after>latest resync, locked redaction & UTF-8 cuts" {
    const gpa = testing.allocator;
    const io = testing.io;

    var mgr = NotificationManager.init(gpa, io);
    defer mgr.deinit();
    mgr.tz = .{ .fixed_offset_sec = 0 };

    // 1. Private sessions (`p-*`) are never announced; locked redacts sensitive fields.
    mgr.emitSession("session_created", "p-secret-1", "Private title");
    mgr.emitSession("session_created", "s-pub-1", "Public title");
    mgr.emitApproval("approval_required", "s-pub-1", "r-1", "apr-1", "rm -rf /secret", "pending");

    var resync = false;
    var last: u64 = 0;
    const locked_frames = try mgr.collectReplay(gpa, 0, true, &resync, &last);
    defer {
        for (locked_frames) |f| gpa.free(f.json);
        gpa.free(locked_frames);
    }
    try testing.expect(!resync);
    try testing.expectEqual(@as(usize, 2), locked_frames.len);
    try testing.expectEqual(@as(u64, 1), locked_frames[0].seq);
    try testing.expectEqual(@as(u64, 2), locked_frames[1].seq);
    for (locked_frames) |f| {
        try testing.expect(std.mem.find(u8, f.json, "p-secret-1") == null);
        try testing.expect(std.mem.find(u8, f.json, "Public title") == null);
        try testing.expect(std.mem.find(u8, f.json, "rm -rf /secret") == null);
    }

    // 2. `#64.9`: after > latest without epoch triggers `resync`.
    const future = try mgr.collectReplay(gpa, 999, false, &resync, &last);
    defer gpa.free(future);
    try testing.expect(resync);

    // 3. `#64.10`: accented UTF-8 private_title > 160B and run prompt > 256B serialize as strings (never byte arrays).
    var long_fr: std.ArrayList(u8) = .empty;
    defer long_fr.deinit(gpa);
    for (0..60) |_| try long_fr.appendSlice(gpa, "café été ");
    const n_id = (try mgr.maybeEmitAt(gpa, .answer_ready, "s-utf8", "r-utf8", long_fr.items, 120, true, 12 * 3600, false)).?;
    defer gpa.free(n_id);
    var nlist = try mgr.listNotifications(gpa, false);
    defer nlist.deinit();
    const pt = nlist.items[0].private_title.?;
    try testing.expect(std.unicode.utf8ValidateSlice(pt));

    var runs = daemon_mod.runs_mod.RunRegistry.init(gpa, io);
    defer runs.deinit();
    const urun = try runs.beginRun("s-utf8", .turn, long_fr.items, true, false);
    defer urun.release();
    try testing.expect(std.unicode.utf8ValidateSlice(urun.prompt));
    var info_arena = std.heap.ArenaAllocator.init(gpa);
    defer info_arena.deinit();
    const info = try urun.snapshotInfo(info_arena.allocator());
    const info_json = try std.json.Stringify.valueAlloc(gpa, info, .{ .emit_null_optional_fields = false });
    defer gpa.free(info_json);
    try testing.expect(std.mem.find(u8, info_json, "\"prompt\":\"caf") != null);

    // 4. Overflow ring -> stale cursor triggers `resync`.
    for (0..(notify_mod.event_ring_cap + 10)) |_| mgr.emitVramChanged();
    const wrapped = try mgr.collectReplay(gpa, 1, false, &resync, &last);
    defer {
        for (wrapped) |f| gpa.free(f.json);
        gpa.free(wrapped);
    }
    try testing.expect(resync);

    // 5. Live daemon `/events`: per-frame `id:`, `Last-Event-ID`, `after > latest`, epoch mismatch, share grant 403.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
    });
    defer d.deinit();
    d.notify.emitSession("session_created", "s-1", "One");
    d.notify.emitSession("session_updated", "s-1", "Two");
    d.notify.emitSession("session_deleted", "s-1", null);

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const Ctx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..5) |_| _ = self.d.serveOne();
        }
    };
    const th = try std.Thread.spawn(.{}, Ctx.run, .{Ctx{ .d = &d }});
    var joined = false;
    defer if (!joined) th.join();

    // Per-frame distinct SSE `id: 1`, `id: 2`, `id: 3` (`#64.8`).
    const r_all = try test_http.get(gpa, io, ua, "/events?after=0&wait_ms=20");
    defer gpa.free(r_all);

    // `Last-Event-ID: 2` header resumes cleanly from event 3 even when URL says `?after=0` (`#64.8`).
    const r_last = try test_http.sendRaw(
        gpa,
        io,
        ua,
        "GET /events?after=0&wait_ms=20 HTTP/1.1\r\nHost: localhost\r\nLast-Event-ID: 2\r\nConnection: close\r\n\r\n",
    );
    defer gpa.free(r_last);

    // `after > latest` without `epoch` emits `resync` (`#64.9`).
    const r_hi = try test_http.get(gpa, io, ua, "/events?after=999&wait_ms=20");
    defer gpa.free(r_hi);

    const r_grant = try test_http.get(gpa, io, ua, "/events?token=tau_share_0123456789abcdef0123456789abcdef");
    defer gpa.free(r_grant);

    const r_epoch = try test_http.get(gpa, io, ua, "/events?after=0&epoch=1&wait_ms=20");
    defer gpa.free(r_epoch);

    th.join();
    joined = true;

    try testing.expect(std.mem.find(u8, r_all, "id: 1\ndata: ") != null);
    try testing.expect(std.mem.find(u8, r_all, "id: 2\ndata: ") != null);
    try testing.expect(std.mem.find(u8, r_all, "id: 3\ndata: ") != null);
    try testing.expect(std.mem.find(u8, r_last, "id: 3\ndata: ") != null);
    try testing.expect(std.mem.find(u8, r_last, "id: 2\ndata: ") == null);
    try testing.expect(std.mem.find(u8, r_hi, "\"type\":\"resync\"") != null);
    try testing.expect(std.mem.find(u8, r_grant, "403 Forbidden") != null);
    try testing.expect(std.mem.find(u8, r_epoch, "\"type\":\"resync\"") != null);
}

test "daemon #64.1-6: full event sequence across turn, sub-agent, approval, cron, rename & model_failed" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // Scripted replies:
    // 0: main turn calls elevated bash (triggers approval_required -> timeout -> approval_resolved)
    // 1: main turn calls delegate_async + finishes
    // 2: sub-agent calls report_progress (task_progress)
    // 3: sub-agent finishes (task_done)
    // 4: main turn final answer (run_phase answering, run_done, session_updated)
    // 5: cron turn final answer (cron_fired, run_started, run_done, cron_done)
    const tc_elev = [_]protocol.ToolCall{.{
        .id = "tc-elev",
        .name = "bash",
        .arguments = "{\"cmd\":\"echo hi\",\"elevation\":{\"need\":[\"net\"],\"reason\":\"test\"}}",
    }};
    const tc_del = [_]protocol.ToolCall{.{
        .id = "tc-del",
        .name = "delegate_async",
        .arguments = "{\"goal\":\"Check status\",\"max_steps\":3}",
    }};
    const tc_rep = [_]protocol.ToolCall{.{
        .id = "tc-rep",
        .name = "report_progress",
        .arguments = "{\"message\":\"halfway there\",\"notify_parent\":true}",
    }};
    const replies = [_]llm.MockReply{
        .{ .reasoning = "Checking elevation", .tool_calls = &tc_elev, .match_reasoning = "none" },
        .{ .tool_calls = &tc_del, .match_reasoning = "none" },
        .{ .content = "Main turn finished.", .match_reasoning = "none" },
        .{ .tool_calls = &tc_rep, .match_reasoning = "high" },
        .{ .content = "Sub-agent finished.", .match_reasoning = "high" },
        .{ .content = "Cron finished." },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies, .load_model_err = error.ModelNotFound };

    var emb = try daemon_mod.Embedded.start(gpa, io, tmp_abs, null, "http://127.0.0.1:1", mock.client());
    defer emb.deinit();
    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());

    // 1. Create session -> `session_created`.
    const r_cr = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\"}");
    defer gpa.free(r_cr);
    const id_k = "\"id\":\"";
    const s0 = (std.mem.find(u8, r_cr, id_k) orelse return error.TestUnexpectedResult) + id_k.len;
    const s1 = std.mem.findScalarPos(u8, r_cr, s0, '"') orelse return error.TestUnexpectedResult;
    const sid = r_cr[s0..s1];

    // 2. Run turn with short approval timeout (80 ms): exercises `run_started`, `run_phase`,
    //    `approval_required` (with `approval_id`), `approval_resolved` (timeout with `run_id`),
    //    `task_started`, `task_progress`, `task_done`, `run_done`, `session_updated`.
    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    const r_turn = try test_http.postJson(
        gpa,
        io,
        ua,
        turn_path,
        "{\"content\":\"run all\",\"reasoning_effort\":\"none\",\"approvals\":\"timeout\",\"approval_timeout_ms\":80}",
    );
    defer gpa.free(r_turn);

    // Wait for background sub-agent `t-1` to complete.
    try testing.expect(emb.daemon.engine.tasks.waitUntilDone("t-1", 5000));

    // 3. Rename via PATCH -> `session_updated`.
    const patch_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(patch_path);
    const r_patch = try test_http.request(gpa, io, ua, "PATCH", patch_path, "application/json", "{\"title\":\"Renamed Session\"}");
    defer gpa.free(r_patch);
    try testing.expect(std.mem.find(u8, r_patch, "200 OK") != null);

    // 4. Cron job -> `cron_fired`, `run_started`, `run_done`, `cron_done`.
    const cron_path = try gpa.print("/sessions/{s}/crons", .{sid});
    defer gpa.free(cron_path);
    const r_cron = try test_http.postJson(gpa, io, ua, cron_path, "{\"id\":\"c-ev\",\"in_sec\":1,\"mode\":\"turn\",\"prompt\":\"ping\"}");
    defer gpa.free(r_cron);
    try testing.expect(std.mem.find(u8, r_cron, "201 Created") != null);
    // Wait up to 2.5s for 1-second cron job to fire and finish.
    var w: u32 = 0;
    while (w < 2500) : (w += 50) {
        const r_chk = try test_http.get(gpa, io, ua, "/events?after=0&wait_ms=10");
        defer gpa.free(r_chk);
        if (std.mem.find(u8, r_chk, "\"type\":\"cron_done\"") != null) break;
        io.sleep(.fromMilliseconds(50), .awake) catch break;
    }

    // 5. Failed model load -> `model_loading` + `model_failed {model, error}`.
    const r_mod = try test_http.postJson(gpa, io, ua, "/models/load", "{\"model\":\"missing-model\"}");
    defer gpa.free(r_mod);
    try testing.expect(std.mem.find(u8, r_mod, "404") != null);

    // 6. Inspect the full `/events` log and assert every single event type & required field!
    const evs = try test_http.get(gpa, io, ua, "/events?after=0&wait_ms=20");
    defer gpa.free(evs);

    try testing.expect(std.mem.find(u8, evs, "\"type\":\"session_created\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"run_started\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"run_phase\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"approval_required\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"approval_id\":\"apr-") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"approval_resolved\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"status\":\"timeout\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"task_started\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"task_progress\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"task_done\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"run_done\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"session_updated\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"title\":\"Renamed Session\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"cron_fired\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"cron_done\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"model_loading\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"type\":\"model_failed\"") != null);
    try testing.expect(std.mem.find(u8, evs, "\"error\":\"unknown model preset\"") != null);
}

test "daemon #64.7/#64.11/#64.13: GET /vram never emits, search regex \\D & kind=400, client tool timeline" {
    const gpa = testing.allocator;
    const io = testing.io;

    // 1. Mock upstream for GET /vram and POST /vram.
    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();
    const UpSrv = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(self: @This()) void {
            for (0..2) |_| {
                const s = self.srv.accept(self.io) catch return;
                defer s.close(self.io);
                var rbuf: [1024]u8 = undefined;
                var sr = s.reader(self.io, &rbuf);
                var lbuf: [256]u8 = undefined;
                var clen: usize = 0;
                while (true) {
                    const l = protocol.wire.readLineBuf(&sr.interface, &lbuf) catch return;
                    if (l.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(l, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, l["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var skip: [256]u8 = undefined;
                if (clen > 0 and clen <= skip.len) sr.interface.readSliceAll(skip[0..clen]) catch return;
                var wbuf: [256]u8 = undefined;
                var sw = s.writer(self.io, &wbuf);
                const body = "{\"vram_ceiling_mib\":22000}";
                sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                sw.interface.flush() catch return;
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpSrv.run, .{UpSrv{ .srv = &up_srv, .io = io }});
    var up_joined = false;
    defer if (!up_joined) up_th.join();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    // Client tool call reply -> final answer.
    const tc_img = [_]protocol.ToolCall{.{
        .id = "tc-img-1",
        .name = "generate_image",
        .arguments = "{\"prompt\":\"cat\"}",
    }};
    const replies = [_]llm.MockReply{
        .{ .tool_calls = &tc_img },
        .{ .content = "Done drawing!" },
    };
    var mock: llm.MockClient = .{ .io = io, .replies = &replies };
    var emb = try daemon_mod.Embedded.start(gpa, io, tmp_abs, null, up_url, mock.client());
    defer emb.deinit();
    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());

    // `#64.7`: GET /vram emits ZERO vram_changed; POST /vram emits ONE vram_changed.
    const r_vget = try test_http.get(gpa, io, ua, "/vram");
    defer gpa.free(r_vget);
    try testing.expect(std.mem.find(u8, r_vget, "200 OK") != null);
    {
        const ev0 = try test_http.get(gpa, io, ua, "/events?after=0&wait_ms=10");
        defer gpa.free(ev0);
        try testing.expect(std.mem.find(u8, ev0, "vram_changed") == null);
    }
    const r_vpost = try test_http.postJson(gpa, io, ua, "/vram", "{\"vram_ceiling_mib\":20000}");
    defer gpa.free(r_vpost);
    up_th.join();
    up_joined = true;
    {
        const ev1 = try test_http.get(gpa, io, ua, "/events?after=0&wait_ms=10");
        defer gpa.free(ev1);
        try testing.expect(std.mem.find(u8, ev1, "vram_changed") != null);
    }

    // `#64.11`: unknown `kind` -> 400; regex `\D+`, `\W+`, `\S+` preserve negated class semantics + case-insensitive literals.
    const r_bad_kind = try test_http.get(gpa, io, ua, "/search?q=abc&kind=bogus");
    defer gpa.free(r_bad_kind);
    try testing.expect(std.mem.find(u8, r_bad_kind, "400 Bad Request") != null);

    const s_rx = try emb.daemon.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(s_rx);
    const n_rx = try emb.daemon.engine.store.appendNode(s_rx, .{ .id = "", .kind = .user, .content = "12345" });
    defer gpa.free(n_rx);
    const n_rx2 = try emb.daemon.engine.store.appendNode(s_rx, .{ .id = "", .kind = .assistant, .content = "Café-OK" });
    defer gpa.free(n_rx2);

    var sr1 = try core.search.searchSessions(&emb.daemon.engine.store, gpa, .{ .q = "^\\D+$", .use_regex = true }, null);
    defer sr1.deinit();
    // `\D+` MUST NOT match "12345", and MUST match "Café-OK"!
    try testing.expectEqual(@as(usize, 1), sr1.hits.len);
    try testing.expectEqualStrings("assistant", sr1.hits[0].kind);

    var sr2 = try core.search.searchSessions(&emb.daemon.engine.store, gpa, .{ .q = "CAFE\\WOK", .use_regex = true }, null);
    defer sr2.deinit();
    try testing.expectEqual(@as(usize, 1), sr2.hits.len);

    // `#64.13`: client tool execution records step, started_ms, duration_ms on node & emits step/elapsed_ms on SSE.
    const r_cs = try test_http.postJson(
        gpa,
        io,
        ua,
        "/sessions",
        "{\"cwd\":\"/tmp\",\"client_tools\":[{\"name\":\"generate_image\",\"description\":\"draw\",\"parameters\":{}}]}",
    );
    defer gpa.free(r_cs);
    const id_k = "\"id\":\"";
    const c0 = (std.mem.find(u8, r_cs, id_k) orelse return error.TestUnexpectedResult) + id_k.len;
    const c1 = std.mem.findScalarPos(u8, r_cs, c0, '"') orelse return error.TestUnexpectedResult;
    const csid = r_cs[c0..c1];

    const TurnRunner = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        ua: std.Io.net.UnixAddress,
        sid: []const u8,
        resp: ?[]u8 = null,
        fn run(self: *@This()) void {
            const tp = self.gpa.print("/sessions/{s}/turns", .{self.sid}) catch return;
            defer self.gpa.free(tp);
            self.resp = test_http.postJson(self.gpa, self.io, self.ua, tp, "{\"content\":\"draw a cat\"}") catch null;
        }
    };
    var runner = TurnRunner{ .gpa = gpa, .io = io, .ua = ua, .sid = csid };
    const t_th = try std.Thread.spawn(.{}, TurnRunner.run, .{&runner});
    var t_joined = false;
    defer {
        if (!t_joined) t_th.join();
        if (runner.resp) |r| gpa.free(r);
    }

    // Wait briefly for `tc-img-1` to be registered, then submit tool_result.
    const tr_path = try gpa.print("/sessions/{s}/tool_result", .{csid});
    defer gpa.free(tr_path);
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        const rr = try test_http.postJson(gpa, io, ua, tr_path, "{\"call_id\":\"tc-img-1\",\"output\":\"ok\",\"exit_code\":0}");
        defer gpa.free(rr);
        if (std.mem.find(u8, rr, "200 OK") != null) break;
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }

    t_th.join();
    t_joined = true;
    const turn_sse = runner.resp orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, turn_sse, "\"type\":\"tool_call_request\"") != null);
    try testing.expect(std.mem.find(u8, turn_sse, "\"step\":\"image\"") != null);
    try testing.expect(std.mem.find(u8, turn_sse, "\"elapsed_ms\":") != null);

    var nodes = try emb.daemon.engine.store.loadAllNodes(csid);
    defer nodes.deinit();
    var saw_timed_client_tool = false;
    for (nodes.nodes) |n| {
        if (n.kind == .tool and n.tool_name != null and std.mem.eql(u8, n.tool_name.?, "generate_image")) {
            try testing.expectEqual(protocol.StepKind.image, n.step.?);
            try testing.expect(n.started_ms != null);
            try testing.expect(n.duration_ms != null);
            saw_timed_client_tool = true;
        }
    }
    try testing.expect(saw_timed_client_tool);
}
