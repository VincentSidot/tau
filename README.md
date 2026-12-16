# tau

> **An opinionated, zero-dep agent kernel + suite** — one static Zig binary (`tau`) providing generic AI & session primitives, plus standalone vertical apps (`tau-assistant`, `tau-imagine`) built strictly on top of `tau daemon`.

A minimal, pure-Zig (`0.17.1`), **single static binary** (zero libc on Linux, zero external dependencies) agent harness built *first* for `neutrino`.

### Core single binary (`tau`)
- **`tau daemon`** — multi-threaded HTTP/1.1 + SSE server over Unix socket or TCP owning all AI & session primitives:
  - Append-only JSONL session trees (`fork`, `distill`, `compact`, `rollback`, `heard`), async sub-agents (`delegate_async`), `thinking=auto`, `.zon` custom tools + hooks, and multimodal MCP stdio support.
  - Generic multimodal gateways so downstream apps never talk to `neutrino-serve` directly: `POST /complete` (ephemeral 1-shot LLM/VLM), `/v1/audio/*`, `/v1/images/{generations,edits}`, `/v1/vision/score`, `/sessions/:id/artifacts*`, `/capabilities`, `/vram`, `/llm/telemetry`, and `client_tools` (HTTP/1.1 + SSE with multimodal `images`).
- **`tau`** — stateless scriptable CLI (`--json`, `--image`, `--branch`, `--tool-mode`, `--allowed-tools`, `--standalone`).
- **`tau chat`** — streaming terminal REPL with `Ctrl+C` cancellation.

### Standalone suite apps (`apps/`, separate binaries on top of `tau daemon`)
- **`tau-assistant`** (`apps/tau-assistant/`) — full-duplex voice & hands-free TUI (`188–229 ms` warm TTFA) with word-in/frame-out VoXtream3 TTS, exact UTF-8 `heard_bytes` barge-in, Jev-Tiny EOU/barge-in/mood, and expressive `[style]` tags.
- **`tau-imagine`** (`apps/tau-imagine/`) — multimodal Art-Director CLI & embedded Studio Web UI (`tau-imagine studio`), registering its 13 image/layout/audit/refinement tools as `client_tools` on `tau daemon`, plus an optional 0 MiB GPU VRAM CPU System-1 MCP verifier sidecar (`apps/tau-imagine/sidecars/image_verifier/`).

## Build

**Prerequisites:** **Zig `0.17.1`** (pinned in `.zvm`). Optional for `tau-assistant`: `pw-cat` / `pacat` on Linux or `sox` on macOS.

```sh
zig build                                 # core single binary -> zig-out/bin/tau
zig build -Doptimize=ReleaseSafe          # stripped static release tau binary
zig build apps -Doptimize=ReleaseSafe     # standalone suite binaries -> zig-out/bin/tau-{assistant,imagine}
zig build tau-assistant                   # build tau-assistant only
zig build tau-imagine                     # build tau-imagine only
zig build check-targets                   # verify x86_64-linux-none + aarch64-macos (tau + apps)
```

## Usage

Start the daemon once (pointing at `neutrino-serve`, default `http://127.0.0.1:8081`):

```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:8081
```

Then drive `tau` or any suite app from any terminal:

```sh
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" "Summarize the failing test in src/serve/"
tau send -s "$SID" --image screenshot.png "What error is on screen?"
tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Hi"
tau chat                                              # interactive streaming REPL

# Standalone suite apps (talk exclusively to tau daemon):
tau-assistant --hands-free --voice amy                # full-duplex voice TUI (Space = mute/unmute)
tau-imagine "A ceramic espresso mug on warm oak"      # CLI Art-Director run
tau-imagine studio --listen 127.0.0.1:7430            # embedded Studio Web UI
```

Custom tools, lifecycle hooks (`pre_tool` / `post_tool` / `on_compact`), and MCP servers are loaded live per turn from `~/.config/tau/` and `<cwd>/.tau/` (`.zon` files, including optional `gpu_vram_mib` for automatic `neutrino` VRAM handoff).

## Developing & Constraints

### Strict module & app boundaries (`src/` never imports `apps/*`, target `<= 800 L`, cap `<= 1,000 L`)
- `src/protocol/` — shared wire types (`tau <-> tau daemon`) & JSON/endpoint helpers.
- `src/store/` — append-only JSONL session trees + atomic refs.
- `src/llm/` — streaming HTTP/1.1 + SSE client (`neutrino-serve` / OpenAI) & `MockClient`.
- `src/tools/` — core host primitives (`read`, `edit`, `bash`, `fork_distill`, `delegate_async`, `task_status`, `message_task`, `cancel_task`) + `.zon` loader + hooks.
- `src/mcp/` — zero-dep JSON-RPC 2.0 MCP stdio client (text + multimodal `image` content blocks).
- `src/core/` — pure multi-step agent loop + `TaskManager` + `thinking=auto` router (no HTTP, no terminal).
- `src/daemon/` — HTTP/1.1 + SSE server + `client_tools` + `/complete`, `/v1/audio/*`, `/v1/images/*`, `/v1/vision/score`, `/sessions/:id/artifacts*`.
- `src/tui/` — shared pure-Zig terminal/ANSI/input/transcript renderer (`tau chat` + `tau-assistant`).
- `src/cli/` — thin stateless CLI, `tau chat`, and reusable `http` daemon client (never auto-starts the daemon).
- `apps/tau-assistant/` — standalone voice assistant binary (imports only `protocol`, `http`, `tui`).
- `apps/tau-imagine/` — standalone Art-Director CLI + Studio Web UI binary (imports only `protocol`, `http`).

### Key engineering constraints
- **Zero dependencies beyond `std`:** no libc on Linux, no external TUI/SQLite/scripting libraries.
- **No silent KV invalidation:** position-0 system prompt stays immutable; tool restrictions use `allowed_tools` / `tool_mode` enforced both in `core` and in `neutrino`'s sampler mask.
- **Allocator & daemon hygiene:** per-request `ArenaAllocator`, **zero steady-state heap allocations** in hot loops (`llm/sse.zig`, `tui/` 40 FPS redraw, `tau-assistant` audio & `StyleTagFilter`), bounded daemon caches/rings, reaped worker threads, `std.Io.Condition` (no sleep-poll loops), and `std.log.scoped(.<module>)` routed away from `stderr` during full-screen TUI.
- **Zero warnings & deterministic tests:** `zig build lint` (`zlinter`) must pass with **0 errors & 0 warnings**; kernel and apps are covered by deterministic unit, fuzz, OOM, FD-leak, and wire-contract tests.

### QA, Git hooks & Tickets
Enable hooks once:

```sh
git config core.hooksPath .githooks
```

- `zig build test` — unit, fuzz corpus, OOM, FD-leak & `tau <-> neutrino-serve` contract tests (kernel + apps).
- `zig build qa` / `zig build qa-full` — lint (0 warnings), `doc_drift --strict`, tests, Linux + macOS cross-compile, file-size budget (`<= 1,000 L`), and static ReleaseSafe builds (`pre-push` enforces `qa --fast`).
- **Tickets & status:** tracked in `.tickets/<id>/ticket.md`; current milestones and implemented capabilities live in [docs/STATE.md](docs/STATE.md) and developer rules in [AGENTS.md](AGENTS.md).

## Onboarding

- **Humans (Setup, Concepts, Builds/Customization, Usage & Development):** [docs/onboarding/README.md](docs/onboarding/README.md)
- **AI Agents (Quick Bootstrap):** [docs/ai-onboarding.md](docs/ai-onboarding.md)
