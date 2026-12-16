//! QA resilience tests for `daemon` (`#9`): malformed HTTP requests, abrupt
//! client disconnects, request bursts, and zero file-descriptor leaks on Linux.

const std = @import("std");
const builtin = @import("builtin");
const llm = @import("llm");
const daemon = @import("root.zig");

const testing = std.testing;

fn countOpenFds(io: std.Io) ?usize {
    if (comptime builtin.os.tag != .linux) return null;
    var dir = std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |_| {
        count += 1;
    }
    return count;
}

test "daemon handles malformed HTTP, abrupt disconnects, and bursts with zero FD or heap leaks" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(store_dir);

    const baseline_fds = countOpenFds(io);

    {
        var mock: llm.MockClient = .{ .replies = &.{} };
        var emb = try daemon.Embedded.start(gpa, io, store_dir, null, "http://127.0.0.1:8081", mock.client());
        defer emb.deinit();

        const ua = try std.Io.net.UnixAddress.init(emb.socketPath());

        // 1. Abrupt client disconnect immediately after connect (0 bytes sent).
        for (0..4) |_| {
            const s = try ua.connect(io);
            s.close(io);
        }

        // 2. Malformed HTTP request line / truncated headers.
        {
            const s = try ua.connect(io);
            defer s.close(io);
            var wbuf: [256]u8 = undefined;
            var sw = s.writer(io, &wbuf);
            try sw.interface.writeAll("GARBAGE NOT_HTTP\r\n\r\n");
            try sw.interface.flush();
            var rbuf: [512]u8 = undefined;
            var sr = s.reader(io, &rbuf);
            const resp = sr.interface.allocRemaining(gpa, .limited(4096)) catch null;
            if (resp) |r| gpa.free(r);
        }

        // 3. Valid /health burst to ensure daemon stays healthy and reaps all workers.
        for (0..8) |_| {
            const s = try ua.connect(io);
            defer s.close(io);
            var wbuf: [256]u8 = undefined;
            var sw = s.writer(io, &wbuf);
            try sw.interface.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
            try sw.interface.flush();
            var rbuf: [1024]u8 = undefined;
            var sr = s.reader(io, &rbuf);
            const resp = try sr.interface.allocRemaining(gpa, .limited(16 * 1024));
            defer gpa.free(resp);
            try testing.expect(std.mem.find(u8, resp, "200 OK") != null);
        }
    }

    // Give detached/joined threads a brief moment if needed; Embedded.deinit joins accept thread.
    if (baseline_fds) |before| {
        const after = countOpenFds(io).?;
        try testing.expectEqual(before, after);
    }
}

test "routes dispatch covers /health, /tools, /tasks, /complete, artifacts PUT/GET & errors" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    const replies = [_]llm.MockReply{
        .{ .content = "{\"accepted\":true}" },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var emb = try daemon.Embedded.start(gpa, io, tmp_path, null, "http://127.0.0.1:1", mock.client());
    defer emb.deinit();

    const ua = try std.Io.net.UnixAddress.init(emb.socketPath());
    const send_raw = struct {
        fn call(alloc: std.mem.Allocator, io_: std.Io, a: std.Io.net.UnixAddress, raw_req: []const u8) ![]u8 {
            const s = try a.connect(io_);
            defer s.close(io_);
            var wbuf: [1024]u8 = undefined;
            var sw = s.writer(io_, &wbuf);
            try sw.interface.writeAll(raw_req);
            try sw.interface.flush();
            var rbuf: [4096]u8 = undefined;
            var sr = s.reader(io_, &rbuf);
            return try sr.interface.allocRemaining(alloc, .limited(1 << 20));
        }
    }.call;

    const r_health = try send_raw(gpa, io, ua, "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_health);
    try testing.expect(std.mem.find(u8, r_health, "200 OK") != null);
    try testing.expect(std.mem.find(u8, r_health, "\"status\":\"ok\"") != null);

    const r_tools = try send_raw(gpa, io, ua, "GET /tools?cwd=%2Ftmp HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_tools);
    try testing.expect(std.mem.find(u8, r_tools, "\"bash\"") != null);

    const r_tasks = try send_raw(gpa, io, ua, "GET /tasks HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_tasks);
    try testing.expect(std.mem.find(u8, r_tasks, "\"tasks\":[]") != null);

    const r_tcancel = try send_raw(gpa, io, ua, "POST /tasks/t-999/cancel HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_tcancel);
    try testing.expect(std.mem.find(u8, r_tcancel, "404") != null);

    const r_missing = try send_raw(gpa, io, ua, "GET /sessions/s-missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_missing);
    try testing.expect(std.mem.find(u8, r_missing, "404") != null);

    const r_bad = try send_raw(gpa, io, ua, "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nConnection: close\r\n\r\n{bad!");
    defer gpa.free(r_bad);
    try testing.expect(std.mem.find(u8, r_bad, "400") != null);

    // POST /complete stateless ephemeral 1-shot LLM primitive
    const comp_body = "{\"system\":\"auditor\",\"prompt\":\"check\",\"reasoning_effort\":\"off\"}";
    const comp_req = try gpa.print(
        "POST /complete HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ comp_body.len, comp_body },
    );
    defer gpa.free(comp_req);
    const r_comp = try send_raw(gpa, io, ua, comp_req);
    defer gpa.free(r_comp);
    try testing.expect(std.mem.find(u8, r_comp, "200 OK") != null);
    try testing.expect(std.mem.find(u8, r_comp, "accepted") != null);

    // PUT & GET /sessions/:id/artifacts/iters/iter_01.png round-trip
    const r_put = try send_raw(
        gpa,
        io,
        ua,
        "PUT /sessions/s-art/artifacts/iters/iter_01.png HTTP/1.1\r\nHost: localhost\r\nContent-Type: image/png\r\nContent-Length: 4\r\nConnection: close\r\n\r\nPNG!",
    );
    defer gpa.free(r_put);
    try testing.expect(std.mem.find(u8, r_put, "200 OK") != null);

    const r_get = try send_raw(gpa, io, ua, "GET /sessions/s-art/artifacts/iters/iter_01.png HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_get);
    try testing.expect(std.mem.find(u8, r_get, "200 OK") != null);
    try testing.expect(std.mem.endsWith(u8, r_get, "PNG!"));

    const r_unk = try send_raw(gpa, io, ua, "GET /nope HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    defer gpa.free(r_unk);
    try testing.expect(std.mem.find(u8, r_unk, "404") != null);
}
