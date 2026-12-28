# `tau` — AI Agent Onboarding

> Operational and development reference for AI agents working with `tau`.
> Human docs: [docs/onboarding/README.md](onboarding/README.md).
> Architecture contracts & rules: [AGENTS.md](../AGENTS.md), [docs/SPEC.md](SPEC.md), [docs/STATE.md](STATE.md).

---

## 1. Environment & Constraints

- **Stack:** Pure-Zig (`0.17.1`, `build.zig.zon`), **single static binary** `tau` (zero libc on Linux, zero external deps beyond `std`) + standalone vertical suite binaries in `apps/` (`tau-assistant`, `tau-imagine`).
- **Clear separation (`src/` never imports `apps/*`):**
  - `tau` owns `tau daemon`, stateless scriptable CLI (`tau`), and `tau chat` — plus all generic AI & session primitives (`/sessions/*`, `client_tools`, `/complete`, `/v1/audio/*`, `/v1/images/*`, `/v1/vision/score`, `/sessions/:id/artifacts*`, `/capabilities`, `/vram`, `/llm/telemetry`).
  - `apps/tau-assistant` and `apps/tau-imagine` are separate binaries that talk **exclusively** to `tau daemon` (never to `neutrino-serve` directly).
- **Backend:** Built for `neutrino` (`neutrino-serve` / Unified AI Daemon, `http://127.0.0.1:13703` default); degrades cleanly to any standard OpenAI-compatible HTTP endpoint.

---

## 2. Track A — Build & Operate `tau` + Suite Apps

```sh
zig version                               # 0.17.1
zig build                                 # Debug -> zig-out/bin/tau
zig build -Doptimize=ReleaseSafe          # stripped static release tau
zig build apps -Doptimize=ReleaseSafe     # standalone zig-out/bin/tau-{assistant,imagine}
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe
zig build check-targets                   # x86_64-linux-none + aarch64-macos (tau + apps)
```

### Daemon & CLI (`tau` never auto-starts the daemon)
```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:13703
# Or TCP:
./zig-out/bin/tau daemon --listen 127.0.0.1:7420 --neutrino http://127.0.0.1:13703
```

Scriptable workflow (all commands accept `--json`, `--socket`, `--host` / `TAU_HOST`):
```sh
tau health --json
tau models --json
tau models use qwen4-35b-a3b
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
tau send --no-daemon --neutrino http://127.0.0.1:13703 -s scratch "Hi"
```

Interactive & suite apps:
- `tau chat` — interactive streaming terminal REPL.
- `tau watch` — standalone live multi-agent & dynamic VRAM/RAM terminal dashboard.
- `tau-assistant --hands-free --voice amy` — standalone voice assistant (needs `pw-cat`/`pacat` on Linux or `sox` on macOS, plus `neutrino-serve` built with `voice-1m`).
- `tau-imagine "<request>"` / `tau-imagine studio --listen 127.0.0.1:7430` — standalone multimodal Art-Director CLI & Studio Web UI (talks only to `tau daemon`).

### Live config (merged per turn: `~/.config/tau/` + `<cwd>/.tau/`)
- `tools/*.zon` — external executable tools (`.gpu_vram_mib` triggers automatic `neutrino` `/v1/vram/budget` handoff).
- `hooks.zon` — `.pre_tool` (`exit 0` allow / `exit 2` deny), `.post_tool`, `.on_compact`.
- `mcp.zon` — zero-dep JSON-RPC 2.0 MCP stdio servers (including multimodal `image` results; see `apps/tau-imagine/sidecars/image_verifier/`).

---

## 3. Track B — Develop & Contribute

Read [AGENTS.md](../AGENTS.md) and [docs/SPEC.md](SPEC.md) before modifying code.

### Module & App Layout (target `<= 800 L`, hard cap `<= 1,000 L` per file)
- `src/protocol/` — shared JSON wire types (`tau <-> tau daemon`), endpoint resolution & JSON helpers; zero business logic.
- `src/store/` — append-only JSONL session trees (`~/.local/share/tau/sessions/<id>.jsonl`) + atomic `<id>.refs.json`.
- `src/llm/` — streaming HTTP/1.1 + SSE client (`neutrino-serve` / OpenAI) + `MockClient`.
- `src/tools/` — core host primitives (`read`, `edit`, `bash`, `fork_distill`, `delegate_async`, `task_status`, `message_task`, `cancel_task`) + `.zon` loader + hooks.
- `src/mcp/` — JSON-RPC 2.0 MCP stdio client (text + multimodal `image` content blocks).
- `src/lisp/` — pure-Zig Clojure-EDN data-oriented runtime (bounded arenas, linear NFA regex, first-class `ImageRef`, 4-budget preemptible eval).
- `src/voidfs/` — in-RAM `/void/` VFS & `/proc`-style multi-agent workspace (`/void/manual`, `/void/self`, `/void/agents`, `/void/groups`, refcounted `MediaStore`, staleness-aware `ValueStore`, streaming `history/`).
- `src/core/` — pure agent loop + `TaskManager` + `thinking=auto` router (no HTTP, no terminal).
- `src/voice/` — shared host-agnostic voice conversation module (`VoiceSession`, VAD/DSP, Jev EOU/barge-in, `WordFeeder`, `HeardMapper`, voice catalog).
- `src/devices/` — microphone and loudspeaker of the client machine, through `pw-cat`, `pacat`/`parec` or `sox` (`tau chat` + `tau-assistant`); never opened by unit tests.
- `src/daemon/` — multi-threaded HTTP/1.1 + SSE + WebSocket server + `client_tools` + `/complete`, `/v1/audio/*`, `/voices`, `/sessions/:id/voice`, `/v1/images/*`, `/v1/vision/score`, `/sessions/:id/artifacts*`.
- `src/tui/` — shared pure-Zig ANSI/input/transcript renderer (`tau chat` + `tau-assistant`).
- `src/cli/` — stateless CLI (`args.zig`, `http.zig`, `render.zig`, `chat.zig`, `slash.zig`).
- `apps/tau-assistant/` — standalone voice assistant binary (imports only `protocol`, `http`, `tui`, `voice`, `devices`).
- `apps/tau-imagine/` — standalone Art-Director CLI & Studio Web UI binary (imports only `protocol`, `http`) + CPU verifier sidecar.
- `apps/tau-lang/` — standalone non-LLM `tau-lang` CLI & REPL binary (imports only `protocol`, `lisp`, `voidfs`).
- `apps/tau-desktop/` — standalone client-side Wayland/Hyprland Computer Use driver & local IPC service (imports only `protocol`, `http`).

### Hard rules
1. Hooks: `git config core.hooksPath .githooks`.
2. Zero external deps (`std` only, no libc on Linux).
3. Strict kernel isolation: `src/` must never import `apps/*`; `apps/*` must talk only to `tau daemon` (never directly to `neutrino-serve`).
4. No silent KV invalidation: position-0 system prompt is immutable; enforce restrictions via `allowed_tools` / `tool_mode` in both `core` and `neutrino`.
5. Lint: `zig build lint` (`zlinter`) — **0 errors, 0 warnings** (`no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_global_vars`, custom `no_debug_print` & `no_sse_json_value`).
6. Allocator & daemon hygiene: per-request `ArenaAllocator`, **0 steady-state heap allocs** in `llm/sse.zig` / `tui/` / `apps/tau-assistant` audio, reap/detach every worker thread, bound daemon caches, `std.Io.Condition` (no sleep-poll), `std.log.scoped(.<module>)` routed away from `stderr` in TUI.
7. Tests: deterministic unit tests (`std.testing.allocator`) required for `core/`, `daemon/`, `store/`, `llm/`, `tui/`, and all `apps/*`.

### Verification commands
```sh
zig build fmt && zig build lint && zig build test
zig build check-targets            # x86_64-linux-none + aarch64-macos (tau + apps)
zig build qa                       # lint, doc_drift --strict, tests, cross-compile, <=1000L budget
zig build qa-full                  # + stripped ReleaseSafe builds (tau + apps)
```
