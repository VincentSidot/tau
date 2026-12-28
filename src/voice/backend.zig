//! Abstract backend and host-sink contracts for `src/voice/` (`#76`, `#77`).
//!
//! `src/voice/` has zero dependency on terminal UI, PipeWire, HTTP client, or
//! daemon internals. Every host (`tau-assistant`, `tau daemon` WebSocket, or
//! unit-test mocks) plugs in a `Backend` (STT/Jev/TTS/turn) and a `HostSink`
//! (24 kHz PCM output, lifecycle events, and live playback position).

const std = @import("std");
const protocol = @import("protocol");
const splitter = @import("splitter.zig");

const Allocator = std.mem.Allocator;

/// High-level conversation lifecycle state owned by `VoiceSession`.
pub const State = enum {
    idle,
    listening,
    transcribing,
    thinking,
    speaking,

    /// Canonical wire name sent over WebSocket `{"type":"state","state":"..."}` (`#77`).
    pub fn wireName(self: State) []const u8 {
        return @tagName(self);
    }
};

/// Vocal mood metadata optionally returned alongside STT transcription.
pub const MoodInfo = struct {
    label: []u8 = &.{},
    coarse: []u8 = &.{},
    confidence: f32 = 0.0,

    /// Releases owned label/coarse slices.
    pub fn deinit(self: *MoodInfo, gpa: Allocator) void {
        if (self.label.len > 0) gpa.free(self.label);
        if (self.coarse.len > 0) gpa.free(self.coarse);
        self.* = .{};
    }
};

/// Owned transcription result returned by `Backend.transcribe`.
pub const SttResult = struct {
    text: []u8,
    mood: ?MoodInfo = null,

    /// Releases owned transcript and optional mood buffers.
    pub fn deinit(self: *SttResult, gpa: Allocator) void {
        gpa.free(self.text);
        if (self.mood) |*m| m.deinit(gpa);
    }
};

/// Parsed result returned by `Backend.decide` (Jev `eou` or `barge_in`).
pub const DecideResult = struct {
    probability: f32 = 0.0,
    noul_logit: f32 = 0.0,
    elapsed_ms: f64 = 0.0,
};

/// Outcome of warming STT/TTS models on the backend (`#77`).
pub const WarmOutcome = enum {
    ready,
    insufficient_memory,
    failed,
};

/// One frame read from a streaming word-in / PCM-out TTS session (`#80`).
pub const TtsFrame = struct {
    /// `0x10` = PCM16 24 kHz audio, `0x11` = DONE, `0x12` = ERR.
    tag: u8,
    spoken_src_end: u32 = 0,
    payload: []const u8 = &.{},
};

/// Polymorphic handle to an open full-duplex word-in / PCM-out TTS stream.
pub const TtsStream = struct {
    ctx: *anyopaque,
    sendTextFn: *const fn (ctx: *anyopaque, text: []const u8, src_end: u32) bool,
    sendFinishFn: *const fn (ctx: *anyopaque) bool,
    readFrameFn: *const fn (ctx: *anyopaque, gpa: Allocator, scratch: *std.ArrayList(u8)) ?TtsFrame,
    abortFn: *const fn (ctx: *anyopaque) void,
    closeFn: *const fn (ctx: *anyopaque) void,

    /// Sends one incremental cleaned text span and its exclusive UTF-8 source offset.
    pub fn sendText(self: TtsStream, text: []const u8, src_end: u32) bool {
        return self.sendTextFn(self.ctx, text, src_end);
    }

    /// Signals end-of-text so the TTS engine flushes remaining audio cleanly.
    pub fn sendFinish(self: TtsStream) bool {
        return self.sendFinishFn(self.ctx);
    }

    /// Reads the next binary frame from the TTS stream into `scratch`.
    pub fn readFrame(self: TtsStream, gpa: Allocator, scratch: *std.ArrayList(u8)) ?TtsFrame {
        return self.readFrameFn(self.ctx, gpa, scratch);
    }

    /// Immediately aborts the underlying stream (barge-in cut).
    pub fn abort(self: TtsStream) void {
        self.abortFn(self.ctx);
    }

    /// Closes and frees the stream handle.
    pub fn close(self: TtsStream) void {
        self.closeFn(self.ctx);
    }
};

/// Callback receiving raw 24 kHz PCM16 bytes from chunked TTS fallback.
pub const PcmCallback = struct {
    ctx: *anyopaque,
    onBytesFn: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};

/// Parameters passed to `Backend.runTurn`.
pub const TurnParams = struct {
    content: []const u8,
    images: []const []const u8 = &.{},
    reasoning_effort: []const u8 = "off",
    approvals: []const u8 = "deny",
    source: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
    /// When `true`, the backend should run the turn detached so dropping the voice
    /// transport lets the turn finish as a normal written turn (`#77`).
    detach_on_disconnect: bool = false,
};

/// Callback invoked by `Backend.runTurn` for run lifecycle and streamed `TurnEvent`s.
pub const TurnCallback = struct {
    ctx: *anyopaque,
    /// Optional notification once a daemon `SessionRun` id is created (`#77`).
    onRunIdFn: ?*const fn (ctx: *anyopaque, run_id: []const u8) void = null,
    /// Delivers each streamed `protocol.TurnEvent` from the active turn.
    onEventFn: *const fn (ctx: *anyopaque, ev: protocol.TurnEvent) void,
};

/// Errors returned by `Backend` operations.
pub const BackendError = error{
    OutOfMemory,
    Unavailable,
    HttpError,
    MalformedResponse,
    Cancelled,
    InsufficientMemory,
};

/// Abstract AI/session backend vtable implemented by `tau-assistant` (over HTTP),
/// `tau daemon` WebSocket voice (in-process), and unit tests (mock Neutrino).
pub const Backend = struct {
    ctx: *anyopaque,
    /// Runs STT + optional vocal mood analysis on a 16 kHz RIFF WAV clip.
    transcribeFn: *const fn (ctx: *anyopaque, gpa: Allocator, wav: []const u8, lang: []const u8) BackendError!SttResult,
    /// Runs Jev audio decision (`preset` = `"eou"` or `"barge_in"`) on a 16 kHz WAV tail.
    decideFn: *const fn (ctx: *anyopaque, gpa: Allocator, preset: []const u8, wav: []const u8) BackendError!DecideResult,
    /// Optional probe returning `true` if STT/TTS models are cold and must be warmed (`#77`).
    needsWarmFn: ?*const fn (ctx: *anyopaque) bool = null,
    /// Pre-warms TTS/STT models for `(voice, lang)`.
    warmFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, voice: []const u8, lang: []const u8) WarmOutcome = null,
    /// Optional full-duplex streaming TTS opener (return `null` to fall back to `streamTtsChunkFn`).
    openTtsStreamFn: ?*const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        voice: []const u8,
        lang: []const u8,
        speed: f32,
        style: ?splitter.VoiceStyle,
    ) ?TtsStream = null,
    /// Chunked TTS fallback streaming PCM16 24 kHz bytes for one cleaned text chunk.
    streamTtsChunkFn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        text: []const u8,
        voice: []const u8,
        lang: []const u8,
        speed: f32,
        style: ?splitter.VoiceStyle,
        cancel_flag: *const std.atomic.Value(bool),
        cb: PcmCallback,
    ) BackendError!void,
    /// Runs one LLM turn synchronously on the caller's worker thread, streaming events to `cb`.
    runTurnFn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        params: TurnParams,
        cancel_flag: *const std.atomic.Value(bool),
        detach_flag: *const std.atomic.Value(bool),
        cb: TurnCallback,
    ) BackendError!void,
    /// Cancels the active turn on the session (`POST /sessions/:id/cancel` or `d.cancelSession`).
    cancelTurnFn: *const fn (ctx: *anyopaque, gpa: Allocator) void,
    /// Records the UTF-8 byte boundary actually heard by the user (`PATCH /sessions/:id/heard`).
    recordHeardFn: *const fn (ctx: *anyopaque, gpa: Allocator, heard_bytes: usize) void,
    /// Optional pre-turn hook (e.g. desktop screenshot capture in `tau-assistant`), run in parallel with STT.
    prepareImagesFn: ?*const fn (ctx: *anyopaque, gpa: Allocator) ?[]u8 = null,
    /// Optional pre-turn text bundler (e.g. pending async-task notes in `tau-assistant`).
    bundleUserTextFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, user_text: []const u8) ?[]u8 = null,
};

/// Per-turn hop-by-hop latency breakdown emitted for benchmarking and structured logs.
pub const TurnMetrics = struct {
    eou_ms: u64 = 0,
    stt_ms: ?u64 = null,
    ttft_ms: ?u64 = null,
    first_chunk_ms: ?u64 = null,
    chunk0_bytes: usize = 0,
    tts_queue_wait_ms: ?u64 = null,
    tts_http_first_byte_ms: ?u64 = null,
    ttfa_ms: ?u64 = null,
    pcm_bytes: u64 = 0,
};

/// Events emitted from `VoiceSession` to its host (`tau-assistant` TUI or WebSocket).
pub const VoiceEvent = union(enum) {
    /// Models are being loaded into VRAM (`#77`).
    warming: void,
    /// Session is warmed and ready to accept voice (`#77`).
    ready: struct {
        voice: []const u8,
    },
    /// Lifecycle state transition (`idle`, `listening`, `transcribing`, `thinking`, `speaking`).
    state: State,
    /// Transcribed user utterance (and optional vocal mood metadata).
    heard: struct {
        text: []const u8,
        final: bool = true,
        voice_ms: u64 = 0,
        stt_ms: ?u64 = null,
        has_screen: bool = false,
        mood_label: []const u8 = "",
        mood_coarse: []const u8 = "",
        mood_confidence: f32 = 0.0,
        mood_active: bool = false,
        is_wakeup: bool = false,
    },
    /// A daemon `SessionRun` has started for this voice turn (`#77`).
    turn_started: struct {
        run_id: []const u8,
    },
    /// Style-tag-filtered assistant text delta (used by TUI; WS skips because `/run/events` carries it).
    assistant_delta: struct {
        text: []const u8,
    },
    /// Assistant reasoning delta (used by TUI).
    assistant_reasoning: struct {
        text: []const u8,
    },
    /// Assistant tool call notification (used by TUI).
    assistant_tool: struct {
        name: []const u8,
    },
    /// Token usage update from the LLM turn (used by TUI).
    assistant_usage: struct {
        prompt_tokens: u32 = 0,
        cached_tokens: u32 = 0,
    },
    /// Maps a speech audio offset (`at_ms`) to UTF-8 byte span `[from..to]` in the reply (`#77`).
    say: struct {
        from: usize,
        to: usize,
        at_ms: u64,
    },
    /// Active speech/turn was interrupted — host must drop unplayed audio immediately.
    cut: struct {
        heard_bytes: ?usize = null,
        played_ms: u64 = 0,
    },
    /// Jev EOU / barge-in / mood status diagnostic badge (used by TUI).
    jev_status: struct {
        text: []const u8,
        eou_holding: bool = false,
    },
    /// Per-turn latency snapshot emitted on milestones and at turn completion.
    metrics: TurnMetrics,
    /// Structured error event (`code` + human-readable `message`).
    @"error": struct {
        code: []const u8,
        message: []const u8,
    },
};

/// Output sink provided by the host of a `VoiceSession`.
pub const HostSink = struct {
    ctx: *anyopaque,
    /// Receives synthesized 24 kHz mono PCM16 speech frames. Return `false` to abort speech.
    onPcmFn: *const fn (ctx: *anyopaque, pcm_bytes: []const u8) bool,
    /// Receives structured lifecycle, transcript, highlight, cut, and error events.
    onEventFn: *const fn (ctx: *anyopaque, ev: VoiceEvent) void,
    /// Optional query for live playback position in milliseconds (e.g. `audio.Player.playedMs`).
    /// When `null`, `VoiceSession` uses the most recent value supplied via `setPlayedMs()`.
    playedMsFn: ?*const fn (ctx: *anyopaque) u64 = null,
    /// Optional notification that all TTS frames for the turn have been delivered (e.g. drain player).
    onSpeechDoneFn: ?*const fn (ctx: *anyopaque) void = null,
};

/// Configuration for a `VoiceSession`.
pub const Config = struct {
    voice: []const u8 = "amy",
    lang: []const u8 = "fr",
    speed: f32 = 1.0,
    thinking: []const u8 = "off",
    hands_free: bool = false,
    approvals: []const u8 = "deny",
    /// When `true`, `detachTransport()` stops speech without cancelling the underlying turn (`#77`).
    detach_on_disconnect: bool = false,
    /// When `true`, does not spawn the background hands-free poll thread (tests drive `tickHandsFree()`).
    manual_tick: bool = false,
};
