//! End-to-end tests for `#91` (private picture sessions):
//! - Zero disk writes across drafts, retouch, final; `cache-control: no-store` on `p-*` and sealed vault sessions (`#124`).
//! - Shared media/artifact byte deduplication, quota hit mid-batch keeps finished pictures readable, never silently evicts older private sessions.
//! - `DELETE /sessions/p-*` stops active drawing, returns 404 on session/media/artifacts, evicts Neutrino namespace AND sends `DELETE /v1/media/:sha256` for exclusive media (best-effort when Neutrino unreachable).
//! - Automatic idle expiration after configured `private_idle_ttl_s`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

const Allocator = std.mem.Allocator;

fn makePngBytes(gpa: Allocator, size: usize, tag: u8) ![]u8 {
    var buf = try gpa.alloc(u8, @max(size, 32));
    @memcpy(buf[0..8], &protocol.png_meta.signature);
    std.mem.writeInt(u32, buf[8..12], 13, .big);
    @memcpy(buf[12..16], "IHDR");
    std.mem.writeInt(u32, buf[16..20], 512, .big);
    std.mem.writeInt(u32, buf[20..24], 512, .big);
    @memset(buf[24..], tag);
    return buf;
}

fn dirIsEmpty(io: std.Io, path: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    return (try it.next(io)) == null;
}

test "#91: private picture session leaves zero files on disk, sends no-store/private cache headers, dedups quota, deletes media in neutrino, and reaps when idle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Mock Neutrino recording DELETE /v1/cache/namespace/* and DELETE /v1/media/* requests!
    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    var mu = std.Io.Mutex.init;
    var stop_up = std.atomic.Value(bool).init(false);
    var deleted_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (deleted_paths.items) |p| gpa.free(p);
        deleted_paths.deinit(gpa);
    }

    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        gpa: Allocator,
        mu: *std.Io.Mutex,
        stop: *std.atomic.Value(bool),
        deleted_paths: *std.ArrayList([]u8),
        fn run(self: @This()) void {
            while (!self.stop.load(.acquire)) {
                const stream = self.srv.accept(self.io) catch break;
                defer stream.close(self.io);
                if (self.stop.load(.acquire)) break;
                var rbuf: [2048]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch continue;
                var hdr_buf: [512]u8 = undefined;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &hdr_buf) catch break;
                    if (hl.len == 0) break;
                }
                if (std.mem.startsWith(u8, req_line, "DELETE ")) {
                    self.mu.lockUncancelable(self.io);
                    if (self.gpa.dupe(u8, req_line)) |dup| {
                        self.deleted_paths.append(self.gpa, dup) catch self.gpa.free(dup);
                    } else |_| {
                        // Ignore OOM in test recorder.
                    }
                    self.mu.unlock(self.io);
                }
                var wbuf: [512]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch continue;
                sw.interface.flush() catch continue;
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .gpa = gpa,
        .mu = &mu,
        .stop = &stop_up,
        .deleted_paths = &deleted_paths,
    }});
    defer {
        stop_up.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", up_port)) |a| {
            if (a.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {
                // Server already closed.
            }
        } else |_| {
            // Static loopback address parse.
        }
        up_th.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    // Tight per-session quota (1500 B) so 2 images (600 B each) fit (even stored as BOTH media + artifact!),
    // while a 3rd 600 B image hits quota mid-batch without losing the first 2!
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = up_url,
        .private_idle_ttl_s = 10,
        .private_max_session_bytes = 1500,
        .private_max_total_bytes = 2500,
    });
    defer d.deinit();

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Create private session `p-...`.
    const c_body = try gpa.print("{{\"cwd\":\"{s}\",\"private\":true}}", .{tmp_abs});
    defer gpa.free(c_body);
    const r_cr = try test_http.postJson(gpa, io, ua, "/sessions", c_body);
    defer gpa.free(r_cr);
    try std.testing.expect(std.mem.find(u8, r_cr, "201 Created") != null);
    const body_start = std.mem.find(u8, r_cr, "\r\n\r\n").? + 4;
    const s_cr = try std.json.parseFromSlice(protocol.SessionSummary, gpa, r_cr[body_start..], .{ .ignore_unknown_fields = true });
    defer s_cr.deinit();
    const sid = s_cr.value.id;
    try std.testing.expect(protocol.isPrivateSessionId(sid));

    // 2. Store two 600-byte PNGs as BOTH media AND artifacts (drafts + final) -> deduped = 1200 B (< 1500 B)!
    const png1 = try makePngBytes(gpa, 600, 0x11);
    defer gpa.free(png1);
    const png2 = try makePngBytes(gpa, 600, 0x22);
    defer gpa.free(png2);
    const png3 = try makePngBytes(gpa, 600, 0x33);
    defer gpa.free(png3);

    const mref1 = try d.engine.store.putMedia(gpa, sid, "png", png1);
    defer gpa.free(mref1);
    const mref2 = try d.engine.store.putMedia(gpa, sid, "png", png2);
    defer gpa.free(mref2);
    const p1_url = try gpa.print("/sessions/{s}/artifacts/iters/iter_01.png", .{sid});
    defer gpa.free(p1_url);
    const p2_url = try gpa.print("/sessions/{s}/artifacts/final.png", .{sid});
    defer gpa.free(p2_url);
    const p3_url = try gpa.print("/sessions/{s}/artifacts/iters/iter_03.png", .{sid});
    defer gpa.free(p3_url);

    const r_put1 = try test_http.request(gpa, io, ua, "PUT", p1_url, "image/png", png1);
    defer gpa.free(r_put1);
    try std.testing.expect(std.mem.find(u8, r_put1, "200 OK") != null);
    const r_put2 = try test_http.request(gpa, io, ua, "PUT", p2_url, "image/png", png2);
    defer gpa.free(r_put2);
    try std.testing.expect(std.mem.find(u8, r_put2, "200 OK") != null);

    // 3rd image pushes over 1500 B -> clear 413 error, AND the first 2 pictures remain readable!
    const r_put3 = try test_http.request(gpa, io, ua, "PUT", p3_url, "image/png", png3);
    defer gpa.free(r_put3);
    try std.testing.expect(std.mem.find(u8, r_put3, "413 Payload Too Large") != null);

    // 3. Browser `cache-control: no-store` on BOTH `/media/` and `/artifacts/` for `p-*`, and ZERO files on disk!
    const m1_url = try gpa.print("/sessions/{s}/media/{s}", .{ sid, store.media.mediaFilename(mref1).? });
    defer gpa.free(m1_url);
    const r_m1 = try test_http.get(gpa, io, ua, m1_url);
    defer gpa.free(r_m1);
    try std.testing.expect(std.mem.find(u8, r_m1, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_m1, "cache-control: no-store") != null);

    const r_a2 = try test_http.get(gpa, io, ua, p2_url);
    defer gpa.free(r_a2);
    try std.testing.expect(std.mem.find(u8, r_a2, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_a2, "cache-control: no-store") != null);

    const a_list_url = try gpa.print("/sessions/{s}/artifacts", .{sid});
    defer gpa.free(a_list_url);
    const r_alist = try test_http.get(gpa, io, ua, a_list_url);
    defer gpa.free(r_alist);
    try std.testing.expect(std.mem.find(u8, r_alist, "cache-control: no-store") != null);

    // Zero files created in `sessions/`!
    try std.testing.expect(try dirIsEmpty(io, sess_dir));

    // 4. DELETE `/sessions/p-*`: session, media, and artifacts all answer 404; Neutrino asked to evict namespace + DELETE /v1/media/:sha!
    const del_url = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(del_url);
    const r_del = try test_http.request(gpa, io, ua, "DELETE", del_url, "application/json", "");
    defer gpa.free(r_del);
    try std.testing.expect(std.mem.find(u8, r_del, "200 OK") != null);

    const r_m1_404 = try test_http.get(gpa, io, ua, m1_url);
    defer gpa.free(r_m1_404);
    try std.testing.expect(std.mem.find(u8, r_m1_404, "404 Not Found") != null);
    const r_a2_404 = try test_http.get(gpa, io, ua, p2_url);
    defer gpa.free(r_a2_404);
    try std.testing.expect(std.mem.find(u8, r_a2_404, "404 Not Found") != null);
    const r_s_404 = try test_http.get(gpa, io, ua, del_url);
    defer gpa.free(r_s_404);
    try std.testing.expect(std.mem.find(u8, r_s_404, "404 Not Found") != null);

    const sha1 = store.media.mediaSha256Hex(store.media.mediaFilename(mref1).?).?;
    var saw_ns_evict = false;
    var saw_media_del = false;
    mu.lockUncancelable(io);
    for (deleted_paths.items) |dp| {
        if (std.mem.find(u8, dp, "/v1/cache/namespace/") != null) saw_ns_evict = true;
        if (std.mem.find(u8, dp, sha1) != null and std.mem.find(u8, dp, "/v1/media/") != null) saw_media_del = true;
    }
    mu.unlock(io);
    try std.testing.expect(saw_ns_evict);
    try std.testing.expect(saw_media_del);

    // 5. Idle expiration: private session idle past `private_idle_ttl_s` is reaped automatically!
    const idle_sid = try d.engine.store.createSessionOpts(tmp_abs, "mock", "sys", &.{}, true);
    defer gpa.free(idle_sid);
    d.engine.store.mu.lockUncancelable(io);
    d.engine.store.mem.setLastActivityForTest(idle_sid, 1);
    d.engine.store.mu.unlock(io);
    try std.testing.expectEqual(@as(usize, 1), d.reapIdlePrivateSessions());
    try std.testing.expectError(error.SessionNotFound, d.engine.store.loadRefs(idle_sid));

    // 6. Plain (non-vault) session keeps its immutable cache headers; sealed vault session answers
    //    `cache-control: no-store` on BOTH `/media/` and `/artifacts/` so the browser never keeps clear copies (`#124`).
    const plain_sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(plain_sid);
    const plain_mref = try d.engine.store.putMedia(gpa, plain_sid, "png", png1);
    defer gpa.free(plain_mref);
    const plain_a_url = try gpa.print("/sessions/{s}/artifacts/iters/iter_01.png", .{plain_sid});
    defer gpa.free(plain_a_url);
    const r_pput = try test_http.request(gpa, io, ua, "PUT", plain_a_url, "image/png", png1);
    defer gpa.free(r_pput);
    try std.testing.expect(std.mem.find(u8, r_pput, "200 OK") != null);
    const plain_m_url = try gpa.print("/sessions/{s}/media/{s}", .{ plain_sid, store.media.mediaFilename(plain_mref).? });
    defer gpa.free(plain_m_url);
    const r_pm = try test_http.get(gpa, io, ua, plain_m_url);
    defer gpa.free(r_pm);
    try std.testing.expect(std.mem.find(u8, r_pm, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_pm, "cache-control: public, max-age=31536000, immutable") != null);
    const r_pa = try test_http.get(gpa, io, ua, plain_a_url);
    defer gpa.free(r_pa);
    try std.testing.expect(std.mem.find(u8, r_pa, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_pa, "cache-control: no-store") == null);

    try d.engine.store.vaultInit("vault-pass-91", "test", .{ .t = 1, .m = 8, .p = 1 });
    const enc_sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(enc_sid);
    const enc_mref = try d.engine.store.putMedia(gpa, enc_sid, "png", png1);
    defer gpa.free(enc_mref);
    const enc_a_url = try gpa.print("/sessions/{s}/artifacts/iters/iter_01.png", .{enc_sid});
    defer gpa.free(enc_a_url);
    const r_eput = try test_http.request(gpa, io, ua, "PUT", enc_a_url, "image/png", png1);
    defer gpa.free(r_eput);
    try std.testing.expect(std.mem.find(u8, r_eput, "200 OK") != null);
    const enc_m_url = try gpa.print("/sessions/{s}/media/{s}", .{ enc_sid, store.media.mediaFilename(enc_mref).? });
    defer gpa.free(enc_m_url);
    const r_em = try test_http.get(gpa, io, ua, enc_m_url);
    defer gpa.free(r_em);
    try std.testing.expect(std.mem.find(u8, r_em, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_em, "cache-control: no-store") != null);
    try std.testing.expect(std.mem.find(u8, r_em, "cache-control: public") == null);
    try std.testing.expect(std.mem.find(u8, r_em, "max-age=") == null);

    const r_ea = try test_http.get(gpa, io, ua, enc_a_url);
    defer gpa.free(r_ea);
    try std.testing.expect(std.mem.find(u8, r_ea, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_ea, "cache-control: no-store") != null);
    try std.testing.expect(std.mem.find(u8, r_ea, "cache-control: private") == null);

    const enc_alist_url = try gpa.print("/sessions/{s}/artifacts", .{enc_sid});
    defer gpa.free(enc_alist_url);
    const r_ealist = try test_http.get(gpa, io, ua, enc_alist_url);
    defer gpa.free(r_ealist);
    try std.testing.expect(std.mem.find(u8, r_ealist, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_ealist, "cache-control: no-store") != null);
}

test "#91: DELETE during an active drawing cancels cleanly and deletes the private session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Mock Neutrino that holds an SSE drawing open until cancelled (or /v1/cancel arrives).
    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();
    var drawing_started = std.atomic.Value(bool).init(false);
    var stop_up = std.atomic.Value(bool).init(false);

    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        drawing_started: *std.atomic.Value(bool),
        stop_up: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            while (!self.stop_up.load(.acquire)) {
                const stream = self.srv.accept(self.io) catch break;
                defer stream.close(self.io);
                if (self.stop_up.load(.acquire)) break;
                var rbuf: [2048]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch continue;
                var hdr_buf: [512]u8 = undefined;
                var clen: usize = 0;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &hdr_buf) catch break;
                    if (hl.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var bbuf: [1024]u8 = undefined;
                if (clen > 0) sr.interface.readSliceAll(bbuf[0..@min(clen, bbuf.len)]) catch continue;
                var wbuf: [1024]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/images/generations") != null) {
                    sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                        "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":1,\"steps\":8}\n\n") catch continue;
                    sw.interface.flush() catch continue;
                    self.drawing_started.store(true, .release);
                    var w: usize = 0;
                    while (!self.stop_up.load(.acquire) and w < 2000) : (w += 10) {
                        self.io.sleep(.fromMilliseconds(10), .awake) catch break;
                    }
                } else {
                    if (std.mem.find(u8, req_line, "/v1/cancel") != null) {
                        self.stop_up.store(true, .release);
                    }
                    sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch continue;
                    sw.interface.flush() catch continue;
                }
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .drawing_started = &drawing_started,
        .stop_up = &stop_up,
    }});
    defer {
        stop_up.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", up_port)) |a| {
            if (a.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {
                // Server already closed.
            }
        } else |_| {
            // Static loopback address parse.
        }
        up_th.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    const tc = [_]protocol.ToolCall{.{ .id = "call_1", .name = "generate_image", .arguments = "{}" }};
    const replies = [_]llm.MockReply{.{ .content = "", .tool_calls = &tc }};
    var mock: llm.MockClient = .{ .replies = &replies, .io = io };

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = up_url,
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ct = [_]protocol.ClientToolDef{.{ .name = "generate_image", .description = "draw", .step = "image", .timeout_ms = 10_000 }};
    const sid = try d.engine.store.createSessionOpts(tmp_abs, "mock", "sys", &ct, true);
    defer gpa.free(sid);

    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    const TurnCtx = struct {
        gpa: Allocator,
        io: std.Io,
        ua: std.Io.net.UnixAddress,
        sid: []const u8,
        fn run(self: @This()) void {
            const p = self.gpa.print("/sessions/{s}/turns", .{self.sid}) catch return;
            defer self.gpa.free(p);
            const r = test_http.postJson(self.gpa, self.io, self.ua, p, "{\"content\":\"draw\",\"detach\":true}") catch return;
            self.gpa.free(r);
        }
    };
    const t_th = try std.Thread.spawn(.{}, TurnCtx.run, .{TurnCtx{ .gpa = gpa, .io = io, .ua = ua, .sid = sid }});
    defer t_th.join();

    var waited: usize = 0;
    while (!d.pending_calls.isPending(io, sid, "call_1") and waited < 2000) : (waited += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    try std.testing.expect(d.pending_calls.isPending(io, sid, "call_1"));

    const ImgCtx = struct {
        gpa: Allocator,
        io: std.Io,
        ua: std.Io.net.UnixAddress,
        sid: []const u8,
        fn run(self: @This()) void {
            const b = self.gpa.print("{{\"prompt\":\"x\",\"stream\":true,\"session_id\":\"{s}\",\"call_id\":\"call_1\"}}", .{self.sid}) catch return;
            defer self.gpa.free(b);
            const r = test_http.postJson(self.gpa, self.io, self.ua, "/v1/images/generations", b) catch return;
            self.gpa.free(r);
        }
    };
    const i_th = try std.Thread.spawn(.{}, ImgCtx.run, .{ImgCtx{ .gpa = gpa, .io = io, .ua = ua, .sid = sid }});
    defer i_th.join();

    waited = 0;
    while (!drawing_started.load(.acquire) and waited < 2000) : (waited += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    try std.testing.expect(drawing_started.load(.acquire));

    // DELETE during drawing -> stops drawing cleanly and returns 200 OK!
    const del_url = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(del_url);
    const r_del = try test_http.request(gpa, io, ua, "DELETE", del_url, "application/json", "");
    defer gpa.free(r_del);
    try std.testing.expect(std.mem.find(u8, r_del, "200 OK") != null);
    try std.testing.expectError(error.SessionNotFound, d.engine.store.loadRefs(sid));
}
