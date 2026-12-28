//! Deterministic unit tests for `VoiceSession` using synthetic 16 kHz voiced/silence
//! PCM frames and a simulated Neutrino backend (`#76`):
//! - hesitation does not end the sentence;
//! - `"ok"` backchannel does not interrupt;
//! - real interruption cuts playback and sets accurate `heard_bytes`;
//! - push-to-talk never calls Jev `eou`.

const std = @import("std");
const splitter = @import("splitter.zig");
const backend_mod = @import("backend.zig");
const session_mod = @import("session.zig");

const Allocator = std.mem.Allocator;

fn makeVoicedFrame() [320]i16 {
    var out: [320]i16 = undefined;
    for (&out, 0..) |*s, i| {
        // 500 Hz voice-band square wave (~0.12 RMS, low ZCR)
        s.* = if ((i / 16) % 2 == 0) 4000 else -4000;
    }
    return out;
}

fn makeQuietFrame() [320]i16 {
    return @splat(20);
}

const RecordedHost = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    states: std.ArrayList(backend_mod.State) = .empty,
    heard_texts: std.ArrayList([]u8) = .empty,
    say_count: usize = 0,
    cut_count: usize = 0,
    last_cut_heard: ?usize = null,
    pcm_bytes: usize = 0,
    eou_holding_seen: bool = false,
    speech_done_count: usize = 0,

    fn deinit(self: *@This()) void {
        self.states.deinit(self.gpa);
        for (self.heard_texts.items) |t| self.gpa.free(t);
        self.heard_texts.deinit(self.gpa);
    }

    fn sink(self: *@This()) backend_mod.HostSink {
        return .{
            .ctx = self,
            .onPcmFn = onPcm,
            .onEventFn = onEvent,
            .onSpeechDoneFn = onSpeechDone,
        };
    }

    fn onPcm(raw: *anyopaque, bytes: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.pcm_bytes += bytes.len;
        self.mu.unlock(self.io);
        return true;
    }

    fn onEvent(raw: *anyopaque, ev: backend_mod.VoiceEvent) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        switch (ev) {
            .state => |st| {
                self.states.append(self.gpa, st) catch return;
            },
            .heard => |h| {
                const dup = self.gpa.dupe(u8, h.text) catch return;
                self.heard_texts.append(self.gpa, dup) catch self.gpa.free(dup);
            },
            .say => self.say_count += 1,
            .cut => |c| {
                self.cut_count += 1;
                self.last_cut_heard = c.heard_bytes;
            },
            .jev_status => |j| {
                if (j.eou_holding) self.eou_holding_seen = true;
            },
            else => {},
        }
    }

    fn onSpeechDone(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.speech_done_count += 1;
        self.mu.unlock(self.io);
    }
};

const MockNeutrino = struct {
    io: std.Io,
    mu: std.Io.Mutex = .init,
    eou_probs: []const f32 = &.{0.85},
    eou_idx: usize = 0,
    barge_probs: []const f32 = &.{0.10},
    barge_idx: usize = 0,
    eou_calls: usize = 0,
    barge_calls: usize = 0,
    stt_calls: usize = 0,
    cancel_calls: usize = 0,
    recorded_heard: ?usize = null,
    transcript: []const u8 = "Bonjour tau, comment ça va ?",
    transcripts: []const []const u8 = &.{},
    stt_idx: usize = 0,
    /// When true, `transcribe` checks whether the WAV contains the opening marker amplitude (`>= 6000`).
    check_first_word_marker: bool = false,
    last_stt_wav_bytes: usize = 0,
    reply_text: []const u8 = "[warm] Bonjour, je vais très bien et je vérifie ton serveur maintenant.",
    /// When true, chunked TTS holds inside `streamTtsChunk` until `release_tts` or `cancel_flag`.
    hold_tts: bool = false,
    tts_started: std.atomic.Value(bool) = .init(false),
    release_tts: std.atomic.Value(bool) = .init(false),

    fn backend(self: *@This()) backend_mod.Backend {
        return .{
            .ctx = self,
            .transcribeFn = transcribe,
            .decideFn = decide,
            .streamTtsChunkFn = streamTtsChunk,
            .runTurnFn = runTurn,
            .cancelTurnFn = cancelTurn,
            .recordHeardFn = recordHeard,
        };
    }

    fn transcribe(raw: *anyopaque, gpa: Allocator, wav: []const u8, _: []const u8) backend_mod.BackendError!backend_mod.SttResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.stt_calls += 1;
        self.last_stt_wav_bytes = wav.len;
        const txt: []const u8 = if (self.check_first_word_marker) blk: {
            var has_marker = false;
            if (wav.len > 44) {
                var off: usize = 44;
                while (off + 2 <= wav.len) : (off += 2) {
                    const s = std.mem.readInt(i16, wav[off .. off + 2][0..2], .little);
                    if (s >= 6000 or s <= -6000) {
                        has_marker = true;
                        break;
                    }
                }
            }
            break :blk if (has_marker) "Raconte-moi une petite histoire de renard." else "histoire de renard.";
        } else if (self.stt_idx < self.transcripts.len) blk: {
            const t = self.transcripts[self.stt_idx];
            self.stt_idx += 1;
            break :blk t;
        } else self.transcript;
        self.mu.unlock(self.io);
        return .{ .text = try gpa.dupe(u8, txt) };
    }

    fn decide(raw: *anyopaque, _: Allocator, preset: []const u8, _: []const u8) backend_mod.BackendError!backend_mod.DecideResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (std.mem.eql(u8, preset, "eou")) {
            self.eou_calls += 1;
            const p = if (self.eou_idx < self.eou_probs.len) self.eou_probs[self.eou_idx] else 0.90;
            self.eou_idx += 1;
            return .{ .probability = p, .elapsed_ms = 5.0 };
        }
        self.barge_calls += 1;
        const p = if (self.barge_idx < self.barge_probs.len) self.barge_probs[self.barge_idx] else 0.10;
        self.barge_idx += 1;
        return .{ .probability = p, .elapsed_ms = 4.0 };
    }

    fn streamTtsChunk(
        raw: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
        _: []const u8,
        _: f32,
        _: ?splitter.VoiceStyle,
        cancel_flag: *const std.atomic.Value(bool),
        cb: backend_mod.PcmCallback,
    ) backend_mod.BackendError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        // Emit 500 ms of 24 kHz PCM16 audio (24000 bytes = 12000 samples = 500 ms).
        var pcm: [4800]u8 = @splat(0x11); // 100 ms per slice
        for (0..5) |_| {
            if (cancel_flag.load(.acquire)) return;
            if (!cb.onBytesFn(cb.ctx, &pcm)) return;
        }
        self.tts_started.store(true, .release);
        if (self.hold_tts) {
            var waited: usize = 0;
            while (!cancel_flag.load(.acquire) and !self.release_tts.load(.acquire) and waited < 200) : (waited += 1) {
                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
        }
    }

    fn runTurn(
        raw: *anyopaque,
        _: Allocator,
        _: backend_mod.TurnParams,
        cancel_flag: *const std.atomic.Value(bool),
        _: *const std.atomic.Value(bool),
        cb: backend_mod.TurnCallback,
    ) backend_mod.BackendError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (cancel_flag.load(.acquire)) return error.Cancelled;
        if (cb.onRunIdFn) |f| f(cb.ctx, "run-mock-1");
        cb.onEventFn(cb.ctx, .{ .type = .delta, .text = self.reply_text });
        cb.onEventFn(cb.ctx, .{ .type = .turn_done, .prompt_tokens = 120, .cached_tokens = 80 });
    }

    fn cancelTurn(raw: *anyopaque, _: Allocator) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.cancel_calls += 1;
        self.mu.unlock(self.io);
    }

    fn recordHeard(raw: *anyopaque, _: Allocator, hb: usize) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.recorded_heard = hb;
        self.mu.unlock(self.io);
    }
};

test "#76: hesitation does not end the sentence; completion triggers STT, reply, and PCM output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var host: RecordedHost = .{ .gpa = gpa, .io = io };
    defer host.deinit();
    var mock: MockNeutrino = .{
        .io = io,
        .eou_probs = &.{ 0.20, 0.88 }, // 1st pause = hesitation (hold), 2nd pause = sentence complete
    };

    var sess = try session_mod.VoiceSession.init(gpa, io, .{
        .hands_free = true,
        .manual_tick = true,
    }, mock.backend(), host.sink());
    defer sess.deinit();
    try sess.start();

    const voiced = makeVoicedFrame();
    const quiet = makeQuietFrame();

    // 300 ms voiced ("euh...")
    for (0..15) |_| sess.pushMicPcm(&voiced);
    sess.tickHandsFree();
    try std.testing.expectEqual(backend_mod.State.listening, sess.currentState());

    // 440 ms hesitation pause -> triggers Jev eou (returns 0.20 -> hold, must NOT submit!)
    for (0..22) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree();
    try std.testing.expectEqual(backend_mod.State.listening, sess.currentState());
    try std.testing.expectEqual(@as(usize, 1), mock.eou_calls);
    try std.testing.expectEqual(@as(usize, 0), mock.stt_calls);
    try std.testing.expect(host.eou_holding_seen);

    // User continues speaking (300 ms) then finishes with 440 ms silence -> Jev eou returns 0.88 -> commit!
    for (0..15) |_| sess.pushMicPcm(&voiced);
    sess.tickHandsFree();
    for (0..22) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree();

    sess.waitIdle(3000);
    try std.testing.expectEqual(@as(usize, 2), mock.eou_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.stt_calls);
    try std.testing.expectEqual(@as(usize, 1), host.heard_texts.items.len);
    try std.testing.expectEqualStrings("Bonjour tau, comment ça va ?", host.heard_texts.items[0]);
    try std.testing.expect(host.pcm_bytes > 0);
    try std.testing.expect(host.say_count >= 1);

    // Verify canonical state progression: listening -> transcribing -> thinking -> speaking -> idle
    try std.testing.expect(host.states.items.len >= 5);
    try std.testing.expectEqual(backend_mod.State.listening, host.states.items[0]);
    try std.testing.expectEqual(backend_mod.State.transcribing, host.states.items[1]);
    try std.testing.expectEqual(backend_mod.State.thinking, host.states.items[2]);
    try std.testing.expectEqual(backend_mod.State.speaking, host.states.items[3]);
    try std.testing.expectEqual(backend_mod.State.idle, host.states.items[host.states.items.len - 1]);
}

test "#76: backchannel 'ok' does not interrupt; real interruption cuts and sets accurate heard_bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var host: RecordedHost = .{ .gpa = gpa, .io = io };
    defer host.deinit();
    var mock: MockNeutrino = .{
        .io = io,
        .barge_probs = &.{ 0.85, 0.08 }, // 1st = "ok" backchannel, 2nd = real interruption
        .hold_tts = true,
    };

    var sess = try session_mod.VoiceSession.init(gpa, io, .{
        .hands_free = true,
        .manual_tick = true,
    }, mock.backend(), host.sink());
    defer sess.deinit();
    try sess.start();

    // Start an assistant reply so session enters `.speaking` and holds mid-audio.
    sess.submitText("Explique-moi le serveur", null, null);
    var waited: usize = 0;
    while (!mock.tts_started.load(.acquire) and waited < 200) : (waited += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(mock.tts_started.load(.acquire));
    try std.testing.expectEqual(backend_mod.State.speaking, sess.currentState());

    // Record known spoken spans + played position so we can assert exact heard_bytes on cut.
    const voiced = makeVoicedFrame();
    const quiet = makeQuietFrame();

    // 1. User says brief "ok" (300 ms voiced + 240 ms silence) -> Jev barge_in returns 0.85 -> NO cut!
    for (0..15) |_| sess.pushMicPcm(&voiced);
    for (0..12) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree();

    try std.testing.expectEqual(@as(usize, 1), mock.barge_calls);
    try std.testing.expectEqual(@as(usize, 0), host.cut_count);
    try std.testing.expectEqual(@as(usize, 0), mock.cancel_calls);
    try std.testing.expectEqual(backend_mod.State.speaking, sess.currentState());

    // Simulate playback progress reaching 250 ms out of the 500 ms first chunk.
    sess.mu.lockUncancelable(io);
    const full_text = try gpa.dupe(u8, sess.active_assistant_text.items);
    defer gpa.free(full_text);
    // Ensure a deterministic span covers [0..full_text.len] across 0..1000 ms for exact check.
    sess.heard_mapper.reset();
    try sess.heard_mapper.record(gpa, .{
        .src_start = 0,
        .src_end = full_text.len,
        .audio_start_ms = 0,
        .audio_end_ms = 1000,
    });
    sess.mu.unlock(io);
    sess.setPlayedMs(400);

    // 2. Real interruption (360 ms voiced + 240 ms silence) -> Jev barge_in returns 0.08 -> CUT!
    for (0..18) |_| sess.pushMicPcm(&voiced);
    for (0..12) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree();

    try std.testing.expectEqual(@as(usize, 2), mock.barge_calls);
    try std.testing.expectEqual(@as(usize, 1), host.cut_count);
    try std.testing.expectEqual(@as(usize, 1), mock.cancel_calls);
    try std.testing.expectEqual(backend_mod.State.listening, sess.currentState());

    const initial_hb = mock.recorded_heard.?;
    try std.testing.expect(initial_hb > 0 and initial_hb < full_text.len);
    try std.testing.expect((full_text[initial_hb] & 0xC0) != 0x80);

    // 3. Post-cut final `played` refinement (browser reports 600 ms actually played before drop).
    sess.setPlayedMs(600);
    const refined_hb = mock.recorded_heard.?;
    try std.testing.expect(refined_hb > initial_hb and refined_hb < full_text.len);
    try std.testing.expect((full_text[refined_hb] & 0xC0) != 0x80);

    mock.release_tts.store(true, .release);
}

test "#76: push-to-talk only submits clip cleanly and never queries Jev eou" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var host: RecordedHost = .{ .gpa = gpa, .io = io };
    defer host.deinit();
    var mock: MockNeutrino = .{ .io = io };

    var sess = try session_mod.VoiceSession.init(gpa, io, .{
        .hands_free = false,
        .manual_tick = true,
    }, mock.backend(), host.sink());
    defer sess.deinit();
    try sess.start();

    const voiced = makeVoicedFrame();
    const quiet = makeQuietFrame();

    sess.setPtt(true);
    try std.testing.expectEqual(backend_mod.State.listening, sess.currentState());
    for (0..15) |_| sess.pushMicPcm(&voiced);
    for (0..30) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree(); // must be a no-op in PTT mode
    try std.testing.expectEqual(@as(usize, 0), mock.eou_calls);

    sess.setPtt(false);
    sess.waitIdle(3000);

    try std.testing.expectEqual(@as(usize, 0), mock.eou_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.stt_calls);
    try std.testing.expect(host.pcm_bytes > 0);
}

fn makeMarkedVoicedFrame(amp: i16) [320]i16 {
    var out: [320]i16 = undefined;
    for (0..320) |i| {
        out[i] = if ((i / 16) % 2 == 0) amp else -amp;
    }
    return out;
}

test "#81: sustained speech judged 0.81 then 0.90 cuts at <=1200ms and preserves first word" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var host: RecordedHost = .{ .gpa = gpa, .io = io };
    defer host.deinit();
    var mock: MockNeutrino = .{
        .io = io,
        .barge_probs = &.{ 0.81, 0.90 },
        .eou_probs = &.{0.92},
        .check_first_word_marker = true,
        .hold_tts = true,
    };

    var sess = try session_mod.VoiceSession.init(gpa, io, .{
        .hands_free = true,
        .manual_tick = true,
    }, mock.backend(), host.sink());
    defer sess.deinit();
    try sess.start();

    sess.submitText("Explique le noyau", null, null);
    var waited: usize = 0;
    while (!mock.tts_started.load(.acquire) and waited < 200) : (waited += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(backend_mod.State.speaking, sess.currentState());

    const first_word = makeMarkedVoicedFrame(7500);
    const rest_speech = makeMarkedVoicedFrame(3200);
    const quiet = makeQuietFrame();

    // 0..200 ms: first word ("Raconte-moi"), 200..720 ms: continuation -> 720 ms check returns 0.81 -> WAIT (no reset!).
    for (0..10) |_| sess.pushMicPcm(&first_word);
    for (0..26) |_| sess.pushMicPcm(&rest_speech);
    sess.tickHandsFree();
    try std.testing.expectEqual(@as(usize, 1), mock.barge_calls);
    try std.testing.expectEqual(@as(usize, 0), host.cut_count);
    try std.testing.expectEqual(backend_mod.State.speaking, sess.currentState());

    // 720..980 ms: speech continues -> 980 ms re-check returns 0.90 -> WAIT (still no reset!).
    for (0..13) |_| sess.pushMicPcm(&rest_speech);
    sess.tickHandsFree();
    try std.testing.expectEqual(@as(usize, 2), mock.barge_calls);
    try std.testing.expectEqual(@as(usize, 0), host.cut_count);
    try std.testing.expectEqual(backend_mod.State.speaking, sess.currentState());

    // 980..1200 ms: reaches 1200 ms -> MUST cut unconditionally without calling decide again!
    for (0..11) |_| sess.pushMicPcm(&rest_speech);
    sess.tickHandsFree();
    try std.testing.expectEqual(@as(usize, 2), mock.barge_calls);
    try std.testing.expectEqual(@as(usize, 1), host.cut_count);
    try std.testing.expectEqual(backend_mod.State.listening, sess.currentState());

    // Release old TTS, finish sentence with trailing silence -> EOU submits full clip including first word!
    mock.release_tts.store(true, .release);
    for (0..22) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree();
    sess.waitIdle(3000);

    try std.testing.expect(host.heard_texts.items.len >= 1);
    const last_heard = host.heard_texts.items[host.heard_texts.items.len - 1];
    try std.testing.expect(std.mem.startsWith(u8, last_heard, "Raconte-moi"));
}

test "#81: short ended utterances obey words over tone (Oui/D'accord/Hum hum stay; Non arrête cuts) and low prob cuts <=0.8s" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var host: RecordedHost = .{ .gpa = gpa, .io = io };
    defer host.deinit();
    var mock: MockNeutrino = .{
        .io = io,
        .barge_probs = &.{ 0.91, 0.95, 0.36, 0.64 },
        .transcripts = &.{ "Oui.", "D'accord.", "Hum hum.", "Non, arrête." },
        .hold_tts = true,
    };

    var sess = try session_mod.VoiceSession.init(gpa, io, .{
        .lang = "fr",
        .hands_free = true,
        .manual_tick = true,
    }, mock.backend(), host.sink());
    defer sess.deinit();
    try sess.start();

    sess.submitText("Explique", null, null);
    var waited: usize = 0;
    while (!mock.tts_started.load(.acquire) and waited < 200) : (waited += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    const voiced = makeVoicedFrame();
    const quiet = makeQuietFrame();

    // 1. "Oui." (0.91), "D'accord." (0.95), "Hum hum." (0.36 — low prob!) must ALL be ignored.
    for (0..3) |_| {
        for (0..15) |_| sess.pushMicPcm(&voiced);
        for (0..12) |_| sess.pushMicPcm(&quiet);
        sess.tickHandsFree();
        try std.testing.expectEqual(@as(usize, 0), host.cut_count);
        try std.testing.expectEqual(backend_mod.State.speaking, sess.currentState());
    }

    // 2. "Non, arrête." (0.64 — above 0.60!) MUST stop because words outweigh tone!
    for (0..15) |_| sess.pushMicPcm(&voiced);
    for (0..12) |_| sess.pushMicPcm(&quiet);
    sess.tickHandsFree();
    try std.testing.expectEqual(@as(usize, 1), host.cut_count);
    try std.testing.expectEqual(backend_mod.State.listening, sess.currentState());
    mock.release_tts.store(true, .release);

    // 3. Low probability (0.04) on ongoing speech still cuts within 0.8 s (720 ms).
    var host2: RecordedHost = .{ .gpa = gpa, .io = io };
    defer host2.deinit();
    var mock2: MockNeutrino = .{
        .io = io,
        .barge_probs = &.{0.04},
        .hold_tts = true,
    };
    var sess2 = try session_mod.VoiceSession.init(gpa, io, .{
        .lang = "fr",
        .hands_free = true,
        .manual_tick = true,
    }, mock2.backend(), host2.sink());
    defer sess2.deinit();
    try sess2.start();

    sess2.submitText("Explique encore", null, null);
    waited = 0;
    while (!mock2.tts_started.load(.acquire) and waited < 200) : (waited += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    for (0..36) |_| sess2.pushMicPcm(&voiced); // 720 ms (<= 0.8 s)
    sess2.tickHandsFree();
    try std.testing.expectEqual(@as(usize, 1), host2.cut_count);
    try std.testing.expectEqual(backend_mod.State.listening, sess2.currentState());
    mock2.release_tts.store(true, .release);
}
