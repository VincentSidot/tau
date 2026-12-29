//! WebSocket message framing (up to written-turn limits with safe oversize
//! draining), one-shot image attachment validation (`attach`), last-answer
//! lookup (`replay`), and background task voice announcer (`#90`).

const std = @import("std");
const builtin = @import("builtin");
const store = @import("store");
const voice = @import("voice");
const daemon_mod = @import("root.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Maximum incoming WebSocket message size on `GET /sessions/:id/voice` (matches written turns `routes.readBody`).
pub const max_ws_message_bytes: usize = 32 << 20;

/// Maximum queued background task announcements per open voice line.
pub const max_queued_announcements: usize = 16;

/// Errors returned by `readWsMessage`.
pub const ReadWsError = error{
    OutOfMemory,
    ConnectionClose,
    UnexpectedOpCode,
    MessageOversize,
    MissingMaskBit,
    ReadFailed,
    EndOfStream,
};

/// One reassembled WebSocket message backed by a caller-owned reusable `ArrayList(u8)`.
pub const WsMessage = struct {
    opcode: std.http.Server.WebSocket.Opcode,
    data: []u8,
};

/// Reads one complete RFC 6455 client-masked WebSocket message (single or multi-frame,
/// up to `max_bytes`), skipping unsolicited `pong` frames and cleanly draining any
/// oversized payload so the connection stays synchronized and open (`#90`).
pub fn readWsMessage(
    ws: *std.http.Server.WebSocket,
    gpa: Allocator,
    max_bytes: usize,
    buf: *std.ArrayList(u8),
) ReadWsError!WsMessage {
    const in = ws.input;
    const Header0 = std.http.Server.WebSocket.Header0;
    const Header1 = std.http.Server.WebSocket.Header1;
    const Opcode = std.http.Server.WebSocket.Opcode;

    buf.clearRetainingCapacity();
    var msg_op: ?Opcode = null;
    var oversize = false;

    while (true) {
        const header = in.takeArray(2) catch |err| return mapReaderErr(err);
        const h0: Header0 = @bitCast(header[0]);
        const h1: Header1 = @bitCast(header[1]);

        switch (h0.opcode) {
            .text, .binary, .continuation, .ping, .pong => {},
            .connection_close => return error.ConnectionClose,
            _ => return error.UnexpectedOpCode,
        }
        if (!h1.mask) return error.MissingMaskBit;

        const frame_len_u64: u64 = switch (h1.payload_len) {
            .len16 => in.takeInt(u16, .big) catch |err| return mapReaderErr(err),
            .len64 => in.takeInt(u64, .big) catch |err| return mapReaderErr(err),
            else => @backingInt(h1.payload_len),
        };
        const mask: [4]u8 = (in.takeArray(4) catch |err| return mapReaderErr(err)).*;

        // Control frames (`ping` / `pong`) may be interleaved inside fragmented data frames.
        if (h0.opcode == .pong) {
            try drainExact(in, frame_len_u64);
            continue;
        }
        if (h0.opcode == .ping) {
            if (!h0.fin or frame_len_u64 > 125) return error.UnexpectedOpCode;
            const plen: usize = @intCast(frame_len_u64);
            if (msg_op == null) {
                try buf.resize(gpa, plen);
                if (plen > 0) {
                    in.readSliceAll(buf.items) catch |err| return mapReaderErr(err);
                    unmaskBytes(buf.items, mask);
                }
                return .{ .opcode = .ping, .data = buf.items };
            }
            // Interleaved ping during a fragmented data message: reply pong immediately and continue.
            var ping_buf: [125]u8 = undefined;
            if (plen > 0) {
                in.readSliceAll(ping_buf[0..plen]) catch |err| return mapReaderErr(err);
                unmaskBytes(ping_buf[0..plen], mask);
            }
            ws.writeMessage(ping_buf[0..plen], .pong) catch |err| {
                log.debug("interleaved ws pong write ignored: {t}", .{err});
            };
            continue;
        }

        if (h0.opcode == .continuation) {
            if (msg_op == null) return error.UnexpectedOpCode;
        } else {
            if (msg_op != null) return error.UnexpectedOpCode;
            msg_op = h0.opcode;
        }

        const frame_len: ?usize = std.math.cast(usize, frame_len_u64);
        if (oversize or frame_len == null or frame_len.? > max_bytes or buf.items.len > max_bytes - frame_len.?) {
            oversize = true;
            buf.clearRetainingCapacity();
            try drainExact(in, frame_len_u64);
            if (h0.fin) return error.MessageOversize;
            continue;
        }

        const n = frame_len.?;
        const old_len = buf.items.len;
        try buf.resize(gpa, old_len + n);
        if (n > 0) {
            const dst = buf.items[old_len .. old_len + n];
            in.readSliceAll(dst) catch |err| return mapReaderErr(err);
            unmaskBytes(dst, mask);
        }
        if (h0.fin) {
            return .{ .opcode = msg_op.?, .data = buf.items };
        }
    }
}

fn mapReaderErr(err: std.Io.Reader.Error) ReadWsError {
    return switch (err) {
        error.EndOfStream => error.EndOfStream,
        error.ReadFailed => error.ReadFailed,
    };
}

fn drainExact(in: *std.Io.Reader, total: u64) ReadWsError!void {
    var rem = total;
    var trash: [4096]u8 = undefined;
    while (rem > 0) {
        const chunk: usize = @intCast(@min(rem, trash.len));
        in.readSliceAll(trash[0..chunk]) catch |err| return mapReaderErr(err);
        rem -= chunk;
    }
}

fn unmaskBytes(bytes: []u8, mask: [4]u8) void {
    for (bytes, 0..) |*b, i| {
        b.* ^= mask[i & 3];
    }
}

/// Validation errors returned when parsing `{"type":"attach","images":[...]}` (`#90`).
pub const AttachError = error{
    OutOfMemory,
    BadAttach,
    ImageTooLarge,
};

/// Parses and validates `{"type":"attach","images":[...]}` enforcing the exact limits
/// of written turns (`max_total_bytes` total payload, `store.media.max_media_bytes` per decoded image).
pub fn parseAttachImages(
    gpa: Allocator,
    obj: std.json.ObjectMap,
    max_total_bytes: usize,
) AttachError![][]u8 {
    const imgs_val = obj.get("images") orelse return error.BadAttach;
    if (imgs_val != .array) return error.BadAttach;
    const items = imgs_val.array.items;
    if (items.len == 0) return &.{};

    var out = try gpa.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        gpa.free(out);
    }

    var total_bytes: usize = 0;
    for (items) |entry| {
        if (entry != .string or entry.string.len == 0) return error.BadAttach;
        const uri = entry.string;
        total_bytes = std.math.add(usize, total_bytes, uri.len) catch return error.ImageTooLarge;
        if (total_bytes > max_total_bytes) return error.ImageTooLarge;

        if (store.media.isMediaRef(uri)) {
            out[filled] = try gpa.dupe(u8, uri);
            filled += 1;
            continue;
        }
        if (!std.mem.startsWith(u8, uri, "data:image/")) return error.BadAttach;
        const marker = ";base64,";
        const mpos = std.mem.find(u8, uri, marker) orelse return error.BadAttach;
        const b64 = std.mem.trim(u8, uri[mpos + marker.len ..], " \t\r\n");
        if (b64.len == 0) return error.BadAttach;
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.BadAttach;
        if (decoded_len == 0) return error.BadAttach;
        if (decoded_len > store.media.max_media_bytes or decoded_len > max_total_bytes) return error.ImageTooLarge;

        out[filled] = try gpa.dupe(u8, uri);
        filled += 1;
    }
    return out;
}

/// Loads the text of the most recent non-empty `.assistant` node on `branch_opt`
/// (or active branch) for `{"type":"replay"}` (`#90`). Returns `null` if none exists
/// or if stripping markdown leaves nothing speakable.
pub fn loadLastAssistantTextAlloc(
    d: *daemon_mod.Daemon,
    gpa: Allocator,
    sid: []const u8,
    branch_opt: ?[]const u8,
) Allocator.Error!?[]u8 {
    var branch = (if (branch_opt) |b|
        d.engine.store.linearizeBranch(sid, b)
    else
        d.engine.store.linearizeHead(sid)) catch return null;
    defer branch.deinit();

    var i = branch.nodes.len;
    while (i > 0) {
        i -= 1;
        const node = branch.nodes[i];
        if (node.kind != .assistant) continue;
        const raw = std.mem.trim(u8, node.content orelse "", " \t\r\n");
        if (raw.len == 0) continue;
        const cleaned = voice.splitter.cleanForSpeech(gpa, raw) catch continue;
        defer gpa.free(cleaned);
        if (cleaned.len == 0) continue;
        return try gpa.dupe(u8, raw);
    }
    return null;
}

const QueuedTask = struct {
    task_id: []u8,
    status: []u8,
    summary: []u8,

    fn deinit(self: *QueuedTask, gpa: Allocator) void {
        gpa.free(self.task_id);
        gpa.free(self.status);
        gpa.free(self.summary);
    }
};

/// Per-connection background task voice announcer (`#90`).
///
/// Queues completed background tasks for the session and speaks each one via
/// `VoiceSession.submitText(..., "task", task_id)` strictly once nobody is speaking
/// and nothing is being said (`isIdleForAnnounce` + `!d.isSessionBusy(sid)`).
pub const TaskAnnouncer = struct {
    gpa: Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    sid: []const u8,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    enabled: bool = true,
    stopped: bool = false,
    sess: ?*voice.VoiceSession = null,
    queue: std.ArrayList(QueuedTask) = .empty,
    thread: ?std.Thread = null,

    /// Starts the announcer worker thread.
    pub fn start(self: *TaskAnnouncer) void {
        self.mu.lockUncancelable(self.io);
        if (self.thread == null and !self.stopped) {
            self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch null;
        }
        self.mu.unlock(self.io);
    }

    /// Attaches the active `VoiceSession` pointer once created (and wakes if items are queued).
    pub fn setSession(self: *TaskAnnouncer, sess: ?*voice.VoiceSession) void {
        self.mu.lockUncancelable(self.io);
        self.sess = sess;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Enables or disables task announcements (`"announce": true|false` in `start`).
    /// Disabling drops any pending queued tasks immediately.
    pub fn setEnabled(self: *TaskAnnouncer, on: bool) void {
        self.mu.lockUncancelable(self.io);
        self.enabled = on;
        if (!on) {
            for (self.queue.items) |*q| q.deinit(self.gpa);
            self.queue.clearRetainingCapacity();
        }
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Wakes the announcer when the voice session transitions to `.idle`.
    pub fn notifyStateChanged(self: *TaskAnnouncer) void {
        self.mu.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Enqueues a finished background task if announcements are enabled and connection is open.
    pub fn enqueue(self: *TaskAnnouncer, task_id: []const u8, status: []const u8, summary: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.stopped or !self.enabled) return;
        for (self.queue.items) |q| {
            if (std.mem.eql(u8, q.task_id, task_id)) return;
        }
        if (self.queue.items.len >= max_queued_announcements) {
            var oldest = self.queue.orderedRemove(0);
            oldest.deinit(self.gpa);
        }
        const tid = self.gpa.dupe(u8, task_id) catch return;
        const st = self.gpa.dupe(u8, status) catch {
            self.gpa.free(tid);
            return;
        };
        const sum = self.gpa.dupe(u8, summary) catch {
            self.gpa.free(tid);
            self.gpa.free(st);
            return;
        };
        self.queue.append(self.gpa, .{ .task_id = tid, .status = st, .summary = sum }) catch {
            self.gpa.free(tid);
            self.gpa.free(st);
            self.gpa.free(sum);
            return;
        };
        self.cond.broadcast(self.io);
    }

    /// Stops the announcer worker thread, joins it, and frees any queued items.
    pub fn stopAndDeinit(self: *TaskAnnouncer) void {
        self.mu.lockUncancelable(self.io);
        self.stopped = true;
        self.sess = null;
        const th = self.thread;
        self.thread = null;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        if (th) |t| t.join();
        for (self.queue.items) |*q| q.deinit(self.gpa);
        self.queue.deinit(self.gpa);
    }

    fn workerMain(self: *TaskAnnouncer) void {
        while (true) {
            self.mu.lockUncancelable(self.io);
            while (!self.stopped and (self.queue.items.len == 0 or !self.enabled or self.sess == null)) {
                self.cond.waitUncancelable(self.io, &self.mu);
            }
            if (self.stopped) {
                self.mu.unlock(self.io);
                return;
            }
            const sess = self.sess.?;
            const ready = sess.isIdleForAnnounce() and !self.daemon.isSessionBusy(self.sid);
            if (!ready) {
                self.cond.waitTimeout(self.io, &self.mu, .{
                    .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
                self.mu.unlock(self.io);
                continue;
            }
            var item = self.queue.orderedRemove(0);
            self.mu.unlock(self.io);
            defer item.deinit(self.gpa);

            const prompt = self.gpa.print(
                "[async task {s} ({s}) completed — terminal result; announce naturally in your own voice without re-delegating]\n{s}",
                .{ item.task_id, item.status, item.summary },
            ) catch continue;
            defer self.gpa.free(prompt);

            // Re-check right before firing so a user who just started speaking goes first (`#90`).
            if (!sess.isIdleForAnnounce() or self.daemon.isSessionBusy(self.sid)) {
                self.enqueue(item.task_id, item.status, item.summary);
                continue;
            }
            sess.submitText(prompt, "task", item.task_id);
        }
    }
};

/// Active voice WebSocket connection tracked by `VoiceHub` (one per session).
pub const ActiveVoiceConn = struct {
    io: std.Io,
    client_fd: std.posix.fd_t,
    ws: *std.http.Server.WebSocket,
    announcer: ?*TaskAnnouncer = null,
    write_mu: std.Io.Mutex = .init,
    closed: std.atomic.Value(bool) = .init(false),
    replaced: std.atomic.Value(bool) = .init(false),

    /// Sends one JSON text WebSocket frame (thread-safe).
    pub fn sendText(self: *ActiveVoiceConn, json: []const u8) bool {
        if (self.closed.load(.acquire)) return false;
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        self.ws.writeMessage(json, .text) catch {
            self.closed.store(true, .release);
            return false;
        };
        return true;
    }

    /// Sends one binary WebSocket frame (PCM16 mono 24 kHz, thread-safe).
    pub fn sendBinary(self: *ActiveVoiceConn, data: []const u8) bool {
        if (self.closed.load(.acquire)) return false;
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        self.ws.writeMessage(data, .binary) catch {
            self.closed.store(true, .release);
            return false;
        };
        return true;
    }

    /// Sends a WebSocket pong frame in response to a client ping (thread-safe).
    pub fn sendPong(self: *ActiveVoiceConn, payload: []const u8) void {
        if (self.closed.load(.acquire)) return;
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        if (self.closed.load(.acquire)) return;
        self.ws.writeMessage(payload, .pong) catch {
            self.closed.store(true, .release);
        };
    }

    /// Notifies an older connection that a newer one took over and closes its socket.
    pub fn notifyReplacedAndClose(self: *ActiveVoiceConn) void {
        self.replaced.store(true, .release);
        self.write_mu.lockUncancelable(self.io);
        if (!self.closed.swap(true, .acq_rel)) {
            self.ws.writeMessage(
                "{\"type\":\"error\",\"code\":\"replaced\",\"message\":\"replaced by a newer voice connection\"}",
                .text,
            ) catch |err| {
                log.debug("voice replace notice write ignored: {t}", .{err});
            };
            self.ws.writeMessage(&.{}, .connection_close) catch |err| {
                log.debug("voice replace close frame ignored: {t}", .{err});
            };
        }
        self.write_mu.unlock(self.io);
        shutdownSocket(self.client_fd);
    }

    /// Forces shutdown of the socket during daemon shutdown.
    pub fn forceClose(self: *ActiveVoiceConn) void {
        self.closed.store(true, .release);
        shutdownSocket(self.client_fd);
    }
};

/// Registry enforcing at most one active voice WebSocket per session (`#77`).
pub const VoiceHub = struct {
    mu: std.Io.Mutex = .init,
    conns: std.StringHashMapUnmanaged(*ActiveVoiceConn) = .empty,

    /// Registers `conn` for `sid`, notifying and closing any previous connection on `sid`.
    /// Returns `true` when `sid` newly entered the live voice set (`false` on same-session takeover, `#84`).
    pub fn register(
        self: *VoiceHub,
        gpa: Allocator,
        io: std.Io,
        sid: []const u8,
        conn: *ActiveVoiceConn,
    ) Allocator.Error!bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.conns.getEntry(sid)) |entry| {
            const old = entry.value_ptr.*;
            entry.value_ptr.* = conn;
            old.notifyReplacedAndClose();
            return false;
        }
        const key_dup = try gpa.dupe(u8, sid);
        errdefer gpa.free(key_dup);
        try self.conns.put(gpa, key_dup, conn);
        return true;
    }

    /// Removes `conn` from the hub if it is still the registered connection for `sid`.
    /// Returns `true` when `sid` left the live voice set (`false` when already replaced, `#84`).
    pub fn unregister(self: *VoiceHub, gpa: Allocator, io: std.Io, sid: []const u8, conn: *ActiveVoiceConn) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.conns.getEntry(sid)) |entry| {
            if (entry.value_ptr.* == conn) {
                const key = entry.key_ptr.*;
                _ = self.conns.remove(sid);
                gpa.free(key);
                return true;
            }
        }
        return false;
    }

    /// Returns a sorted owned list of session IDs with an active voice WebSocket (`#84`).
    pub fn listActiveAlloc(self: *VoiceHub, gpa: Allocator, io: std.Io) Allocator.Error![][]u8 {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| gpa.free(s);
            out.deinit(gpa);
        }
        var it = self.conns.keyIterator();
        while (it.next()) |k| {
            try out.append(gpa, try gpa.dupe(u8, k.*));
        }
        std.mem.sort([]u8, out.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        return out.toOwnedSlice(gpa);
    }

    /// Returns `true` when `sid` currently has an active voice WebSocket connection (`#91`).
    pub fn hasSession(self: *VoiceHub, io: std.Io, sid: []const u8) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.conns.contains(sid);
    }

    /// Routes a finished background task to the single open voice line for `sid` (if any, `#90`).
    pub fn notifyTaskDone(
        self: *VoiceHub,
        io: std.Io,
        sid: []const u8,
        task_id: []const u8,
        status: []const u8,
        summary: []const u8,
    ) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.conns.get(sid)) |conn| {
            if (!conn.closed.load(.acquire)) {
                if (conn.announcer) |ann| ann.enqueue(task_id, status, summary);
            }
        }
    }

    /// Forces all active voice WebSockets closed during daemon shutdown.
    pub fn closeAll(self: *VoiceHub, io: std.Io) void {
        self.mu.lockUncancelable(io);
        var it = self.conns.valueIterator();
        while (it.next()) |conn_ptr| {
            conn_ptr.*.forceClose();
        }
        self.mu.unlock(io);
    }

    /// Releases hub map memory (call after all connection workers have exited).
    pub fn deinit(self: *VoiceHub, gpa: Allocator) void {
        var it = self.conns.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.conns.deinit(gpa);
    }
};

fn shutdownSocket(fd: std.posix.fd_t) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.shutdown(fd, std.posix.SHUT.RDWR);
    }
}
