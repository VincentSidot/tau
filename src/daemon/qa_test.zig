//! QA resilience tests for `daemon` (`#9`): malformed HTTP requests, abrupt
//! client disconnects, request bursts, and zero file-descriptor leaks on Linux.

const std = @import("std");
const builtin = @import("builtin");
const llm = @import("llm");
const daemon = @import("root.zig");
const test_http = @import("test_http.zig");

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
        if (test_http.sendRaw(gpa, io, ua, "GARBAGE NOT_HTTP\r\n\r\n")) |r| {
            gpa.free(r);
        } else |_| {
            // Daemon may close the connection on invalid HTTP head; both outcomes are valid.
        }

        // 3. Valid /health burst to ensure daemon stays healthy and reaps all workers.
        for (0..8) |_| {
            const resp = try test_http.get(gpa, io, ua, "/health");
            defer gpa.free(resp);
            try testing.expect(std.mem.find(u8, resp, "200 OK") != null);
        }
    }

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

    const r_health = try test_http.get(gpa, io, ua, "/health");
    defer gpa.free(r_health);
    try testing.expect(std.mem.find(u8, r_health, "200 OK") != null);
    try testing.expect(std.mem.find(u8, r_health, "\"status\":\"ok\"") != null);

    const r_tools = try test_http.get(gpa, io, ua, "/tools?cwd=%2Ftmp");
    defer gpa.free(r_tools);
    try testing.expect(std.mem.find(u8, r_tools, "\"bash\"") != null);

    const r_tasks = try test_http.get(gpa, io, ua, "/tasks");
    defer gpa.free(r_tasks);
    try testing.expect(std.mem.find(u8, r_tasks, "\"tasks\":[]") != null);

    const r_tcancel = try test_http.request(gpa, io, ua, "POST", "/tasks/t-999/cancel", null, "");
    defer gpa.free(r_tcancel);
    try testing.expect(std.mem.find(u8, r_tcancel, "404") != null);

    const r_missing = try test_http.get(gpa, io, ua, "/sessions/s-missing");
    defer gpa.free(r_missing);
    try testing.expect(std.mem.find(u8, r_missing, "404") != null);

    const r_bad = try test_http.request(gpa, io, ua, "POST", "/sessions", null, "{bad!");
    defer gpa.free(r_bad);
    try testing.expect(std.mem.find(u8, r_bad, "400") != null);

    // POST /complete stateless ephemeral 1-shot LLM primitive
    const r_comp = try test_http.postJson(gpa, io, ua, "/complete", "{\"system\":\"auditor\",\"prompt\":\"check\",\"reasoning_effort\":\"off\"}");
    defer gpa.free(r_comp);
    try testing.expect(std.mem.find(u8, r_comp, "200 OK") != null);
    try testing.expect(std.mem.find(u8, r_comp, "accepted") != null);

    // Unknown session artifacts must return 404 (`#67`).
    const r_put_unk = try test_http.request(gpa, io, ua, "PUT", "/sessions/s-art/artifacts/iters/iter_01.png", "image/png", "PNG!");
    defer gpa.free(r_put_unk);
    try testing.expect(std.mem.find(u8, r_put_unk, "404") != null);

    // Create a real session, then PUT & GET /sessions/:id/artifacts/iters/iter_01.png round-trip.
    const r_create = try test_http.postJson(gpa, io, ua, "/sessions", "{\"cwd\":\"/tmp\"}");
    defer gpa.free(r_create);
    try testing.expect(std.mem.find(u8, r_create, "201 Created") != null);
    const id_key = "\"id\":\"";
    const id_start = (std.mem.find(u8, r_create, id_key) orelse return error.TestUnexpectedResult) + id_key.len;
    const id_end = std.mem.findScalarPos(u8, r_create, id_start, '"') orelse return error.TestUnexpectedResult;
    const sid = r_create[id_start..id_end];

    const art_path = try gpa.print("/sessions/{s}/artifacts/iters/iter_01.png", .{sid});
    defer gpa.free(art_path);
    const r_put = try test_http.request(gpa, io, ua, "PUT", art_path, "image/png", "PNG!");
    defer gpa.free(r_put);
    try testing.expect(std.mem.find(u8, r_put, "200 OK") != null);

    const r_get = try test_http.get(gpa, io, ua, art_path);
    defer gpa.free(r_get);
    try testing.expect(std.mem.find(u8, r_get, "200 OK") != null);
    try testing.expect(std.mem.endsWith(u8, r_get, "PNG!"));

    const r_unk = try test_http.get(gpa, io, ua, "/nope");
    defer gpa.free(r_unk);
    try testing.expect(std.mem.find(u8, r_unk, "404") != null);
}
