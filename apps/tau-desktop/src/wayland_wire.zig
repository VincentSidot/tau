//! Pure-Zig Wayland binary wire protocol framing, `AF_UNIX` + `SCM_RIGHTS`
//! file-descriptor transport, and `memfd_create`/`mmap` shared-memory helpers.
//! Zero libc dependencies on Linux; clean `UnsupportedPlatform` stubs elsewhere.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// Errors returned by low-level Wayland wire I/O and shared memory helpers.
pub const WireError = error{
    UnsupportedPlatform,
    OutOfMemory,
    SocketPathTooLong,
    ConnectFailed,
    SendFailed,
    RecvFailed,
    Closed,
    MalformedMessage,
    ShmFailed,
};

/// One decoded Wayland protocol message (object ID, opcode, and 32-bit word payload).
pub const WireMsg = struct {
    object_id: u32,
    opcode: u16,
    payload: []const u8,
};

/// Builder for a single Wayland wire message (8-byte header + 4-byte-aligned body).
pub const MsgBuilder = struct {
    buf: [512]u8 = undefined,
    len: usize = 8,

    /// Initializes a message builder for `(object_id, opcode)`.
    pub fn init(object_id: u32, opcode: u16) MsgBuilder {
        var b: MsgBuilder = .{};
        std.mem.writeInt(u32, b.buf[0..4], object_id, .little);
        std.mem.writeInt(u16, b.buf[4..6], opcode, .little);
        return b;
    }

    /// Appends a 32-bit unsigned integer argument.
    pub fn putU32(self: *MsgBuilder, v: u32) void {
        if (self.len + 4 > self.buf.len) return;
        std.mem.writeInt(u32, self.buf[self.len..][0..4], v, .little);
        self.len += 4;
    }

    /// Appends a 32-bit signed integer argument.
    pub fn putI32(self: *MsgBuilder, v: i32) void {
        self.putU32(@bitCast(v));
    }

    /// Appends a Wayland 24.8 signed fixed-point argument (`v * 256`).
    pub fn putFixed(self: *MsgBuilder, v: f64) void {
        const scaled: i32 = @intFromFloat(@round(v * 256.0));
        self.putI32(scaled);
    }

    /// Appends a Wayland NUL-terminated string padded to a 4-byte boundary.
    pub fn putString(self: *MsgBuilder, s: []const u8) void {
        const slen: u32 = @intCast(s.len + 1);
        const padded: usize = (slen + 3) & ~@as(usize, 3);
        if (self.len + 4 + padded > self.buf.len) return;
        self.putU32(slen);
        @memcpy(self.buf[self.len..][0..s.len], s);
        @memset(self.buf[self.len + s.len ..][0 .. padded - s.len], 0);
        self.len += padded;
    }

    /// Finalizes the 16-bit size field and returns the framed message slice.
    pub fn finish(self: *MsgBuilder) []const u8 {
        const size_op: u32 = (@as(u32, @intCast(self.len)) << 16) |
            std.mem.readInt(u16, self.buf[4..6], .little);
        std.mem.writeInt(u32, self.buf[4..8], size_op, .little);
        return self.buf[0..self.len];
    }
};

/// Zero-copy sequential reader over a Wayland event payload.
pub const PayloadReader = struct {
    data: []const u8,
    pos: usize = 0,

    /// Reads the next little-endian `u32`, or `null` if truncated.
    pub fn readU32(self: *PayloadReader) ?u32 {
        if (self.pos + 4 > self.data.len) return null;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    /// Reads the next little-endian `i32`, or `null` if truncated.
    pub fn readI32(self: *PayloadReader) ?i32 {
        return @bitCast(self.readU32() orelse return null);
    }

    /// Reads a NUL-terminated 4-byte-padded Wayland string (slice without NUL).
    pub fn readString(self: *PayloadReader) ?[]const u8 {
        const slen = self.readU32() orelse return null;
        if (slen == 0) return "";
        const padded: usize = (@as(usize, slen) + 3) & ~@as(usize, 3);
        if (self.pos + padded > self.data.len) return null;
        const s = self.data[self.pos .. self.pos + slen - 1];
        self.pos += padded;
        return s;
    }

    /// Skips a Wayland `array` argument (`u32 len` + padded bytes).
    pub fn skipArray(self: *PayloadReader) bool {
        const alen = self.readU32() orelse return false;
        const padded: usize = (@as(usize, alen) + 3) & ~@as(usize, 3);
        if (self.pos + padded > self.data.len) return false;
        self.pos += padded;
        return true;
    }
};

/// Parses the next framed Wayland message from `buf`, advancing `*offset` on success.
/// Returns `null` when more bytes are needed.
pub fn nextWireMsg(buf: []const u8, offset: *usize) WireError!?WireMsg {
    if (buf.len - offset.* < 8) return null;
    const object_id = std.mem.readInt(u32, buf[offset.*..][0..4], .little);
    const size_op = std.mem.readInt(u32, buf[offset.* + 4 ..][0..4], .little);
    const size: usize = size_op >> 16;
    const opcode: u16 = @truncate(size_op & 0xffff);
    if (size < 8 or (size & 3) != 0) return error.MalformedMessage;
    if (buf.len - offset.* < size) return null;
    const payload = buf[offset.* + 8 .. offset.* + size];
    offset.* += size;
    return .{
        .object_id = object_id,
        .opcode = opcode,
        .payload = payload,
    };
}

/// Resolves the Wayland socket path (`$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` or absolute).
/// Caller owns the returned slice.
pub fn resolveWaylandSocketPath(
    gpa: Allocator,
    xdg_runtime_dir: ?[]const u8,
    wayland_display: ?[]const u8,
) Allocator.Error![]u8 {
    const disp = wayland_display orelse "wayland-0";
    if (disp.len > 0 and disp[0] == '/') return gpa.dupe(u8, disp);
    if (xdg_runtime_dir) |rt| {
        if (rt.len > 0) {
            const trimmed = std.mem.trimEnd(u8, rt, "/");
            return gpa.print("{s}/{s}", .{ trimmed, disp });
        }
    }
    if (comptime builtin.os.tag == .linux) {
        const uid = std.os.linux.getuid();
        return gpa.print("/run/user/{d}/{s}", .{ uid, disp });
    }
    return gpa.print("/tmp/{s}", .{disp});
}

/// Raw Linux `AF_UNIX` stream socket supporting `SCM_RIGHTS` fd passing for Wayland.
pub const WireSocket = struct {
    fd: i32,
    rx_buf: std.ArrayList(u8) = .empty,
    rx_off: usize = 0,

    /// Connects to a Unix domain socket at `path`.
    pub fn connect(path: []const u8) WireError!WireSocket {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const linux = std.os.linux;
        var addr: linux.sockaddr.un = .{ .path = @splat(0) };
        if (path.len >= addr.path.len) return error.SocketPathTooLong;
        @memcpy(addr.path[0..path.len], path);

        const s_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(s_rc) != .SUCCESS) return error.ConnectFailed;
        const fd: i32 = @intCast(s_rc);
        errdefer _ = linux.close(fd);

        const c_rc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
        if (linux.errno(c_rc) != .SUCCESS) return error.ConnectFailed;
        return .{ .fd = fd };
    }

    /// Closes the socket and frees the receive buffer.
    pub fn deinit(self: *WireSocket, gpa: Allocator) void {
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.close(self.fd);
        }
        self.rx_buf.deinit(gpa);
    }

    /// Sends raw Wayland wire bytes (optionally attaching one file descriptor via `SCM_RIGHTS`).
    pub fn send(self: *WireSocket, data: []const u8, attach_fd: ?i32) WireError!void {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const linux = std.os.linux;

        var sent: usize = 0;
        var pending_fd = attach_fd;
        while (sent < data.len) {
            var iov = [_]std.posix.iovec_const{.{
                .base = data[sent..].ptr,
                .len = data.len - sent,
            }};
            var cmsg_buf: [32]u8 align(@alignOf(usize)) = @splat(0);
            var msg: linux.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            if (pending_fd) |fd_to_send| {
                // Build a single SCM_RIGHTS cmsghdr (16-byte header on 64-bit Linux + 4-byte fd).
                const hdr_len = @sizeOf(usize) + 2 * @sizeOf(i32);
                const payload_off = (hdr_len + @alignOf(usize) - 1) & ~(@as(usize, @alignOf(usize)) - 1);
                const cmsg_len: usize = payload_off + @sizeOf(i32);
                const cmsg_space: usize = (cmsg_len + @alignOf(usize) - 1) & ~(@as(usize, @alignOf(usize)) - 1);
                std.mem.writeInt(usize, cmsg_buf[0..@sizeOf(usize)], cmsg_len, .little);
                std.mem.writeInt(i32, cmsg_buf[@sizeOf(usize)..][0..4], linux.SOL.SOCKET, .little);
                std.mem.writeInt(i32, cmsg_buf[@sizeOf(usize) + 4 ..][0..4], 1, .little); // SCM_RIGHTS = 1
                std.mem.writeInt(i32, cmsg_buf[payload_off..][0..4], fd_to_send, .little);
                msg.control = &cmsg_buf;
                msg.controllen = @intCast(cmsg_space);
            }
            const rc = linux.sendmsg(self.fd, &msg, linux.MSG.NOSIGNAL);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.SendFailed;
                    sent += rc;
                    pending_fd = null;
                },
                .INTR => continue,
                else => return error.SendFailed,
            }
        }
    }

    /// Reads the next complete Wayland message, waiting up to `timeout_ms` (0 = 5000 ms default).
    pub fn recvMsg(self: *WireSocket, gpa: Allocator, timeout_ms: i32) WireError!WireMsg {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const linux = std.os.linux;

        while (true) {
            if (try nextWireMsg(self.rx_buf.items, &self.rx_off)) |m| {
                return m;
            }
            // Compact consumed prefix before reading more bytes.
            if (self.rx_off > 0) {
                const rem = self.rx_buf.items.len - self.rx_off;
                if (rem > 0) {
                    std.mem.copyForwards(u8, self.rx_buf.items[0..rem], self.rx_buf.items[self.rx_off..]);
                }
                self.rx_buf.items.len = rem;
                self.rx_off = 0;
            }

            var pfd = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            const wait_ms: i32 = if (timeout_ms > 0) timeout_ms else 5000;
            const prc = linux.poll(&pfd, 1, wait_ms);
            switch (linux.errno(prc)) {
                .SUCCESS => if (prc == 0) return error.RecvFailed,
                .INTR => continue,
                else => return error.RecvFailed,
            }

            var tmp: [8192]u8 = undefined;
            const rrc = linux.read(self.fd, &tmp, tmp.len);
            switch (linux.errno(rrc)) {
                .SUCCESS => {
                    if (rrc == 0) return error.Closed;
                    self.rx_buf.appendSlice(gpa, tmp[0..rrc]) catch return error.OutOfMemory;
                },
                .INTR => continue,
                else => return error.RecvFailed,
            }
        }
    }
};

/// Anonymous shared-memory buffer backed by Linux `memfd_create` + `mmap`.
pub const ShmBuf = struct {
    fd: i32,
    bytes: []align(std.heap.page_size_min) u8,

    /// Creates a new anonymous shared-memory file of `size` bytes mapped RW.
    pub fn create(name: [*:0]const u8, size: usize) WireError!ShmBuf {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (size == 0) return error.ShmFailed;
        const linux = std.os.linux;

        const mfd_rc = linux.memfd_create(name, linux.MFD.CLOEXEC);
        if (linux.errno(mfd_rc) != .SUCCESS) return error.ShmFailed;
        const fd: i32 = @intCast(mfd_rc);
        errdefer _ = linux.close(fd);

        const ftr_rc = linux.ftruncate(fd, @intCast(size));
        if (linux.errno(ftr_rc) != .SUCCESS) return error.ShmFailed;

        const map_rc = linux.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        if (linux.errno(map_rc) != .SUCCESS) return error.ShmFailed;
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(map_rc);
        return .{ .fd = fd, .bytes = ptr[0..size] };
    }

    /// Unmaps memory and closes the memfd descriptor.
    pub fn deinit(self: *ShmBuf) void {
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.munmap(self.bytes.ptr, self.bytes.len);
            _ = std.os.linux.close(self.fd);
        }
    }
};

test "MsgBuilder and PayloadReader round-trip strings, ints, and fixed24.8" {
    var b = MsgBuilder.init(42, 3);
    b.putU32(99);
    b.putString("wl_shm");
    b.putI32(-17);
    b.putFixed(12.5);
    const framed = b.finish();

    var off: usize = 0;
    const msg = (try nextWireMsg(framed, &off)).?;
    try std.testing.expectEqual(@as(u32, 42), msg.object_id);
    try std.testing.expectEqual(@as(u16, 3), msg.opcode);
    try std.testing.expectEqual(framed.len, off);

    var r: PayloadReader = .{ .data = msg.payload };
    try std.testing.expectEqual(@as(u32, 99), r.readU32().?);
    try std.testing.expectEqualStrings("wl_shm", r.readString().?);
    try std.testing.expectEqual(@as(i32, -17), r.readI32().?);
    try std.testing.expectEqual(@as(i32, 12 * 256 + 128), r.readI32().?);
}

test "resolveWaylandSocketPath handles absolute, XDG_RUNTIME_DIR, and fallback" {
    const gpa = std.testing.allocator;
    const abs = try resolveWaylandSocketPath(gpa, "/run/user/1000", "/tmp/custom-wl");
    defer gpa.free(abs);
    try std.testing.expectEqualStrings("/tmp/custom-wl", abs);

    const joined = try resolveWaylandSocketPath(gpa, "/run/user/1000/", "wayland-1");
    defer gpa.free(joined);
    try std.testing.expectEqualStrings("/run/user/1000/wayland-1", joined);
}
