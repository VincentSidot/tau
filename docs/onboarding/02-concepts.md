# 02 — Architecture & Concepts

## 1. Headless Daemon + Stateless Clients

One `~1.1 MiB` static binary provides four entry points:
- **`tau daemon`** — owns all mutable state: JSONL session trees, active agent loops, background tasks, MCP stdio servers, and `neutrino-serve` coordination.
- **`tau <cmd>`** — stateless CLI talking HTTP/1.1 + SSE over Unix socket or TCP (`--host` / `TAU_HOST`). Shell scripts, editors, `tmux`, and custom UIs share identical sessions.
- **`tau chat`** — streaming terminal REPL on `src/tui/`.
- **`tau voice`** — full-duplex voice TUI (`188–229 ms` warm TTFA) on `src/tui/` + `neutrino-serve` audio endpoints.

`--no-daemon` runs an ephemeral in-process session directly against `--neutrino <url>`.

---

## 2. Append-Only JSONL Session Trees

Stored under `~/.local/share/tau/sessions/`:
- **`<id>.jsonl`** — immutable nodes (`meta`, `system`, `user`, `assistant`, `tool`, `compact`) linked by `parent`.
- **`<id>.refs.json`** — atomically replaced (`tmp + rename`) pointers: `head`, `pinned` (`n1`), `branches`, `neutrino_sessions`.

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

- **4 built-in primitives:** `read` (bounded, line-numbered, binary-safe), `edit` (exact match / create), `bash` (timeout + capped output with `/tmp/tau-out/...` spill), `fork_distill` (model-invoked CoW branch synthesis).
- **Async background sub-agents:** `delegate_async`, `task_status`, `cancel_task` with automatic main-session wakeup on completion.
- **Frontend `client_tools` (HTTP/1.1 + SSE, zero WebSocket):** declared at `POST /sessions` (pinned in position 0 for 100% KV prefix hit), dispatched as parallel `tool_call_request` SSE events with `: ping` / `POLLHUP` heartbeats, resolved via `POST /sessions/:id/tool_result` (supports multimodal `images`).

---

## 5. `neutrino` Extensions & OpenAI Fallback

Capabilities are probed via `GET /health`:

| `tau` Feature | `neutrino-serve` Extension | Effect |
|---|---|---|
| `--allowed-tools` / `--tool-mode` | Sampler mask | 0-token KV invalidation |
| `tau fork` / `tau distill` | `/v1/sessions/:id/fork` | `< 1 ms` CoW branch |
| `tau compact` & restart recovery | `cache_namespace` + `cache_policy: "pin"` + L3 disk cache | Fast reload & namespace eviction |
| `.gpu_vram_mib` custom tools | `POST /v1/vram/budget` | Automatic ~50 ms VRAM handoff & restore |
| `tau voice --hands-free` | `/v1/audio/{transcriptions,speech/stream,decide}` | Streaming TTS, exact `heard_bytes` barge-in, Jev-Tiny EOU & mood |

Against a plain OpenAI-compatible server, `tau` degrades cleanly to stateless chat completions.

---

**Next:** [03 — Builds & Customization](03-builds-and-customization.md)
