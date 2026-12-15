---
id: 4
title: Extract shared pure-Zig TUI library (src/tui/) unifying tau voice and tau chat rendering, input & zero-alloc viewport
status: CLOSED
priority: medium
area: tui
target: maintainability
depends: 2
created: 2026-12-15
---

## Description

Centralize terminal UI primitives, ANSI styling, transcript rendering, and keyboard/input handling currently split between `src/voice/tui.zig` (`608 L`, full-screen raw-mode TUI) and `src/cli/chat.zig` (`1,210 L`, streaming ANSI REPL with duplicate escape constants and formatting) into a single zero-dependency module **`src/tui/`** shared by both `tau voice` and `tau chat`.

### Proposed Module Layout (`src/tui/`)
1. **`src/tui/term.zig`**:
   - Portable raw-mode `termios` RAII guard (Linux syscalls / macOS `std.c`, zero libc deps), `terminalSize()` (`IOCGWINSZ`), `writeStdoutAll`, and generic Kitty keyboard + legacy escape decoder (`Key` primitives: printable char, `space` press/release/legacy, arrows, `Ctrl+C`, `Enter`, `Backspace`, etc. — decoupling key decoding from `voice`-specific `KeyEvent` bindings).
2. **`src/tui/ansi.zig`**:
   - Single source of truth for ANSI styles/colors, box borders, UTF-8-aware word wrapping (`appendWrappedStyled`), VU meter bar, and reusable inline badges (`mood`, `screen`, `async tasks`, `heard_bytes` cut marker, `stt`/`ttft`/`ttfa` timing lines).
3. **`src/tui/transcript.zig`**:
   - Shared `TranscriptItem` model (user/assistant/system, streaming `text`/`thoughts`/`tools_note`, optional voice metadata) and persistent **`TuiRenderer`** using a reusable `ArenaAllocator` (`.reset(.retain_capacity)` per frame) + reused `out: ArrayList(u8)` (`.clearRetainingCapacity()`) + dirty version flag (**0 steady-state heap allocations per frame**, delivering the `#2` fix in one place for both frontends).
4. **`src/tui/root.zig`** (+ optional `src/tui/input.zig`):
   - Public facade re-exporting `term`, `ansi`, `transcript`, and shared interactive input helpers so `tau voice` and `tau chat` consume one consistent TUI API (and can eventually share hybrid voice+text input in the same UI).

### Exit Criteria
- `src/voice/tui.zig` retired (voice-specific keymap & status header sit as thin adapters over `src/tui/`).
- `src/cli/chat.zig` drops duplicate ANSI constants and reuses `src/tui/ansi.zig` & `src/tui/transcript.zig` formatting/wrapping helpers.
- Counting-allocator unit test verifies `TuiRenderer.renderFrame` performs `0` steady-state heap allocations after warmup.
- `zig build test` (with `std.testing.allocator`) and `zig build lint` (`0` errors, `0` warnings) pass on Linux & macOS cross-build.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed (CLOSED): Extracted shared zero-dependency `src/tui/` (`term.zig`, `ansi.zig`, `transcript.zig`, `root.zig`) with portable raw-mode `termios`, generic Kitty/legacy key decoder, unified ANSI styles/wrapping/VU helpers, and persistent zero-steady-state-allocation `TuiRenderer` (verified by `CountingAllocator` unit test with 0 allocs across 40 post-warmup frames). Retired `src/voice/tui.zig` into thin adapter `src/voice/ui.zig`, updated `src/cli/chat.zig` to reuse `tui.ansi`, and verified Linux + `aarch64-macos` builds, tests, and `zlinter` (`0` issues).
