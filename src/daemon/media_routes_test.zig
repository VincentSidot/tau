//! Integration tests for `media_routes` (`#45`, `#55`, `#66`):
//! VRAM arbiter pass-through, exact Neutrino `#171` SSE wire fixture (`stage`,
//! `step` with `{mime,w,h,b64}` preview, malformed preview fallback, `image`, `done`),
//! ring compaction, JSON fallback, and immediate cancel while `waiting` for VRAM.

const std = @import("std");
const protocol = @import("protocol");
const daemon_mod = @import("root.zig");
const media_routes = @import("media_routes.zig");
const test_http = @import("test_http.zig");

test "media_routes validates artifact paths and rejects path traversal" {
    try std.testing.expect(media_routes.isSafeRelArtifactPath("base.png"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("final.png"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("plan.json"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("left_defects.json"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("iters/iter_01.png"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("iters/iter_01.json"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("audits/iter_01.json"));
    try std.testing.expect(media_routes.isSafeRelArtifactPath("refs/ref_locked_hero.png"));
    try std.testing.expect(!media_routes.isSafeRelArtifactPath("../secret.txt"));
    try std.testing.expect(!media_routes.isSafeRelArtifactPath("iters/../../etc/passwd"));
    try std.testing.expect(!media_routes.isSafeRelArtifactPath("unknown/foo.png"));
}

test "VRAM arbiter proxies #45: status/policy/workflows pass-through, errors, oversized & share-grant denial" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    const UpstreamCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(self: @This()) void {
            for (0..4) |_| {
                const stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch return;
                var line_buf: [512]u8 = undefined;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &line_buf) catch return;
                    if (hl.len == 0) break;
                }
                var wbuf: [2048]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/vram/status") != null) {
                    const body = "{\"card_total_mib\":24576,\"vram_ceiling_mib\":22000,\"resources\":[]}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                } else if (std.mem.find(u8, req_line, "/v1/vram/policy") != null) {
                    const body = "{\"error\":\"bad_policy\"}";
                    sw.interface.print("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                } else if (std.mem.find(u8, req_line, "/v1/vram/workflows") != null) {
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 999999\r\nConnection: close\r\n\r\n", .{}) catch return;
                } else {
                    const body = "{\"ok\":true}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
                }
                sw.interface.flush() catch return;
            }
        }
    };
    const up_thread = try std.Thread.spawn(.{}, UpstreamCtx.run, .{UpstreamCtx{ .srv = &up_srv, .io = io }});
    defer up_thread.join();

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

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DaemonCtx = struct {
        d: *daemon_mod.Daemon,
        fn run(self: @This()) void {
            for (0..5) |_| _ = self.d.serveOne();
        }
    };
    const d_thread = try std.Thread.spawn(.{}, DaemonCtx.run, .{DaemonCtx{ .d = &d }});
    defer d_thread.join();

    const r1 = try test_http.get(gpa, io, ua, "/vram/status");
    defer gpa.free(r1);
    try std.testing.expect(std.mem.find(u8, r1, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"card_total_mib\":24576") != null);

    const r2 = try test_http.postJson(gpa, io, ua, "/vram/policy", "{\"mode\":\"bad\"}");
    defer gpa.free(r2);
    try std.testing.expect(std.mem.find(u8, r2, "400 Bad Request") != null);
    try std.testing.expect(std.mem.find(u8, r2, "\"error\":\"bad_policy\"") != null);

    const r3 = try test_http.postJson(gpa, io, ua, "/vram/workflows", "{\"preset\":\"image\"}");
    defer gpa.free(r3);
    try std.testing.expect(std.mem.find(u8, r3, "502 Bad Gateway") != null);

    const r4 = try test_http.postJson(gpa, io, ua, "/vram/policy?token=tau_share_0123456789abcdef0123456789abcdef", "{}");
    defer gpa.free(r4);
    try std.testing.expect(std.mem.find(u8, r4, "403 Forbidden") != null);

    const r5 = try test_http.get(gpa, io, ua, "/vram/status");
    defer gpa.free(r5);
    try std.testing.expect(std.mem.find(u8, r5, "200 OK") != null);
}

test "streaming image proxy #55/#66: exact Neutrino #171 fixture (stages, object preview, malformed step kept, JSON fallback & cancel)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var up_srv = try bind_addr.listen(io, .{ .reuse_address = true });
    defer up_srv.deinit(io);
    const up_port = up_srv.socket.address.getPort();

    var saw_cancel = std.atomic.Value(bool).init(false);
    var saw_stripped = std.atomic.Value(bool).init(true);
    const UpCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        saw_cancel: *std.atomic.Value(bool),
        saw_stripped: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            for (0..4) |idx| {
                const stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var req_buf: [512]u8 = undefined;
                const req_line = protocol.wire.readLineBuf(&sr.interface, &req_buf) catch return;
                var clen: usize = 0;
                var line_buf: [512]u8 = undefined;
                while (true) {
                    const hl = protocol.wire.readLineBuf(&sr.interface, &line_buf) catch return;
                    if (hl.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, hl["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                var body_buf: [1024]u8 = undefined;
                const blen = @min(clen, body_buf.len);
                if (blen > 0) sr.interface.readSliceAll(body_buf[0..blen]) catch continue;
                const req_body = body_buf[0..blen];
                if (std.mem.find(u8, req_body, "session_id") != null or std.mem.find(u8, req_body, "call_id") != null) {
                    self.saw_stripped.store(false, .release);
                }

                var wbuf: [4096]u8 = undefined;
                var sw = stream.writer(self.io, &wbuf);
                if (std.mem.find(u8, req_line, "/v1/cancel") != null) {
                    self.saw_cancel.store(true, .release);
                    sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch return;
                    sw.interface.flush() catch return;
                    continue;
                }
                if (idx == 0) {
                    // Exact Neutrino #171 SSE fixture: queued -> waiting -> encode -> denoise -> steps w/ object previews -> decode -> image -> done.
                    sw.interface.writeAll(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                            "data: {\"type\":\"stage\",\"image\":0,\"images\":1,\"stage\":\"queued\"}\n\n" ++
                            "data: {\"type\":\"stage\",\"image\":0,\"images\":1,\"stage\":\"waiting\"}\n\n" ++
                            "data: {\"type\":\"stage\",\"image\":0,\"images\":1,\"stage\":\"encode\"}\n\n" ++
                            "data: {\"type\":\"stage\",\"image\":0,\"images\":1,\"stage\":\"denoise\"}\n\n" ++
                            "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":1,\"steps\":3,\"preview\":{\"mime\":\"image/png\",\"w\":128,\"h\":96,\"b64\":\"UDFfQkFTRTY0\"}}\n\n" ++
                            "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":2,\"steps\":3,\"preview\":\"BAD_TYPE_KEEP_STEP\"}\n\n" ++
                            "data: {\"type\":\"step\",\"image\":0,\"images\":1,\"step\":3,\"steps\":3,\"preview\":{\"mime\":\"image/png\",\"w\":128,\"h\":96,\"b64\":\"UDJfQkFTRTY0\"}}\n\n" ++
                            "data: {\"type\":\"stage\",\"image\":0,\"images\":1,\"stage\":\"decode\"}\n\n" ++
                            "data: {\"type\":\"image\",\"index\":0,\"b64_json\":\"AAAA\",\"seed\":42}\n\n" ++
                            "data: {\"type\":\"done\",\"model\":\"qwen-image-2.1-turbo\",\"width\":1024,\"height\":1024,\"seed\":42,\"data\":[{\"b64_json\":\"AAAA\",\"seed\":42}]}\n\n",
                    ) catch continue;
                } else if (idx == 1) {
                    const jb = "{\"data\":[{\"b64_json\":\"LEGACY\"}]}";
                    sw.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ jb.len, jb }) catch continue;
                } else {
                    sw.interface.writeAll(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
                            "data: {\"type\":\"stage\",\"image\":0,\"images\":1,\"stage\":\"waiting\"}\n\n",
                    ) catch continue;
                }
                sw.interface.flush() catch continue;
            }
        }
    };
    const up_th = try std.Thread.spawn(.{}, UpCtx.run, .{UpCtx{
        .srv = &up_srv,
        .io = io,
        .saw_cancel = &saw_cancel,
        .saw_stripped = &saw_stripped,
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

    const run = try d.runs.beginRun("s-img-live", .turn, "draw cat", true, false);
    defer run.release();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..3) |_| _ = self.d.serveOne();
        }
    };
    const d_th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var d_joined = false;
    defer if (!d_joined) d_th.join();

    const r1 = try test_http.postJson(gpa, io, ua, "/v1/images/generations", "{\"prompt\":\"cat\",\"stream\":true,\"preview\":\"auto\",\"session_id\":\"s-img-live\",\"call_id\":\"c1\"}");
    defer gpa.free(r1);

    const r2 = try test_http.postJson(gpa, io, ua, "/v1/images/generations", "{\"prompt\":\"dog\",\"stream\":true}");
    defer gpa.free(r2);

    const run2 = try d.runs.beginRun("s-img-can", .turn, "draw bird", true, false);
    defer run2.release();
    run2.cancel();
    const r3 = try test_http.postJson(gpa, io, ua, "/v1/images/generations", "{\"prompt\":\"bird\",\"stream\":true,\"session_id\":\"s-img-can\",\"call_id\":\"c2\"}");
    defer gpa.free(r3);
    d.runs.completeRun(run2, .cancelled);

    d_th.join();
    d_joined = true;
    up_th.join();
    up_joined = true;

    try std.testing.expect(std.mem.find(u8, r1, "text/event-stream") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"stage\":\"waiting\"") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"step\":1") != null);
    try std.testing.expect(saw_stripped.load(.acquire));

    var run_out: std.Io.Writer.Allocating = .init(gpa);
    defer run_out.deinit();
    d.runs.completeRun(run, .done);
    run.streamToWriter(gpa, &run_out.writer, null, null, null, 0, false, null);
    const out_s = run_out.written();
    // Under `#89`, once `image` finishes, `image_done` replaces the prior `image_stage` and `image_step`
    // entries of `(c1, 0)` on replay, naming `media:...` only (never raw base64 bytes).
    try std.testing.expect(std.mem.find(u8, out_s, "\"type\":\"image_done\"") != null);
    try std.testing.expect(std.mem.find(u8, out_s, "\"media\":\"media:") != null);
    try std.testing.expect(std.mem.find(u8, out_s, "\"seed\":42") != null);
    try std.testing.expect(std.mem.find(u8, out_s, "\"type\":\"image_stage\"") == null);
    try std.testing.expect(std.mem.find(u8, out_s, "\"type\":\"image_step\"") == null);
    try std.testing.expect(std.mem.find(u8, out_s, "AAAA") == null);

    // Verify `TurnEvent` round-trips cleanly with object `preview`.
    const step_line = "{\"type\":\"image_step\",\"call_id\":\"c1\",\"image\":0,\"images\":1,\"step\":3,\"steps\":3,\"preview\":{\"mime\":\"image/png\",\"w\":128,\"h\":96,\"b64\":\"UDJfQkFTRTY0\"}}";
    const parsed_ev = try std.json.parseFromSlice(protocol.TurnEvent, gpa, step_line, .{ .ignore_unknown_fields = true });
    defer parsed_ev.deinit();
    try std.testing.expectEqualStrings("UDJfQkFTRTY0", parsed_ev.value.preview.?.b64);
    try std.testing.expectEqual(@as(u32, 128), parsed_ev.value.preview.?.w);

    try std.testing.expect(std.mem.find(u8, r2, "LEGACY") != null);
    try std.testing.expect(saw_cancel.load(.acquire));
}

test "daemon #68: GET /sessions/:id/plan returns rounds null and image_kept carries stop_reason" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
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

    const sid = try d.engine.store.createSession(".", "test-model", "sys");
    defer gpa.free(sid);

    const run = try d.runs.beginRun(sid, .turn, "draw", true, false);
    defer run.release();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..3) |_| _ = self.d.serveOne();
        }
    };
    const d_th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var d_joined = false;
    defer if (!d_joined) d_th.join();

    const put_plan_path = try gpa.print("/sessions/{s}/artifacts/plan.json", .{sid});
    defer gpa.free(put_plan_path);
    const plan_body = "{\"v\":1,\"request\":\"draw\",\"checklist\":[],\"limits\":{\"drafts\":3,\"check\":true,\"rounds\":null},\"user_limits\":{\"drafts\":3,\"check\":true,\"rounds\":null}}";
    const r_put_plan = try test_http.request(gpa, io, ua, "PUT", put_plan_path, "application/json", plan_body);
    defer gpa.free(r_put_plan);

    const get_plan_path = try gpa.print("/sessions/{s}/plan", .{sid});
    defer gpa.free(get_plan_path);
    const r_get_plan = try test_http.get(gpa, io, ua, get_plan_path);
    defer gpa.free(r_get_plan);

    const put_iter_path = try gpa.print("/sessions/{s}/artifacts/iters/iter_02.json", .{sid});
    defer gpa.free(put_iter_path);
    const r_put_iter = try test_http.request(gpa, io, ua, "PUT", put_iter_path, "application/json", "{\"v\":1,\"n\":2,\"status\":\"final\",\"stop_reason\":\"no_progress\"}");
    defer gpa.free(r_put_iter);

    d_th.join();
    d_joined = true;

    try std.testing.expect(std.mem.find(u8, r_put_plan, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_get_plan, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_get_plan, "\"rounds\":null") != null);
    try std.testing.expect(std.mem.find(u8, r_put_iter, "200 OK") != null);

    var run_out: std.Io.Writer.Allocating = .init(gpa);
    defer run_out.deinit();
    d.runs.completeRun(run, .done);
    run.streamToWriter(gpa, &run_out.writer, null, null, null, 0, false, null);
    const sse = run_out.written();
    try std.testing.expect(std.mem.find(u8, sse, "\"type\":\"image_plan\"") != null);
    try std.testing.expect(std.mem.find(u8, sse, "\\\"rounds\\\":null") != null);
    try std.testing.expect(std.mem.find(u8, sse, "\"type\":\"image_kept\"") != null);
    try std.testing.expect(std.mem.find(u8, sse, "\"reason\":\"no_progress\"") != null);
}

test "daemon #111: POST /complete without model uses active loaded model, then default_model, and GET /sessions/:id?summary=1 returns live model" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const llm = @import("llm");

    const ModelCaptureLlm = struct {
        gpa: std.mem.Allocator,
        models: std.ArrayList([]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.models.items) |m| self.gpa.free(m);
            self.models.deinit(self.gpa);
        }

        fn completeStream(
            raw: *anyopaque,
            a: std.mem.Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.models.append(self.gpa, try self.gpa.dupe(u8, req.model));
            return .{
                .content = try a.dupe(u8, "ok"),
                .reasoning = try a.dupe(u8, ""),
                .tool_calls = &.{},
                .stop_reason = .eos,
            };
        }

        fn client(self: *@This()) llm.Client {
            return .{ .ctx = self, .completeStreamFn = completeStream };
        }
    };

    var cap: ModelCaptureLlm = .{ .gpa = gpa };
    defer cap.deinit();

    var tmp = std.testing.tmpDir(.{});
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
        .default_model = "model-default-a",
        .llm_override = cap.client(),
    });
    defer d.deinit();

    const sid = try d.engine.store.createSession(".", "model-active-b", "sys");
    defer gpa.free(sid);

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..6) |_| _ = self.d.serveOne();
        }
    };
    const d_th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var d_joined = false;
    defer if (!d_joined) d_th.join();

    // 1. No active model loaded -> falls back to default_model ("model-default-a").
    const r1 = try test_http.postJson(gpa, io, ua, "/complete", "{\"prompt\":\"hi\"}");
    defer gpa.free(r1);
    try std.testing.expect(std.mem.find(u8, r1, "200 OK") != null);

    // 2. Active model set to "model-active-b" -> /complete without model uses "model-active-b".
    d.setActiveModel("model-active-b");
    const r2 = try test_http.postJson(gpa, io, ua, "/complete", "{\"prompt\":\"hi\"}");
    defer gpa.free(r2);
    try std.testing.expect(std.mem.find(u8, r2, "200 OK") != null);

    // 3. Explicit model in request always wins over active model.
    const r3 = try test_http.postJson(gpa, io, ua, "/complete", "{\"model\":\"model-explicit-c\",\"prompt\":\"hi\"}");
    defer gpa.free(r3);
    try std.testing.expect(std.mem.find(u8, r3, "200 OK") != null);

    // 4. Active model unloaded ("none") -> falls back to default_model ("model-default-a").
    d.setActiveModel("none");
    const r4 = try test_http.postJson(gpa, io, ua, "/complete", "{\"prompt\":\"hi\"}");
    defer gpa.free(r4);
    try std.testing.expect(std.mem.find(u8, r4, "200 OK") != null);

    // 5. GET /sessions/:id?summary=1 reflects live model before and after setSessionModel.
    const sum_path = try gpa.print("/sessions/{s}?summary=1", .{sid});
    defer gpa.free(sum_path);
    const r5 = try test_http.get(gpa, io, ua, sum_path);
    defer gpa.free(r5);
    try std.testing.expect(std.mem.find(u8, r5, "\"model\":\"model-active-b\"") != null);

    try d.engine.store.setSessionModel(sid, "model-new-c");
    const r6 = try test_http.get(gpa, io, ua, sum_path);
    defer gpa.free(r6);
    try std.testing.expect(std.mem.find(u8, r6, "\"model\":\"model-new-c\"") != null);

    d_th.join();
    d_joined = true;

    try std.testing.expectEqual(@as(usize, 4), cap.models.items.len);
    try std.testing.expectEqualStrings("model-default-a", cap.models.items[0]);
    try std.testing.expectEqualStrings("model-active-b", cap.models.items[1]);
    try std.testing.expectEqualStrings("model-explicit-c", cap.models.items[2]);
    try std.testing.expectEqualStrings("model-default-a", cap.models.items[3]);
}

test "daemon #116: POST /complete exposes finish_reason length on max_tokens and stop on eos" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const llm = @import("llm");

    const replies = [_]llm.MockReply{
        .{
            .content = "truncated half-sentence",
            .completion_tokens = 4096,
            .stop_reason = .max_tokens,
        },
        .{
            .content = "complete prompt.",
            .completion_tokens = 42,
            .stop_reason = .eos,
        },
    };
    var mock = llm.MockClient{ .replies = &replies };

    var tmp = std.testing.tmpDir(.{});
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
        .default_model = "mock-model",
        .llm_override = mock.client(),
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..2) |_| _ = self.d.serveOne();
        }
    };
    const d_th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var d_joined = false;
    defer if (!d_joined) d_th.join();

    const r1 = try test_http.postJson(gpa, io, ua, "/complete", "{\"prompt\":\"write long\",\"max_tokens\":4096}");
    defer gpa.free(r1);
    try std.testing.expect(std.mem.find(u8, r1, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"finish_reason\":\"length\"") != null);
    try std.testing.expect(std.mem.find(u8, r1, "\"completion_tokens\":4096") != null);

    const r2 = try test_http.postJson(gpa, io, ua, "/complete", "{\"prompt\":\"write short\",\"max_tokens\":4096}");
    defer gpa.free(r2);
    try std.testing.expect(std.mem.find(u8, r2, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r2, "\"finish_reason\":\"stop\"") != null);
    try std.testing.expect(std.mem.find(u8, r2, "\"completion_tokens\":42") != null);

    d_th.join();
    d_joined = true;
}
