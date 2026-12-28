//! Integration tests for `#67`: strict artifact session existence (`404`),
//! no cleartext fallback when vault exists (`423` / transparent encryption on write),
//! lock-serialized write vs delete, and `DELETE /sessions/:id` cancelling in-flight drawing.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const store = @import("store");
const daemon = @import("root.zig");
const test_http = @import("test_http.zig");

const testing = std.testing;
const png_sig = "\x89PNG\r\n\x1a\nTEST_PNG_PAYLOAD_67";

/// Recursively checks whether ANY file under `dir_path` contains the raw PNG magic bytes.
fn dirContainsPngSignature(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !bool {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try gpa.print("{s}/{s}", .{ dir_path, entry.name });
        defer gpa.free(child);
        if (entry.kind == .directory) {
            if (try dirContainsPngSignature(gpa, io, child)) return true;
        } else if (entry.kind == .file) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, child, gpa, .limited(2 << 20));
            defer gpa.free(bytes);
            if (std.mem.find(u8, bytes, "\x89PNG\r\n\x1a\n") != null) return true;
        }
    }
    return false;
}

test "artifacts #67: write/upload/list after deletion returns 404, vault locked returns 423, pre-vault session encrypts on next write" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(sess_dir);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var emb = try daemon.Embedded.start(gpa, io, sess_dir, null, "http://127.0.0.1:1", mock.client());
    defer emb.deinit();
    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());

    // 1. Pre-vault plain session created BEFORE vault init.
    const old_sid = try emb.daemon.engine.store.createSession(sess_dir, "mock", "sys");
    defer gpa.free(old_sid);
    try store.artifacts.writeArtifact(&emb.daemon.engine.store, old_sid, "base.png", png_sig);
    try testing.expect(try dirContainsPngSignature(gpa, io, sess_dir));

    // 2. Initialize vault (unlocked). Pre-vault session MUST stay readable!
    try emb.daemon.engine.store.vaultInit("pass-67-test", "unit", .{ .t = 1, .m = 64, .p = 1 });
    {
        const get_old_list = try gpa.print("/sessions/{s}/artifacts", .{old_sid});
        defer gpa.free(get_old_list);
        const r_list = try test_http.get(gpa, io, ua, get_old_list);
        defer gpa.free(r_list);
        try testing.expect(std.mem.find(u8, r_list, "200 OK") != null);
        try testing.expect(std.mem.find(u8, r_list, "\"base\":true") != null);

        const get_old_base = try gpa.print("/sessions/{s}/artifacts/base.png", .{old_sid});
        defer gpa.free(get_old_base);
        const r_base = try test_http.get(gpa, io, ua, get_old_base);
        defer gpa.free(r_base);
        try testing.expect(std.mem.find(u8, r_base, "200 OK") != null);
        try testing.expect(std.mem.endsWith(u8, r_base, png_sig));
    }

    // 3. Vault locked -> writing to pre-vault session MUST return 423 (never cleartext!).
    emb.daemon.engine.store.vaultLock();
    {
        const put_old = try gpa.print("/sessions/{s}/artifacts/final.png", .{old_sid});
        defer gpa.free(put_old);
        const r_locked = try test_http.request(gpa, io, ua, "PUT", put_old, "image/png", png_sig);
        defer gpa.free(r_locked);
        try testing.expect(std.mem.find(u8, r_locked, "423") != null);
    }

    // 4. Unlock vault -> next write to pre-vault session encrypts it & all its artifacts (zero PNG signature on disk!).
    try emb.daemon.engine.store.vaultUnlock("pass-67-test", null, null);
    {
        const put_old = try gpa.print("/sessions/{s}/artifacts/final.png", .{old_sid});
        defer gpa.free(put_old);
        const r_put = try test_http.request(gpa, io, ua, "PUT", put_old, "image/png", png_sig);
        defer gpa.free(r_put);
        try testing.expect(std.mem.find(u8, r_put, "200 OK") != null);
        try testing.expect(!(try dirContainsPngSignature(gpa, io, sess_dir)));

        // Both base.png (migrated) and final.png (new) decrypt cleanly!
        const r_final = try test_http.get(gpa, io, ua, put_old);
        defer gpa.free(r_final);
        try testing.expect(std.mem.endsWith(u8, r_final, png_sig));
    }

    // 5. Vault locked on encrypted session -> 423 on write, upload, and list, zero PNG on disk.
    emb.daemon.engine.store.vaultLock();
    {
        const p_put = try gpa.print("/sessions/{s}/artifacts/iters/iter_01.png", .{old_sid});
        defer gpa.free(p_put);
        const r1 = try test_http.request(gpa, io, ua, "PUT", p_put, "image/png", png_sig);
        defer gpa.free(r1);
        try testing.expect(std.mem.find(u8, r1, "423") != null);

        const p_up = try gpa.print("/sessions/{s}/artifacts/upload", .{old_sid});
        defer gpa.free(p_up);
        const r2 = try test_http.request(gpa, io, ua, "POST", p_up, "image/png", png_sig);
        defer gpa.free(r2);
        try testing.expect(std.mem.find(u8, r2, "423") != null);

        const p_ls = try gpa.print("/sessions/{s}/artifacts", .{old_sid});
        defer gpa.free(p_ls);
        const r3 = try test_http.get(gpa, io, ua, p_ls);
        defer gpa.free(r3);
        try testing.expect(std.mem.find(u8, r3, "423") != null);
        try testing.expect(!(try dirContainsPngSignature(gpa, io, sess_dir)));
    }

    // 6. Unlock & delete session -> write, upload, and list ALL return 404, zero .artifacts or PNG on disk!
    try emb.daemon.engine.store.vaultUnlock("pass-67-test", null, null);
    {
        const p_del = try gpa.print("/sessions/{s}", .{old_sid});
        defer gpa.free(p_del);
        const r_del = try test_http.request(gpa, io, ua, "DELETE", p_del, null, null);
        defer gpa.free(r_del);
        try testing.expect(std.mem.find(u8, r_del, "200 OK") != null);

        const p_put = try gpa.print("/sessions/{s}/artifacts/iters/iter_02.png", .{old_sid});
        defer gpa.free(p_put);
        const r_put = try test_http.request(gpa, io, ua, "PUT", p_put, "image/png", png_sig);
        defer gpa.free(r_put);
        try testing.expect(std.mem.find(u8, r_put, "404") != null);

        const p_up = try gpa.print("/sessions/{s}/artifacts/upload", .{old_sid});
        defer gpa.free(p_up);
        const r_up = try test_http.request(gpa, io, ua, "POST", p_up, "image/png", png_sig);
        defer gpa.free(r_up);
        try testing.expect(std.mem.find(u8, r_up, "404") != null);

        const p_ls = try gpa.print("/sessions/{s}/artifacts", .{old_sid});
        defer gpa.free(p_ls);
        const r_ls = try test_http.get(gpa, io, ua, p_ls);
        defer gpa.free(r_ls);
        try testing.expect(std.mem.find(u8, r_ls, "404") != null);

        const adir = try gpa.print("{s}/{s}.artifacts", .{ sess_dir, old_sid });
        defer gpa.free(adir);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, adir, .{}));
        try testing.expect(!(try dirContainsPngSignature(gpa, io, sess_dir)));
    }
}

test "artifacts #67: concurrent write vs deletion leaves zero PNG bytes on disk" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(sess_dir);

    var st = try store.Store.init(gpa, io, sess_dir);
    defer st.deinit();
    try st.vaultInit("pass-race-67", "unit", .{ .t = 1, .m = 64, .p = 1 });

    const sid = try st.createSession(sess_dir, "mock", "sys");
    defer gpa.free(sid);

    const WriteWorker = struct {
        st: *store.Store,
        sid: []const u8,
        fn run(self: @This()) void {
            for (0..8) |i| {
                var rel_buf: [32]u8 = undefined;
                const rel = std.mem.print(&rel_buf, "iters/iter_{d:0>2}.png", .{i + 1}) catch return;
                store.artifacts.writeArtifact(self.st, self.sid, rel, png_sig) catch |err| switch (err) {
                    error.SessionNotFound => return,
                    else => return,
                };
            }
        }
    };
    const wt = try std.Thread.spawn(.{}, WriteWorker.run, .{WriteWorker{ .st = &st, .sid = sid }});
    try st.deleteSession(sid);
    wt.join();

    const adir = try gpa.print("{s}/{s}.artifacts", .{ sess_dir, sid });
    defer gpa.free(adir);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, adir, .{}));
    try testing.expect(!(try dirContainsPngSignature(gpa, io, sess_dir)));
}

test "artifacts #67: DELETE /sessions/:id cancels in-flight drawing via POST /v1/cancel" {
    const gpa = testing.allocator;
    const io = testing.io;

    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    var img_started = std.atomic.Value(bool).init(false);
    var saw_cancel = std.atomic.Value(bool).init(false);

    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        img_started: *std.atomic.Value(bool),
        saw_cancel: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            // Connection 1: slow image stream that blocks in `waiting` until cancel arrives.
            const s1 = self.srv.accept(self.io) catch return;
            defer s1.close(self.io);
            var rbuf1: [2048]u8 = undefined;
            var sr1 = s1.reader(self.io, &rbuf1);
            var req1_buf: [256]u8 = undefined;
            _ = protocol.wire.readLineBuf(&sr1.interface, &req1_buf) catch return;
            var clen: usize = 0;
            var hdr_buf: [256]u8 = undefined;
            while (true) {
                const hl = protocol.wire.readLineBuf(&sr1.interface, &hdr_buf) catch return;
                if (hl.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                }
            }
            var skip_buf: [512]u8 = undefined;
            if (clen > 0 and clen <= skip_buf.len) sr1.interface.readSliceAll(skip_buf[0..clen]) catch return;

            var wbuf1: [512]u8 = undefined;
            var sw1 = s1.writer(self.io, &wbuf1);
            sw1.interface.writeAll(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                    "data: {\"type\":\"stage\",\"image\":0,\"stage\":\"waiting\"}\n\n",
            ) catch return;
            sw1.interface.flush() catch return;
            self.img_started.store(true, .release);

            // Connection 2: POST /v1/cancel triggered immediately by DELETE /sessions/:id!
            const s2 = self.srv.accept(self.io) catch return;
            defer s2.close(self.io);
            var rbuf2: [1024]u8 = undefined;
            var sr2 = s2.reader(self.io, &rbuf2);
            var req2_buf: [256]u8 = undefined;
            const req2 = protocol.wire.readLineBuf(&sr2.interface, &req2_buf) catch return;
            if (std.mem.find(u8, req2, "/v1/cancel") != null) {
                self.saw_cancel.store(true, .release);
            }
            var wbuf2: [256]u8 = undefined;
            var sw2 = s2.writer(self.io, &wbuf2);
            sw2.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch return;
            sw2.interface.flush() catch return;
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .img_started = &img_started,
        .saw_cancel = &saw_cancel,
    }});
    var up_joined = false;
    defer if (!up_joined) up_th.join();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(sess_dir);
    const up_url = try gpa.print("http://127.0.0.1:{d}", .{up_port});
    defer gpa.free(up_url);

    var mock: llm.MockClient = .{ .replies = &.{} };
    var emb = try daemon.Embedded.start(gpa, io, sess_dir, null, up_url, mock.client());
    defer emb.deinit();
    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());

    const sid = try emb.daemon.engine.store.createSession(sess_dir, "mock", "sys");
    defer gpa.free(sid);

    // Start streaming image generation tied to `sid` in background thread.
    const ImgClient = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        ua: std.Io.net.UnixAddress,
        sid: []const u8,
        fn run(self: @This()) void {
            const body = self.gpa.print(
                "{{\"prompt\":\"cat\",\"stream\":true,\"session_id\":\"{s}\",\"call_id\":\"c-67\"}}",
                .{self.sid},
            ) catch return;
            defer self.gpa.free(body);
            if (test_http.postJson(self.gpa, self.io, self.ua, "/v1/images/generations", body)) |resp| {
                self.gpa.free(resp);
            } else |err| {
                // Expected when DELETE /sessions/:id aborts the in-flight image stream.
                std.log.scoped(.daemon).debug("test image stream aborted as expected: {t}", .{err});
            }
        }
    };
    const img_th = try std.Thread.spawn(.{}, ImgClient.run, .{ImgClient{
        .gpa = gpa,
        .io = io,
        .ua = ua,
        .sid = sid,
    }});
    var img_joined = false;
    defer if (!img_joined) img_th.join();

    // Wait until upstream image request is in-flight (`waiting` stage).
    var wait_ms: u32 = 0;
    while (!img_started.load(.acquire) and wait_ms < 2000) : (wait_ms += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }

    // Delete the session while drawing is blocked in `waiting`!
    const del_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(del_path);
    const del_resp = try test_http.request(gpa, io, ua, "DELETE", del_path, null, null);
    defer gpa.free(del_resp);

    img_th.join();
    img_joined = true;
    up_th.join();
    up_joined = true;

    try testing.expect(img_started.load(.acquire));
    try testing.expect(std.mem.find(u8, del_resp, "200 OK") != null);
    try testing.expect(saw_cancel.load(.acquire));
    try testing.expect(!(try dirContainsPngSignature(gpa, io, sess_dir)));
}
