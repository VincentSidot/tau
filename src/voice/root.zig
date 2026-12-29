//! Shared host-agnostic voice conversation module (`src/voice/`, `#76`, `#77`).
//!
//! Contains zero terminal, PipeWire, HTTP client, or daemon-route dependencies.
//! Used by `src/daemon/voice_ws.zig` (`GET /sessions/:id/voice` WebSocket endpoint)
//! and `src/devices/` / `src/cli/dictation.zig` (shared PCM16 WAV encoding).

/// Pure offline voice DSP & RIFF WAV encoding.
pub const dsp = @import("dsp.zig");
/// Post-TTS robotic audio effect processor (`#126`).
pub const robot = @import("robot.zig");
/// Adaptive RMS VAD, 30 s continuous ring buffer, and push-to-talk PCM accumulator.
pub const vad = @import("vad.zig");
/// Streaming word/clause splitter, speech sanitizer, style tag filter, and `HeardMapper`.
pub const splitter = @import("splitter.zig");
/// Canonical built-in TTS voices, persona, and reasoning levels.
pub const voices = @import("voices.zig");
/// Abstract `Backend` and `HostSink` vtables, states, and event types.
pub const backend = @import("backend.zig");
/// O(1) circular ring FIFO queue for chunked TTS jobs.
pub const tts_queue = @import("tts_queue.zig");
/// Full-duplex hands-free semantic EOU & smart barge-in controller.
pub const hands_free = @import("hands_free.zig");
/// Per-language stop and backchannel cue word lists for smart barge-in (`#81`).
pub const barge_words = @import("barge_words.zig");
/// Voice turn orchestration worker and live streaming TTS bridge.
pub const turn = @import("turn.zig");
/// Core stateful voice conversation controller (`VoiceSession`).
pub const session = @import("session.zig");

/// High-level conversation lifecycle state.
pub const State = backend.State;
/// Host-agnostic voice conversation engine.
pub const VoiceSession = session.VoiceSession;
/// Backend vtable for STT, Jev decisions, TTS, and LLM turns.
pub const Backend = backend.Backend;
/// Host output sink vtable for 24 kHz PCM frames and lifecycle events.
pub const HostSink = backend.HostSink;
/// Events emitted from `VoiceSession` to its host.
pub const VoiceEvent = backend.VoiceEvent;
/// Configuration for `VoiceSession`.
pub const Config = backend.Config;

test {
    _ = dsp;
    _ = robot;
    _ = vad;
    _ = splitter;
    _ = voices;
    _ = barge_words;
    _ = tts_queue;
    _ = @import("session_test.zig");
}
