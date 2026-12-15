---
id: 3
title: Architecture & test hygiene: centralize JSON escaping, split voice/chat/core monoliths, ring TTS queue & close 0-test gaps
status: CLOSED
priority: medium
area: refactor
target: maintainability
created: 2026-12-15
---

## Description

Clean up structural debt accumulated during rapid post-M4 iteration (`tau chat`, `tau voice`, `client_tools`, `delegate_async`) so modules stay close to `tau`'s modularity goals:

1. **Deduplicate JSON escaping (`6` copies)**
   - `jsonEscape` / `appendJson` helpers are duplicated across `src/cli/http.zig`, `src/daemon/routes.zig`, `src/llm/sse.zig`, `src/store/root.zig`, `src/voice/root.zig`, and `src/voice/screen.zig` → consolidate into `src/protocol/root.zig`.

2. **Split the 3 largest monolithic functions / files**
   - `src/voice/root.zig` (`1,904 L`, `turnWorkerMain` = `528 L`, `ttsWorkerMain` = `196 L`) → split into `src/voice/turn.zig` and `src/voice/tts_worker.zig`; replace `tts_queue.orderedRemove(0)` (`L1209`) with a small ring FIFO.
   - `src/cli/chat.zig` (`1,211 L`, `handleSlash` = `299 L`) → extract slash-command handlers into `src/cli/slash.zig`.
   - `src/core/root.zig` (`1,490 L`, `runTurnWithClientBridge` = `264 L`) → extract ephemeral/background exploration helpers cleanly.

3. **Close unit-test gaps on 0-test host modules**
   - Add deterministic unit tests (`std.testing.allocator`, mock HTTP/LLM) for:
     - `src/daemon/routes.zig` (`1,163 L`, `0` tests)
     - `src/cli/http.zig` (`663 L`, `0` tests)
     - `src/daemon/client_tools.zig` (`362 L`, `0` tests)

## Exit Criteria
- Single shared JSON-escape helper in `src/protocol/root.zig`; `0` duplicate copies.
- No file exceeds `~1,000` lines; `turnWorkerMain` and `handleSlash` decomposed cleanly.
- `daemon/routes.zig`, `daemon/client_tools.zig`, and `cli/http.zig` have deterministic leak-checked unit tests passing under `zig build test` and `zig build lint` (`0` warnings).

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed (CLOSED): Centralized RFC 8259 JSON string escaping (`protocol.appendJsonString`) in `src/protocol/root.zig` with unit tests, extracted `src/llm/mock.zig`, `src/core/explore.zig` + `src/core/tests.zig`, `src/cli/slash.zig`, `src/daemon/audio_routes.zig`, and split `src/voice/root.zig` (`2,277 L` -> `~1,006 L`) into `tts_worker.zig` (with O(1) `TtsQueue` ring FIFO replacing `orderedRemove(0)`), `turn.zig`, `hands_free.zig`, and `headless.zig`. Closed 0-test gaps with deterministic leak-checked unit tests for `daemon/routes.zig`, `daemon/client_tools.zig`, and `cli/http.zig` (added `http` test target to `build.zig`).
