# `tau` — AI Agent Onboarding

> Operational and development reference for AI agents working with `tau`.
> Human docs: [docs/onboarding/README.md](onboarding/README.md).
> Architecture contracts & rules: [AGENTS.md](../AGENTS.md), [docs/SPEC.md](SPEC.md), [docs/STATE.md](STATE.md).

---

## 1. Environment & Constraints

- **Stack:** Pure-Zig (`0.17.1`, `build.zig.zon`), **single static binary** (`~1.1 MiB`, zero libc on Linux, zero external deps beyond `std`).
- **Four modes in one binary:** `tau daemon` (HTTP/1.1 + SSE over Unix socket or TCP), `tau` (stateless CLI), `tau chat` (streaming REPL), `tau voice` (full-duplex voice TUI).
- **Backend:** Built for [`../neutrino`](../../neutrino/docs/ai-onboarding.md) (`http://127.0.0.1:8081` default); degrades cleanly to any standard OpenAI-compatible HTTP endpoint.

---

## 2. Track A — Build & Operate `tau`

```sh
zig version                         # 0.17.1
zig build                           # Debug -> zig-out/bin/tau
zig build -Doptimize=ReleaseSafe    # stripped static release (~1.1 MiB)
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe
zig build check-targets             # x86_64-linux-none + aarch64-macos
```

### Daemon & CLI (`tau` never auto-starts the daemon)
```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:8081
# Or TCP:
./zig-out/bin/tau daemon --listen 127.0.0.1:7420 --neutrino http://127.0.0.1:8081
```

Scriptable workflow (all commands accept `--json`, `--socket`, `--host` / `TAU_HOST`):
```sh
tau health --json
tau tools --json
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" "Summarize build.zig"
tau send -s "$SID" --allowed-tools read "Propose a refactor plan"
tau send -s "$SID" --image screen.png "Describe the error"
tau distill -s "$SID" "Inspect logs and return root cause only"
tau fork -s "$SID" --name experiment
tau tree -s "$SID"
tau rollback -s "$SID" n2
tau compact -s "$SID"
```

Standalone (no daemon):
```sh
tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Hi"
```

Interactive: `tau chat`, `tau voice --hands-free --voice amy` (needs `pw-cat`/`pacat` on Linux or `sox` on macOS, plus `neutrino-serve` built with `voice-1m`).

### Live config (merged per turn: `~/.config/tau/` + `<cwd>/.tau/`)
- `tools/*.zon` — external executable tools (`.gpu_vram_mib` triggers automatic `neutrino` `/v1/vram/budget` handoff).
- `hooks.zon` — `.pre_tool` (`exit 0` allow / `exit 2` deny), `.post_tool`, `.on_compact`.
- `mcp.zon` — zero-dep JSON-RPC 2.0 MCP stdio servers.

---

## 3. Track B — Develop & Contribute

Read [AGENTS.md](../AGENTS.md) and [docs/SPEC.md](SPEC.md) before modifying code.

### 10-module layout (target `<= 800 L`, hard cap `<= 1,000 L` per file)
- `src/protocol/` — shared JSON wire types (`tau <-> tau daemon`) & helpers; zero business logic.
- `src/store/` — append-only JSONL session trees (`~/.local/share/tau/sessions/<id>.jsonl`) + atomic `<id>.refs.json`.
- `src/llm/` — streaming HTTP/1.1 + SSE client (`neutrino-serve` / OpenAI) + `MockClient`.
- `src/tools/` — 4 core primitives (`read`, `edit`, `bash`, `fork_distill`) + `.zon` loader + hooks.
- `src/mcp/` — JSON-RPC 2.0 MCP stdio client.
- `src/core/` — pure agent loop + `TaskManager` (no HTTP, no terminal).
- `src/daemon/` — multi-threaded HTTP/1.1 + SSE server + `client_tools` + `/v1/audio/*` relay.
- `src/tui/` — shared pure-Zig ANSI/input/transcript renderer (`chat` + `voice`).
- `src/voice/` — audio I/O, `StyleTagFilter`, `WordFeeder`, `hands_free` Jev-Tiny controller.
- `src/cli/` — stateless CLI (`args.zig`, `http.zig`, `render.zig`, `chat.zig`, `slash.zig`).

### Hard rules
1. Hooks: `git config core.hooksPath .githooks`.
2. Zero external deps (`std` only, no libc on Linux).
3. No silent KV invalidation: position-0 system prompt is immutable; enforce restrictions via `allowed_tools` / `tool_mode` in both `core` and `neutrino`.
4. Lint: `zig build lint` (`zlinter`) — **0 errors, 0 warnings** (`no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_global_vars`, custom `no_debug_print` & `no_sse_json_value`).
5. Allocator & daemon hygiene: per-request `ArenaAllocator`, **0 steady-state heap allocs** in `llm/sse.zig` / `tui/` / `voice/audio.zig`, reap/detach every worker thread, bound daemon caches, `std.Io.Condition` (no sleep-poll), `std.log.scoped(.<module>)` routed away from `stderr` in TUI.
6. Tests: deterministic `MockLlm` unit tests (`std.testing.allocator`) required for `core/`, `daemon/`, `store/`, `llm/`, `tui/`, `voice/`.

### Verification commands
```sh
zig build fmt && zig build lint && zig build test
zig build check-targets            # x86_64-linux-none + aarch64-macos
zig build qa                       # lint, doc_drift --strict, tests, cross-compile, <=1000L budget
zig build qa-full                  # + stripped ReleaseSafe binary
```
