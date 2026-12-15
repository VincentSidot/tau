---
id: 10
title: Voice streaming FR liaisons, speech sanitizer & anti-click VAD
status: CLOSED
priority: high
area: voice
target: voice-polish
created: 2026-12-15
---

## Description

Polish `tau voice` alongside `neutrino#109` before evaluating next-gen TTS models:

1. **Liaison-aware `WordFeeder.findWordBatchBoundary`** (`src/voice/splitter.zig`): defer micro-clause splits by 1 word when the trailing token is a French liaison/proclitic word (`les`, `des`, `un`, `en`, `dans`, `très`, `est`, `on`, `nous`, `vous`, `aux`, `mon/ton/son`, etc.) so `espeak-ng` preserves French liaisons across chunks.
2. **Richer `cleanForSpeech`** (`src/voice/splitter.zig`): strip fenced code blocks (`` ```...``` ``), collapse Markdown links `[label](https://...)` to `label`, and omit bare `http(s)://` URLs so TTS never spells URLs or code syntax aloud.
3. **Anti-click/hiss VAD guard** (`src/voice/audio.zig`): add a voice-band high-frequency roll-off (1-pole LPF + HPF bandpass) and zero-crossing-rate (ZCR) ceiling inside `ContinuousRing.pushFrame` (0 allocations) so keyboard clicks and sharp breath/hiss spikes do not false-trigger hands-free VAD.

## Exit Criteria
- Unit tests cover FR liaison deferral, Markdown link/code/URL stripping, and ZCR/bandpass click rejection.
- `zig build lint` passes with 0 errors / 0 warnings, `zig build test` passes, and `python3 tools/qa.py --fast` passes.
