//! What the machine of the person has and a client uses: the microphone, the loudspeaker, the screen.
//!
//! Shared by `tau chat` and `tau-assistant`. Knows no terminal, no daemon and no conversation.

/// Capture and playback through the small programs of the system.
pub const audio = @import("audio.zig");
/// Plays a voice as it comes and knows how much of it was heard.
pub const voice_out = @import("voice_out.zig");
/// Takes a picture of the screen, when the person asked for it.
pub const screen = @import("screen.zig");

test {
    _ = audio;
    _ = screen;
    _ = voice_out;
}
