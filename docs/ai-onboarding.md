# `tau` — AI Agent Onboarding

> Machine-actionable bootstrap for AI agents operating or developing on `tau`.
> For human-paced tutorials, see [docs/onboarding/README.md](onboarding/README.md).
> For full architecture contracts and developer rules, read [AGENTS.md](../AGENTS.md), [docs/SPEC.md](SPEC.md), and [docs/STATE.md](STATE.md).

---

## 1. Project Identity & Hard Constraints

- **What:** Minimal, pure-Zig (`0.17.1`), **single static binary** (`~1.1 MiB`, zero libc on Linux, zero external dependencies beyond `std`) agent harness built *first* for [`neutrino`](../../neutrino).
- **One binary, four modes:** `tau daemon` (HTTP/1.1 + SSE server over Unix socket or TCP), `tau` (stateless scriptable CLI), `tau chat` (streaming terminal REPL), and `tau voice` (full-duplex voice TUI).
- **Zig version & `zvm` trap:** `.zvm` pins Zig `0.17.1` per directory. Always run `zig` from the `tau` repo root and verify `zig version` is `0.17.1`.
- **Companion engine:** `../neutrino` (`neutrino-serve`, default `http://127.0.0.1:8081`; see [../neutrino/docs/ai-onboarding.md](../../neutrino/docs/ai-onboarding.md)). Falls back gracefully to any standard OpenAI-compatible server.

---

## 2. Track A — Setup, Build & Operate `tau`

### Build targets
```sh
zig version                         # must print 0.17.1
zig build                           # debug binary -> zig-out/bin/tau
zig build -Doptimize=ReleaseSafe    # stripped static release binary (~1.1 MiB)
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe   # macOS arm64 cross-build
zig build check-targets             # verify x86_64-linux-none + aarch64-macos
```

### Start daemon & verify
`tau` CLI **never auto-starts** the daemon (fail-fast by design). Start it explicitly:
```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:8081
# Optional TCP listener instead of Unix socket ($XDG_RUNTIME_DIR/tau/taud.sock):
./zig-out/bin/tau daemon --listen 127.0.0.1:7420 --neutrino http://127.0.0.1:8081
```

Verify health & active tools:
```sh
./zig-out/bin/tau health --json
./zig-out/bin/tau tools --json
```

### Scriptable CLI workflow (all commands support `--json`)
```sh
SID=$(./zig-out/bin/tau new --cwd . --quiet)
./zig-out/bin/tau send -s "$SID" "Summarize build.zig"
./zig-out/bin/tau send -s "$SID" --allowed-tools read "Propose a refactor plan"
./zig-out/bin/tau send -s "$SID" --image screen.png "Describe the error"
./zig-out/bin/tau distill -s "$SID" "Inspect logs and return root cause only"
./zig-out/bin/tau fork -s "$SID" --name experiment
./zig-out/bin/tau tree -s "$SID"
./zig-out/bin/tau rollback -s "$SID" n2
./zig-out/bin/tau compact -s "$SID"
```

Ephemeral in-process mode (no daemon required):
```sh
./zig-out/bin/tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Hi"
```

Interactive frontends:
- `./zig-out/bin/tau chat` — streaming terminal REPL (`Ctrl+C` cancels turn).
- `./zig-out/bin/tau voice --hands-free --voice amy` — full-duplex voice TUI (requires `pw-cat`/`pacat` on Linux or `sox` on macOS, plus `neutrino-serve` built with `voice-1m`).

### Live customization (no recompile)
Loaded live per turn by merging `~/.config/tau/` and `<cwd>/.tau/`:
- `tools/*.zon` — custom executable tools (supports `.gpu_vram_mib` for automatic `neutrino` `/v1/vram/budget` handoff).
- `hooks.zon` — `.pre_tool` (`exit 0` allow / `exit 2` deny), `.post_tool`, `.on_compact`.
- `mcp.zon` — zero-dep JSON-RPC 2.0 MCP stdio servers.

---

## 3. Track B — Develop & Contribute

Read [AGENTS.md](../AGENTS.md) and [docs/SPEC.md](SPEC.md) before modifying code.

### Strict 10-module layout (target `<= 800 L`, hard cap `<= 1,000 L` per file)
- `src/protocol/` — shared wire types (`tau <-> tau daemon`) & JSON helpers (zero business logic).
- `src/store/` — append-only JSONL session trees (`~/.local/share/tau/sessions/<id>.jsonl`) + atomic `<id>.refs.json`.
- `src/llm/` — streaming HTTP/1.1 + SSE client (`neutrino-serve` / OpenAI) + deterministic `MockClient`.
- `src/tools/` — 4 core primitives (`read`, `edit`, `bash`, `fork_distill`) + `.zon` loader + hooks.
- `src/mcp/` — zero-dep JSON-RPC 2.0 MCP stdio client.
- `src/core/` — pure multi-step agent loop + `TaskManager` (knows neither HTTP nor terminal).
- `src/daemon/` — multi-threaded HTTP/1.1 + SSE server + `client_tools` + `/v1/audio/*` relay.
- `src/tui/` — shared pure-Zig ANSI/input/transcript renderer (used by `chat` and `voice`).
- `src/voice/` — PipeWire/PulseAudio/CoreAudio I/O, `StyleTagFilter`, `WordFeeder`, `hands_free` Jev-Tiny controller.
- `src/cli/` — thin stateless CLI (`args.zig`, `http.zig`, `render.zig`, `chat.zig`, `slash.zig`).

### Mandatory guardrails
1. **Enable git hooks once:** `git config core.hooksPath .githooks`
2. **Zero external deps:** `std` only — no libc on Linux, no TUI/SQLite/scripting libraries.
3. **No silent KV invalidation:** Position-0 system prompt is immutable; enforce tool restrictions via `allowed_tools` / `tool_mode` (both in `core` and in `neutrino`'s sampler mask).
4. **Zero warnings:** `zig build lint` (`zlinter`) must pass with **0 errors & 0 warnings** (`no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_global_vars`, plus custom `no_debug_print` and `no_sse_json_value`).
5. **Allocator & daemon hygiene:**
   - Per-request `ArenaAllocator` (`.reset(.retain_capacity)`) + stack `FixedBufferAllocator` for short JSON/headers.
   - **Zero steady-state heap allocations** in hot loops (`llm/sse.zig`, `tui/` 40 FPS redraw, `voice/audio.zig` & `StyleTagFilter`).
   - Reap/detach every worker thread on completion; bound all daemon caches/rings; use `std.Io.Condition` (no sleep-poll loops).
   - Use `std.log.scoped(.<module>)` (never `std.debug.print`; TUI routes logs away from `stderr`).
6. **Deterministic tests:** Every feature in `core/`, `daemon/`, `store/`, `llm/`, `tui/`, `voice/` must have deterministic `MockLlm` unit tests (`std.testing.allocator`, no GPU/network required).

### Essential verification commands
```sh
zig build fmt                # format in place
zig build lint               # zlinter (0 errors, 0 warnings)
zig build test               # unit, fuzz corpus, OOM, FD-leak & wire-contract tests
zig build check-targets      # verify x86_64-linux-none + aarch64-macos builds
zig build qa                 # fast QA (lint, tests, cross-compile, <=1000L file budget)
zig build qa-full            # full QA (+ stripped ReleaseSafe static binary)
```
