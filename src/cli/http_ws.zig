//! WebSocket client for the doors of `tau daemon` that stay open both ways (`GET /sessions/:id/voice`).
//! One thread reads, any thread writes.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http.zig");

const Allocator = std.mem.Allocator;
const wire = protocol.wire;
const ClientError = http.ClientError;

/// Largest message taken from the daemon.
const max_message = 1 << 20;

/// A message of the daemon; `data` lives until the next one is read.
pub const Message = union(enum) { text: []const u8, binary: []const u8 };

/// One open connection.
pub const WebSocket = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    writing: std.Io.Mutex = .init,
    shut: std.atomic.Value(bool) = .init(false),

    /// Connects. `hangUp` works from now on, even while the daemon makes one wait.
    pub fn dial(io: std.Io, endpoint: protocol.Endpoint) ClientError!WebSocket {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.IoFailed;
        return .{ .io = io, .stream = try http.connectEndpoint(io, endpoint) };
    }

    /// Asks for the door at `path`. `error.HttpError` when the daemon refuses it.
    pub fn upgrade(self: *WebSocket, path: []const u8) ClientError!void {
        const fd = self.stream.socket.handle;
        var seed: [16]u8 = undefined;
        self.io.random(&seed);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &seed);
        var buf: [1024]u8 = undefined;
        const ask = std.mem.print(
            &buf,
            "GET {s} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ path, key },
        ) catch return error.IoFailed;
        if (!wire.writeAllRawFd(fd, ask)) return error.IoFailed;

        // Byte by byte: what follows the head is already the first message.
        var n: usize = 0;
        while (n < 4 or !std.mem.eql(u8, buf[n - 4 .. n], "\r\n\r\n")) : (n += 1) {
            if (n == buf.len) return error.MalformedResponse;
            if (!wire.readExactRawFd(fd, buf[n..][0..1])) return error.IoFailed;
        }
        const status = wire.parseHttpStatus(buf[0..n]) orelse return error.MalformedResponse;
        if (status != 101) return error.HttpError;
    }

    /// Ends the connection for both sides: who reads or writes comes back at once.
    pub fn hangUp(self: *WebSocket) void {
        if (self.shut.swap(true, .acq_rel)) return;
        self.stream.shutdown(self.io, .both) catch return;
    }

    /// Releases it, once nobody uses it any more.
    pub fn close(self: *WebSocket) void {
        self.hangUp();
        self.stream.close(self.io);
    }

    /// Sends a message of text. Returns `false` when the line is dead.
    pub fn sendText(self: *WebSocket, text: []const u8) bool {
        return self.send(0x1, text);
    }

    /// Sends bytes.
    pub fn sendBinary(self: *WebSocket, bytes: []const u8) bool {
        return self.send(0x2, bytes);
    }

    fn send(self: *WebSocket, opcode: u4, payload: []const u8) bool {
        if (self.shut.load(.acquire)) return false;
        var buf: [2048]u8 = undefined;
        buf[0] = 0x80 | @as(u8, opcode);
        var n: usize = 2;
        if (payload.len <= 125) {
            buf[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (std.math.cast(u16, payload.len)) |len| {
            buf[1] = 0x80 | 126;
            std.mem.writeInt(u16, buf[2..4], len, .big);
            n = 4;
        } else {
            buf[1] = 0x80 | 127;
            std.mem.writeInt(u64, buf[2..10], payload.len, .big);
            n = 10;
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        @memcpy(buf[n..][0..4], &mask);
        n += 4;

        self.writing.lockUncancelable(self.io);
        defer self.writing.unlock(self.io);
        const fd = self.stream.socket.handle;
        var done: usize = 0;
        while (true) {
            const part = @min(buf.len - n, payload.len - done);
            for (buf[n..][0..part], payload[done..][0..part], done..) |*to, b, i| to.* = b ^ mask[i % 4];
            if (!wire.writeAllRawFd(fd, buf[0 .. n + part])) return false;
            done += part;
            if (done == payload.len) return true;
            n = 0;
        }
    }

    /// Waits for the next message, kept in `room`. `null`: the line is closed.
    pub fn next(self: *WebSocket, gpa: Allocator, room: *std.ArrayList(u8)) ?Message {
        const fd = self.stream.socket.handle;
        room.clearRetainingCapacity();
        var kind: u4 = 0;
        while (true) {
            var head: [2]u8 = undefined;
            if (!wire.readExactRawFd(fd, &head)) return null;
            const len: usize = switch (head[1] & 0x7F) {
                126 => blk: {
                    var b: [2]u8 = undefined;
                    if (!wire.readExactRawFd(fd, &b)) return null;
                    break :blk std.mem.readInt(u16, &b, .big);
                },
                127 => blk: {
                    var b: [8]u8 = undefined;
                    if (!wire.readExactRawFd(fd, &b)) return null;
                    break :blk std.math.cast(usize, std.mem.readInt(u64, &b, .big)) orelse return null;
                },
                else => |n| n,
            };
            // The daemon never hides what it says: a mask here is not a WebSocket.
            if (head[1] & 0x80 != 0 or len > max_message or room.items.len + len > max_message) return null;
            const from = room.items.len;
            room.resize(gpa, from + len) catch return null;
            if (!wire.readExactRawFd(fd, room.items[from..])) return null;
            const op: u4 = @truncate(head[0]);
            switch (op) {
                0x0, 0x1, 0x2 => {
                    if (op != 0) kind = op;
                    if (head[0] & 0x80 == 0) continue;
                    return if (kind == 0x1) .{ .text = room.items } else .{ .binary = room.items };
                },
                0x9 => if (!self.send(0xA, room.items[from..])) return null,
                0xA => {},
                else => return null,
            }
            room.shrinkRetainingCapacity(from);
        }
    }
};

test "a conversation both ways, with a ping, a message in parts and a long one" {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const side = struct {
        fn run(srv: *std.Io.net.Server, sio: std.Io, got: *[3][300]u8, lens: *[3]usize) void {
            const s = srv.accept(sio) catch return;
            defer s.close(sio);
            const fd = s.socket.handle;
            var buf: [1024]u8 = undefined;
            var n: usize = 0;
            while (n < 4 or !std.mem.eql(u8, buf[n - 4 .. n], "\r\n\r\n")) : (n += 1) if (!wire.readExactRawFd(fd, buf[n..][0..1])) return;
            _ = wire.writeAllRawFd(fd, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n" ++ "\x81\x02hi" ++ "\x02\x02ab" ++ "\x89\x01!" ++ "\x80\x02cd");
            var long: [304]u8 = @splat('x');
            long[0..4].* = .{ 0x81, 126, 1, 44 };
            _ = wire.writeAllRawFd(fd, &long);
            for (got, lens) |*g, *l| {
                var head: [2]u8 = undefined;
                if (!wire.readExactRawFd(fd, &head)) return;
                var len: usize = head[1] & 0x7F;
                if (len == 126) {
                    var b: [2]u8 = undefined;
                    if (!wire.readExactRawFd(fd, &b)) return;
                    len = std.mem.readInt(u16, &b, .big);
                }
                var mask: [4]u8 = undefined;
                if (!wire.readExactRawFd(fd, &mask) or !wire.readExactRawFd(fd, g[0..len])) return;
                for (g[0..len], 0..) |*b, i| b.* ^= mask[i % 4];
                l.* = len;
            }
        }
    };
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{});
    defer srv.deinit(io);
    var got: [3][300]u8 = undefined;
    var lens: [3]usize = @splat(0);
    const other = try std.Thread.spawn(.{}, side.run, .{ &srv, io, &got, &lens });
    var ws = try WebSocket.dial(io, .{ .tcp = .{ .host = "127.0.0.1", .port = srv.socket.address.getPort() } });
    defer ws.close();
    try ws.upgrade("/x");
    var room: std.ArrayList(u8) = .empty;
    defer room.deinit(gpa);
    try std.testing.expect(ws.sendText("yes"));
    const long: [300]u8 = @splat('y');
    try std.testing.expectEqualStrings("hi", ws.next(gpa, &room).?.text);
    try std.testing.expectEqualStrings("abcd", ws.next(gpa, &room).?.binary);
    try std.testing.expectEqual(300, ws.next(gpa, &room).?.text.len);
    try std.testing.expect(ws.sendBinary(&long));
    other.join();
    try std.testing.expectEqualStrings("yes", got[0][0..lens[0]]);
    try std.testing.expectEqualStrings("!", got[1][0..lens[1]]);
    try std.testing.expectEqualStrings(&long, got[2][0..lens[2]]);
    try std.testing.expectEqual(null, ws.next(gpa, &room));
}
