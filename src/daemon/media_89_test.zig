//! End-to-end tests for per-picture streaming (`image_done`), immediate media
//! readability (plain, private, and encrypted/locked vault), replay compaction,
//! partial results on cancel, and same-`call_id` isolation (`#89`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const runs_mod = @import("runs.zig");
const test_http = @import("test_http.zig");

const Allocator = std.mem.Allocator;

/// Builds a tiny valid 24-byte PNG header + payload with unique width/height/tag bytes so
/// `parsePngInfo` succeeds and every picture hashes to a distinct SHA-256 sidecar filename.
fn makeDistinctPngBytes(gpa: Allocator, w: u32, h: u32, tag: u8) ![]u8 {
    var buf = try gpa.alloc(u8, 32);
    @memcpy(buf[0..8], &protocol.png_meta.signature);
    std.mem.writeInt(u32, buf[8..12], 13, .big);
    @memcpy(buf[12..16], "IHDR");
    std.mem.writeInt(u32, buf[16..20], w, .big);
    std.mem.writeInt(u32, buf[20..24], h, .big);
    buf[24] = 8;
    buf[25] = 2;
    @memset(buf[26..32], tag);
    return buf;
}

fn encodeB64(gpa: Allocator, raw: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    _ = std.base64.standard.Encoder.encode(out, raw);
    return out;
}

fn countMediaFiles(io: std.Io, mdir: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, mdir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind == .file) n += 1;
    }
    return n;
}

test "#89: four pictures emit image_done in order before next image_step, readable immediately (plain/private/encrypted), deduped with final result" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var pngs: [4][]u8 = undefined;
    var b64s: [4][]u8 = undefined;
    var data_uris: [4][]u8 = undefined;
    for (0..4) |i| {
        pngs[i] = try makeDistinctPngBytes(gpa, 512 + @as(u32, @intCast(i * 16)), 384 + @as(u32, @intCast(i * 16)), @intCast(i + 1));
        b64s[i] = try encodeB64(gpa, pngs[i]);
        data_uris[i] = try gpa.print("data:image/png;base64,{s}", .{b64s[i]});
    }
    defer for (0..4) |i| {
        gpa.free(pngs[i]);
        gpa.free(b64s[i]);
        gpa.free(data_uris[i]);
    };

    // Mock upstream Neutrino streaming 4 pictures sequentially: stage -> step -> image -> ... -> done.
    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        b64s: *const [4][]u8,
        requests: usize,
        fn run(self: @This()) void {
            for (0..self.requests) |_| {
                const stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var lbuf: [512]u8 = undefined;
                _ = protocol.wire.readLineBuf(&sr.interface, &lbuf) catch return;
                var clen: usize = 0;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &lbuf) catch return;
                    if (hl.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var bbuf: [2048]u8 = undefined;
                if (clen > 0) sr.interface.readSliceAll(bbuf[0..@min(clen, bbuf.len)]) catch continue;

                var wbuf: [8192]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return;
                for (0..4) |k| {
                    sw.interface.print(
                        "data: {{\"type\":\"stage\",\"image\":{d},\"images\":4,\"stage\":\"denoise\"}}\n\n" ++
                            "data: {{\"type\":\"step\",\"image\":{d},\"images\":4,\"step\":1,\"steps\":2}}\n\n" ++
                            "data: {{\"type\":\"step\",\"image\":{d},\"images\":4,\"step\":2,\"steps\":2}}\n\n" ++
                            "data: {{\"type\":\"image\",\"image\":{d},\"images\":4,\"seed\":{d},\"b64_json\":\"{s}\",\"media_id\":\"m{d}\"}}\n\n",
                        .{ k, k, k, k, 100 + k, self.b64s[k], k },
                    ) catch return;
                    sw.interface.flush() catch return;
                }
                sw.interface.writeAll("data: {\"type\":\"done\",\"data\":[]}\n\n") catch return;
                sw.interface.flush() catch return;
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .b64s = &b64s,
        .requests = 3,
    }});
    var up_joined = false;
    defer if (!up_joined) up_th.join();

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

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = up_url,
    });
    defer d.deinit();

    // 1. Plain session + live subscriber checking exact event order & immediate HTTP media read.
    const sid_plain = try d.engine.store.createSession(tmp_abs, "test-model", "sys");
    defer gpa.free(sid_plain);
    const run_plain = try d.runs.beginRun(sid_plain, .turn, "draw 4", true, false);
    defer run_plain.release();

    // Attach a live subscriber BEFORE the generation starts so we observe every event in emission order.
    var live_out: std.Io.Writer.Allocating = .init(gpa);
    defer live_out.deinit();
    const SubCtx = struct {
        run: *runs_mod.SessionRun,
        gpa: Allocator,
        out: *std.Io.Writer.Allocating,
        fn stream(self: @This()) void {
            self.run.streamToWriter(self.gpa, &self.out.writer, null, null, null, 0, false, null);
        }
    };
    const sub_th = try std.Thread.spawn(.{}, SubCtx.stream, .{SubCtx{ .run = run_plain, .gpa = gpa, .out = &live_out }});
    var sub_joined = false;
    defer if (!sub_joined) {
        d.runs.completeRun(run_plain, .done);
        sub_th.join();
    };
    while (run_plain.subscribers.load(.acquire) == 0) {
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        n: usize,
        fn serve(self: @This()) void {
            for (0..self.n) |_| _ = self.d.serveOne();
        }
    };

    // 1 POST /v1/images/generations + 4 GET /sessions/:id/media/<file> = 5 requests.
    const d_th1 = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d, .n = 5 }});
    var d1_joined = false;
    defer if (!d1_joined) d_th1.join();

    const gen_body_plain = try gpa.print(
        "{{\"prompt\":\"four cats\",\"n\":4,\"stream\":true,\"session_id\":\"{s}\",\"call_id\":\"call_1\"}}",
        .{sid_plain},
    );
    defer gpa.free(gen_body_plain);
    const r_gen = try test_http.postJson(gpa, io, ua, "/v1/images/generations", gen_body_plain);
    defer gpa.free(r_gen);

    d.runs.completeRun(run_plain, .done);
    sub_th.join();
    sub_joined = true;

    // Parse live SSE stream: 4 image_done in order 0..3, each BEFORE the first image_step of k+1, no raw base64.
    var done_pos: [4]?usize = .{ null, null, null, null };
    var first_step_pos: [4]?usize = .{ null, null, null, null };
    var done_media: [4]?[]u8 = .{ null, null, null, null };
    defer for (done_media) |m_opt| if (m_opt) |m| gpa.free(m);

    var line_idx: usize = 0;
    var it = std.mem.splitScalar(u8, live_out.written(), '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data: ")) continue;
        const json = line["data: ".len..];
        const parsed = try std.json.parseFromSlice(protocol.TurnEvent, gpa, json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const ev = parsed.value;
        if (ev.type == .image_step) {
            const k = ev.image.?;
            if (first_step_pos[k] == null) first_step_pos[k] = line_idx;
        } else if (ev.type == .image_done) {
            const k = ev.image.?;
            try std.testing.expectEqual(@as(u32, 4), ev.images.?);
            try std.testing.expectEqual(@as(i64, @intCast(100 + k)), ev.seed.?);
            try std.testing.expectEqual(@as(u32, 512 + k * 16), ev.w.?);
            try std.testing.expectEqual(@as(u32, 384 + k * 16), ev.h.?);
            try std.testing.expect(std.mem.startsWith(u8, ev.media.?, "media:"));
            try std.testing.expect(std.mem.find(u8, json, b64s[k]) == null); // never raw bytes!
            done_pos[k] = line_idx;
            done_media[k] = try gpa.dupe(u8, ev.media.?);
        }
        line_idx += 1;
    }
    for (0..4) |k| try std.testing.expect(done_pos[k] != null);
    for (0..3) |k| {
        try std.testing.expect(done_pos[k].? < done_pos[k + 1].?);
        try std.testing.expect(done_pos[k].? < first_step_pos[k + 1].?);
    }

    // Immediately readable on GET /sessions/:id/media/<file> for all 4 pictures.
    for (0..4) |k| {
        const fname = store.media.mediaFilename(done_media[k].?).?;
        const mpath = try gpa.print("/sessions/{s}/media/{s}", .{ sid_plain, fname });
        defer gpa.free(mpath);
        const mresp = try test_http.get(gpa, io, ua, mpath);
        defer gpa.free(mresp);
        try std.testing.expect(std.mem.find(u8, mresp, "200 OK") != null);
        const body_start = std.mem.find(u8, mresp, "\r\n\r\n").? + 4;
        try std.testing.expectEqualSlices(u8, pngs[k], mresp[body_start..]);
    }
    d_th1.join();
    d1_joined = true;

    // Final tool result with the exact same 4 images names the IDENTICAL `media:...` refs and keeps each file ONCE.
    const imgs_slice: []const []const u8 = &data_uris;
    const node_id = try d.engine.store.appendNode(sid_plain, .{
        .id = "",
        .kind = .tool,
        .call_id = "call_1",
        .tool_name = "generate_image",
        .content = "done",
        .images = imgs_slice,
        .exit_code = 0,
    });
    defer gpa.free(node_id);
    var lin = try d.engine.store.linearizeHead(sid_plain);
    defer lin.deinit();
    const tool_node = lin.nodes[lin.nodes.len - 1];
    try std.testing.expectEqual(@as(usize, 4), tool_node.images.len);
    for (0..4) |k| {
        try std.testing.expectEqualStrings(done_media[k].?, tool_node.images[k]);
    }
    const mdir = try store.media.mediaDirPathAlloc(gpa, sess_dir, sid_plain);
    defer gpa.free(mdir);
    try std.testing.expectEqual(@as(usize, 4), try countMediaFiles(io, mdir));

    // 2. Private (`p-...`) session: media stored in RAM only and immediately readable via HTTP.
    const sid_priv = try d.engine.store.createSessionOpts(tmp_abs, "test-model", "sys", &.{}, true);
    defer gpa.free(sid_priv);
    const run_priv = try d.runs.beginRun(sid_priv, .turn, "draw priv", true, true);
    defer run_priv.release();

    const d_th2 = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d, .n = 2 }});
    var d2_joined = false;
    defer if (!d2_joined) d_th2.join();

    const gen_body_priv = try gpa.print(
        "{{\"prompt\":\"priv\",\"n\":4,\"stream\":true,\"session_id\":\"{s}\",\"call_id\":\"call_1\"}}",
        .{sid_priv},
    );
    defer gpa.free(gen_body_priv);
    const r_priv = try test_http.postJson(gpa, io, ua, "/v1/images/generations", gen_body_priv);
    defer gpa.free(r_priv);
    d.runs.completeRun(run_priv, .done);

    var priv_out: std.Io.Writer.Allocating = .init(gpa);
    defer priv_out.deinit();
    run_priv.streamToWriter(gpa, &priv_out.writer, null, null, null, 0, false, null);
    const priv_m0 = extractFirstMediaRef(priv_out.written()).?;
    const priv_path = try gpa.print("/sessions/{s}/media/{s}", .{ sid_priv, store.media.mediaFilename(priv_m0).? });
    defer gpa.free(priv_path);
    const priv_get = try test_http.get(gpa, io, ua, priv_path);
    defer gpa.free(priv_get);
    try std.testing.expect(std.mem.find(u8, priv_get, "200 OK") != null);
    d_th2.join();
    d2_joined = true;

    // 3. Encrypted vault session: readable while unlocked, 423 Locked once vault is locked.
    try d.engine.store.vaultInit("test-passphrase-89", "test", .{ .t = 1, .m = 8, .p = 1 });
    const sid_enc = try d.engine.store.createSession(tmp_abs, "test-model", "sys");
    defer gpa.free(sid_enc);
    try std.testing.expect(d.engine.store.isSessionEncrypted(sid_enc));
    const run_enc = try d.runs.beginRun(sid_enc, .turn, "draw enc", true, true);
    defer run_enc.release();

    const d_th3 = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d, .n = 3 }});
    var d3_joined = false;
    defer if (!d3_joined) d_th3.join();

    const gen_body_enc = try gpa.print(
        "{{\"prompt\":\"enc\",\"n\":4,\"stream\":true,\"session_id\":\"{s}\",\"call_id\":\"call_1\"}}",
        .{sid_enc},
    );
    defer gpa.free(gen_body_enc);
    const r_enc = try test_http.postJson(gpa, io, ua, "/v1/images/generations", gen_body_enc);
    defer gpa.free(r_enc);
    d.runs.completeRun(run_enc, .done);

    var enc_out: std.Io.Writer.Allocating = .init(gpa);
    defer enc_out.deinit();
    run_enc.streamToWriter(gpa, &enc_out.writer, null, null, null, 0, false, null);
    const enc_m0 = extractFirstMediaRef(enc_out.written()).?;
    try std.testing.expect(std.mem.endsWith(u8, enc_m0, ".enc"));
    const enc_path = try gpa.print("/sessions/{s}/media/{s}", .{ sid_enc, store.media.mediaFilename(enc_m0).? });
    defer gpa.free(enc_path);
    const enc_ok = try test_http.get(gpa, io, ua, enc_path);
    defer gpa.free(enc_ok);
    try std.testing.expect(std.mem.find(u8, enc_ok, "200 OK") != null);

    d.engine.store.vaultLock();
    const enc_locked = try test_http.get(gpa, io, ua, enc_path);
    defer gpa.free(enc_locked);
    try std.testing.expect(std.mem.find(u8, enc_locked, "423 Locked") != null);

    d_th3.join();
    d3_joined = true;
    up_th.join();
    up_joined = true;
}

test "#89: late joiner during third picture gets two image_done and one image_step; two call_1 calls stay separate" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = runs_mod.RunRegistry.init(gpa, io);
    defer reg.deinit();

    // Part A: late joiner during picture 3 (0-based image=2).
    const run = try reg.beginRun("s-late", .turn, "draw 4", true, false);
    defer run.release();

    run.pushEvent(.{ .type = .tool_call_request, .call_id = "call_1", .name = "generate_image", .arguments = "{}" });
    for (0..2) |k| {
        const idx: u32 = @intCast(k);
        var mbuf: [32]u8 = undefined;
        const mref = try std.mem.print(&mbuf, "media:pic{d}.png", .{k});
        run.pushEvent(.{ .type = .image_stage, .call_id = "call_1", .image = idx, .images = 4, .stage = "denoise" });
        run.pushEvent(.{ .type = .image_step, .call_id = "call_1", .image = idx, .images = 4, .step = .{ .num = 1 }, .steps = 4 });
        run.pushEvent(.{ .type = .image_step, .call_id = "call_1", .image = idx, .images = 4, .step = .{ .num = 4 }, .steps = 4 });
        run.pushEvent(.{ .type = .image_stage, .call_id = "call_1", .image = idx, .images = 4, .stage = "decode" });
        run.pushEvent(.{ .type = .image_done, .call_id = "call_1", .image = idx, .images = 4, .media = mref, .w = 512, .h = 512, .seed = @intCast(k) });
    }
    // Picture 3 is mid-denoising (steps 1 and 2).
    run.pushEvent(.{ .type = .image_step, .call_id = "call_1", .image = 2, .images = 4, .step = .{ .num = 1 }, .steps = 4 });
    run.pushEvent(.{ .type = .image_step, .call_id = "call_1", .image = 2, .images = 4, .step = .{ .num = 2 }, .steps = 4 });
    reg.completeRun(run, .done);

    var replay: std.Io.Writer.Allocating = .init(gpa);
    defer replay.deinit();
    run.streamToWriter(gpa, &replay.writer, null, null, null, 0, false, null);

    var done_count: usize = 0;
    var step_count: usize = 0;
    var stage_count: usize = 0;
    var it = std.mem.splitScalar(u8, replay.written(), '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data: ")) continue;
        const parsed = try std.json.parseFromSlice(protocol.TurnEvent, gpa, line["data: ".len..], .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        switch (parsed.value.type) {
            .image_done => done_count += 1,
            .image_step => {
                step_count += 1;
                try std.testing.expectEqual(@as(u32, 2), parsed.value.image.?);
                try std.testing.expectEqual(@as(u32, 2), parsed.value.step.?.num);
            },
            .image_stage => stage_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), done_count);
    try std.testing.expectEqual(@as(usize, 1), step_count);
    try std.testing.expectEqual(@as(usize, 0), stage_count);

    // Part B: Two calls BOTH named `call_1` in the same turn keep their own pictures separately.
    const run2 = try reg.beginRun("s-dup-cid", .turn, "two steps", true, false);
    defer run2.release();

    // First `call_1`: 2 pictures.
    run2.pushEvent(.{ .type = .tool_call_request, .call_id = "call_1", .name = "generate_image", .arguments = "{}" });
    run2.pushEvent(.{ .type = .image_step, .call_id = "call_1", .image = 0, .images = 2, .step = .{ .num = 1 }, .steps = 2 });
    run2.pushEvent(.{ .type = .image_done, .call_id = "call_1", .image = 0, .images = 2, .media = "media:first0.png", .w = 512, .h = 512, .seed = 1 });
    run2.pushEvent(.{ .type = .image_done, .call_id = "call_1", .image = 1, .images = 2, .media = "media:first1.png", .w = 512, .h = 512, .seed = 2 });
    run2.pushEvent(.{ .type = .tool_end, .call_id = "call_1", .name = "generate_image", .exit_code = 0 });

    // Second `call_1`: 1 picture (index 0 must NOT overwrite `first0.png`!).
    run2.pushEvent(.{ .type = .tool_call_request, .call_id = "call_1", .name = "generate_image", .arguments = "{}" });
    run2.pushEvent(.{ .type = .image_stage, .call_id = "call_1", .image = 0, .images = 1, .stage = "denoise" });
    run2.pushEvent(.{ .type = .image_step, .call_id = "call_1", .image = 0, .images = 1, .step = .{ .num = 1 }, .steps = 2 });
    run2.pushEvent(.{ .type = .image_done, .call_id = "call_1", .image = 0, .images = 1, .media = "media:second0.png", .w = 1024, .h = 1024, .seed = 3 });
    run2.pushEvent(.{ .type = .tool_end, .call_id = "call_1", .name = "generate_image", .exit_code = 0 });
    reg.completeRun(run2, .done);

    var rep2: std.Io.Writer.Allocating = .init(gpa);
    defer rep2.deinit();
    run2.streamToWriter(gpa, &rep2.writer, null, null, null, 0, false, null);
    const s2 = rep2.written();
    try std.testing.expect(std.mem.find(u8, s2, "media:first0.png") != null);
    try std.testing.expect(std.mem.find(u8, s2, "media:first1.png") != null);
    try std.testing.expect(std.mem.find(u8, s2, "media:second0.png") != null);
    try std.testing.expect(std.mem.find(u8, s2, "\"type\":\"image_step\"") == null);
    try std.testing.expect(std.mem.find(u8, s2, "\"type\":\"image_stage\"") == null);
}

test "#89: stopped during third picture keeps two completed pictures in the thread with the call" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png0 = try makeDistinctPngBytes(gpa, 512, 512, 11);
    defer gpa.free(png0);
    const png1 = try makeDistinctPngBytes(gpa, 512, 512, 22);
    defer gpa.free(png1);
    const b64_0 = try encodeB64(gpa, png0);
    defer gpa.free(b64_0);
    const b64_1 = try encodeB64(gpa, png1);
    defer gpa.free(b64_1);

    // Upstream Neutrino emits picture 0, picture 1, step 1 of picture 2, then holds until cancelled!
    const up_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try up_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    var pic2_started = std.atomic.Value(bool).init(false);
    var stop_upstream = std.atomic.Value(bool).init(false);
    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        b0: []const u8,
        b1: []const u8,
        pic2_started: *std.atomic.Value(bool),
        stop_upstream: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            for (0..2) |_| {
                const stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var lbuf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &lbuf) catch return;
                var clen: usize = 0;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &lbuf) catch return;
                    if (hl.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var bbuf: [1024]u8 = undefined;
                if (clen > 0) sr.interface.readSliceAll(bbuf[0..@min(clen, bbuf.len)]) catch {};
                var wbuf: [4096]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/cancel") != null) {
                    self.stop_upstream.store(true, .release);
                    sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch return;
                    sw.interface.flush() catch return;
                    return;
                }
                sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return;
                sw.interface.print(
                    "data: {{\"type\":\"image\",\"image\":0,\"images\":4,\"seed\":1,\"b64_json\":\"{s}\"}}\n\n" ++
                        "data: {{\"type\":\"image\",\"image\":1,\"images\":4,\"seed\":2,\"b64_json\":\"{s}\"}}\n\n" ++
                        "data: {{\"type\":\"step\",\"image\":2,\"images\":4,\"step\":1,\"steps\":4}}\n\n",
                    .{ self.b0, self.b1 },
                ) catch return;
                sw.interface.flush() catch return;
                self.pic2_started.store(true, .release);
                var wait_ms: usize = 0;
                while (!self.stop_upstream.load(.acquire) and wait_ms < 2000) : (wait_ms += 10) {
                    self.io.sleep(.fromMilliseconds(10), .awake) catch {};
                }
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .b0 = b64_0,
        .b1 = b64_1,
        .pic2_started = &pic2_started,
        .stop_upstream = &stop_upstream,
    }});
    var up_joined = false;
    defer {
        stop_upstream.store(true, .release);
        if (!up_joined) up_th.join();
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

    // Mock LLM invokes client_tool `generate_image` with call_id = "call_1".
    const tc = [_]protocol.ToolCall{.{ .id = "call_1", .name = "generate_image", .arguments = "{\"n\":4}" }};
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
    const sid = try d.engine.store.createSessionOpts(tmp_abs, "mock", "sys", &ct, false);
    defer gpa.free(sid);

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    var d_joined = false;
    defer {
        d.requestStop();
        if (!d_joined) d_th.join();
    }

    // Thread 1: start detached turn so it blocks awaiting `call_1`.
    const TurnCtx = struct {
        gpa: Allocator,
        io: std.Io,
        ua: std.Io.net.UnixAddress,
        sid: []const u8,
        fn run(self: @This()) void {
            const path = self.gpa.print("/sessions/{s}/turns", .{self.sid}) catch return;
            defer self.gpa.free(path);
            const r = test_http.postJson(self.gpa, self.io, self.ua, path, "{\"content\":\"draw 4\",\"detach\":true}") catch return;
            self.gpa.free(r);
        }
    };
    const t_th = try std.Thread.spawn(.{}, TurnCtx.run, .{TurnCtx{ .gpa = gpa, .io = io, .ua = ua, .sid = sid }});
    var t_joined = false;
    defer if (!t_joined) t_th.join();

    // Wait until `call_1` is registered as pending.
    var w_ms: usize = 0;
    while (!d.pending_calls.isPending(io, sid, "call_1") and w_ms < 2000) : (w_ms += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(d.pending_calls.isPending(io, sid, "call_1"));

    // Thread 2: start streaming /v1/images/generations for `(sid, call_1)`.
    const ImgCtx = struct {
        gpa: Allocator,
        io: std.Io,
        ua: std.Io.net.UnixAddress,
        sid: []const u8,
        fn run(self: @This()) void {
            const body = self.gpa.print("{{\"prompt\":\"4\",\"n\":4,\"stream\":true,\"session_id\":\"{s}\",\"call_id\":\"call_1\"}}", .{self.sid}) catch return;
            defer self.gpa.free(body);
            const r = test_http.postJson(self.gpa, self.io, self.ua, "/v1/images/generations", body) catch return;
            self.gpa.free(r);
        }
    };
    const i_th = try std.Thread.spawn(.{}, ImgCtx.run, .{ImgCtx{ .gpa = gpa, .io = io, .ua = ua, .sid = sid }});
    var i_joined = false;
    defer if (!i_joined) i_th.join();

    // Wait until picture 0 & 1 finished and picture 2 started denoising.
    w_ms = 0;
    while ((!pic2_started.load(.acquire) or !hasTwoDoneInRun(&d, sid)) and w_ms < 2000) : (w_ms += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(hasTwoDoneInRun(&d, sid));

    // Cancel during picture 3!
    const can_path = try gpa.print("/sessions/{s}/cancel", .{sid});
    defer gpa.free(can_path);
    const r_can = try test_http.postJson(gpa, io, ua, can_path, "{}");
    defer gpa.free(r_can);
    try std.testing.expect(std.mem.find(u8, r_can, "200 OK") != null);

    t_th.join();
    t_joined = true;
    i_th.join();
    i_joined = true;
    d.requestStop();
    d_th.join();
    d_joined = true;
    stop_upstream.store(true, .release);
    up_th.join();
    up_joined = true;

    // Wait briefly for the detached run worker to finish appending the partial tool node.
    if (d.runs.latestForSession(sid)) |run| {
        defer run.release();
        run.joinThreadIfNeeded();
    }

    // Verify the session thread kept the `.tool` node for `call_1` with BOTH completed pictures!
    var lin = try d.engine.store.linearizeHead(sid);
    defer lin.deinit();
    var found_tool = false;
    for (lin.nodes) |node| {
        if (node.kind == .tool and node.call_id != null and std.mem.eql(u8, node.call_id.?, "call_1")) {
            found_tool = true;
            try std.testing.expectEqual(@as(usize, 2), node.images.len);
            const raw0 = try d.engine.store.readMedia(gpa, sid, store.media.mediaFilename(node.images[0]).?);
            defer gpa.free(raw0);
            const raw1 = try d.engine.store.readMedia(gpa, sid, store.media.mediaFilename(node.images[1]).?);
            defer gpa.free(raw1);
            try std.testing.expectEqualSlices(u8, png0, raw0);
            try std.testing.expectEqualSlices(u8, png1, raw1);
        }
    }
    try std.testing.expect(found_tool);
}

fn hasTwoDoneInRun(d: *daemon_mod.Daemon, sid: []const u8) bool {
    const run = d.runs.latestForSession(sid) orelse return false;
    defer run.release();
    run.mu.lockUncancelable(run.io);
    defer run.mu.unlock(run.io);
    return run.completed_images.items.len >= 2;
}

fn extractFirstMediaRef(sse: []const u8) ?[]const u8 {
    const needle = "\"media\":\"";
    const start = (std.mem.find(u8, sse, needle) orelse return null) + needle.len;
    const end = std.mem.findScalarPos(u8, sse, start, '"') orelse return null;
    return sse[start..end];
}
