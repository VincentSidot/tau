//! End-to-end tests for `#102`: atomic persistence of notification settings across
//! daemon restarts, broken file safety (never overwritten until next change),
//! partial `PUT` with explicit `null`, local-time quiet hours across DST transitions
//! (TZif v2 + fixed offset), and `approval_needed` held during quiet hours then
//! emitted once when quiet hours end.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const notify_mod = @import("notify.zig");
const ws_test = @import("voice_ws_test.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

/// Builds a minimal RFC 8536 TZif v2 binary buffer matching Europe/Paris 2026 DST rules:
/// - Type 0: CET (+3600 s, isdst=0)
/// - Type 1: CEST (+7200 s, isdst=1)
/// - Spring forward: 2026-03-29 01:00:00 UTC (`1774746000`) -> type 1 (+7200)
/// - Fall back:      2026-10-25 01:00:00 UTC (`1792890000`) -> type 0 (+3600)
fn buildParis2026TzifV2(gpa: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // v1 block: minimal valid header with 0 transitions, 1 ttinfo (+3600), 4 abbr bytes.
    try out.appendSlice(gpa, "TZif2");
    try out.appendNTimes(gpa, 0, 15);
    var hdr_ints: [6]u32 = .{ 0, 0, 0, 0, 1, 4 };
    for (hdr_ints) |v| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        try out.appendSlice(gpa, &b);
    }
    // 1 ttinfo: utoff=+3600, isdst=0, desigidx=0
    var off_b: [4]u8 = undefined;
    std.mem.writeInt(i32, &off_b, 3600, .big);
    try out.appendSlice(gpa, &off_b);
    try out.appendSlice(gpa, &.{ 0, 0 });
    try out.appendSlice(gpa, "CET\x00");

    // v2 64-bit block: 2 transitions, 2 ttinfos (CET +3600, CEST +7200), 9 abbr bytes.
    try out.appendSlice(gpa, "TZif2");
    try out.appendNTimes(gpa, 0, 15);
    hdr_ints = .{ 0, 0, 0, 2, 2, 9 };
    for (hdr_ints) |v| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        try out.appendSlice(gpa, &b);
    }
    const transitions = [_]i64{ 1774746000, 1792890000 };
    for (transitions) |t| {
        var tb: [8]u8 = undefined;
        std.mem.writeInt(i64, &tb, t, .big);
        try out.appendSlice(gpa, &tb);
    }
    // Transition type indices: spring -> type 1 (CEST), fall -> type 0 (CET).
    try out.appendSlice(gpa, &.{ 1, 0 });
    // ttinfo[0]: CET (+3600, isdst=0, idx=0)
    std.mem.writeInt(i32, &off_b, 3600, .big);
    try out.appendSlice(gpa, &off_b);
    try out.appendSlice(gpa, &.{ 0, 0 });
    // ttinfo[1]: CEST (+7200, isdst=1, idx=4)
    std.mem.writeInt(i32, &off_b, 7200, .big);
    try out.appendSlice(gpa, &off_b);
    try out.appendSlice(gpa, &.{ 1, 4 });
    try out.appendSlice(gpa, "CET\x00CEST\x00");

    return out.toOwnedSlice(gpa);
}

fn sendPutSettings(gpa: Allocator, io: std.Io, port: u16, json: []const u8) ![]u8 {
    const req = try gpa.print(
        "PUT /notifications/settings HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ json.len, json },
    );
    defer gpa.free(req);
    return ws_test.sendHttpSimple(gpa, io, port, req);
}

fn sendGetSettings(gpa: Allocator, io: std.Io, port: u16) ![]u8 {
    return ws_test.sendHttpSimple(gpa, io, port, "GET /notifications/settings HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
}

test "#102: persistence across restart, broken file preserved, partial PUT & explicit null" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{root_path});
    defer gpa.free(cfg_dir);
    const settings_path = try gpa.print("{s}/notifications.json", .{cfg_dir});
    defer gpa.free(settings_path);

    // 1. Missing file gives defaults and does not crash.
    {
        var mgr = notify_mod.NotificationManager.initWithConfigDir(gpa, io, cfg_dir);
        defer mgr.deinit();
        const s = mgr.getSettings();
        try testing.expect(s.cron_done);
        try testing.expectEqual(@as(u32, 30), s.min_duration_s);
        try testing.expectEqual(@as(?u8, null), s.quiet_start_hour);
    }

    // 2. Broken file gives defaults and is NOT overwritten until the next change.
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    const broken_content = "{broken json!!!";
    {
        var f = try std.Io.Dir.cwd().createFile(io, settings_path, .{ .truncate = true });
        defer f.close(io);
        var wbuf: [128]u8 = undefined;
        var wr = f.writer(io, &wbuf);
        try wr.interface.writeAll(broken_content);
        try wr.interface.flush();
    }
    {
        var mgr = notify_mod.NotificationManager.initWithConfigDir(gpa, io, cfg_dir);
        defer mgr.deinit();
        try testing.expect(mgr.getSettings().cron_done);
        try testing.expectEqual(@as(u32, 30), mgr.getSettings().min_duration_s);
        const still_broken = try std.Io.Dir.cwd().readFileAlloc(io, settings_path, gpa, .limited(4096));
        defer gpa.free(still_broken);
        try testing.expectEqualStrings(broken_content, still_broken);
    }

    // 3. Daemon #1: turn `cron_done` off via partial PUT, then partial PUT `min_duration_s: 60` + quiet hours.
    var mock1: llm.MockClient = .{ .replies = &.{} };
    {
        var d1 = try daemon_mod.Daemon.bind(gpa, io, .{
            .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
            .sessions_dir = sessions_dir,
            .global_config_dir = cfg_dir,
            .llm_override = mock1.client(),
            .auto_title = false,
        });
        const port1 = d1.server.socket.address.getPort();
        const th1 = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d1});
        defer {
            d1.requestStop();
            th1.join();
            d1.deinit();
        }

        const r1 = try sendPutSettings(gpa, io, port1, "{\"cron_done\":false}");
        defer gpa.free(r1);
        try testing.expect(std.mem.find(u8, r1, "200 OK") != null);
        try testing.expect(std.mem.find(u8, r1, "\"cron_done\":false") != null);
        try testing.expect(std.mem.find(u8, r1, "\"answer_ready\":true") != null);
        try testing.expect(std.mem.find(u8, r1, "\"min_duration_s\":30") != null);

        // Partial PUT `{"min_duration_s":60}` keeps `cron_done: false` and everything else!
        const r2 = try sendPutSettings(gpa, io, port1, "{\"min_duration_s\":60}");
        defer gpa.free(r2);
        try testing.expect(std.mem.find(u8, r2, "\"cron_done\":false") != null);
        try testing.expect(std.mem.find(u8, r2, "\"min_duration_s\":60") != null);

        // Set quiet hours, then clear with explicit `null`!
        const r3 = try sendPutSettings(gpa, io, port1, "{\"quiet_start_hour\":22,\"quiet_end_hour\":8}");
        defer gpa.free(r3);
        try testing.expect(std.mem.find(u8, r3, "\"quiet_start_hour\":22") != null);
        try testing.expect(std.mem.find(u8, r3, "\"quiet_end_hour\":8") != null);

        const r4 = try sendPutSettings(gpa, io, port1, "{\"quiet_start_hour\":null}");
        defer gpa.free(r4);
        try testing.expect(std.mem.find(u8, r4, "\"quiet_start_hour\":null") != null);
        try testing.expect(std.mem.find(u8, r4, "\"quiet_end_hour\":8") != null);
        try testing.expect(std.mem.find(u8, r4, "\"cron_done\":false") != null);
        try testing.expect(std.mem.find(u8, r4, "\"min_duration_s\":60") != null);

        // Invalid hour -> 400 Bad Request, settings untouched.
        const r_bad = try sendPutSettings(gpa, io, port1, "{\"quiet_start_hour\":25}");
        defer gpa.free(r_bad);
        try testing.expect(std.mem.find(u8, r_bad, "400 Bad Request") != null);
    }

    // 4. Restart Daemon #2 on same `cfg_dir`: `cron_done` is STILL false and `min_duration_s` STILL 60!
    {
        var d2 = try daemon_mod.Daemon.bind(gpa, io, .{
            .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
            .sessions_dir = sessions_dir,
            .global_config_dir = cfg_dir,
            .llm_override = mock1.client(),
            .auto_title = false,
        });
        const port2 = d2.server.socket.address.getPort();
        const th2 = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d2});
        defer {
            d2.requestStop();
            th2.join();
            d2.deinit();
        }

        const g = try sendGetSettings(gpa, io, port2);
        defer gpa.free(g);
        try testing.expect(std.mem.find(u8, g, "200 OK") != null);
        try testing.expect(std.mem.find(u8, g, "\"cron_done\":false") != null);
        try testing.expect(std.mem.find(u8, g, "\"min_duration_s\":60") != null);
        try testing.expect(std.mem.find(u8, g, "\"quiet_start_hour\":null") != null);
        try testing.expect(std.mem.find(u8, g, "\"quiet_end_hour\":8") != null);
    }
}

test "#102: local quiet hours across DST transitions (Europe/Paris winter+summer) and held approval_needed emitted once" {
    const gpa = testing.allocator;
    const io = testing.io;

    const paris_tzif = try buildParis2026TzifV2(gpa);
    defer gpa.free(paris_tzif);

    var mgr = notify_mod.NotificationManager.init(gpa, io);
    defer mgr.deinit();
    mgr.tz = .{ .tzif_bytes = paris_tzif };
    mgr.updateSettings(.{
        .quiet_start_hour = 22,
        .quiet_end_hour = 8,
    });

    // Winter (2026-01-15, CET = UTC+1):
    // 2026-01-15 00:00:00 UTC = 1768435200
    const winter_day: i64 = 1768435200;
    const winter_2130_local = winter_day + 20 * 3600 + 1800; // 20:30 UTC = 21:30 Paris (not quiet)
    const winter_2230_local = winter_day + 21 * 3600 + 1800; // 21:30 UTC = 22:30 Paris (quiet!)
    try testing.expectEqual(@as(u8, 21), notify_mod.store.localHourForSource(io, gpa, mgr.tz, winter_2130_local));
    try testing.expectEqual(@as(u8, 22), notify_mod.store.localHourForSource(io, gpa, mgr.tz, winter_2230_local));

    const w_ok = (try mgr.maybeEmitAt(gpa, .cron_done, "s-w", "r-w1", "winter day", 0, true, winter_2130_local, false)).?;
    defer gpa.free(w_ok);
    try testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .cron_done, "s-w", "r-w2", "winter quiet", 0, true, winter_2230_local, false));

    // Summer (2026-07-15, CEST = UTC+2):
    // 2026-07-15 00:00:00 UTC = 1784073600
    const summer_day: i64 = 1784073600;
    const summer_2130_local = summer_day + 19 * 3600 + 1800; // 19:30 UTC = 21:30 Paris (not quiet)
    const summer_2230_local = summer_day + 20 * 3600 + 1800; // 20:30 UTC = 22:30 Paris (quiet! Notice 20:30 UTC was NOT quiet in winter!)
    try testing.expectEqual(@as(u8, 21), notify_mod.store.localHourForSource(io, gpa, mgr.tz, summer_2130_local));
    try testing.expectEqual(@as(u8, 22), notify_mod.store.localHourForSource(io, gpa, mgr.tz, summer_2230_local));

    const s_ok = (try mgr.maybeEmitAt(gpa, .cron_done, "s-s", "r-s1", "summer day", 0, true, summer_2130_local, false)).?;
    defer gpa.free(s_ok);
    try testing.expectEqual(@as(?[]u8, null), try mgr.maybeEmitAt(gpa, .cron_done, "s-s", "r-s2", "summer quiet", 0, true, summer_2230_local, false));

    // Post-fall-back winter (2026-11-15, CET = UTC+1): 20:30 UTC is 21:30 local again (not quiet).
    const nov_day: i64 = 1794700800;
    try testing.expectEqual(@as(u8, 21), notify_mod.store.localHourForSource(io, gpa, mgr.tz, nov_day + 20 * 3600 + 1800));

    // Fixed-offset test + held `approval_needed` emitted ONCE after quiet hours end!
    var mgr2 = notify_mod.NotificationManager.init(gpa, io);
    defer mgr2.deinit();
    mgr2.tz = .{ .fixed_offset_sec = 3600 };
    mgr2.updateSettings(.{
        .quiet_start_hour = 22,
        .quiet_end_hour = 8,
    });

    const PendingMock = struct {
        still_waiting_id: []const u8,
        fn isPending(raw: *anyopaque, aid: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return std.mem.eql(u8, aid, self.still_waiting_id);
        }
    };
    var pm: PendingMock = .{ .still_waiting_id = "apr-wait" };
    mgr2.setApprovalPendingCheck(&pm, PendingMock.isPending);

    // 22:30 local (quiet): two approvals arrive -> both stay silent!
    const t_quiet_2230 = winter_day + 21 * 3600 + 1800;
    try testing.expectEqual(@as(?[]u8, null), try mgr2.maybeEmitApprovalAt(gpa, "s-1", "run-a", "apr-wait", "rm -rf /tmp/a", t_quiet_2230, false));
    try testing.expectEqual(@as(?[]u8, null), try mgr2.maybeEmitApprovalAt(gpa, "s-2", "run-b", "apr-done", "rm -rf /tmp/b", t_quiet_2230, false));

    // `apr-done` is resolved while still in quiet hours -> must NOT fire later!
    mgr2.emitApproval("approval_resolved", "s-2", "run-b", "apr-done", null, "approved");

    // 07:30 local (still quiet): flush emits 0.
    const t_quiet_0730 = winter_day + 24 * 3600 + 6 * 3600 + 1800;
    try testing.expectEqual(@as(usize, 0), mgr2.flushHeldApprovalsAt(t_quiet_0730, false));

    // 08:05 local (quiet hours over): flush emits ONLY `apr-wait` ONCE!
    const t_awake_0805 = winter_day + 24 * 3600 + 7 * 3600 + 300;
    try testing.expectEqual(@as(usize, 1), mgr2.flushHeldApprovalsAt(t_awake_0805, false));
    // Calling flush again does NOT emit a duplicate.
    try testing.expectEqual(@as(usize, 0), mgr2.flushHeldApprovalsAt(t_awake_0805 + 60, false));

    var list = try mgr2.listNotifications(gpa, false);
    defer list.deinit();
    try testing.expectEqual(@as(usize, 1), list.items.len);
    try testing.expectEqual(protocol.notify.NotifyKind.approval_needed, list.items[0].kind);
    try testing.expectEqualStrings("run-a", list.items[0].run_id.?);
    try testing.expectEqualStrings("rm -rf /tmp/a", list.items[0].private_title.?);
}
