//! Shared pure-Zig, `std.Io` async-ready, `comptime`-driven TUI library (`src/tui/`)
//! powering `tau chat` and standalone suite apps (`apps/tau-assistant`).

/// Packed 128-bit TrueColor style primitives, `comptime` SGR/markup compiler, and themes.
pub const style = @import("style.zig");
/// Zero-dependency `comptime`-verified Unicode display width and grapheme cluster engine.
pub const unicode = @import("unicode.zig");
/// Zero-allocation incremental VT / Kitty CSI-u / UTF-8 / Paste / SGR Mouse / APC input parser.
pub const input = @import("input.zig");
/// Kitty Graphics Protocol (`APC G`), PNG `IHDR` metadata, LRU cache, scroll crop, and half-block fallback.
pub const graphics = @import("graphics.zig");
/// Portable `std.Io` clipboard reader (PNG image + UTF-8 text, mockable provider).
pub const clipboard = @import("clipboard.zig");
/// Double-buffered 128-bit cell grid, clipped `Surface`, and `DEC 2026` diff renderer.
pub const buffer = @import("buffer.zig");
/// Portable `std.Io`-native raw terminal backend (`SIGWINCH` self-pipe, `TermCaps`, `OSC 52`).
pub const term = @import("term.zig");
/// Gives the terminal back after a kill, a crash or a panic (`SIGTERM`, `SIGHUP`, `SIGSEGV`…).
pub const guard = @import("guard.zig");
/// Zero-allocation 2-pass widget-driven intrinsic layout engine with `comptime` named slots.
pub const layout = @import("layout.zig");
/// Small flat drawings, their PNG, and the cache of those the terminal already has.
pub const bitmap = @import("bitmap.zig");
/// `comptime` keybinding DSL with conflict checking and auto-generated legends.
pub const keymap = @import("keymap.zig");
/// `std.Io`-native async-ready `App(Model)` runtime and headless `TestHarness(Model)`.
pub const app = @import("app.zig");
/// Composable zero-vtable widget suite (`Editor`, `ScrollView`, `Markdown`, `SelectList`, `ImageView`, `Bars`).
pub const widgets = @import("widgets/root.zig");
/// Reusable ANSI string constants & helpers (used by non-TTY CLI output).
pub const ansi = @import("ansi.zig");

test {
    _ = style;
    _ = unicode;
    _ = input;
    _ = graphics;
    _ = clipboard;
    _ = buffer;
    _ = term;
    _ = guard;
    _ = layout;
    _ = bitmap;
    _ = keymap;
    _ = app;
    _ = widgets;
    _ = ansi;
    _ = @import("qa_test.zig");
}
