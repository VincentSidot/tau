//! What the machine of the person has and a client uses: the microphone and the loudspeaker.
//!
//! Shared by `tau chat` and `tau-assistant`. Knows no terminal, no daemon and no conversation.

/// Capture and playback through the small programs of the system.
pub const audio = @import("audio.zig");
/// Plays a voice as it comes and knows how much of it was heard.
pub const voice_out = @import("voice_out.zig");

test {
    _ = audio;
    _ = voice_out;
}
