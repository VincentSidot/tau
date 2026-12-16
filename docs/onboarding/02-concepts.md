# 02 — Architecture & Concepts

## 1. Single-Binary Kernel (`tau`) + Standalone Suite Apps (`apps/`)

`tau` separates **generic agent & AI primitives** from **vertical user products**:

### Core binary (`zig-out/bin/tau`)
- **`tau daemon`** — owns all mutable state and AI backend communication: JSONL session trees, active agent loops, background tasks, MCP stdio servers, and `neutrino-serve` gateways (`/complete`, `/v1/audio/*`, `/v1/images/*`, `/v1/vision/score`, `/sessions/:id/artifacts*`, `/capabilities`, `/vram`, `/llm/telemetry`).
- **`tau <cmd>`** — stateless CLI talking HTTP/1.1 + SSE over Unix socket or TCP (`--host` / `TAU_HOST`). Shell scripts, editors, `tmux`, and custom UIs share identical sessions.
- **`tau chat`** — streaming terminal REPL on `src/tui/`.

`--no-daemon` runs an ephemeral in-process session directly against `--neutrino <url>`.

### Standalone suite apps (`apps/`, built via `zig build apps`)
- **`tau-assistant`** (`apps/tau-assistant/`) — full-duplex voice & hands-free TUI (`188–229 ms` warm TTFA) built strictly on `tau daemon` + `src/tui/`.
- **`tau-imagine`** (`apps/tau-imagine/`) — multimodal Art-Director CLI & embedded Studio Web UI (`tau-imagine studio`) registering its 13 image/layout/audit/refinement tools via `client_tools` on `tau daemon` and consuming `/v1/images/*`, `/v1/vision/score`, `/complete`, and `/sessions/:id/artifacts*`.

Neither suite app ever imports `src/core/`, `src/daemon/`, `src/llm/`, `src/store/`, or talks to `neutrino-serve` directly.

---

## 2. Append-Only JSONL Session Trees

Stored under `~/.local/share/tau/sessions/`:
- **`<id>.jsonl`** — immutable nodes (`meta`, `system`, `user`, `assistant`, `tool`, `compact`, `heard`) linked by `parent`.
- **`<id>.refs.json`** — atomically replaced (`tmp + rename`) pointers: `head`, `pinned` (`n1`), `branches`, `client_tools`, `neutrino_ns`.

Operations:
- **`tau rollback -s <id> <node>`** — moves `head` without deleting history.
- **`tau fork -s <id> [--name <branch>]`** — new branch ref + `neutrino` `POST /v1/sessions/:sid/fork` (`< 1 ms` CoW).
- **`tau distill -s <id> "<task>"`** — *Read-Distill-Drop*: runs noisy exploration on a disposable CoW branch, commits only the summary to the parent branch, drops the child.
- **`tau compact -s <id>`** — summarizes context, rewinds to `pinned` (`n1`), evicts the old KV namespace (`DELETE /v1/cache/namespace/:ns`).

---

## 3. Zero Silent KV Invalidation

Position-0 `system` nodes (`n1`) are immutable. Tool restrictions (`--allowed-tools`, `--tool-mode`) never edit the system prompt — they are enforced both in `core` at tool-execution time and in `neutrino-serve`'s sampler mask (**0 invalidated KV tokens**).

---

## 4. Tools, Async Sub-Agents & `client_tools`

- **Built-in host primitives:** `read` (bounded, line-numbered, binary-safe), `edit` (exact match / create), `bash` (timeout + capped output with `/tmp/tau-out/...` spill), `fork_distill` (model-invoked CoW branch synthesis).
- **Async background sub-agents:** `delegate_async`, `task_status`, `message_task`, `cancel_task` with automatic main-session wakeup on completion.
- **Frontend `client_tools` (HTTP/1.1 + SSE, zero WebSocket):** declared at `POST /sessions` (pinned in position 0 for 100% KV prefix hit), dispatched as parallel `tool_call_request` SSE events with `: ping` / `POLLHUP` heartbeats, resolved via `POST /sessions/:id/tool_result` (supports multimodal `images` and `timeout_ms: 0`).
- **Stateless ephemeral 1-shot LLM/VLM (`POST /complete`):** lets suite apps run blind critics, refiner prompts, or classifiers without polluting any session.

---

## 5. `neutrino` Extensions & OpenAI Fallback

| `tau` Feature | `neutrino-serve` Extension | Effect |
|---|---|---|
| `--allowed-tools` / `--tool-mode` | Sampler mask | 0-token KV invalidation |
| `tau fork` / `tau distill` | `/v1/sessions/:id/fork` | `< 1 ms` CoW branch |
| `tau compact` & restart recovery | `cache_namespace` + `cache_policy: "pin"` + L3 disk cache | Fast reload & namespace eviction |
| `.gpu_vram_mib` custom tools | `POST /v1/vram/budget` | Automatic ~50 ms VRAM handoff & restore |
| `--reasoning auto` (`tau#11`) | `thinking_budget_tokens` + `include_entropy` | `0.02 ms` lexical router + soft `</think>` cap & escalation |
| `tau-assistant --hands-free` | `/v1/audio/{transcriptions,speech/stream,decide}` | Streaming TTS, exact `heard_bytes` barge-in, Jev-Tiny EOU & mood |
| `tau-imagine` | `/v1/capabilities`, `/v1/images/{generations,edits}`, `/v1/vision/score` | Dual-model image gen/edit, multi-seed batches, 1-pass `VQAScore` |

Against a plain OpenAI-compatible server, `tau` degrades cleanly to stateless chat completions.

---

**Next:** [03 — Builds & Customization](03-builds-and-customization.md)
