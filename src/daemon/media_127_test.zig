//! Integration tests for `#127`:
//! - Old neutrino `stage` SSE events without `part`/`done`/`total`/`unit`/`cached`
//!   produce clean `image_stage` events with none of those fields invented.
//! - New neutrino `#209` `stage` SSE events across all four parts (`vae` encode,
//!   `text` encode + `cached: true`, `denoise`/`weights`, `decode`/`vae`) forward
//!   `part`, `done`, `total`, `unit`, `cached` faithfully.
//! - Replay compaction (`runs.zig`): keeps only the latest `image_stage` per
//!   `(call_id, call_gen, image)` so rapid 10 Hz updates never fill the run ring.
//! - Vision VRAM refusal (`neutrino#208` HTTP 507 on `/v1/chat/completions` and
//!   `POST /complete`) ends the turn with `<model> could not look at the picture: not enough room on the card`
//!   and persists that message in the session thread.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const runs_mod = @import("runs.zig");
const test_http = @import("test_http.zig");

const MockNeutrino127 = struct {
    io: std.Io,
    server: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    sse_lines: []const []const u8 = &.{},
    chat_status: []const u8 = "507 Insufficient Storage",
    chat_body: []const u8 = "{\"error\":{\"code\":\"vram_too_small\",\"message\":\"vision encode failed\",\"need_mib\":1200,\"available_mib\":400}}",

    fn start(io: std.Io) !*MockNeutrino127 {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const srv = try addr.listen(io, .{ .reuse_address = true });
        const self = try std.testing.allocator.create(MockNeutrino127);
        self.* = .{ .io = io, .server = srv };
        return self;
    }

    fn port(self: *const MockNeutrino127) u16 {
        return self.server.socket.address.getPort();
    }

    fn stopAndDestroy(self: *MockNeutrino127, th: std.Thread) void {
        self.stop.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", self.port())) |addr| {
            if (addr.connect(self.io, .{ .mode = .stream })) |c| c.close(self.io) else |_| {
                // Listener may already have closed.
            }
        } else |_| {
            // Static loopback address never fails.
        }
        th.join();
        self.server.deinit(self.io);
        std.testing.allocator.destroy(self);
    }

    fn runLoop(self: *MockNeutrino127) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.server.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                conn.close(self.io);
                break;
            }
            self.handleConn(conn);
            conn.close(self.io);
        }
    }

    fn handleConn(self: *MockNeutrino127, conn: std.Io.net.Stream) void {
        var rbuf: [4096]u8 = undefined;
        var sr = conn.reader(self.io, &rbuf);
        var req_line_buf: [512]u8 = undefined;
        const req_line = protocol.wire.readLineBuf(&sr.interface, &req_line_buf) catch return;

        var hdr_buf: [512]u8 = undefined;
        var content_len: usize = 0;
        while (true) {
            const line = protocol.wire.readLineBuf(&sr.interface, &hdr_buf) catch return;
            if (line.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                content_len = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch 0;
            }
        }
        var drain: [2048]u8 = undefined;
        var rem = content_len;
        while (rem > 0) {
            const want = @min(rem, drain.len);
            const n = sr.interface.readSliceShort(drain[0..want]) catch break;
            if (n == 0) break;
            rem -= n;
        }

        const fd = conn.socket.handle;
        if (std.mem.find(u8, req_line, "/v1/images/") != null) {
            _ = protocol.wire.writeAllRawFd(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
            for (self.sse_lines) |ln| {
                _ = protocol.wire.writeAllRawFd(fd, "data: ");
                _ = protocol.wire.writeAllRawFd(fd, ln);
                _ = protocol.wire.writeAllRawFd(fd, "\n\n");
            }
            return;
        }
        if (std.mem.find(u8, req_line, "/v1/chat/completions") != null) {
            var hbuf: [256]u8 = undefined;
            const hdr = std.mem.print(
                &hbuf,
                "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{ self.chat_status, self.chat_body.len },
            ) catch return;
            _ = protocol.wire.writeAllRawFd(fd, hdr);
            _ = protocol.wire.writeAllRawFd(fd, self.chat_body);
            return;
        }
        _ = protocol.wire.writeAllRawFd(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    }
};

test "#127: old neutrino stage events invent no fields; new #209 parts forward part/done/total/unit/cached; replay keeps latest only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_dir);
    const sess_dir = try gpa.print("{s}/sessions", .{root_dir});
    defer gpa.free(sess_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_dir});
    defer gpa.free(sock_path);

    var mock = try MockNeutrino127.start(io);
    const mock_th = try std.Thread.spawn(.{}, MockNeutrino127.runLoop, .{mock});
    defer mock.stopAndDestroy(mock_th);
    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock.port()});
    defer gpa.free(neutrino_url);

    var mock_llm: llm.MockClient = .{ .replies = &.{} };
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .llm_override = mock_llm.client(),
        .auto_title = false,
        .auto_warm = false,
    });
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // 1. Old neutrino without part/done/total/unit/cached -> nothing invented!
    {
        const run = try d.runs.beginRun("s-old", .turn, "draw", true, false);
        defer run.release();
        run.pushEvent(.{ .type = .tool_call_request, .call_id = "call_old", .name = "generate_image", .arguments = "{}" });

        mock.sse_lines = &.{
            "{\"type\":\"stage\",\"stage\":\"encode\"}",
            "{\"type\":\"stage\",\"stage\":\"denoise\"}",
            "{\"type\":\"stage\",\"stage\":\"decode\"}",
        };
        const resp = try test_http.postJson(
            gpa,
            io,
            ua,
            "/v1/images/generations",
            "{\"session_id\":\"s-old\",\"call_id\":\"call_old\",\"prompt\":\"cat\",\"stream\":true}",
        );
        defer gpa.free(resp);
        d.runs.completeRun(run, .done);

        var replay: std.Io.Writer.Allocating = .init(gpa);
        defer replay.deinit();
        run.streamToWriter(gpa, &replay.writer, null, null, null, 0, false, null);
        const s = replay.written();

        // Only latest stage ("decode") kept in replay, and NONE of the new optional fields invented.
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "\"type\":\"image_stage\""));
        try std.testing.expect(std.mem.find(u8, s, "\"stage\":\"decode\"") != null);
        try std.testing.expect(std.mem.find(u8, s, "\"part\"") == null);
        try std.testing.expect(std.mem.find(u8, s, "\"done\"") == null);
        try std.testing.expect(std.mem.find(u8, s, "\"total\"") == null);
        try std.testing.expect(std.mem.find(u8, s, "\"unit\"") == null);
        try std.testing.expect(std.mem.find(u8, s, "\"cached\"") == null);
    }

    // 2. All four #209 parts live over SSE: VAE encode, Text encoder (incl. cached), Diffusion weights, VAE decode.
    {
        const run = try d.runs.beginRun("s-parts", .turn, "edit", true, false);
        defer run.release();
        run.pushEvent(.{ .type = .tool_call_request, .call_id = "call_new", .name = "edit_image", .arguments = "{}" });

        // Check each part individually so we assert every field serialized cleanly on `image_stage`.
        const cases = [_]struct { line: []const u8, expect: []const []const u8 }{
            .{
                .line = "{\"type\":\"stage\",\"stage\":\"encode\",\"part\":\"vae\",\"done\":1,\"total\":2,\"unit\":\"tiles\"}",
                .expect = &.{ "\"stage\":\"encode\"", "\"part\":\"vae\"", "\"done\":1", "\"total\":2", "\"unit\":\"tiles\"" },
            },
            .{
                .line = "{\"type\":\"stage\",\"stage\":\"encode\",\"part\":\"text\",\"done\":36,\"total\":36,\"unit\":\"layers\",\"cached\":true}",
                .expect = &.{ "\"stage\":\"encode\"", "\"part\":\"text\"", "\"done\":36", "\"total\":36", "\"unit\":\"layers\"", "\"cached\":true" },
            },
            .{
                .line = "{\"type\":\"stage\",\"stage\":\"denoise\",\"part\":\"weights\",\"done\":2048,\"total\":7300,\"unit\":\"MiB\"}",
                .expect = &.{ "\"stage\":\"denoise\"", "\"part\":\"weights\"", "\"done\":2048", "\"total\":7300", "\"unit\":\"MiB\"" },
            },
            .{
                .line = "{\"type\":\"stage\",\"stage\":\"decode\",\"part\":\"vae\",\"image\":0,\"images\":4,\"done\":3,\"total\":12,\"unit\":\"tiles\"}",
                .expect = &.{ "\"stage\":\"decode\"", "\"part\":\"vae\"", "\"image\":0", "\"images\":4", "\"done\":3", "\"total\":12", "\"unit\":\"tiles\"" },
            },
        };

        for (cases) |c| {
            mock.sse_lines = &.{c.line};
            const resp = try test_http.postJson(
                gpa,
                io,
                ua,
                "/v1/images/edits",
                "{\"session_id\":\"s-parts\",\"call_id\":\"call_new\",\"prompt\":\"cat\",\"stream\":true}",
            );
            defer gpa.free(resp);

            run.mu.lockUncancelable(io);
            const last_idx = (run.ring_head + run.ring_len - 1) % run.ring_cap;
            const last_payload = try gpa.dupe(u8, run.ring[last_idx].payload);
            run.mu.unlock(io);
            defer gpa.free(last_payload);
            for (c.expect) |needle| {
                try std.testing.expect(std.mem.find(u8, last_payload, needle) != null);
            }
        }
        d.runs.completeRun(run, .done);
    }

    // 3. Replay buffer compaction: 200 rapid image_stage events never fill the ring; resumed stream gets only latest per (call, picture).
    {
        var reg = runs_mod.RunRegistry.init(gpa, io);
        defer reg.deinit();
        const run = try reg.beginRun("s-compact", .turn, "draw", true, false);
        defer run.release();

        run.pushEvent(.{ .type = .tool_call_request, .call_id = "call_1", .name = "generate_image", .arguments = "{}" });
        for (0..120) |i| {
            run.pushEvent(.{
                .type = .image_stage,
                .call_id = "call_1",
                .image = 0,
                .images = 2,
                .stage = "encode",
                .part = "text",
                .done = @intCast(i),
                .total = 120,
                .unit = "layers",
            });
        }
        for (0..80) |i| {
            run.pushEvent(.{
                .type = .image_stage,
                .call_id = "call_1",
                .image = 1,
                .images = 2,
                .stage = "decode",
                .part = "vae",
                .done = @intCast(i),
                .total = 80,
                .unit = "tiles",
            });
        }
        reg.completeRun(run, .done);

        var replay: std.Io.Writer.Allocating = .init(gpa);
        defer replay.deinit();
        run.streamToWriter(gpa, &replay.writer, null, null, null, 0, false, null);

        var saw_tool_req = false;
        var stage_count: usize = 0;
        var img0_done: ?u64 = null;
        var img1_done: ?u64 = null;
        var it = std.mem.splitScalar(u8, replay.written(), '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, "data: ")) continue;
            const parsed = try std.json.parseFromSlice(protocol.TurnEvent, gpa, line["data: ".len..], .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            switch (parsed.value.type) {
                .tool_call_request => saw_tool_req = true,
                .image_stage => {
                    stage_count += 1;
                    if ((parsed.value.image orelse 0) == 0) img0_done = parsed.value.done;
                    if ((parsed.value.image orelse 0) == 1) img1_done = parsed.value.done;
                },
                else => {},
            }
        }
        try std.testing.expect(saw_tool_req);
        try std.testing.expectEqual(@as(usize, 2), stage_count);
        try std.testing.expectEqual(@as(?u64, 119), img0_done);
        try std.testing.expectEqual(@as(?u64, 79), img1_done);
    }
}

test "#127: refused vision look (HTTP 507) ends turn with clear message and persists it in the thread" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_dir);
    const sess_dir = try gpa.print("{s}/sessions", .{root_dir});
    defer gpa.free(sess_dir);
    const sock_path = try gpa.print("{s}/tau.sock", .{root_dir});
    defer gpa.free(sock_path);

    var mock = try MockNeutrino127.start(io);
    const mock_th = try std.Thread.spawn(.{}, MockNeutrino127.runLoop, .{mock});
    defer mock.stopAndDestroy(mock_th);
    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock.port()});
    defer gpa.free(neutrino_url);

    // Real HttpClient talking to MockNeutrino127 returning HTTP 507 on /v1/chat/completions.
    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .default_model = "qwen4-35b-a3b",
        .auto_title = false,
        .auto_warm = false,
    });
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    // Create a session with model qwen4-35b-a3b.
    const create_resp = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\".\",\"model\":\"qwen4-35b-a3b\"}");
    defer gpa.free(create_resp);
    const sess = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(create_resp).?, .{ .ignore_unknown_fields = true });
    defer sess.deinit();
    const sid = sess.value.id;

    // Encode a tiny valid 2x2 PNG as a data URI for the turn.
    var px: [2 * 2 * 3]u8 = @splat(200);
    const png_bytes = try protocol.png.encodeRgb(gpa, .{ .width = 2, .height = 2, .pixels = &px });
    defer gpa.free(png_bytes);
    const b64_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const b64 = try gpa.alloc(u8, b64_len);
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png_bytes);
    const data_uri = try gpa.print("data:image/png;base64,{s}", .{b64});
    defer gpa.free(data_uri);

    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);
    const turn_body = try gpa.print("{{\"content\":\"change the sky\",\"images\":[\"{s}\"]}}", .{data_uri});
    defer gpa.free(turn_body);

    const turn_sse = try test_http.postJson(gpa, io, ua, turn_path, turn_body);
    defer gpa.free(turn_sse);

    const expected_msg = "qwen4-35b-a3b could not look at the picture: not enough room on the card";
    // 1. Live SSE stream ends with the exact error event.
    try std.testing.expect(std.mem.find(u8, turn_sse, "\"type\":\"error\"") != null);
    try std.testing.expect(std.mem.find(u8, turn_sse, expected_msg) != null);

    // 2. Run reports failed status.
    const run_path = try gpa.print("/sessions/{s}/run", .{sid});
    defer gpa.free(run_path);
    const run_resp = try test_http.get(gpa, io, ua, run_path);
    defer gpa.free(run_resp);
    try std.testing.expect(std.mem.find(u8, run_resp, "\"status\":\"failed\"") != null);

    // 3. The error message is persisted in the session thread (not an empty answer!).
    const sess_path = try gpa.print("/sessions/{s}", .{sid});
    defer gpa.free(sess_path);
    const detail_resp = try test_http.get(gpa, io, ua, sess_path);
    defer gpa.free(detail_resp);
    const detail = try std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, test_http.bodyOf(detail_resp).?, .{ .ignore_unknown_fields = true });
    defer detail.deinit();
    var found_in_thread = false;
    for (detail.value.nodes) |node| {
        if (node.kind == .assistant) {
            if (node.content) |c| {
                if (std.mem.eql(u8, c, expected_msg)) found_in_thread = true;
            }
        }
    }
    try std.testing.expect(found_in_thread);

    // 4. Stateless POST /complete with an image also returns 507 with the exact message.
    const comp_body = try gpa.print("{{\"model\":\"qwen4-35b-a3b\",\"prompt\":\"audit\",\"images\":[\"{s}\"]}}", .{data_uri});
    defer gpa.free(comp_body);
    const comp_resp = try test_http.postJson(gpa, io, ua, "/complete", comp_body);
    defer gpa.free(comp_resp);
    try std.testing.expect(std.mem.find(u8, comp_resp, "507") != null);
    try std.testing.expect(std.mem.find(u8, comp_resp, expected_msg) != null);
}
