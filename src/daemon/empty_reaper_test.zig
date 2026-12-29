//! Deterministic fake-clock tests for automatic cleanup of abandoned empty
//! sessions older than 24 h (`#104`).

const std = @import("std");
const store_mod = @import("store");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const empty_reaper = @import("empty_reaper.zig");
const test_http = @import("test_http.zig");
const voice_ws_mod = @import("voice_ws.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

fn createSessionViaHttp(
    gpa: Allocator,
    io: std.Io,
    ua: std.Io.net.UnixAddress,
    json_body: []const u8,
) ![]u8 {
    const resp = try test_http.postJson(gpa, io, ua, "/sessions", json_body);
    defer gpa.free(resp);
    try testing.expect(std.mem.find(u8, resp, "201 Created") != null);
    const body = test_http.bodyOf(resp) orelse return error.TestUnexpectedResult;
    const key = "\"id\":\"";
    const s0 = (std.mem.find(u8, body, key) orelse return error.TestUnexpectedResult) + key.len;
    const s1 = std.mem.findScalarPos(u8, body, s0, '"') orelse return error.TestUnexpectedResult;
    return gpa.dupe(u8, body[s0..s1]);
}

fn hasSessionDeletedEvent(d: *daemon_mod.Daemon, gpa: Allocator, sid: []const u8) !bool {
    var resync = false;
    var last_seq: u64 = 0;
    const frames = try d.notify.collectReplay(gpa, 0, false, &resync, &last_seq);
    defer {
        for (frames) |f| gpa.free(f.json);
        gpa.free(frames);
    }
    for (frames) |f| {
        if (std.mem.find(u8, f.json, "\"type\":\"session_deleted\"") != null and
            std.mem.find(u8, f.json, sid) != null)
        {
            return true;
        }
    }
    return false;
}

fn sessionExists(d: *daemon_mod.Daemon, sid: []const u8) bool {
    var refs = d.engine.store.loadRefs(sid) catch return false;
    refs.deinit();
    return true;
}

test "#104: fake clock just before vs just after 24 h, mode default_project reaped, session_deleted emitted" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_path});
    defer gpa.free(sock_path);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sessions_dir,
        .llm_override = mock.client(),
        .auto_title = false,
    });
    const th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        d.deinit();
    }

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    // Plain empty session + mode-created session (`mode: "agent"` sets automatic `project: "dev"`).
    const sid_plain = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_plain);
    const sid_mode = try createSessionViaHttp(gpa, io, ua, "{\"mode\":\"agent\"}");
    defer gpa.free(sid_mode);

    var r_plain = try d.engine.store.loadRefs(sid_plain);
    const t0 = r_plain.refs.created_ts;
    r_plain.deinit();
    var r_mode = try d.engine.store.loadRefs(sid_mode);
    const t0_mode = r_mode.refs.created_ts;
    try testing.expectEqualStrings("dev", r_mode.refs.project.?);
    try testing.expectEqualStrings("mode", r_mode.refs.project_source.?);
    r_mode.deinit();

    const base_ts = @max(t0, t0_mode);

    // Just before 24 h: neither session is deleted.
    try testing.expectEqual(@as(usize, 0), empty_reaper.reapEmptySessionsAt(&d, base_ts + empty_reaper.empty_session_ttl_s - 1));
    try testing.expect(sessionExists(&d, sid_plain));
    try testing.expect(sessionExists(&d, sid_mode));

    // At/after 24 h: both abandoned empty threads are deleted and emit `session_deleted`.
    try testing.expectEqual(@as(usize, 2), empty_reaper.reapEmptySessionsAt(&d, base_ts + empty_reaper.empty_session_ttl_s));
    try testing.expect(!sessionExists(&d, sid_plain));
    try testing.expect(!sessionExists(&d, sid_mode));
    try testing.expect(try hasSessionDeletedEvent(&d, gpa, sid_plain));
    try testing.expect(try hasSessionDeletedEvent(&d, gpa, sid_mode));
}

test "#104: one test per reason to keep an aged empty thread (turn, title, project, pin, picture, cron, voice, /events)" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_path});
    defer gpa.free(sock_path);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sessions_dir,
        .llm_override = mock.client(),
        .auto_title = false,
    });
    const th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        d.deinit();
    }

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Thread that had a turn.
    const sid_turn = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_turn);
    const nid = try d.engine.store.appendNode(sid_turn, .{ .id = "", .kind = .user, .content = "hello" });
    gpa.free(nid);

    // 2. Thread with manual title.
    const sid_title = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_title);
    {
        const p = try gpa.print("/sessions/{s}", .{sid_title});
        defer gpa.free(p);
        const r = try test_http.request(gpa, io, ua, "PATCH", p, "application/json", "{\"title\":\"Draft notes\"}");
        defer gpa.free(r);
        try testing.expect(std.mem.find(u8, r, "200 OK") != null);
    }

    // 3. Thread with manual project.
    const sid_proj = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_proj);
    {
        const p = try gpa.print("/sessions/{s}", .{sid_proj});
        defer gpa.free(p);
        const r = try test_http.request(gpa, io, ua, "PATCH", p, "application/json", "{\"project\":\"workbench\"}");
        defer gpa.free(r);
        try testing.expect(std.mem.find(u8, r, "200 OK") != null);
    }

    // 4. Pinned thread.
    const sid_pin = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_pin);
    {
        const p = try gpa.print("/sessions/{s}", .{sid_pin});
        defer gpa.free(p);
        const r = try test_http.request(gpa, io, ua, "PATCH", p, "application/json", "{\"pinned\":true}");
        defer gpa.free(r);
        try testing.expect(std.mem.find(u8, r, "200 OK") != null);
    }

    // 5a. Thread with uploaded picture in `.artifacts/refs/`.
    const sid_art = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_art);
    _ = try store_mod.artifacts.uploadNextRef(&d.engine.store, sid_art, "\x89PNG\r\n\x1a\nfake");

    // 5b. Thread with uploaded picture in `.media/`.
    const sid_med = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_med);
    const med_uri = try store_mod.media.putMediaBytes(&d.engine.store, gpa, sid_med, "\x89PNG\r\n\x1a\nfake2", ".png");
    gpa.free(med_uri);

    // 6. Thread with a scheduled cron job.
    const sid_cron = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_cron);
    var job = try d.engine.crons.createJob(gpa, sid_cron, .{
        .id = "j-keep",
        .every_sec = 3600,
        .mode = .eval,
        .code = "1",
    });
    job.deinit();

    // 7. Thread with an open voice line.
    const sid_voice = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_voice);
    var dummy_ws: std.http.Server.WebSocket = undefined;
    var dummy_conn: voice_ws_mod.ActiveVoiceConn = .{
        .io = io,
        .client_fd = -1,
        .ws = &dummy_ws,
    };
    _ = try d.voice_hub.register(gpa, io, sid_voice, &dummy_conn);
    defer _ = d.voice_hub.unregister(gpa, io, sid_voice, &dummy_conn);

    // 8. Thread with an open `/events` stream.
    const sid_ev = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_ev);
    d.enterSessionEventStream(sid_ev);
    var ev_open = true;
    defer if (ev_open) d.leaveSessionEventStream(sid_ev);

    // Advance fake clock well past 24 h: EVERY protected thread survives!
    const future_ts = d.currentUnixSec() + empty_reaper.empty_session_ttl_s + 3600;
    try testing.expectEqual(@as(usize, 0), empty_reaper.reapEmptySessionsAt(&d, future_ts));
    try testing.expect(sessionExists(&d, sid_turn));
    try testing.expect(sessionExists(&d, sid_title));
    try testing.expect(sessionExists(&d, sid_proj));
    try testing.expect(sessionExists(&d, sid_pin));
    try testing.expect(sessionExists(&d, sid_art));
    try testing.expect(sessionExists(&d, sid_med));
    try testing.expect(sessionExists(&d, sid_cron));
    try testing.expect(sessionExists(&d, sid_voice));
    try testing.expect(sessionExists(&d, sid_ev));

    // Once `/events` stream closes, `sid_ev` becomes eligible and is reaped!
    d.leaveSessionEventStream(sid_ev);
    ev_open = false;
    try testing.expectEqual(@as(usize, 1), empty_reaper.reapEmptySessionsAt(&d, future_ts));
    try testing.expect(!sessionExists(&d, sid_ev));
    try testing.expect(sessionExists(&d, sid_voice));
}

test "#104: locked vault defers empty-session cleanup until vault is unlocked" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_path});
    defer gpa.free(sock_path);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sessions_dir,
        .llm_override = mock.client(),
        .auto_title = false,
    });
    const th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        d.deinit();
    }

    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Initialize encrypted vault (fast test Argon2 params) and create an empty encrypted session.
    const r_init = try test_http.postJson(
        gpa,
        io,
        ua,
        "/vault/init",
        "{\"passphrase\":\"test-vault-pass\",\"label\":\"test\",\"argon2_t\":1,\"argon2_m\":1024,\"argon2_p\":1}",
    );
    defer gpa.free(r_init);
    try testing.expect(std.mem.find(u8, r_init, "200 OK") != null);

    const sid_enc = try createSessionViaHttp(gpa, io, ua, "{}");
    defer gpa.free(sid_enc);
    var refs = try d.engine.store.loadRefs(sid_enc);
    const created_ts = refs.refs.created_ts;
    refs.deinit();

    // 2. Lock the vault and move fake clock past 24 h.
    const r_lock = try test_http.postJson(gpa, io, ua, "/vault/lock", "{}");
    defer gpa.free(r_lock);
    try testing.expect(std.mem.find(u8, r_lock, "200 OK") != null);

    d.test_now_s = created_ts + empty_reaper.empty_session_ttl_s + 60;
    try testing.expect(d.isVaultLocked());
    try testing.expectEqual(@as(usize, 0), d.reapEmptySessionsIfDue());
    try testing.expectEqual(@as(usize, 0), empty_reaper.reapEmptySessionsAt(&d, d.test_now_s.?));

    // 3. Unlock the vault via HTTP: deferred empty-session cleanup runs immediately!
    const r_unlock = try test_http.postJson(
        gpa,
        io,
        ua,
        "/vault/unlock",
        "{\"passphrase\":\"test-vault-pass\"}",
    );
    defer gpa.free(r_unlock);
    try testing.expect(std.mem.find(u8, r_unlock, "200 OK") != null);

    try testing.expect(!sessionExists(&d, sid_enc));
    try testing.expect(try hasSessionDeletedEvent(&d, gpa, sid_enc));
}
