# tau

> **An opinionated, zero-dep agent harness** — one `~1.1 MiB` static Zig binary built first for `neutrino`.

A minimal, pure-Zig (`0.17.1`), **single static binary** (`~1.1 MiB`, zero libc, zero external dependencies) agent harness built *first* for `neutrino`.

One binary provides:
- **`tau daemon`** — multi-threaded HTTP/1.1 + SSE session & tool server over Unix socket or TCP.
- **`tau`** — stateless scriptable CLI (`--json`, `--image`, `--branch`, `--tool-mode`, `--allowed-tools`, `--standalone`).
- **`tau chat`** — streaming terminal REPL with `Ctrl+C` cancellation.
- **`tau voice`** — full-duplex voice TUI (`188–229 ms` warm TTFA) with word-in/frame-out VoXtream3 TTS, exact UTF-8 `heard_bytes` barge-in, Jev-Tiny hands-free EOU/barge-in/mood, and expressive `[style]` voice modulation.

Sessions are append-only JSONL trees with atomic branch refs (`fork`, `distill`, `compact`, `rollback`), async background sub-agents (`delegate_async`), `.zon` custom tools + hooks, and zero-dep MCP stdio support.

## Build

**Prerequisites:** **Zig `0.17.1`** (pinned in `.zvm`). Optional for `tau voice`: `pw-cat` / `pacat` on Linux or `sox` on macOS.

```sh
zig build                          # debug binary -> zig-out/bin/tau
zig build -Doptimize=ReleaseSafe   # stripped static release binary (~1.1 MiB)
zig build check-targets            # verify x86_64-linux-none + aarch64-macos builds
```

## Usage

Start the daemon (pointing at `neutrino-serve`, default `http://127.0.0.1:8081`):

```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:8081
```

Then drive it from any terminal:

```sh
tau "Summarize the failing test in src/serve/"              # one-shot turn
tau --image screenshot.png "What error is on screen?"       # multimodal turn
tau --standalone --neutrino http://127.0.0.1:8081 "Hi"      # ephemeral in-process mode (no daemon)
tau chat                                                    # interactive streaming REPL
tau voice --hands-free --voice amy                          # full-duplex voice TUI (Space = mute/unmute)
```

Custom tools, lifecycle hooks (`pre_tool` / `post_tool` / `on_compact`), and MCP servers are loaded live per turn from `~/.config/tau/` and `<cwd>/.tau/` (`.zon` files, including optional `gpu_vram_mib` for automatic `neutrino` VRAM handoff).

## Developing & Constraints

### Strict module layout (10 modules, target `<= 800 L`, hard cap `<= 1,000 L`)
- `src/protocol/` — shared wire types (`tau <-> tau daemon`) & JSON helpers.
- `src/store/` — append-only JSONL session trees + atomic refs.
- `src/llm/` — streaming HTTP/1.1 + SSE client (`neutrino-serve` / OpenAI) & `MockLlm`.
- `src/tools/` — 4 core primitives (`read`, `edit`, `bash`, `fork_distill`) + `.zon` loader + hooks.
- `src/mcp/` — zero-dep JSON-RPC 2.0 MCP stdio client.
- `src/core/` — pure multi-step agent loop + `TaskManager` (no HTTP, no terminal).
- `src/daemon/` — HTTP/1.1 + SSE server + `client_tools` + `/v1/audio/*` streaming relay.
- `src/tui/` — shared pure-Zig terminal/ANSI/input/transcript renderer.
- `src/voice/` — PipeWire/PulseAudio/CoreAudio I/O, streaming splitter/`StyleTagFilter`, hands-free Jev-Tiny controller.
- `src/cli/` — thin stateless CLI & `tau chat` (never auto-starts the daemon).

### Key engineering constraints
- **Zero dependencies beyond `std`:** no libc, no external TUI/SQLite/scripting libraries.
- **No silent KV invalidation:** position-0 system prompt stays immutable; tool restrictions use `allowed_tools` / `tool_mode` enforced both in `core` and in `neutrino`'s sampler mask.
- **Allocator & daemon hygiene:** per-request `ArenaAllocator`, **zero steady-state heap allocations** in hot loops (`llm/sse.zig`, `tui/` 40 FPS redraw, `voice/audio.zig` & `StyleTagFilter`), bounded daemon caches/rings, reaped worker threads, `std.Io.Condition` (no sleep-poll loops), and `std.log.scoped(.<module>)` routed away from `stderr` during full-screen TUI.
- **Zero warnings & deterministic tests:** `zig build lint` (`zlinter`) must pass with **0 errors & 0 warnings**; `core/`, `daemon/`, `store/`, `llm/`, `tui/`, and `voice/` are covered by deterministic `MockLlm` unit, fuzz, OOM, FD-leak, and wire-contract tests.

### QA, Git hooks & Tickets
Enable hooks once:

```sh
git config core.hooksPath .githooks
```

- `zig build test` — unit, fuzz corpus, OOM, FD-leak & `tau <-> neutrino-serve` contract tests.
- `zig build qa` / `zig build qa-full` — lint (0 warnings), tests, Linux + macOS cross-compile, file-size budget (`<= 1,000 L`), and static ReleaseSafe build (`pre-push` enforces `qa --fast`).
- **Tickets & status:** tracked in `.tickets/<id>/ticket.md`; current milestones and implemented capabilities live in [docs/STATE.md](docs/STATE.md) and developer rules in [AGENTS.md](AGENTS.md).

## Onboarding

- **Humans (Setup, Concepts, Builds/Customization, Usage & Development):** [docs/onboarding/README.md](docs/onboarding/README.md)
- **AI Agents (Quick Bootstrap):** [docs/ai-onboarding.md](docs/ai-onboarding.md)
