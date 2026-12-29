//! Measures a spoken turn through the voice door of a running `tau daemon`, without a microphone
//! nor a loudspeaker: a recording, or a sentence that tau says first, is sent at the pace of a
//! voice, and the wait is counted from the end of the speech.
//!
//!     zig build bench-talk -- --text "What time is it?" --runs 3
//!     zig build bench-talk -- --wav question.wav --voice jm
//!
//! `heard` is the text of what was said, `words` the first ones given to the voice, `sound` the
//! first one that comes back. Each run has a private session of its own, without tools, which is
//! removed at its end.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const help =
    \\bench-talk [--socket <path> | --host <host:port>] (--wav <file> | --text <words>)
    \\           [--voice <id>] [--lang <code>] [--speed <0.5..1.5>] [--runs <n>]
    \\
;
const mic_rate = 16_000;
const voice_rate = 24_000;
/// 20 ms.
const frame = mic_rate / 50;
/// The end of a recording that stays under this is not speech.
const silent_under = 300;
/// A turn that takes longer is given up.
const longest_ms = 120_000;

const Options = struct {
    socket: ?[]const u8 = null,
    host: ?[]const u8 = null,
    wav: ?[]const u8 = null,
    text: ?[]const u8 = null,
    voice: []const u8 = "amy",
    lang: []const u8 = "fr",
    speed: f32 = 1,
    runs: u32 = 1,
};

const Fault = error{ BadOption, BadWav, NoSession, NoSpeech, Refused, Lost, TooLong };

/// Runs the bench.
pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    bench(init.gpa, init.arena.allocator(), init.io, init.environ_map, args[@min(1, args.len)..]) catch |err| {
        if (err == error.BadOption) print(init.io, .stderr(), help, .{}) else print(init.io, .stderr(), "bench-talk: {t}\n", .{err});
        return if (err == error.BadOption) 2 else 1;
    };
    return 0;
}

fn parse(args: []const [:0]const u8) Fault!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 == args.len) return error.BadOption;
        const name = args[i];
        const value = args[i + 1];
        inline for (.{ "socket", "host", "wav", "text", "voice", "lang" }) |f| {
            if (std.mem.eql(u8, name, "--" ++ f)) {
                @field(o, f) = value;
                break;
            }
        } else if (std.mem.eql(u8, name, "--speed")) {
            o.speed = std.fmt.parseFloat(f32, value) catch return error.BadOption;
        } else if (std.mem.eql(u8, name, "--runs")) {
            o.runs = std.fmt.parseInt(u32, value, 10) catch return error.BadOption;
        } else return error.BadOption;
    }
    return if ((o.wav == null) == (o.text == null)) error.BadOption else o;
}

fn bench(gpa: Allocator, arena: Allocator, io: Io, map: *const std.process.Environ.Map, args: []const [:0]const u8) !void {
    const o = try parse(args);
    var door = try protocol.resolveDaemonEndpoint(gpa, map, o.socket, o.host);
    defer door.deinit(gpa);
    const speech = if (o.wav) |path|
        try readWav(arena, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(32 << 20)))
    else
        try sayFirst(arena, io, door.endpoint, &o);
    print(io, .stdout(), "speech {d} ms\n", .{speech.len * 1000 / mic_rate});
    for (0..o.runs) |_| try runOnce(gpa, io, door.endpoint, &o, speech);
}

/// The sentence as tau says it, at the rate of a microphone.
fn sayFirst(arena: Allocator, io: Io, endpoint: protocol.Endpoint, o: *const Options) ![]i16 {
    var got: std.ArrayList(u8) = .empty;
    errdefer got.deinit(arena);
    const Taker = struct {
        list: *std.ArrayList(u8),
        gpa: Allocator,
        fn take(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.list.appendSlice(self.gpa, bytes) catch return false;
            return true;
        }
    };
    var taker: Taker = .{ .list = &got, .gpa = arena };
    const never: std.atomic.Value(bool) = .init(false);
    const body = try std.json.Stringify.valueAlloc(arena, .{ .input = o.text.?, .voice = o.voice, .language = o.lang, .speed = @as(f32, 1) }, .{});
    try http.streamAudioPcm(arena, io, endpoint, "/v1/audio/speech", body, &never, .{ .ctx = &taker, .onBytesFn = Taker.take });
    if (got.items.len < 2) return error.NoSpeech;
    return resample(arena, got.items, voice_rate);
}

fn readWav(arena: Allocator, bytes: []const u8) (Fault || Allocator.Error)![]i16 {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.BadWav;
    var at: usize = 12;
    var rate: u32 = 0;
    while (at + 8 <= bytes.len) {
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        const body = bytes[at + 8 ..][0..@min(size, bytes.len - at - 8)];
        if (std.mem.eql(u8, bytes[at..][0..4], "fmt ")) {
            if (body.len < 16) return error.BadWav;
            const whole = std.mem.readInt(u16, body[0..2], .little) == 1 and std.mem.readInt(u16, body[2..4], .little) == 1;
            if (!whole or std.mem.readInt(u16, body[14..16], .little) != 16) return error.BadWav;
            rate = std.mem.readInt(u32, body[4..8], .little);
        } else if (std.mem.eql(u8, bytes[at..][0..4], "data")) {
            return if (rate == 0 or body.len < 2) error.BadWav else resample(arena, body, rate);
        }
        at += 8 + body.len + (body.len & 1);
    }
    return error.BadWav;
}

/// Samples of 16 bits at `rate`, brought to that of a microphone.
fn resample(arena: Allocator, bytes: []const u8, rate: u32) Allocator.Error![]i16 {
    const n = bytes.len / 2;
    const out = try arena.alloc(i16, @intCast(@as(u64, n) * mic_rate / rate));
    for (out, 0..) |*o, i| {
        const at = @as(f64, @floatFromInt(i)) * @as(f64, @floatFromInt(rate)) / mic_rate;
        const k: usize = @min(@as(usize, @intFromFloat(at)), n - 1);
        const a: f64 = @floatFromInt(std.mem.readInt(i16, bytes[k * 2 ..][0..2], .little));
        const b: f64 = @floatFromInt(std.mem.readInt(i16, bytes[@min(k + 1, n - 1) * 2 ..][0..2], .little));
        o.* = @intFromFloat(a + (b - a) * (at - @floor(at)));
    }
    return out;
}

/// The recording and then silence, at the pace of a voice, and what a loudspeaker would have played.
const Mouth = struct {
    io: Io,
    line: *http.WebSocket,
    speech: []const i16,
    closing: std.atomic.Value(bool) = .init(false),
    /// When the last word was sent.
    ended_ms: std.atomic.Value(i64) = .init(0),
    first_sound_ms: std.atomic.Value(i64) = .init(0),
    sound_ms: std.atomic.Value(u64) = .init(0),
    begun_ms: i64,

    fn work(self: *Mouth) void {
        const began = Io.Timestamp.now(self.io, .awake);
        var n: usize = 0;
        while (!self.closing.load(.acquire)) : (n += 1) {
            if (now(self.io) - self.begun_ms > longest_ms) return self.line.hangUp();
            var bytes: [frame * 2]u8 = @splat(0);
            const from = @min(n * frame, self.speech.len);
            const part = self.speech[from..@min(from + frame, self.speech.len)];
            var loud = false;
            for (part, 0..) |s, i| {
                std.mem.writeInt(i16, bytes[i * 2 ..][0..2], s, .little);
                loud = loud or @abs(s) > silent_under;
            }
            if (loud) self.ended_ms.store(now(self.io), .release);
            if (!self.line.sendBinary(&bytes)) return;
            const first = self.first_sound_ms.load(.acquire);
            if (first > 0 and n % 5 == 0) {
                var buf: [48]u8 = undefined;
                const ms = @min(self.sound_ms.load(.acquire), @as(u64, @intCast(now(self.io) - first)));
                const text = std.mem.print(&buf, "{{\"type\":\"played\",\"ms\":{d}}}", .{ms}) catch return;
                if (!self.line.sendText(text)) return;
            }
            const next = began.addDuration(.fromMilliseconds(@intCast((n + 1) * 20)));
            const left = Io.Timestamp.now(self.io, .awake).durationTo(next);
            if (left.nanoseconds > 0) self.io.sleep(left, .awake) catch return;
        }
    }
};

const Said = struct { type: []const u8 = "", state: []const u8 = "", text: []const u8 = "", message: []const u8 = "" };

fn runOnce(gpa: Allocator, io: Io, endpoint: protocol.Endpoint, o: *const Options, speech: []const i16) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resp = try http.requestJson(arena, io, endpoint, "POST", "/sessions", "{\"private\":true}");
    if (resp.status != 200 and resp.status != 201) return error.NoSession;
    const session = try std.json.parseFromSliceLeaky(struct { id: []const u8 }, arena, resp.body, .{ .ignore_unknown_fields = true });
    defer remove(arena, io, endpoint, session.id);

    var line: http.WebSocket = try .dial(io, endpoint);
    defer line.close();
    try line.upgrade(try arena.print("/sessions/{s}/voice", .{session.id}));
    const start = .{ .type = "start", .voice = o.voice, .lang = o.lang, .speed = o.speed, .hands_free = true, .approvals = "auto", .turn = .{ .allowed_tools = [_][]const u8{} } };
    const asked_ms = now(io);
    if (!line.sendText(try std.json.Stringify.valueAlloc(arena, start, .{}))) return error.Lost;

    var mouth: Mouth = .{ .io = io, .line = &line, .speech = speech, .begun_ms = asked_ms };
    var thread: ?std.Thread = null;
    defer if (thread) |t| {
        mouth.closing.store(true, .release);
        t.join();
    };
    var words: ?i64 = null;
    var room: std.ArrayList(u8) = .empty;
    errdefer room.deinit(arena);
    while (line.next(arena, &room)) |message| switch (message) {
        .binary => |b| {
            if (mouth.sound_ms.load(.acquire) == 0) mouth.first_sound_ms.store(now(io), .release);
            _ = mouth.sound_ms.fetchAdd(b.len * 1000 / (2 * voice_rate), .acq_rel);
        },
        .text => |t| {
            const m = std.json.parseFromSliceLeaky(Said, arena, t, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (std.mem.eql(u8, m.type, "ready") and thread == null) {
                print(io, .stdout(), "ready    {d:>6} ms\n", .{@as(u64, @intCast(now(io) - asked_ms))});
                mouth.begun_ms = now(io);
                thread = try std.Thread.spawn(.{}, Mouth.work, .{&mouth});
            } else if (std.mem.eql(u8, m.type, "heard")) {
                print(io, .stdout(), "heard    {d:>6} ms  {s}\n", .{ since(&mouth, now(io)), m.text });
            } else if (std.mem.eql(u8, m.state, "speaking")) {
                if (words == null) words = now(io);
            } else if (std.mem.eql(u8, m.type, "error")) {
                print(io, .stderr(), "tau: {s}\n", .{m.message});
                return error.Refused;
            } else if (std.mem.eql(u8, m.state, "idle") and mouth.sound_ms.load(.acquire) > 0) {
                if (words) |w| print(io, .stdout(), "words    {d:>6} ms\n", .{since(&mouth, w)});
                print(io, .stdout(), "sound    {d:>6} ms  for {d} ms\n", .{ since(&mouth, mouth.first_sound_ms.load(.acquire)), mouth.sound_ms.load(.acquire) });
                return;
            }
        },
    };
    return if (now(io) - mouth.begun_ms > longest_ms) error.TooLong else error.Lost;
}

fn remove(arena: Allocator, io: Io, endpoint: protocol.Endpoint, id: []const u8) void {
    const path = arena.print("/sessions/{s}", .{id}) catch return;
    _ = http.requestJson(arena, io, endpoint, "DELETE", path, null) catch |err| print(io, .stderr(), "the session stays: {t}\n", .{err});
}

fn since(mouth: *const Mouth, ms: i64) u64 {
    return @intCast(@max(0, ms - mouth.ended_ms.load(.acquire)));
}

fn now(io: Io) i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn print(io: Io, file: Io.File, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = file.writer(io, &buf);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch return;
}

test "a recording is brought to the rate of a microphone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const head = "RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x04\x00\x00\x00";
    try std.testing.expectEqualSlices(i16, &.{ 1, 2 }, try readWav(arena.allocator(), head ++ "\x01\x00\x02\x00"));
    try std.testing.expectError(error.BadWav, readWav(arena.allocator(), "RIFF"));
    try std.testing.expectEqual(2, (try resample(arena.allocator(), &.{ 0, 0, 1, 0, 2, 0 }, voice_rate)).len);
    try std.testing.expectError(error.BadOption, parse(&.{ "--wav", "a", "--text", "b" }));
}
