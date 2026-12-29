//! The two ends of a spoken conversation. The microphone goes to the daemon by the voice door of
//! the session, and what comes back is played; tau hears, decides and speaks on its side. Here is
//! only the sound, and the place where the ear is.

const std = @import("std");
const devices = @import("devices");
const http = @import("http");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const dictation = @import("dictation.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Queue = Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const VoiceOut = devices.voice_out.VoiceOut;
const window = tui.widgets.face.window;
const log = std.log.scoped(.talk);

/// Samples sent at once: 20 ms at 16 kHz.
const frame = 320;
const mic_rate = devices.audio.capture_sample_rate;
/// Moments of 20 ms between two words to the daemon about what was heard.
const tell_every = 5;
/// The picture moves this often while there is sound, in moments of 20 ms.
const show_every = 2;
/// It goes on for so long after the last sound.
const fades = 40;

const look_away = "{\"type\":\"attach\",\"images\":[]}";

/// What the daemon does, in its own words.
pub const Phase = enum { idle, listening, transcribing, thinking, speaking };

/// Why it is over, when nobody ended it.
pub const Why = enum { no_daemon, no_door, lost, more_tools, replaced, no_memory, no_voice, bad_settings, no_microphone, deaf, no_speaker };

/// From `at_ms` of the answer on, the voice says these bytes of its text.
pub const Say = struct { from: usize, to: usize, at_ms: u64 };

/// The voices tau has.
pub const Voices = struct {
    /// More than these are left out.
    pub const most = 12;

    list: [most]Voice = undefined,
    len: usize = 0,
    /// The one that speaks.
    now: usize = 0,
    /// Active post-TTS effect echoed by the daemon (`none` or `robot`).
    effect: Short = .of("none"),

    /// All of them.
    pub fn slice(self: *const Voices) []const Voice {
        return self.list[0..self.len];
    }

    fn of(entries: []const Message.Entry, now: []const u8, effect: []const u8) Voices {
        var out: Voices = .{ .effect = .of(if (effect.len > 0) effect else "none") };
        for (entries) |e| {
            if (out.len == most) break;
            out.list[out.len] = .{ .id = .of(e.id), .lang = .of(e.lang), .label = .of(if (e.label.len > 0) e.label else e.id) };
            if (std.mem.eql(u8, e.id, now)) out.now = out.len;
            out.len += 1;
        }
        return out;
    }
};

/// One of them, with the language it speaks.
pub const Voice = struct { id: Short, lang: Short, label: Short };

/// A short text kept in place.
pub const Short = struct {
    buf: [24]u8 = undefined,
    len: u8 = 0,

    /// Keeps what fits of `text`.
    pub fn of(text: []const u8) Short {
        const cut = protocol.truncateUtf8(text, 24);
        var out: Short = .{ .len = @intCast(cut.len) };
        @memcpy(out.buf[0..cut.len], cut);
        return out;
    }

    /// The text.
    pub fn slice(self: *const Short) []const u8 {
        return self.buf[0..self.len];
    }
};

/// What was understood, or what an agent brings back.
pub const Heard = struct { text: []u8, agent: bool = false };

/// What tau speaks with, what it understands with, or both.
pub const Part = enum { tts, stt, voice };

/// Something that happened, for the page.
pub const Told = struct {
    /// Which conversation it belongs to.
    id: u32,
    what: What,

    /// All that can happen.
    pub const What = union(enum) {
        /// tau listens, and has these voices.
        ready: Voices,
        phase: Phase,
        heard: Heard,
        say: Say,
        cut,
        turn,
        trouble: []u8,
        /// This could not be loaded: there is no conversation with it.
        failed: Part,
        over: Why,
        /// The microphone with this name gives nothing.
        silent: []u8,
        /// Some sound went by.
        sound,
        /// The picture of the screen that waited went with what was said.
        saw,
        /// The screen cannot be seen.
        blind,
    };

    /// Releases the words.
    pub fn deinit(self: *Told, gpa: Allocator) void {
        switch (self.what) {
            .heard => |h| gpa.free(h.text),
            .trouble, .silent => |t| gpa.free(t),
            .failed, .ready, .phase, .say, .cut, .turn, .over, .sound, .saw, .blind => {},
        }
    }
};

/// How it is called.
pub const Call = struct {
    /// Number of the conversation.
    id: u32,
    /// The voice door of the session.
    path: []const u8,
    /// The message that starts it, and the settings of the turns it holds.
    first: []const u8,
    turn: []const u8,
    hands: bool,
};

/// One conversation, from the call to its end.
pub const Talk = struct {
    gpa: Allocator,
    io: Io,
    endpoint: protocol.Endpoint,
    queue: *Queue,
    id: u32,
    path: []u8,
    hello: []u8,
    thread: ?std.Thread = null,
    closing: std.atomic.Value(bool) = .init(false),

    /// Guards the line until it is up, and the settings that wait for their answer.
    mutex: Io.Mutex = .init,
    line: ?http.WebSocket = null,
    /// The settings that were sent, oldest first: `ready` must repeat one of them.
    asked: std.ArrayList([]u8) = .empty,
    out: ?*VoiceOut = null,
    mic: ?*devices.audio.MicStream = null,

    live: std.atomic.Value(bool) = .init(false),
    muted: std.atomic.Value(bool) = .init(false),
    /// Without hands free, the microphone only counts while the key is held.
    hands: std.atomic.Value(bool),
    holding: std.atomic.Value(bool) = .init(false),
    /// Some of the voice of tau is still to be heard.
    speaks: std.atomic.Value(bool) = .init(false),
    /// The page was told that there is sound, and did not come yet.
    told: std.atomic.Value(bool) = .init(false),
    /// Answers since the beginning.
    turns: std.atomic.Value(u32) = .init(0),
    /// tau says its last answer again: what still comes of another one is dropped.
    again: std.atomic.Value(bool) = .init(false),
    /// Whether tau may see the screen, and the look at it under way.
    sees: std.atomic.Value(bool) = .init(false),
    looking: std.atomic.Value(bool) = .init(false),
    look: ?Io.Future(void) = null,
    /// Moments of loudspeaker.
    beat: u32 = 0,

    /// Guards what comes from the microphone.
    ear: Io.Mutex = .init,
    recent: [2 * window]f32 = @splat(0),
    came: usize = 0,
    /// The microphone gave something else than zeros.
    sounds: bool = false,
    levels: dictation.Levels = .{},
    since_loud: u32 = fades,
    late: [frame]i16 = undefined,
    late_len: usize = 0,

    /// Calls tau. What comes of it comes as events.
    pub fn start(gpa: Allocator, io: Io, endpoint: protocol.Endpoint, queue: *Queue, call: Call) (Allocator.Error || std.Thread.SpawnError)!*Talk {
        const self = try gpa.create(Talk);
        errdefer gpa.destroy(self);
        const path = try gpa.dupe(u8, call.path);
        errdefer gpa.free(path);
        const hello = try gpa.dupe(u8, call.first);
        errdefer gpa.free(hello);
        self.* = .{ .gpa = gpa, .io = io, .endpoint = endpoint, .queue = queue, .id = call.id, .path = path, .hello = hello, .hands = .init(call.hands) };
        errdefer self.forget();
        try self.ask(call.turn);
        self.thread = try std.Thread.spawn(.{}, work, .{self});
        return self;
    }

    /// Hangs up: the microphone closes, the voice stops. A turn under way goes on in writing.
    pub fn end(self: *Talk) void {
        self.closing.store(true, .release);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.line) |*l| l.hangUp();
        }
        if (self.thread) |t| t.join();
        if (self.look) |*l| l.cancel(self.io);
        if (self.mic) |m| m.stop();
        if (self.out) |o| o.close();
        if (self.line) |*l| l.close();
        self.forget();
        self.gpa.free(self.path);
        self.gpa.free(self.hello);
        self.gpa.destroy(self);
    }

    fn forget(self: *Talk) void {
        for (self.asked.items) |a| self.gpa.free(a);
        self.asked.deinit(self.gpa);
    }

    fn ask(self: *Talk, turn: []const u8) Allocator.Error!void {
        const copy = try self.gpa.dupe(u8, turn);
        errdefer self.gpa.free(copy);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.asked.append(self.gpa, copy);
    }

    /// Whether tau is there: before that nothing can be told to it.
    pub fn isLive(self: *const Talk) bool {
        return self.live.load(.acquire);
    }

    /// Sends other settings: `turn` are the ones of the turns in `message`.
    pub fn settle(self: *Talk, message: []const u8, turn: []const u8, hands: bool) Allocator.Error!void {
        if (!self.isLive()) return;
        try self.ask(turn);
        self.hands.store(hands, .release);
        self.send(message);
    }

    fn send(self: *Talk, message: []const u8) void {
        if (self.line) |*l| if (!l.sendText(message)) log.debug("not sent: {s}", .{message[0..@min(message.len, 80)]});
    }

    fn sendPlayed(self: *Talk, ms: u64) void {
        var buf: [48]u8 = undefined;
        self.send(std.mem.print(&buf, "{{\"type\":\"played\",\"ms\":{d}}}", .{ms}) catch return);
    }

    /// Closes the ear of tau, or opens it.
    pub fn mute(self: *Talk, on: bool) void {
        self.muted.store(on, .release);
        if (self.isLive()) self.send(if (on) "{\"type\":\"mute\",\"on\":true}" else "{\"type\":\"mute\",\"on\":false}");
    }

    /// The key is held, or was let go. tau stops speaking at once.
    pub fn hold(self: *Talk, on: bool) void {
        if (!self.isLive()) return;
        if (on) self.cut();
        self.send(if (on) "{\"type\":\"talk\",\"on\":true}" else "{\"type\":\"talk\",\"on\":false}");
        self.holding.store(on, .release);
    }

    /// tau stops speaking, and gives up what it was doing.
    pub fn quiet(self: *Talk) void {
        if (!self.isLive()) return;
        self.send("{\"type\":\"stop\"}");
        self.cut();
    }

    /// tau says its last answer once more.
    pub fn replay(self: *Talk) void {
        if (!self.isLive()) return;
        self.cut();
        self.again.store(true, .release);
        self.send("{\"type\":\"replay\"}");
    }

    /// Lets tau see the screen each time one speaks, or not any more.
    pub fn see(self: *Talk, on: bool) void {
        self.sees.store(on, .release);
        if (!on and self.isLive()) self.send(look_away);
    }

    /// One speaks: the screen as it is now goes with it. Runs on the thread that listens to the daemon.
    fn glance(self: *Talk) void {
        if (!self.sees.load(.acquire) or self.looking.load(.acquire)) return;
        if (self.look) |*l| l.await(self.io);
        self.looking.store(true, .release);
        self.look = self.io.concurrent(lookAtScreen, .{self}) catch |err| {
            self.look = null;
            self.looking.store(false, .release);
            log.warn("the screen was not looked at: {t}", .{err});
            return;
        };
    }

    fn lookAtScreen(self: *Talk) void {
        defer self.looking.store(false, .release);
        const uri = devices.screen.captureDesktopDataUri(self.gpa, self.io) catch |err| {
            if (self.closing.load(.acquire)) return;
            log.warn("no picture of the screen: {t}", .{err});
            self.sees.store(false, .release);
            return self.tell(.blind);
        };
        defer self.gpa.free(uri);
        const message = self.gpa.print("{{\"type\":\"attach\",\"images\":[\"{s}\"]}}", .{uri}) catch return;
        defer self.gpa.free(message);
        if (!self.sees.load(.acquire)) return;
        self.send(message);
        // It was turned off while this went out.
        if (!self.sees.load(.acquire)) self.send(look_away);
    }

    fn cut(self: *Talk) void {
        const o = self.out orelse return;
        self.sendPlayed(o.cut());
        self.speaks.store(false, .release);
    }

    /// Whether some of the voice of tau is still to be heard.
    pub fn isSpeaking(self: *const Talk) bool {
        return self.speaks.load(.acquire);
    }

    /// Nobody listens to the microphone now.
    fn isDeaf(self: *const Talk) bool {
        return self.muted.load(.acquire) or !(self.hands.load(.acquire) or self.holding.load(.acquire));
    }

    /// The newest samples of the voice under way, that of tau or yours, and their rate; `null` when
    /// there is none.
    pub fn hearing(self: *Talk, into: *[window]f32) ?f32 {
        if (!self.isLive()) return null;
        if (self.isSpeaking()) {
            self.out.?.hearing(into);
            return devices.voice_out.rate;
        }
        if (self.isDeaf()) return null;
        self.ear.lockUncancelable(self.io);
        defer self.ear.unlock(self.io);
        if (self.since_loud >= fades) return null;
        for (into, 0..) |*o, i| o.* = self.recent[(self.came + self.recent.len - window + i) % self.recent.len];
        return mic_rate;
    }

    /// Whether the microphone gave any sound since the beginning.
    pub fn hasSound(self: *Talk) bool {
        self.ear.lockUncancelable(self.io);
        defer self.ear.unlock(self.io);
        return self.sounds;
    }

    /// Milliseconds of the answer number `turn` heard and received; `null` before it.
    pub fn place(self: *Talk, turn: u32) ?[2]u64 {
        if (!self.isLive() or self.turns.load(.acquire) != turn) return null;
        return self.out.?.place();
    }

    /// The page came for the sound.
    pub fn taken(self: *Talk) void {
        self.told.store(false, .release);
    }

    fn tell(self: *Talk, what: Told.What) void {
        var t: Told = .{ .id = self.id, .what = what };
        // A page that goes away reads no more: it must not hold this thread.
        while (!self.closing.load(.acquire)) {
            const n = self.queue.putUncancelable(self.io, &.{.{ .custom = .{ .talk = t } }}, 0) catch break;
            if (n > 0) return;
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        t.deinit(self.gpa);
    }

    fn tellSound(self: *Talk) void {
        if (self.told.swap(true, .acq_rel)) return;
        const n = self.queue.putUncancelable(self.io, &.{.{ .custom = .{ .talk = .{ .id = self.id, .what = .sound } } }}, 0) catch 0;
        if (n == 0) self.told.store(false, .release);
    }

    fn work(self: *Talk) void {
        const why = self.converse() orelse return;
        self.live.store(false, .release);
        self.tell(.{ .over = why });
    }

    /// Lasts as long as the conversation. Returns why it ended, if nobody here ended it.
    fn converse(self: *Talk) ?Why {
        const dialed = http.WebSocket.dial(self.io, self.endpoint) catch return .no_daemon;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.line = dialed;
        }
        const line = &self.line.?;
        if (self.closing.load(.acquire)) return null;
        line.upgrade(self.path) catch |err| return if (err == error.HttpError) .no_door else .no_daemon;
        self.out = VoiceOut.start(self.gpa, self.io, .{ .ctx = self, .step = onPlayed, .mute = onNoSpeaker }) catch return .no_speaker;
        self.send(self.hello);

        var room: std.ArrayList(u8) = .empty;
        defer room.deinit(self.gpa);
        while (line.next(self.gpa, &room)) |m| switch (m) {
            .binary => |pcm| if (!self.again.load(.acquire)) self.out.?.push(pcm) catch return .no_memory,
            .text => |t| if (self.take(t) catch .no_memory) |why| return why,
        };
        return .lost;
    }

    /// One message of the daemon. Returns why it is over, if it is.
    fn take(self: *Talk, text: []const u8) Allocator.Error!?Why {
        const parsed = std.json.parseFromSlice(Message, self.gpa, text, .{ .ignore_unknown_fields = true }) catch |err| {
            log.debug("not understood ({t}): {s}", .{ err, text });
            return null;
        };
        defer parsed.deinit();
        const m = parsed.value;
        switch (std.meta.stringToEnum(Kind, m.type) orelse return null) {
            .state => {
                const p = std.meta.stringToEnum(Phase, m.state) orelse return null;
                // You speak: it does not go on over you.
                if (p == .listening and self.isSpeaking()) self.cut();
                if (p == .listening) self.glance();
                if (p == .speaking and self.again.swap(false, .acq_rel)) self.out.?.fresh();
                self.tell(.{ .phase = p });
            },
            .ready => {
                if (!try self.keepsTo(m.turn)) return .more_tools;
                if (self.mic == null) {
                    self.mic = devices.audio.MicStream.start(self.gpa, self.io, .{ .ctx = self, .onSamplesFn = onSamples, .onEndFn = onDeaf }) catch return .no_microphone;
                    self.live.store(true, .release);
                }
                self.tell(.{ .ready = .of(m.voices, m.voice, m.effect) });
            },
            .heard => self.tell(.{ .heard = .{ .text = try self.gpa.dupe(u8, m.text), .agent = std.mem.eql(u8, m.source, "task") } }),
            .say => self.tell(.{ .say = .{ .from = m.from, .to = m.to, .at_ms = m.at_ms } }),
            .cut => {
                self.cut();
                self.tell(.cut);
            },
            .attached => if (m.count == 0 and self.sees.load(.acquire)) self.tell(.saw),
            .turn => {
                self.again.store(false, .release);
                self.out.?.fresh();
                self.speaks.store(false, .release);
                _ = self.turns.fetchAdd(1, .acq_rel);
                self.tell(.turn);
            },
            .@"error" => {
                const ends: std.StaticStringMap(Why) = .initComptime(.{
                    .{ "replaced", .replaced },
                    .{ "insufficient_memory", .no_memory },
                    .{ "init_failed", .no_voice },
                    .{ "warm_failed", .no_voice },
                    .{ "bad_turn_settings", .bad_settings },
                });
                if (ends.get(m.code)) |why| return why;
                if (std.mem.eql(u8, m.code, "voice_failed")) {
                    log.info("not loaded, {s}: {s}", .{ m.component, m.message });
                    self.tell(.{ .failed = std.meta.stringToEnum(Part, m.component) orelse .voice });
                    return null;
                }
                const plain: std.StaticStringMap([]const u8) = .initComptime(.{
                    .{ "nothing_to_replay", "tau said nothing yet" },
                    .{ "image_too_large", "The picture of your screen is too large for tau" },
                });
                self.again.store(false, .release);
                self.tell(.{ .trouble = try self.gpa.dupe(u8, plain.get(m.code) orelse m.message) });
            },
        }
        return null;
    }

    /// Whether the settings tau repeats are ones that were asked for: it must not have more tools
    /// than the thread. An older tau repeats nothing, and would use them all.
    fn keepsTo(self: *Talk, turn: ?std.json.Value) Allocator.Error!bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // The newest first: one that asks for less than the others must not be taken for them.
        var i = self.asked.items.len;
        while (i > 0) {
            i -= 1;
            const raw = self.asked.items[i];
            const want = std.json.parseFromSlice(Asked, self.gpa, raw, .{ .ignore_unknown_fields = true }) catch continue;
            defer want.deinit();
            if (!repeats(&want.value, turn)) continue;
            // Those before it were replaced on the way.
            for (self.asked.items[0..i]) |old| self.gpa.free(old);
            self.asked.replaceRangeAssumeCapacity(0, i, &.{});
            return true;
        }
        return false;
    }

    fn onSamples(ctx: *anyopaque, samples: []const i16) void {
        const self: *Talk = @ptrCast(@alignCast(ctx));
        const deaf = self.isDeaf();
        const show = blk: {
            self.ear.lockUncancelable(self.io);
            defer self.ear.unlock(self.io);
            for (samples) |s| {
                self.recent[self.came % self.recent.len] = @as(f32, @floatFromInt(s)) / 32768;
                self.came += 1;
                if (s != 0) self.sounds = true;
            }
            const loud = self.levels.add(samples) > 0.006 and !deaf;
            const begins = loud and self.since_loud >= fades;
            self.since_loud = if (loud) 0 else self.since_loud +| 1;
            break :blk begins or (self.since_loud < fades and self.levels.n % show_every == 0);
        };
        if (show and !self.isSpeaking()) self.tellSound();
        if (deaf) {
            self.late_len = 0;
            return;
        }
        for (samples) |s| {
            self.late[self.late_len] = s;
            self.late_len += 1;
            if (self.late_len < frame) continue;
            self.late_len = 0;
            _ = self.line.?.sendBinary(std.mem.sliceAsBytes(&self.late));
        }
    }

    fn onPlayed(ctx: *anyopaque, heard_ms: u64, busy: bool) void {
        const self: *Talk = @ptrCast(@alignCast(ctx));
        const was = self.speaks.swap(busy, .acq_rel);
        self.beat +%= 1;
        if ((busy and self.beat % tell_every == 0) or (was and !busy)) self.sendPlayed(heard_ms);
        if ((busy and self.beat % show_every == 0) or was != busy) self.tellSound();
    }

    fn onDeaf(ctx: *anyopaque) void {
        const self: *Talk = @ptrCast(@alignCast(ctx));
        self.tell(.{ .over = .deaf });
    }

    fn onNoSpeaker(ctx: *anyopaque) void {
        const self: *Talk = @ptrCast(@alignCast(ctx));
        self.tell(.{ .over = .no_speaker });
    }
};

const Kind = enum { ready, state, heard, say, cut, turn, attached, @"error" };

const Message = struct {
    type: []const u8 = "",
    state: []const u8 = "",
    voice: []const u8 = "",
    effect: []const u8 = "",
    text: []const u8 = "",
    code: []const u8 = "",
    component: []const u8 = "",
    source: []const u8 = "",
    message: []const u8 = "",
    from: usize = 0,
    to: usize = 0,
    at_ms: u64 = 0,
    count: u32 = 0,
    turn: ?std.json.Value = null,
    voices: []const Entry = &.{},

    const Entry = struct { id: []const u8, lang: []const u8 = "", label: []const u8 = "" };
};

/// Finds how the system calls the microphone that gives nothing, and tells it.
pub fn nameMicrophone(gpa: Allocator, io: Io, queue: *Queue, id: u32) void {
    const name = devices.audio.microphoneName(gpa, io) orelse gpa.dupe(u8, "the microphone") catch return;
    queue.putOne(io, .{ .custom = .{ .talk = .{ .id = id, .what = .{ .silent = name } } } }) catch gpa.free(name);
}

/// What limits a turn.
const Asked = struct {
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    branch: ?[]const u8 = null,
};

/// Whether `turn` says the same of all that is set in `want`.
fn repeats(want: *const Asked, turn: ?std.json.Value) bool {
    const t = turn orelse return false;
    if (t != .object) return false;
    inline for (.{ "tool_mode", "reasoning_effort", "branch" }) |name| if (@as(?[]const u8, @field(want, name))) |w| {
        const got = t.object.get(name) orelse return false;
        if (got != .string or !std.mem.eql(u8, got.string, w)) return false;
    };
    const tools = want.allowed_tools orelse return true;
    const got = t.object.get("allowed_tools") orelse return false;
    if (got != .array or got.array.items.len != tools.len) return false;
    for (got.array.items, tools) |g, w| if (g != .string or !std.mem.eql(u8, g.string, w)) return false;
    return true;
}

test "tau must repeat the settings it was given" {
    const gpa = std.testing.allocator;
    const Case = struct { asked: []const u8, turn: []const u8, ok: bool };
    for ([_]Case{
        .{ .asked = "{}", .turn = "null", .ok = false },
        .{ .asked = "{}", .turn = "{\"tool_mode\":\"auto\",\"allowed_tools\":null}", .ok = true },
        .{ .asked = "{\"tool_mode\":\"none\"}", .turn = "null", .ok = false },
        .{ .asked = "{\"tool_mode\":\"none\"}", .turn = "{\"tool_mode\":\"none\",\"allowed_tools\":null}", .ok = true },
        .{ .asked = "{\"allowed_tools\":[\"read\"]}", .turn = "{\"tool_mode\":\"auto\",\"allowed_tools\":null}", .ok = false },
        .{ .asked = "{\"allowed_tools\":[\"read\"]}", .turn = "{\"tool_mode\":\"auto\",\"allowed_tools\":[\"read\",\"bash\"]}", .ok = false },
        .{ .asked = "{\"allowed_tools\":[\"read\"],\"reasoning_effort\":\"low\"}", .turn = "{\"allowed_tools\":[\"read\"],\"reasoning_effort\":\"low\"}", .ok = true },
    }) |c| {
        const want = try std.json.parseFromSlice(Asked, gpa, c.asked, .{ .ignore_unknown_fields = true });
        defer want.deinit();
        const got = try std.json.parseFromSlice(std.json.Value, gpa, c.turn, .{});
        defer got.deinit();
        try std.testing.expectEqual(c.ok, repeats(&want.value, if (got.value == .null) null else got.value));
    }
}
