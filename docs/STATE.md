# State of `tau`

Current milestone: **M1 — Boucle agent V0** (2026-12-13).

## Implemented
- Single static pure-Zig (`0.17.1`, no libc) binary `tau` (`730 KiB` stripped ELF in `zig-out/bin/tau`).
- `src/store/`: append-only JSONL session trees (`<id>.jsonl`) + atomic `<id>.refs.json` pointers (`createSession`, `appendNode`, `linearizeHead`, `rollback`, `listSessions`, `deleteSession`).
- `src/tools/`: built-in `read`, `edit`, and `bash` tools (bounded 32 KiB output, binary guard, exact single-match edit, shell timeout) + OpenAI function schemas.
- `src/llm/`: streaming HTTP/1.1 + SSE client (`src/llm/sse.zig` + `HttpClient`, supporting chunked transfer, `reasoning_content`, streamed `tool_calls`, `usage`, `timings.cached_tokens`, and `neutrino` `tool_mode`/`allowed_tools`/`cache_namespace`) + deterministic `MockClient`.
- `src/core/`: pure multi-step agent loop (`Engine.runTurn`) emitting `TurnEvent`s, unit-tested end-to-end with `MockClient` (`edit` -> `read` -> reply).
- `src/daemon/`: multi-threaded HTTP/1.1 + SSE server over Unix socket or TCP (`/health`, `/tools`, `/sessions`, `/sessions/:id`, `/sessions/:id/turns`, `/sessions/:id/rollback`, `/sessions/:id/cancel`).
- `src/cli/`: scriptable stateless CLI (`daemon`, `health`, `tools`, `new`, `ls`, `send` with piped stdin & `--tool-mode`/`--allowed-tools`/`--reasoning`/`--json`, `tree`, `rollback`, `cancel`, `rm`).
- `zlinter`: 0 errors, 0 warnings.

## Next
- **M2 — Arbre & zéro-invalidation**: `tau fork` / `tau distill` (plus `fork_distill` tool & `--image`) backed by `neutrino /v1/sessions` + live GPU end-to-end test against `neutrino-serve`.
