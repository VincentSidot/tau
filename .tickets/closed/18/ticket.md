---
id: 18
title: Pure-Zig comptime TUI library (std.Io async-ready, 2-pass intrinsic layout, Kitty graphics) & migration of tau chat + tau-assistant
status: CLOSED
priority: high
area: tui
target: tui-v2
created: 2026-12-18
---

## Description

Build a zero-dependency, pure-Zig (`0.17.1`), `std.Io` async-ready TUI library under `src/tui/` that leverages `comptime` aggressively and unifies all interactive terminal frontends in `tau` (`tau chat` + `apps/tau-assistant`).

### Architecture
- **Core (`src/tui/`)**:
  - `style.zig` — 128-bit TrueColor inline style/color primitives, `comptime` SGR & markup compiler, adaptive themes (`truecolor`/`256`/`16`/`mono`).
  - `unicode.zig` — `comptime`-verified East Asian Width / combining / ZWJ grapheme engine (zero libc `wcwidth`).
  - `input.zig` — incremental VT / Kitty CSI-u (press/repeat/release + mods) / UTF-8 / Bracketed Paste / SGR Mouse / Focus / APC / DA1 state machine.
  - `graphics.zig` — Kitty Graphics Protocol (`a=q`/`a=t`/`a=p`/`a=d`, PNG `IHDR` sizing, chunked base64/file upload, LRU cache, smooth scroll cropping, half-block `▀` fallback).
  - `buffer.zig` — 128-bit `Cell`, per-frame `GraphemePool`, `Placement` tracking, clipped `Surface`, double-buffered `Screen` with minimal diff + `DEC 2026` synchronized output under `swapCancelProtection(.blocked)`.
  - `term.zig` — portable raw mode (`VMIN=1`), `TermCaps` probe, `SIGWINCH` self-pipe (`std.Io`-native), `IOCGWINSZ` pixel dims, `OSC 52`.
  - `layout.zig` — 2-pass widget-driven intrinsic sizing (`SizeLimits -> SizeHint`), priority shrinkage/collapse, `AdaptiveSplit`, `comptime` named-slot solver.
  - `keymap.zig` — `comptime` keybinding DSL with compile-time conflict detection, Kitty press/release support, and auto-generated legend.
  - `app.zig` — `App(Model)` native on `std.Io` (`Group` + `Queue` coalescing + `Future.cancel`) and headless `TestHarness(Model)`.
- **Widgets (`src/tui/widgets/`)**: `verifyWidget` / `FocusGroup` / `Border` / `Modal` / `Toast`, `Editor`, `ScrollView`, `Markdown`, `SelectList`, `ImageView`, `Bars` (`StatusBar`, adaptive `StackedBar`, `VuMeter`, `Spinner`).
- **Frontend Migrations**:
  - `src/cli/chat.zig` -> full raw-mode TUI on `tui.App(ChatModel)` (non-blocking `io.concurrent` SSE turns, `Future.cancel(io)`, multiline editor, `/` & `@` autocomplete, streaming Markdown, collapsible thoughts/tools, Kitty image previews, non-TTY fallback).
  - `apps/tau-assistant/` -> migrate onto `tui.App(AssistantModel)`, move voice-specific transcript fields out of `src/tui/`, remove legacy `src/tui/transcript.zig`, and eliminate the file-size ratchet on `apps/tau-assistant/src/root.zig`.

### Exit Criteria
- All tests run mock-only (no live `neutrino` required) with `std.testing.allocator` + `std.testing.io` and `FailingAllocator` zero-steady-state-allocation proofs.
- `zig build qa` passes with 0 errors and 0 warnings (lint, ticket check, doc_drift, tests, Linux+macOS cross-compile, `<= 1000 L` file budget with zero ratchets).

## Log

- 2026-12-18 created (OPEN)
- 2026-12-18 OPEN -> IN_PROGRESS: Architecture approved; starting Phase 1 (mock-only tests)
- 2026-12-18 note: Phases 1-4 implemented & verified mock-only (src/tui engine + widgets, tau chat raw TUI, apps/tau-assistant migrated, legacy transcript.zig removed, zero file-size ratchets)
- 2026-12-18 note: Added generic src/tui clipboard (std.Io), Editor inline chips ([Image #N], [Pasted text #N +Kchars]) with Ctrl+V, mouse hover (?1003h) & cursor AttachmentPopover, inline feed images, and upgraded Markdown (tables, checkboxes, links, strike, syntax tinting)
- 2026-12-18 note: Added pure-Zig 2D Unicode TeX math engine (src/tui/widgets/math.zig + math_symbols.zig), wired inline/display math into markdown.zig, added fuzzing in qa_test.zig and streaming snapshot test in chat_tui_test.zig
- 2026-12-18 note: Implemented Option C hybrid math-to-PNG engine (pure-Zig anti-aliased vector math_font.zig + math_pixel.zig + optional typst/latex+dvipng upgrade & LRU cache in math_png.zig) + 3-layer copy/paste (z=1 hidden LaTeX, hover [LaTeX]/[PNG]/[Unicode] + double-click + OSC 52/PNG clipboard write, Alt+M cycle), verified with mock-only E2E + fuzz tests
- 2026-12-18 note: Fixed AZERTY/Kitty CSI-u Shift+: -> '/' & PUA modifier filtering (flags 31), added live model/ctx/tok-s/agents bottom StatusBar, and added /usage centered UsageModal popup with cumulative token/cache-miss stats & dynamic VRAM/RAM StackedBars
- 2026-12-18 note: Added live agent phase (IDLE/THINKING/GENERATING/TOOL CALL) + 4KiB live_trace streaming in daemon/TaskManager + POST /tasks/:id/message steer route + LiveAgentStrip ticker + Alt+A / /agents adaptive AgentInspector (side-by-side >=116 cols, stacked above main chat <116 cols, zoom, steer, cancel); created ticket #19 for tau watch
- 2026-12-28 note: Shipped in e1929ac and 713aa22 (pure-Zig comptime TUI v2 + tau chat & tau-assistant migration).
- 2026-12-28 IN_PROGRESS -> CLOSED

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
