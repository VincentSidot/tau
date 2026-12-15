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
