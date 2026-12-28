//! Hardware (`evdev` `/dev/input/event*`) + software instant kill-switch (`< 1 ms`).
//! Monitors physical mouse motion or `Esc` keypresses when `/dev/input/event*` is
//! readable by the user, and degrades gracefully to `software_only` (IPC `/abort`,
//! Ctrl+C, voice barge-in) when `input` group permissions are absent.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.desktop);

/// Operating mode of the kill-switch watcher.
pub const Mode = enum {
    hardware_evdev,
    software_only,
};

/// Linux `struct input_event` layout on 64-bit little-endian targets (24 bytes).
const LinuxInputEvent = extern struct {
    tv_sec: i64,
    tv_usec: i64,
    type: u16,
    code: u16,
    value: i32,
};

const ev_key: u16 = 0x01;
const ev_rel: u16 = 0x02;
const key_esc: u16 = 1;
const rel_x: u16 = 0x00;
const rel_y: u16 = 0x01;

/// Thread-safe instant kill-switch shared between the batch executor, IPC `/abort`,
/// and an optional background `evdev` monitor thread.
pub const KillSwitch = struct {
    tripped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    armed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mode: Mode = .software_only,
    watched_fds: [32]i32 = @splat(-1),
    watched_count: usize = 0,
    thread: ?std.Thread = null,

    /// Initializes the kill-switch and attempts to attach read-only `evdev` watchers.
    /// Never fails when `/dev/input/event*` is inaccessible; falls back to `.software_only`.
    pub fn start(self: *KillSwitch) void {
        if (comptime builtin.os.tag != .linux) {
            self.mode = .software_only;
            return;
        }
        self.openEvdevDevices();
        if (self.watched_count == 0) {
            self.mode = .software_only;
            return;
        }
        self.mode = .hardware_evdev;
        self.thread = std.Thread.spawn(.{}, evdevWorker, .{self}) catch |err| blk: {
            log.warn("evdev watcher spawn failed ({t}); using software_only kill-switch", .{err});
            self.closeFds();
            self.mode = .software_only;
            break :blk null;
        };
    }

    /// Stops the background `evdev` thread (joining it cleanly) and closes all FDs.
    pub fn deinit(self: *KillSwitch) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        self.closeFds();
    }

    /// Arms the hardware watcher and clears any prior trip before starting a GUI batch.
    pub fn beginBatch(self: *KillSwitch) void {
        self.tripped.store(false, .release);
        self.armed.store(true, .release);
    }

    /// Disarms the hardware watcher once a GUI batch finishes.
    pub fn endBatch(self: *KillSwitch) void {
        self.armed.store(false, .release);
    }

    /// Immediately trips the kill-switch (called by IPC `/abort`, `Ctrl+C`, or `evdev`).
    pub fn trip(self: *KillSwitch) void {
        self.tripped.store(true, .release);
    }

    /// Returns `true` if the kill-switch has been tripped since `beginBatch()`.
    pub fn isTripped(self: *const KillSwitch) bool {
        return self.tripped.load(.acquire);
    }

    fn openEvdevDevices(self: *KillSwitch) void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        var path_buf: [32]u8 = undefined;
        var idx: usize = 0;
        while (idx < 64 and self.watched_count < self.watched_fds.len) : (idx += 1) {
            const p = std.mem.print(&path_buf, "/dev/input/event{d}", .{idx}) catch continue;
            if (p.len >= path_buf.len) continue;
            path_buf[p.len] = 0;
            const z: [*:0]const u8 = @ptrCast(path_buf[0..p.len]);
            const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
            if (linux.errno(rc) == .SUCCESS) {
                self.watched_fds[self.watched_count] = @intCast(rc);
                self.watched_count += 1;
            }
        }
    }

    fn closeFds(self: *KillSwitch) void {
        if (comptime builtin.os.tag != .linux) return;
        for (self.watched_fds[0..self.watched_count]) |fd| {
            if (fd >= 0) _ = std.os.linux.close(fd);
        }
        self.watched_count = 0;
    }

    fn evdevWorker(self: *KillSwitch) void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        var pfds: [32]linux.pollfd = undefined;
        var motion_accum: i32 = 0;

        while (!self.stop_flag.load(.acquire)) {
            const n = self.watched_count;
            if (n == 0) break;
            for (0..n) |i| {
                pfds[i] = .{ .fd = self.watched_fds[i], .events = linux.POLL.IN, .revents = 0 };
            }
            const prc = linux.poll(&pfds, n, 40);
            if (linux.errno(prc) != .SUCCESS or prc == 0) {
                if (!self.armed.load(.acquire)) motion_accum = 0;
                continue;
            }
            const armed_now = self.armed.load(.acquire);
            for (0..n) |i| {
                if ((pfds[i].revents & linux.POLL.IN) == 0) continue;
                var evs: [16]LinuxInputEvent = undefined;
                const rrc = linux.read(self.watched_fds[i], @ptrCast(&evs), @sizeOf(@TypeOf(evs)));
                if (linux.errno(rrc) != .SUCCESS) continue;
                const count = rrc / @sizeOf(LinuxInputEvent);
                if (!armed_now) continue;
                for (evs[0..count]) |ev| {
                    if (ev.type == ev_key and ev.code == key_esc and ev.value == 1) {
                        self.trip();
                        break;
                    }
                    if (ev.type == ev_rel and (ev.code == rel_x or ev.code == rel_y)) {
                        const mag: i32 = if (ev.value < 0) -ev.value else ev.value;
                        motion_accum += mag;
                        if (motion_accum >= 24) {
                            self.trip();
                            motion_accum = 0;
                            break;
                        }
                    }
                }
            }
        }
    }
};

test "KillSwitch software trip/reset lifecycle works without evdev access" {
    var ks: KillSwitch = .{};
    try std.testing.expect(!ks.isTripped());
    ks.beginBatch();
    try std.testing.expect(!ks.isTripped());
    ks.trip();
    try std.testing.expect(ks.isTripped());
    ks.endBatch();
    ks.beginBatch();
    try std.testing.expect(!ks.isTripped());
}
