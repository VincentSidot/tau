---
id: 7
title: Voice expressive style tags & spoken-form prompt rules (VoXtream3 multi-style TTS + Jev-Tiny mood loop)
status: CLOSED
priority: low
area: voice
target: voice-ux
created: 2026-12-15
closed: 2026-12-15
---

## Description

Wire `tau voice` to the VoXtream3 diction & multi-style emotion improvements in `neutrino` (`neutrino#104`, `neutrino#105`) so Qwen4 can dynamically modulate its spoken tone per sentence and avoid raw syntax that degrades TTS diction.

### Scope
1. **Inline sentence style tag parsing in `tau voice` TTS splitter**:
   - Support lightweight optional leading tags emitted by Qwen4 on a sentence or turn: `[neutral]`, `[warm]`, `[excited]`, `[calm]`, `[serious]`.
   - Strip the tag cleanly before sending text to TTS (and before displaying spoken text in the TUI, or show it as a subtle dim badge), and forward `style` (plus optional `speaking_rate` override) in the `/v1/audio/speech` payload to `neutrino-serve`.
   - Ensure the tag is never read aloud even if streaming chunks split mid-tag (buffer while a leading `[` is open up to ~12 bytes before flushing).
2. **Close the `Jev-Tiny` mood → response style loop**:
   - `tau voice` already receives `Jev-Tiny` user mood (`frustrated`, `worried_down`, `positive`, etc.) from STT/decide.
   - Include concise style-adaptation guidance in the voice system prompt (e.g. respond `[calm]` when user sounds frustrated/stressed, `[warm]`/`[excited]` on positive momentum, `[serious]` on concise technical diagnostics) while keeping natural variation.
3. **Spoken-form voice system prompt rules (complementary to `neutrino#104`)**:
   - Instruct the fast voice model (`thinking=off`) to write numbers, units, and technical symbols in natural spoken French when speaking aloud (e.g. avoiding raw file paths, code blocks, arrows `->`, or dense markdown), and to use crisp expressive punctuation (`!`, `?`, `…`, `—`) for natural prosodic cadence.

### Dependencies
- Backend multi-style `.vxp` cache & `style`/`speaking_rate` API: `neutrino#105` (and diction/code-switching in `neutrino#104`).

### Acceptance criteria
- Unit tests for streaming tag parser (complete tag, split across SSE deltas `[ca` + `lm]`, unknown bracketed text preserved verbatim, zero extra heap allocations on steady-state chunks).
- Verified end-to-end with `neutrino-serve` `/v1/audio/speech` accepting `style` and falling back cleanly when a style `.vxp` is absent.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed: Added zero-allocation streaming `StyleTagFilter` + `VoiceStyle` (`neutral`, `warm`, `excited`, `calm`, `serious`) in `src/voice/splitter.zig` (buffers unclosed `[` up to 12 bytes across SSE deltas, strips known tags cleanly before TUI display & TTS while keeping unknown `[foo]` verbatim and `heard_bytes` 1:1 aligned), forwarded `style` in `TtsStreamClient.open` (`/v1/audio/speech/stream?style=...`, automatically reopening on mid-turn style shifts to hit VoXtream3's 6-slot LRU cache) and chunked `/v1/audio/speech` JSON fallback, and updated `default_voice_persona` with `Jev-Tiny` mood -> style mapping and French spoken-form rules. Verified via unit tests + `zig build lint` (0 warnings) + `tools/qa.py --fast`.
