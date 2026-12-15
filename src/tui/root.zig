//! Shared pure-Zig terminal UI library (`src/tui/`) used by `tau voice` and `tau chat`.

/// Portable raw-mode `termios` guard, `IOCGWINSZ` sizing, and Kitty/legacy key decoder.
pub const term = @import("term.zig");
/// Single source of truth for ANSI styling, box rules, VU meters, and word wrapping.
pub const ansi = @import("ansi.zig");
/// Shared `TranscriptItem` model and zero-steady-state-allocation `TuiRenderer`.
pub const transcript = @import("transcript.zig");

test {
    _ = term;
    _ = ansi;
    _ = transcript;
    _ = @import("qa_test.zig");
}
