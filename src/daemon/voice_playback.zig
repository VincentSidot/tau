//! Client playback completion tracker for `GET /sessions/:id/voice` (`#80`).
//!
//! Keeps `VoiceSession` in `.speaking` after TTS synthesis finishes until the
//! remote browser/mobile client has actually played the buffered audio, while:
//! - completing immediately once `played.ms` reaches `sent_ms` within ~80 ms;
//! - falling back to `idle` after `remaining + 1.5 s` from the last `played`
//!   (or first audio sent) when a client stops reporting;
//! - extending the wait while a paused client repeats the same `played.ms`,
//!   capped at 30 s max;
//! - waking up immediately on interruption (`.cut` / `stop`), disconnect, or
//!   daemon shutdown via `std.Io.Condition` (zero sleep polling).

const std = @import("std");
const voice = @import("voice");

/// Tunable playback-completion timing parameters (`#80` production defaults).
pub const PlaybackConfig = struct {
    /// Consider audio fully played once `played_ms + done_tolerance_ms >= sent_ms`.
    done_tolerance_ms: u64 = 80,
    /// Grace window added to remaining audio time when client stops sending `played`.
    silence_grace_ms: u64 = 1500,
    /// Upper bound for holding `.speaking` while a paused client repeats the same `played.ms`.
    max_pause_ms: u64 = 30_000,
};

/// Result of evaluating whether playback wait is complete at a point in time.
pub const WaitDecision = union(enum) {
    done,
    wait_ms: u64,
};

/// Thread-safe per-connection playback gate used by `WsHostSink.onSpeechDoneFn`.
pub const PlaybackTracker = struct {
    io: std.Io,
    cfg: PlaybackConfig = .{},
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    sent_bytes: u64 = 0,
    first_audio_ns: ?i96 = null,
    played_ms: u64 = 0,
    last_played_ns: ?i96 = null,
    pause_start_ns: ?i96 = null,
    aborted: bool = false,

    /// Resets per-turn counters before a new assistant turn begins sending audio.
    pub fn beginTurn(self: *PlaybackTracker) void {
        self.mu.lockUncancelable(self.io);
        self.sent_bytes = 0;
        self.first_audio_ns = null;
        self.played_ms = 0;
        self.last_played_ns = null;
        self.pause_start_ns = null;
        self.aborted = false;
        self.mu.unlock(self.io);
    }

    /// Records `byte_count` bytes of 24 kHz PCM16 audio sent to the WebSocket client.
    pub fn noteAudioSent(self: *PlaybackTracker, byte_count: usize) void {
        if (byte_count == 0) return;
        const now = nowNs(self.io);
        self.mu.lockUncancelable(self.io);
        self.noteAudioSentLocked(byte_count, now);
        self.mu.unlock(self.io);
    }

    fn noteAudioSentLocked(self: *PlaybackTracker, byte_count: usize, now_ns: i96) void {
        if (self.first_audio_ns == null) self.first_audio_ns = now_ns;
        self.sent_bytes += @intCast(byte_count);
    }

    /// Records a `{"type":"played","ms":...}` progress update from the client and wakes any waiter.
    pub fn notePlayed(self: *PlaybackTracker, ms: u64) void {
        const now = nowNs(self.io);
        self.mu.lockUncancelable(self.io);
        self.notePlayedLocked(ms, now);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    fn notePlayedLocked(self: *PlaybackTracker, ms: u64, now_ns: i96) void {
        // Ignore stale `played` frames from a previous turn before any new audio is sent.
        if (self.sent_bytes == 0) return;
        if (ms > self.played_ms) {
            self.played_ms = ms;
            self.pause_start_ns = null;
        } else {
            // Same (or non-advancing) `played.ms`: paused client keepalive; cap at `max_pause_ms`.
            if (self.pause_start_ns == null) {
                self.pause_start_ns = self.last_played_ns orelse now_ns;
            }
        }
        self.last_played_ns = now_ns;
    }

    /// Aborts any active playback wait immediately (on `.cut`, `stop`, disconnect, or shutdown).
    pub fn abort(self: *PlaybackTracker) void {
        self.mu.lockUncancelable(self.io);
        self.aborted = true;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Returns total duration (ms) of PCM16 24 kHz audio sent in the current turn.
    pub fn sentMsLocked(self: *const PlaybackTracker) u64 {
        return (self.sent_bytes / 2) * 1000 / voice.dsp.playback_sample_rate;
    }

    /// Pure state evaluation at `now_ns` (caller holds `mu`).
    pub fn evaluateAtLocked(self: *const PlaybackTracker, now_ns: i96) WaitDecision {
        if (self.aborted or self.sent_bytes == 0) return .done;
        const sent_ms = self.sentMsLocked();
        if (sent_ms == 0) return .done;

        // 1. Client reported reaching the end of sent audio (within `done_tolerance_ms`).
        if (self.last_played_ns != null and self.played_ms + self.cfg.done_tolerance_ms >= sent_ms) {
            return .done;
        }

        // 2. Fallback silence deadline: from last `played` (or first audio sent), remaining + grace.
        const anchor_ns: i96 = self.last_played_ns orelse self.first_audio_ns orelse now_ns;
        const remaining_ms: u64 = if (sent_ms > self.played_ms) sent_ms - self.played_ms else 0;
        var deadline_ns: i96 = anchor_ns + @as(i96, @intCast(remaining_ms + self.cfg.silence_grace_ms)) * std.time.ns_per_ms;

        // 4. Paused client cap: repeated identical `played.ms` holds for at most `max_pause_ms`.
        if (self.pause_start_ns) |ps| {
            const pause_deadline_ns: i96 = ps + @as(i96, @intCast(self.cfg.max_pause_ms)) * std.time.ns_per_ms;
            if (pause_deadline_ns < deadline_ns) deadline_ns = pause_deadline_ns;
        }

        if (now_ns >= deadline_ns) return .done;
        const delta_ns = deadline_ns - now_ns;
        const wait_ms: u64 = @intCast(@divTrunc(delta_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms));
        return .{ .wait_ms = @max(wait_ms, 1) };
    }

    /// Blocks `VoiceSession`'s TTS drain path until the client finishes playing,
    /// times out safely, or the turn is interrupted/disconnected (`#80`).
    pub fn waitUntilDone(self: *PlaybackTracker) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        while (true) {
            const decision = self.evaluateAtLocked(nowNs(self.io));
            switch (decision) {
                .done => return,
                .wait_ms => |ms| {
                    self.cond.waitTimeout(self.io, &self.mu, .{
                        .duration = .{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake },
                    }) catch |err| switch (err) {
                        error.Timeout, error.Canceled => {},
                    };
                },
            }
        }
    }
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn msToNs(ms: u64) i96 {
    return @as(i96, @intCast(ms)) * std.time.ns_per_ms;
}

test "#80: PlaybackTracker enforces 80ms done tolerance, remaining+1.5s silence timeout, 30s pause cap, and abort" {
    const io = std.testing.io;
    var tr: PlaybackTracker = .{ .io = io };

    // 1. 0 bytes sent -> done immediately.
    try std.testing.expectEqual(WaitDecision.done, tr.evaluateAtLocked(0));

    // Stale `played` before any audio is sent must be ignored.
    tr.notePlayedLocked(9999, msToNs(10));
    try std.testing.expectEqual(@as(u64, 0), tr.played_ms);

    // 2. Send 10 s of 24 kHz PCM16 audio (480,000 bytes) at t = 0.
    tr.noteAudioSentLocked(10_000 * 48, msToNs(0));
    try std.testing.expectEqual(@as(u64, 10_000), tr.sentMsLocked());

    // Without any `played`, wait is remaining (10_000) + grace (1_500) = 11_500 ms.
    try std.testing.expectEqual(WaitDecision{ .wait_ms = 11_500 }, tr.evaluateAtLocked(msToNs(0)));
    try std.testing.expectEqual(WaitDecision{ .wait_ms = 1_500 }, tr.evaluateAtLocked(msToNs(10_000)));
    try std.testing.expectEqual(WaitDecision.done, tr.evaluateAtLocked(msToNs(11_500)));

    // 3. Client reports progress in real time up to 9919 ms -> still waiting; 9920 ms -> done!
    tr.notePlayedLocked(6_000, msToNs(6_000));
    try std.testing.expectEqual(WaitDecision{ .wait_ms = 5_500 }, tr.evaluateAtLocked(msToNs(6_000)));
    tr.notePlayedLocked(9_919, msToNs(9_919));
    try std.testing.expect(tr.evaluateAtLocked(msToNs(9_919)) != .done);
    tr.notePlayedLocked(9_920, msToNs(9_920));
    try std.testing.expectEqual(WaitDecision.done, tr.evaluateAtLocked(msToNs(9_920)));

    // 4. Short audio (< 80 ms) with NO `played` reported yet must NOT finish early at t = 0.
    tr.beginTurn();
    tr.noteAudioSentLocked(50 * 48, msToNs(0));
    try std.testing.expectEqual(WaitDecision{ .wait_ms = 1_550 }, tr.evaluateAtLocked(msToNs(0)));
    tr.notePlayedLocked(50, msToNs(50));
    try std.testing.expectEqual(WaitDecision.done, tr.evaluateAtLocked(msToNs(50)));

    // 5. Paused client sends repeated identical `played: 4000` -> keeps waiting past 11.5 s, capped at 30 s!
    tr.beginTurn();
    tr.noteAudioSentLocked(10_000 * 48, msToNs(0));
    tr.notePlayedLocked(4_000, msToNs(4_000));
    // Pauses at 4 s, keeps sending `played: 4000` every 2 s up to t = 32 s.
    var t_ms: u64 = 6_000;
    while (t_ms <= 32_000) : (t_ms += 2_000) {
        tr.notePlayedLocked(4_000, msToNs(t_ms));
        const d = tr.evaluateAtLocked(msToNs(t_ms));
        try std.testing.expect(d != .done);
    }
    // At t = 34_000 (30 s after stalling at 4_000 ms), pause cap fires -> done!
    try std.testing.expectEqual(WaitDecision.done, tr.evaluateAtLocked(msToNs(34_000)));

    // If the client resumes BEFORE 30 s, pause clock resets cleanly.
    tr.beginTurn();
    tr.noteAudioSentLocked(10_000 * 48, msToNs(0));
    tr.notePlayedLocked(4_000, msToNs(4_000));
    tr.notePlayedLocked(4_000, msToNs(20_000));
    try std.testing.expect(tr.pause_start_ns != null);
    tr.notePlayedLocked(4_500, msToNs(25_000));
    try std.testing.expect(tr.pause_start_ns == null);
    try std.testing.expect(tr.evaluateAtLocked(msToNs(25_000)) != .done);

    // 6. Abort immediately finishes regardless of remaining time.
    tr.abort();
    try std.testing.expectEqual(WaitDecision.done, tr.evaluateAtLocked(msToNs(25_000)));
}
