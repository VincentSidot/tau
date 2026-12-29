//! Zero-C-dependency PipeWire (`pw-cat`) / PulseAudio (`parec`/`pacat`) / macOS (`sox`)
//! audio I/O adapter for `tau chat` and `tau-assistant` (`#76`).
//!
//! All DSP, VAD, ring buffering, and WAV encoding live in `src/voice/`; this file
//! solely owns OS subprocess audio capture (`MicStream`) and playback (`Player`).
//! Nothing is ever opened by a unit test: there both only fail.

const std = @import("std");
const builtin = @import("builtin");
const voice_mod = @import("voice");

const log = std.log.scoped(.audio);
const Allocator = std.mem.Allocator;

/// Capture sample rate (`16 kHz` mono s16le).
pub const capture_sample_rate: u32 = voice_mod.dsp.capture_sample_rate;
/// Playback sample rate (`24 kHz` mono s16le).
pub const playback_sample_rate: u32 = voice_mod.dsp.playback_sample_rate;
/// Configured PipeWire playback buffer latency in milliseconds (`#79`: 20 ms).
pub const playback_latency_ms: u32 = 20;

/// Errors returned while capturing or playing audio.
pub const AudioError = error{
    SpawnFailed,
    WriteFailed,
    OutOfMemory,
};

/// Callback receiving live 16 kHz mono PCM16 frames captured from the OS microphone.
pub const MicCallback = struct {
    ctx: *anyopaque,
    onSamplesFn: *const fn (ctx: *anyopaque, samples: []const i16) void,
    /// The capture ended by itself: nothing comes any more.
    onEndFn: ?*const fn (ctx: *anyopaque) void = null,
};

/// Streaming microphone subprocess pushing 20 ms PCM16 16 kHz frames into `MicCallback`.
pub const MicStream = struct {
    gpa: Allocator,
    io: std.Io,
    child: std.process.Child,
    cb: MicCallback,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Starts streaming microphone capture and spawns its reader thread.
    pub fn start(gpa: Allocator, io: std.Io, cb: MicCallback) AudioError!*MicStream {
        const mic = try gpa.create(MicStream);
        errdefer gpa.destroy(mic);

        const child = spawnCapture(io) catch return error.SpawnFailed;
        mic.* = .{
            .gpa = gpa,
            .io = io,
            .child = child,
            .cb = cb,
        };
        mic.thread = std.Thread.spawn(.{}, readerMain, .{mic}) catch {
            mic.child.kill(io);
            return error.SpawnFailed;
        };
        return mic;
    }

    /// Stops capture cleanly, joins the reader thread, and frees `self`.
    pub fn stop(self: *MicStream) void {
        const gpa = self.gpa;
        self.stop_flag.store(true, .release);
        self.child.kill(self.io);
        if (self.thread) |t| t.join();
        self.thread = null;
        gpa.destroy(self);
    }

    fn readerMain(self: *MicStream) void {
        const stdout = self.child.stdout orelse return;
        var buf: [640]u8 = undefined; // 20 ms @ 16 kHz s16le
        var carry: ?u8 = null;
        var tmp_s: [321]i16 = undefined;

        while (!self.stop_flag.load(.acquire)) {
            const n = readFd(stdout.handle, &buf) orelse break;
            if (n == 0) break;
            const s_count = voice_mod.dsp.decodePcm16Le(buf[0..n], &carry, &tmp_s);
            if (s_count > 0) {
                self.cb.onSamplesFn(self.cb.ctx, tmp_s[0..s_count]);
            }
        }
        if (!self.stop_flag.load(.acquire)) if (self.cb.onEndFn) |end| end(self.cb.ctx);
    }
};

/// Streaming PCM16 24 kHz mono audio player backed by `pw-cat --playback` (or `pacat`/`play`).
pub const Player = struct {
    io: std.Io,
    child: std.process.Child,
    closed_stdin: bool = false,
    aborted: bool = false,
    first_write_ns: ?i96 = null,
    bytes_written: std.atomic.Value(u64) = .init(0),

    /// Spawns a low-latency streaming playback sink (`24 kHz` mono s16le).
    pub fn start(io: std.Io) AudioError!Player {
        const child = spawnPlayback(io, 1, playback_latency_ms) catch return error.SpawnFailed;
        return .{ .io = io, .child = child };
    }

    /// Streams raw `s16le` PCM bytes directly into PipeWire playback.
    pub fn writeBytes(self: *Player, bytes: []const u8) AudioError!void {
        if (self.aborted or self.closed_stdin or bytes.len == 0) return;
        const stdin = self.child.stdin orelse return error.WriteFailed;
        if (self.first_write_ns == null) {
            self.first_write_ns = voice_mod.dsp.nowNs(self.io);
        }
        var off: usize = 0;
        while (off < bytes.len) {
            const n = writeFd(stdin.handle, bytes[off..]) orelse return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            off += n;
        }
        _ = self.bytes_written.fetchAdd(@intCast(bytes.len), .acq_rel);
    }

    /// Total duration of audio written into the playback stream in milliseconds.
    pub fn writtenMs(self: *const Player) u64 {
        const bytes = self.bytes_written.load(.acquire);
        const samples = bytes / 2;
        return samples * 1000 / playback_sample_rate;
    }

    /// Estimated milliseconds of audio actually heard by the user (elapsed wall
    /// time since first audio minus PipeWire buffer latency, clamped to written).
    pub fn playedMs(self: *const Player) u64 {
        const start_ns = self.first_write_ns orelse return 0;
        const now = voice_mod.dsp.nowNs(self.io);
        const elapsed_ms: u64 = if (now > start_ns) @intCast(@divTrunc(now - start_ns, std.time.ns_per_ms)) else 0;
        const heard = if (elapsed_ms > playback_latency_ms) elapsed_ms - playback_latency_ms else 0;
        return @min(heard, self.writtenMs());
    }

    /// Immediately terminates playback (`< 5 ms` barge-in cut) without draining.
    pub fn abort(self: *Player) void {
        if (self.aborted) return;
        self.aborted = true;
        if (!self.closed_stdin) {
            if (self.child.stdin) |f| f.close(self.io);
            self.child.stdin = null;
            self.closed_stdin = true;
        }
        self.child.kill(self.io);
    }

    /// Closes stdin cleanly and waits for PipeWire to drain the remaining buffer.
    pub fn finish(self: *Player) void {
        if (self.aborted) return;
        if (!self.closed_stdin) {
            if (self.child.stdin) |f| f.close(self.io);
            self.child.stdin = null;
            self.closed_stdin = true;
        }
        _ = self.child.wait(self.io) catch |err| {
            log.warn("voice player wait failed: {t}", .{err});
        };
    }
};

fn spawnCapture(io: std.Io) std.process.SpawnError!std.process.Child {
    if (comptime builtin.is_test) return error.FileNotFound;
    if (comptime builtin.os.tag == .macos) {
        return std.process.spawn(io, .{
            .argv = &.{
                "rec", "-q",             "--buffer", "1024",
                "-t",  "raw",            "-r",       "16000",
                "-c",  "1",              "-b",       "16",
                "-e",  "signed-integer", "-L",       "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch std.process.spawn(io, .{
            .argv = &.{
                "sox",   "-q", "--buffer",       "1024",
                "-d",    "-t", "raw",            "-r",
                "16000", "-c", "1",              "-b",
                "16",    "-e", "signed-integer", "-L",
                "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch std.process.spawn(io, .{
            .argv = &.{
                "ffmpeg",   "-loglevel",    "quiet",
                "-f",       "avfoundation", "-i",
                ":default", "-ar",          "16000",
                "-ac",      "1",            "-f",
                "s16le",    "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
    }
    return std.process.spawn(io, .{
        .argv = &.{
            "pw-cat",    "--record", "--raw",
            "--rate",    "16000",    "--channels",
            "1",         "--format", "s16",
            "--latency", "20ms",     "-",
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch std.process.spawn(io, .{
        .argv = &.{
            "parec",          "--raw",
            "--rate=16000",   "--channels=1",
            "--format=s16le", "--latency-msec=20",
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

/// Starts a program of the system that plays `s16le` at 24 kHz from its stdin.
pub fn spawnPlayback(io: std.Io, comptime channels: u8, comptime latency_ms: u32) std.process.SpawnError!std.process.Child {
    if (comptime builtin.is_test) return error.FileNotFound;
    const rate = std.fmt.comptimePrint("{d}", .{playback_sample_rate});
    const count = std.fmt.comptimePrint("{d}", .{channels});
    const late = std.fmt.comptimePrint("{d}", .{latency_ms});
    const programs: []const []const []const u8 = if (comptime builtin.os.tag == .macos) &.{
        &.{ "play", "-q", "--buffer", "1024", "-t", "raw", "-r", rate, "-c", count, "-b", "16", "-e", "signed-integer", "-L", "-" },
        &.{ "sox", "-q", "--buffer", "1024", "-t", "raw", "-r", rate, "-c", count, "-b", "16", "-e", "signed-integer", "-L", "-", "-d" },
    } else &.{
        &.{ "pw-cat", "--playback", "--raw", "--rate", rate, "--channels", count, "--format", "s16", "--latency", late ++ "ms", "-" },
        &.{ "pacat", "--playback", "--raw", "--rate=" ++ rate, "--channels=" ++ count, "--format=s16le", "--latency-msec=" ++ late },
    };
    for (programs[0 .. programs.len - 1]) |argv| {
        return std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch continue;
    }
    return std.process.spawn(io, .{ .argv = programs[programs.len - 1], .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
}

/// What the system calls the microphone it would open, when it tells.
pub fn microphoneName(gpa: Allocator, io: std.Io) ?[]u8 {
    if (comptime builtin.is_test or builtin.os.tag != .linux) return null;
    const told = std.process.run(gpa, io, .{
        .argv = &.{ "wpctl", "inspect", "@DEFAULT_AUDIO_SOURCE@" },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 12),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } },
    }) catch return null;
    defer gpa.free(told.stdout);
    defer gpa.free(told.stderr);
    const name = describedIn(told.stdout) orelse return null;
    return gpa.dupe(u8, name) catch null;
}

fn describedIn(text: []const u8) ?[]const u8 {
    const key = "node.description = \"";
    const at = std.mem.find(u8, text, key) orelse return null;
    const rest = text[at + key.len ..];
    return rest[0 .. std.mem.findScalar(u8, rest, '"') orelse return null];
}

test "the microphone has the name the system gives it" {
    try std.testing.expectEqualStrings("Desk Mic", describedIn("id 57\n  * node.description = \"Desk Mic\"\n    node.name = \"x\"").?);
    try std.testing.expectEqual(null, describedIn("node.description = \"cut"));
}

fn readFd(fd: std.posix.fd_t, buf: []u8) ?usize {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        while (true) {
            const rc = std.posix.system.read(fd, buf.ptr, buf.len);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            return @intCast(rc);
        }
    }
    return null;
}

fn writeFd(fd: std.posix.fd_t, buf: []const u8) ?usize {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        while (true) {
            const rc = std.posix.system.write(fd, buf.ptr, buf.len);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return null;
            return @intCast(rc);
        }
    }
    return null;
}
