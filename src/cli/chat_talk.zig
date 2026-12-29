//! Talking with tau in `tau chat`: who speaks now, what is heard and said, and the keys. The
//! sound is in `talk.zig`, the page in `chat_talk_view.zig`; the turns are those of the thread.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_spaces = @import("chat_spaces.zig");
const chat_start = @import("chat_start.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");
const dictation = @import("dictation.zig");
const lyrics = @import("lyrics.zig");
const talk = @import("talk.zig");
const talk_choices = @import("talk_choices.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const KeyEvent = tui.input.KeyEvent;
const Face = tui.widgets.face.Face;
const Mood = tui.widgets.face.Mood;
const window = tui.widgets.face.window;
const log = std.log.scoped(.talk);

/// A microphone that gave only zeros for so long is said to give nothing.
const silent_after_ms = 1500;
/// The longest wait of a keyboard before it repeats a key.
const key_held_ms = 700;
/// Between two sentences the voice of tau may rest for so long.
const rests_ms = 1500;

/// What the page shows now.
pub const Scene = enum {
    wake,
    rest,
    hear,
    think,
    speak,
    mute,
    ask,

    fn mood(self: Scene) Mood {
        return switch (self) {
            .wake, .rest, .ask => .wait,
            .hear => .hear,
            .think => .think,
            .speak => .speak,
            .mute => .mute,
        };
    }

    /// The huge words behind the cloud.
    fn words(self: Scene) []const []const u8 {
        return switch (self) {
            .wake => &.{ "WAKE", "STANDBY", "SIGNAL", "TAU" },
            .rest => &.{ "REST", "TAU", "STANDBY", "SIGNAL" },
            .hear => &.{ "LISTEN", "GO ON", "INPUT", "ALL EARS" },
            .think => &.{ "THINK", "TRACE", "COMPUTE", "HOLD ON" },
            .speak => &.{ "SPEAK", "OUTPUT", "ON AIR", "TRANSMIT" },
            .mute => &.{ "MUTED", "SILENCE", "OFF AIR" },
            .ask => &.{"ALLOW"},
        };
    }
};

/// The conversation under way, and how the next one will be.
pub const Talking = struct {
    on: enum { off, wake, live } = .off,
    live: ?*talk.Talk = null,
    /// Which conversation it is: what comes from another one is dropped.
    id: u32 = 0,
    phase: talk.Phase = .idle,
    /// Some of the voice of tau is still to be heard.
    speaking: bool = false,
    muted: bool = false,
    holding: bool = false,

    /// tau knows when you are done. Otherwise you hold space while you speak.
    hands: bool = true,
    /// Percent of the usual pace.
    pace: u8 = 100,
    voices: talk.Voices = .{},
    /// The one that was chosen, by its name; nothing is the one of the daemon.
    voice: talk.Short = .of(""),
    /// The last one that could be loaded.
    good: talk.Short = .of(""),
    /// What one speaks, by its code; nothing keeps the usual language.
    lang: talk.Short = .of(""),
    /// Post-TTS audio effect (`none` or `robot`).
    effect: talk.Short = .of(""),
    /// The thread is in sight instead of the cloud.
    thread: bool = false,

    /// What was heard last, and what tau answers.
    heard: std.ArrayList(u8) = .empty,
    /// It is not somebody who said it: an agent came back.
    agent: bool = false,
    answer: std.ArrayList(u8) = .empty,
    says: std.ArrayList(talk.Say) = .empty,
    /// Where the voice is in the answer.
    at: ?usize = null,
    word: ?usize = null,
    /// Answers since the beginning.
    turn: u32 = 0,

    face: ?*Face = null,
    scene: ?Scene = null,
    levels: dictation.Levels = .{},
    moved_ms: i64 = 0,
    ready_ms: i64 = 0,
    /// The microphone that gives nothing, once its name was asked for.
    silent: std.ArrayList(u8) = .empty,
    named: bool = false,

    space_down: bool = false,
    key_down: bool = true,
    key_ms: i64 = 0,
    /// tau sees the screen when one speaks: never by itself, and not longer than a conversation.
    sees: bool = false,
    /// It did, for the turn that begins.
    saw: bool = false,
    /// The settings the daemon has: of the voice, and of the turns.
    told_voice: []u8 = &.{},
    told_turn: []u8 = &.{},
    /// The choices of the last time were taken.
    recalled: bool = false,
    /// Since when the answer is over, for a conversation of one question.
    done_ms: ?i64 = null,

    /// There is a conversation, or there is about to be one.
    pub fn isOn(self: *const Talking) bool {
        return self.on != .off;
    }

    /// Releases what it keeps between two conversations.
    pub fn deinit(self: *Talking, gpa: Allocator) void {
        self.heard.deinit(gpa);
        self.answer.deinit(gpa);
        self.says.deinit(gpa);
        self.silent.deinit(gpa);
        gpa.free(self.told_voice);
        gpa.free(self.told_turn);
        if (self.face) |f| gpa.destroy(f);
    }
};

/// What it does now, in one word.
pub fn sceneOf(m: *const Model) Scene {
    const t = &m.talking;
    if (m.approval_modal.open) return .ask;
    if (t.on == .wake) return .wake;
    if (t.speaking) return .speak;
    if (t.muted) return .mute;
    if (t.holding) return .hear;
    return switch (t.phase) {
        // Without hands free tau hears only while the key is held.
        .listening => if (t.hands) .hear else .rest,
        .transcribing, .thinking, .speaking => .think,
        .idle => if (m.streaming) .think else if (t.hands) .hear else .rest,
    };
}

/// Starts a conversation in the open thread, or ends the one under way.
pub fn toggle(m: *Model, ctx: *Ctx) Allocator.Error!void {
    ctx.markDirty();
    if (m.talking.isOn()) return end(m);
    if (m.state.term_env.remote) return m.setToast(.info, "The microphone is on your side of the link, not here");
    if (m.imagine.on or m.state.draws) return m.setToast(.info, "One talks in a thread, F1 goes there");
    if (m.shell_running) return m.setToast(.info, "A command runs here, esc stops it");
    const t = &m.talking;
    recall(m);
    m.speaker.hush(false);
    m.toast_len = 0;
    m.picked = .nothing;
    m.menu.open = false;
    m.autocomplete_open = false;
    m.agents.open = false;
    m.scroll.scrollToBottom();
    t.on = .wake;
    t.id +%= 1;
    t.phase = .idle;
    t.speaking = false;
    t.muted = false;
    t.holding = false;
    t.turn = 0;
    t.scene = null;
    t.named = false;
    t.sees = false;
    t.saw = false;
    t.key_down = true;
    t.key_ms = m.now_ms;
    t.moved_ms = m.now_ms;
    t.heard.clearRetainingCapacity();
    t.agent = false;
    t.good = .of("");
    t.silent.clearRetainingCapacity();
    forget(t);
    if (m.motion == .all and t.face == null) t.face = try .create(m.gpa);
    if (!m.enable_network) return;

    const voice = try voiceSettings(m);
    defer m.gpa.free(voice);
    const turn = try turnSettings(m);
    defer m.gpa.free(turn);
    const first = try m.gpa.print("{{\"type\":\"start\",{s},\"turn\":{s}}}", .{ voice, turn });
    defer m.gpa.free(first);
    const path = try m.gpa.print("/sessions/{s}/voice", .{m.state.session_id});
    defer m.gpa.free(path);
    t.live = talk.Talk.start(m.gpa, ctx.io, m.state.endpoint, ctx.queue, .{ .id = t.id, .path = path, .first = first, .turn = turn, .hands = t.hands }) catch |err| {
        log.warn("no conversation: {t}", .{err});
        end(m);
        return m.setToast(.err, "Too much at once, try again");
    };
    try keep(m, voice, turn);
}

/// Starts the conversation that was asked for on the command line.
pub fn begin(m: *Model, ctx: *Ctx) Allocator.Error!void {
    recall(m);
    try toggle(m, ctx);
    // No finger is on the key.
    m.talking.key_down = false;
    m.talking.key_ms = 0;
}

/// How it was the last time, and what the command line asks for.
fn recall(m: *Model) void {
    const t = &m.talking;
    if (t.recalled) return;
    t.recalled = true;
    var c: talk_choices.Choices = if (m.state.choices) |path| .read(m.gpa, m.state.io, path) else .{};
    if (m.state.talk) |asked| c = c.with(asked);
    t.voice = c.voice;
    t.lang = c.lang;
    t.effect = c.effect;
    t.pace = c.pace;
    t.hands = c.hands_free;
}

/// Hangs up. A turn under way goes on in writing.
pub fn end(m: *Model) void {
    const t = &m.talking;
    if (t.live) |l| l.end();
    t.live = null;
    t.on = .off;
    t.speaking = false;
    if (t.face) |f| m.gpa.destroy(f);
    t.face = null;
    m.menu.open = false;
    m.picked = .nothing;
    m.doc_version +%= 1;
}

fn forget(t: *Talking) void {
    t.answer.clearRetainingCapacity();
    t.says.clearRetainingCapacity();
    t.at = null;
    t.word = null;
}

/// The settings of the voice, as the daemon reads them.
fn voiceSettings(m: *const Model) Allocator.Error![]u8 {
    const t = &m.talking;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(m.gpa);
    try out.print(m.gpa, "\"hands_free\":{},\"approvals\":\"ask\",\"speed\":{d}.{d:0>2}", .{ t.hands, t.pace / 100, t.pace % 100 });
    const lang = t.lang;
    var voice = t.voice;
    if (t.voices.len > 0) {
        const v = &t.voices.list[t.voices.now];
        voice = v.id;
    }
    if (voice.len > 0) {
        try out.appendSlice(m.gpa, ",\"voice\":");
        try protocol.appendJsonString(m.gpa, &out, voice.slice());
    }
    if (lang.len > 0) {
        try out.appendSlice(m.gpa, ",\"lang\":");
        try protocol.appendJsonString(m.gpa, &out, lang.slice());
    }
    if (t.effect.len > 0) {
        try out.appendSlice(m.gpa, ",\"effect\":");
        try protocol.appendJsonString(m.gpa, &out, t.effect.slice());
    }
    return out.toOwnedSlice(m.gpa);
}

/// The settings of the thread, for the turns that are spoken: the same as for those in writing.
fn turnSettings(m: *const Model) Allocator.Error![]u8 {
    const st = m.state;
    var tools: std.ArrayList([]const u8) = .empty;
    defer tools.deinit(m.gpa);
    if (st.allowed_tools_csv) |csv| {
        var it = std.mem.tokenizeAny(u8, csv, ", \t");
        while (it.next()) |name| try tools.append(m.gpa, name);
    }
    return std.json.Stringify.valueAlloc(m.gpa, .{
        .branch = st.branch,
        .tool_mode = st.tool_mode,
        .allowed_tools = if (st.allowed_tools_csv != null) tools.items else null,
        .reasoning_effort = st.reasoning,
    }, .{ .emit_null_optional_fields = false });
}

fn keep(m: *Model, voice: []const u8, turn: []const u8) Allocator.Error!void {
    const t = &m.talking;
    const a = try m.gpa.dupe(u8, voice);
    errdefer m.gpa.free(a);
    const b = try m.gpa.dupe(u8, turn);
    m.gpa.free(t.told_voice);
    m.gpa.free(t.told_turn);
    t.told_voice = a;
    t.told_turn = b;
}

/// Sends the settings that changed: they are those of the next thing said.
pub fn settle(m: *Model) Allocator.Error!void {
    const t = &m.talking;
    const l = t.live orelse return;
    if (t.on == .live) try tellSettings(m, l);
}

fn tellSettings(m: *Model, l: *talk.Talk) Allocator.Error!void {
    const t = &m.talking;
    const voice = try voiceSettings(m);
    defer m.gpa.free(voice);
    const turn = try turnSettings(m);
    defer m.gpa.free(turn);
    const same_voice = std.mem.eql(u8, voice, t.told_voice);
    if (!same_voice) if (m.state.choices) |path| {
        const c: talk_choices.Choices = .{ .voice = t.voice, .lang = t.lang, .effect = t.effect, .pace = t.pace, .hands_free = t.hands };
        c.write(m.gpa, m.state.io, path);
    };
    if (same_voice and std.mem.eql(u8, turn, t.told_turn)) return;
    // A `start` without the settings of the turns would drop them.
    const message = if (same_voice)
        try m.gpa.print("{{\"type\":\"turn_settings\",\"turn\":{s}}}", .{turn})
    else
        try m.gpa.print("{{\"type\":\"start\",{s},\"turn\":{s}}}", .{ voice, turn });
    defer m.gpa.free(message);
    try l.settle(message, turn, t.hands);
    try keep(m, voice, turn);
}

/// A part of the conversation could not be loaded. Another voice speaks when there is one to try;
/// else it is over, and that is said: nobody talks to something that will not answer.
fn failed(m: *Model, part: talk.Part) Allocator.Error!void {
    const t = &m.talking;
    if (part == .stt or std.mem.eql(u8, t.voice.slice(), t.good.slice())) {
        end(m);
        return m.setToast(.err, switch (part) {
            .stt => "What understands your voice could not be loaded",
            .tts => "No voice could be loaded, tau still answers in writing",
            .voice => "Neither hearing nor voice could be loaded",
        });
    }
    var buf: [120]u8 = undefined;
    const name = for (t.voices.slice()) |*v| {
        if (std.mem.eql(u8, v.id.slice(), t.voice.slice())) break v.label.slice();
    } else t.voice.slice();
    m.setToast(.err, std.mem.print(&buf, "The voice {s} could not be loaded, {s}", .{ name, if (t.good.len > 0) "the one before goes on" else "this is another one" }) catch "This voice could not be loaded");
    t.voice = t.good;
    for (t.voices.slice(), 0..) |*v, i| if (std.mem.eql(u8, v.id.slice(), t.voice.slice())) {
        t.voices.now = i;
    };
    if (t.live) |l| try tellSettings(m, l);
}

/// tau sees the screen when one speaks, from now on, or not any more.
pub fn see(m: *Model, on: bool) void {
    const t = &m.talking;
    if (t.sees == on) return;
    t.sees = on;
    t.saw = false;
    if (t.live) |l| l.see(on);
}

/// tau says its last answer once more, from the start.
fn replay(m: *Model) Allocator.Error!void {
    const t = &m.talking;
    if (t.on != .live or t.holding or m.streaming) return;
    const last = lastAnswer(m) orelse return m.setToast(.info, "tau said nothing yet");
    forget(t);
    try t.answer.appendSlice(m.gpa, last);
    t.at = 0;
    t.speaking = false;
    if (t.live) |l| l.replay();
}

fn lastAnswer(m: *const Model) ?[]const u8 {
    var i = m.entries.items.len;
    while (i > 0) {
        i -= 1;
        const blocks = m.entries.items[i].blocks.items;
        var b = blocks.len;
        while (b > 0) {
            b -= 1;
            const text = std.mem.trim(u8, blocks[b].body.items, " \t\r\n");
            if (blocks[b].kind == .text and text.len > 0) return text;
        }
    }
    return null;
}

/// Takes what came from the conversation.
pub fn take(m: *Model, told: talk.Told, ctx: *Ctx) Allocator.Error!void {
    var got = told;
    defer got.deinit(m.gpa);
    const t = &m.talking;
    if (!t.isOn() or got.id != t.id) return;
    if (got.what != .sound) ctx.markDirty();
    switch (got.what) {
        .sound => {
            if (t.live) |l| l.taken();
            move(m);
            ctx.markDirty();
        },
        .ready => |v| {
            const first = t.on == .wake;
            const before = try voiceSettings(m);
            defer m.gpa.free(before);
            const same = std.mem.eql(u8, before, t.told_voice);
            t.voices = v;
            const known = for (v.slice(), 0..) |*x, i| {
                if (std.mem.eql(u8, x.id.slice(), t.voice.slice())) break i;
            } else null;
            if (known) |i| t.voices.now = i;
            const gone = known == null and t.voice.len > 0 and v.len > 0;
            if (gone) {
                t.voice = .of("");
                m.setToast(.info, "The voice you had is gone, this is another one");
            }
            t.good = if (t.voice.len > 0 or v.len == 0) t.voice else t.voices.slice()[t.voices.now].id;
            if (t.effect.len == 0 and v.effect.len > 0) t.effect = v.effect;
            t.on = .live;
            if (!first) return;
            t.ready_ms = m.now_ms;
            if (same and !gone) {
                // Now one knows which voice speaks: that changes nothing for tau.
                const voice = try voiceSettings(m);
                m.gpa.free(t.told_voice);
                t.told_voice = voice;
            }
            // What was changed while it woke up.
            try settle(m);
        },
        .phase => |p| t.phase = p,
        .saw => t.saw = true,
        .blind => {
            t.sees = false;
            m.setToast(.err, "Your screen cannot be seen from here");
        },
        .heard => |h| {
            t.heard.clearRetainingCapacity();
            try t.heard.appendSlice(m.gpa, std.mem.trim(u8, h.text, " \t\r\n"));
            t.agent = h.agent;
            forget(t);
            if (t.face) |f| if (!t.agent) f.say(lastWord(t.heard.items));
        },
        .say => |s| try t.says.append(m.gpa, s),
        .cut => {
            t.speaking = false;
            t.says.clearRetainingCapacity();
        },
        .turn => {
            t.turn += 1;
            t.speaking = false;
            forget(t);
            try follow(m, ctx);
        },
        .failed => |part| try failed(m, part),
        .trouble => |text| m.setToast(.err, text),
        .silent => |name| {
            t.silent.clearRetainingCapacity();
            try t.silent.appendSlice(m.gpa, name);
        },
        .over => |why| {
            const was_live = t.on == .live;
            end(m);
            m.setToast(.err, switch (why) {
                .no_daemon => "The daemon does not answer",
                .no_door => "The daemon refused the conversation",
                .lost => if (was_live) "The line dropped. What was asked goes on in writing" else "tau did not pick up",
                .more_tools => "By voice, this tau does not say which settings it keeps to. Update the daemon first",
                .replaced => "You are talking from another place now",
                .no_memory => "Not enough room on the card for the voice",
                .no_voice => "The voice could not be loaded",
                .bad_settings => "The daemon refused the settings of this thread",
                .no_microphone => dictation.no_microphone,
                .deaf => "The microphone stopped",
                .no_speaker => "Nothing here can play a voice: pw-cat or pacat is needed",
            });
        },
    }
}

/// What was said begins a turn: it goes in the thread, and its steps are followed from the first.
fn follow(m: *Model, ctx: *Ctx) Allocator.Error!void {
    if (m.turn_future != null) {
        // The one before was cut short by the voice.
        m.left_turns += 1;
        m.cancelActiveTurn(ctx.io, false);
    }
    try m.entries.ensureUnusedCapacity(m.gpa, 2);
    var said: chat_stream.ChatEntry = try .fromSaid(m.gpa, m.talking.heard.items, m.talking.agent);
    errdefer said.deinit(m.gpa);
    if (m.talking.saw) try said.meta.appendSlice(m.gpa, "with your screen");
    m.talking.saw = false;
    m.entries.appendAssumeCapacity(said);
    m.entries.appendAssumeCapacity(.{ .role = .assistant });
    m.agents.beginMainTurn(m.talking.heard.items);
    m.turn_ms = m.now_ms;
    m.still_ms = m.now_ms;
    m.ended = null;
    m.streaming = true;
    m.stale = false;
    // Whoever leaves the conversation leaves the turn to the daemon.
    m.joined = true;
    m.scroll.scrollToBottom();
    m.doc_version +%= 1;
    if (!m.enable_network) return;
    followRun(m, ctx) catch {
        m.settleTurn();
        m.setToast(.err, "The steps of this turn cannot be followed");
    };
}

fn followRun(m: *Model, ctx: *Ctx) (Allocator.Error || std.Io.ConcurrentError)!void {
    const path = try m.gpa.print("/sessions/{s}/run", .{m.state.session_id});
    errdefer m.gpa.free(path);
    m.turn_cancel.store(false, .release);
    m.turn_future = try ctx.io.concurrent(chat_stream.sseTurnWorker, .{ m.gpa, ctx.io, m.state.endpoint, null, path, null, &m.turn_cancel, ctx.queue, null, .from_the_start });
}

/// tau wrote more of its answer.
pub fn wrote(m: *Model, text: []const u8) Allocator.Error!void {
    if (m.talking.isOn()) try m.talking.answer.appendSlice(m.gpa, text);
}

/// The picture and the words go on to this moment.
fn move(m: *Model) void {
    const t = &m.talking;
    const dt = @as(f32, @floatFromInt(std.math.clamp(m.now_ms - t.moved_ms, 0, 250))) / 1000;
    t.moved_ms = m.now_ms;
    var sound: [window]f32 = undefined;
    var rate: ?f32 = null;
    if (t.live) |l| {
        t.speaking = l.isSpeaking();
        rate = l.hearing(&sound);
        if (l.place(t.turn)) |p| if (lyrics.reached(t.says.items, p[0], p[1])) |at| {
            t.at = at;
        };
    }
    if (rate != null) {
        var last: [320]i16 = undefined;
        for (&last, sound[window - last.len ..]) |*o, s| o.* = @intFromFloat(std.math.clamp(s, -1, 1) * 32767);
        _ = t.levels.add(&last);
    } else _ = t.levels.add(&.{0});
    const scene = sceneOf(m);
    defer t.scene = scene;
    const f = t.face orelse return;
    if (t.scene != scene) f.be(scene.mood(), scene.words());
    if (t.at) |at| if (spoken(t.answer.items, at)) |w| if (t.word != w[0]) {
        t.word = w[0];
        f.say(std.mem.trim(u8, t.answer.items[w[0]..w[1]], ".,;:!?\"'()*_`"));
    };
    f.step(dt, if (rate != null) &sound else null, rate orelse 0);
}

/// The word around the byte `at`.
fn spoken(text: []const u8, at: usize) ?[2]usize {
    if (at >= text.len) return null;
    const from = if (std.mem.findLastAny(u8, text[0 .. at + 1], " \t\r\n")) |i| i + 1 else 0;
    const to = std.mem.findAnyPos(u8, text, from, " \t\r\n") orelse text.len;
    return if (from <= at and to > from) .{ from, to } else null;
}

fn lastWord(text: []const u8) []const u8 {
    const plain = std.mem.trimEnd(u8, text, " .,;:!?");
    return plain[if (std.mem.findScalarLast(u8, plain, ' ')) |i| i + 1 else 0..];
}

/// Time goes by, with or without a sound.
pub fn clock(m: *Model, ctx: *Ctx) void {
    const t = &m.talking;
    if (m.state.talk) |a| if (a.once and isDone(m)) return ctx.quit();
    if (!t.isOn()) return;
    if (t.live) |l| if (t.on == .live and !t.muted and m.now_ms - t.ready_ms > silent_after_ms) {
        if (l.hasSound()) {
            if (t.silent.items.len > 0) ctx.markDirty();
            t.silent.clearRetainingCapacity();
        } else if (!t.named) {
            t.named = true;
            ctx.spawn(talk.nameMicrophone, .{ m.gpa, ctx.io, ctx.queue, t.id }) catch |err| log.debug("the microphone has no name: {t}", .{err});
        }
    };
    const scene = sceneOf(m);
    if (scene != t.scene and m.now_ms - t.moved_ms > 30) {
        move(m);
        return ctx.markDirty();
    }
    // Sounds bring their own pictures; a silence needs few of them, and without the focus none.
    const every: u64 = switch (scene) {
        .think, .wake => 1,
        .hear, .rest, .ask, .speak => 2,
        .mute => 5,
    };
    if (!m.focus or t.face == null or m.tick_count % every != 0 or m.now_ms - t.moved_ms < 70) return;
    move(m);
    ctx.markDirty();
}

/// The one question has its answer, to the last word, or there is no conversation any more.
fn isDone(m: *Model) bool {
    const t = &m.talking;
    if (!t.isOn()) return t.recalled;
    const busy = t.turn == 0 or m.streaming or m.approval_modal.open or t.phase == .speaking or t.phase == .thinking or
        (if (t.live) |l| l.isSpeaking() else t.speaking);
    if (busy) t.done_ms = null else if (t.done_ms == null) t.done_ms = m.now_ms;
    return !busy and m.now_ms - t.done_ms.? >= rests_ms;
}

/// The window has the keys no more: neither will it have the release.
pub fn blur(m: *Model) void {
    m.talking.space_down = false;
    m.talking.key_down = false;
    hold(m, false);
}

fn hold(m: *Model, on: bool) void {
    const t = &m.talking;
    if (t.holding == on or !t.isOn()) return;
    t.holding = on;
    if (t.live) |l| l.hold(on);
}

/// Keys of a conversation: it takes them all, but those of a question. Returns `false` for these.
pub fn handleKey(m: *Model, k: KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    const t = &m.talking;
    const c: u21 = if (k.code == .char) k.code.char else 0;
    if (k.kind == .release) {
        if (c == 'o') t.key_down = false;
        if (c == ' ') {
            t.space_down = false;
            hold(m, false);
            ctx.markDirty();
        }
        return true;
    }
    // A view over the conversation has the keys, all but the one that ends it.
    const over = chat_spaces.isOver(m);
    if (k.code == .f or (over and !(c == 'o' and k.mods.ctrl))) return false;
    if (k.isCtrlC() or (c == 'o' and k.mods.ctrl)) {
        // The finger is still on the key that started it.
        const held = c == 'o' and if (m.dictate.releases and k.is_kitty) t.key_down else m.now_ms - t.key_ms <= key_held_ms;
        t.key_ms = m.now_ms;
        if (held) return true;
        end(m);
        ctx.markDirty();
        return true;
    }
    if (m.approval_modal.open) return k.mods.ctrl;
    ctx.markDirty();
    if (try chat_start.sentenceKey(m, k, ctx)) {
        try settle(m);
        return true;
    }
    if (c == ' ' and k.mods.eql(.none)) {
        space(m, k);
        return true;
    }
    if (k.kind == .repeat) return true;
    switch (k.code) {
        .escape => {
            const busy = t.speaking or m.streaming or (t.phase != .idle and t.phase != .listening);
            if (busy) quiet(m) else end(m);
        },
        .page_up => m.scroll.scrollUp(@max(4, m.scroll.last_viewport_rows / 2)),
        .page_down => m.scroll.scrollDown(@max(4, m.scroll.last_viewport_rows / 2)),
        .char => if (k.mods.ctrl) {
            if (c == 'l') ctx.invalidate();
        } else switch (c) {
            'm', 'M' => {
                t.muted = !t.muted;
                if (t.live) |l| l.mute(t.muted);
            },
            't', 'T' => t.thread = !t.thread,
            'r', 'R' => try replay(m),
            else => {},
        },
        else => {},
    }
    return true;
}

/// Space is held while one speaks. Where nothing says that it is let go, a second press does.
fn space(m: *Model, k: KeyEvent) void {
    const t = &m.talking;
    const was = t.key_ms;
    t.key_ms = m.now_ms;
    if (t.on != .live or k.kind == .repeat or t.space_down) return;
    const tells = m.dictate.releases and k.is_kitty;
    t.space_down = tells;
    if (t.hands) return m.setToast(.info, "tau listens all the time, tab changes it");
    if (tells) return hold(m, true);
    // The repeats of one long press come fast.
    if (t.holding and m.now_ms - was <= key_held_ms) return;
    hold(m, !t.holding);
}

/// tau stops speaking, and what it was doing.
fn quiet(m: *Model) void {
    const t = &m.talking;
    if (t.live) |l| l.quiet();
    t.speaking = false;
    t.phase = .idle;
    if (m.streaming and m.turn_future == null) m.settleTurn();
}

/// A press on the page.
pub fn press(m: *Model, col: u16, row: u16, ctx: *Ctx) Allocator.Error!void {
    if (m.approval_modal.open) return;
    if (!try chat_start.press(m, col, row, ctx)) return;
    try settle(m);
    ctx.markDirty();
}

/// What is wrong now, if something is, written in `buf`.
pub fn trouble(m: *const Model, buf: []u8) ?[]const u8 {
    const t = &m.talking;
    if (t.silent.items.len == 0 or t.muted or !(t.hands or t.holding)) return null;
    return std.mem.print(buf, "No sound from {s}", .{protocol.truncateUtf8(t.silent.items, buf.len -| 14)}) catch "No sound";
}
