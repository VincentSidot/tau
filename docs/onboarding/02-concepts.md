# 02 — Core Concepts

`tau` is intentionally small and composable. Understanding five core ideas explains almost everything about how it behaves.

---

## 1. One Static Binary, Headless Daemon + Stateless CLI

`tau` compiles to a single `~1.1 MiB` pure-Zig static binary (no libc on Linux, no runtime dependencies) that plays four roles:
- **`tau daemon`** — holds all state: session trees on disk, active agent loops, background tasks, MCP servers, and HTTP/SSE coordination with `neutrino-serve`.
- **`tau <cmd>`** — a completely stateless scriptable CLI speaking HTTP/1.1 + SSE over a Unix socket (`$XDG_RUNTIME_DIR/tau/taud.sock`) or TCP (`--host` / `TAU_HOST`). Because it is stateless, shell scripts, `tmux`, editors, and custom UIs all share the exact same sessions.
- **`tau chat`** — an interactive streaming terminal REPL built on `src/tui/`.
- **`tau voice`** — a full-duplex voice TUI (`188–229 ms` warm TTFA) built on the same `src/tui/` renderer and `neutrino-serve`'s native audio endpoints.

For quick one-off invocations without starting a daemon, pass `--no-daemon` to run an ephemeral in-process session directly against `--neutrino <url>`.

---

## 2. Append-Only JSONL Session Trees (`fork`, `distill`, `compact`, `rollback`)

Sessions are plain files you can inspect with `cat` or `jq` in `~/.local/share/tau/sessions/`:
- **`<id>.jsonl`** — append-only tree of immutable nodes (`meta`, `system`, `user`, `assistant`, `tool`, `compact`), each pointing to its `parent` node ID.
- **`<id>.refs.json`** — tiny atomically-replaced file (`tmp + rename`) holding mutable pointers: `head`, `pinned` (usually `n1`, the immutable system prompt), `branches`, and `neutrino_sessions`.

This tree design gives you Git-like context control with zero history loss:
- **`tau rollback -s <id> <node>`** — moves `head` back to an earlier node; old branches stay intact.
- **`tau fork -s <id> [--name <branch>]`** — creates a new branch pointer and calls `neutrino`'s `POST /v1/sessions/:sid/fork` (`< 1 ms` Copy-on-Write KV fork).
- **`tau distill -s <id> "<task>"`** — *Read-Distill-Drop*: runs a noisy exploration (big logs, screenshots, greps) on a disposable CoW branch, injects only the concise summary back into the parent branch, and drops the child branch.
- **`tau compact -s <id>`** — *Surgical compaction*: summarizes the conversation, rewinds to the `pinned` system node (`n1`), and evicts the old KV cache namespace (`DELETE /v1/cache/namespace/:ns`).

---

## 3. Zero Silent KV Invalidation

Rewriting the system prompt invalidates the entire KV cache and forces a costly re-prefill. `tau` avoids this by construction:
- The position-0 `system` node (`n1`) is **immutable** for the lifetime of a session.
- Switching modes (for example read-only planning with `--allowed-tools read` or `--tool-mode none`) never edits the system prompt. Instead, `tau` enforces the restriction both in `core` at tool-execution time **and** in `neutrino-serve`'s sampler mask — yielding **0 invalidated KV tokens**.

---

## 4. Tools, Async Sub-Agents & `client_tools`

### The 4 built-in core primitives
Always available without configuration:
1. **`read`** — bounded file reader with line numbers and binary detection.
2. **`edit`** — exact string replacement (fails on missing or ambiguous matches) or file creation.
3. **`bash`** — shell execution with timeout and bounded output capture (oversized output is saved to `/tmp/tau-out/...`).
4. **`fork_distill`** — lets the model itself spawn a disposable CoW branch for noisy sub-tasks and keep only the clean summary.

### Background sub-agents (`delegate_async`)
The model can delegate long-running work asynchronously (`delegate_async`, `task_status`, `cancel_task`). When a background task finishes, `tau daemon` automatically wakes up the main session with the grounded result.

### Frontend `client_tools` (HTTP/1.1 + SSE, zero WebSocket)
External frontends (Web UIs, desktop apps, game emulators, voice frontends) can declare their own tools at `POST /sessions` (`client_tools`). Because schemas are pinned at session creation, KV prefix hits stay at 100%. When the model invokes a `client_tool`, the daemon emits SSE `tool_call_request` events and waits for `POST /sessions/:id/tool_result` (including multimodal `images`).

---

## 5. `neutrino` Superpowers & OpenAI Fallback

When pointed at `neutrino-serve`, `tau` automatically detects and uses its native extensions via `GET /health`:

| `tau` Feature | `neutrino-serve` Mechanism | Practical Benefit |
|---|---|---|
| `--allowed-tools` / `--tool-mode` | Sampler mask (`allowed_tools`, `tool_mode`) | 0-token KV invalidation even at 200k+ ctx |
| `tau fork` / `tau distill` | `/v1/sessions/:id/fork` | `< 1 ms` CoW branch |
| `tau compact` & restart recovery | `cache_namespace` + `cache_policy: "pin"` + L3 disk cache | Fast reload & clean namespace eviction |
| Custom GPU tools (`.gpu_vram_mib`) | `POST /v1/vram/budget` | Automatic ~50 ms VRAM handoff & restore |
| `tau voice --hands-free` | `/v1/audio/{transcriptions,speech/stream,decide}` | `188–229 ms` warm TTFA, exact `heard_bytes` barge-in, Jev-Tiny EOU & mood |

If `tau` points at a standard OpenAI-compatible server without these extensions, it degrades cleanly to standard stateless OpenAI chat completions.

---

**Next:** [03 — Builds & Customization](03-builds-and-customization.md)
