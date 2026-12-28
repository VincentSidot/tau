# tau

Minimal, pure-Zig (`0.17.1`), **single static binary** agent kernel built
*first* for `neutrino`: headless daemon (`tau daemon`) + thin scriptable CLI &
TUI (`tau` / `tau chat`), accompanied in `apps/` by standalone vertical suite
binaries (`tau-assistant`, `tau-imagine`) that talk exclusively to `tau daemon`.

Read `docs/SPEC.md` for architecture and contracts, and `docs/STATE.md` for
current milestone status. For quick agent setup/operation see
`docs/ai-onboarding.md`; for human-paced guides see `docs/onboarding/README.md`.

## Principles & Guardrails

- **Simple-first, zero dependencies beyond `std`.** No external TUI framework,
  no SQLite, no embedded scripting VM. Custom tools are plain executables
  described by `.zon`.
- **Generic kernel, separate vertical apps (`src/` NEVER imports `apps/*`).**
  `tau` exposes generic agent, session, and multimodal primitives (`POST /complete`,
  `/v1/audio/*`, `/v1/images/*`, `/v1/vision/score`, `/sessions/:id/artifacts*`,
  `client_tools`, MCP) so `apps/tau-*` never talk to `neutrino-serve` directly
  and never bloat the `tau` single binary.
- **Prove fast, then specialize — with cheap pass-1 guardrails.** Ship working
  features quickly and defer deep optimisation to a follow-up ticket in
  `.tickets/`, *but* keep pass-1 hygiene (shared helpers, right allocator
  lifetime, bounded daemon state, reaped threads) so prototypes stay clean.
- **Strict module boundaries (target `<= 800` lines/file; split past `~1,000` L
  or 3+ responsibilities):**
  - `src/protocol/` — shared JSON wire types (`tau <-> tau daemon`), endpoint resolution & shared JSON helpers; zero business logic.
  - `src/store/` — append-only JSONL session trees + atomic refs (pure I/O).
  - `src/llm/` — `neutrino-serve` HTTP/SSE client (+ OpenAI fallback) & `MockClient`.
  - `src/tools/` — core host tools (`read`, `edit`, `bash`, `fork_distill`, `delegate_async`, `task_status`, `message_task`, `cancel_task`) + `.zon` loader + hooks.
  - `src/mcp/` — zero-dep JSON-RPC 2.0 MCP stdio client (text + multimodal `image` blocks).
  - `src/lisp/` — pure-Zig Clojure-EDN data-oriented runtime (bounded arenas, linear NFA regex, first-class `ImageRef`, 4-budget preemptible eval).
  - `src/voidfs/` — in-RAM `/void/` VFS & `/proc`-style multi-agent workspace (`/void/manual`, `/void/self`, `/void/agents`, `/void/groups`, refcounted `MediaStore`, staleness-aware `ValueStore`, streaming `history/`).
  - `src/core/` — pure agent loop + `TaskManager` + `thinking=auto` router (`Store` + `Llm` + `Tools` -> `Events`); knows neither HTTP nor terminal.
  - `src/voice/` — host-agnostic voice conversation engine (`VoiceSession`, `ContinuousRing` VAD, DSP, Jev EOU & smart barge-in, `WordFeeder`/`StyleTagFilter`/`HeardMapper`, voice catalog); zero terminal, PipeWire, or HTTP dependencies.
  - `src/devices/` — microphone & loudspeaker of the client machine through its own small programs (`pw-cat`, `pacat`/`parec`, `sox`), shared by `tau chat` and `apps/tau-assistant`; imports only `voice`, never opened by unit tests.
  - `src/daemon/` — HTTP/1.1 + SSE + WebSocket server over Unix socket (or TCP), `client_tools`, `/complete`, `/v1/audio/*`, `/voices`, `/sessions/:id/voice`, `/v1/images/*`, `/v1/vision/score`, `/sessions/:id/artifacts*`.
  - `src/tui/` — shared pure-Zig `comptime` + `std.Io` TUI engine (128-bit cell diff, 2-pass intrinsic layout, Kitty keyboard & graphics, widgets) used by `tau chat` and `apps/tau-assistant`.
  - `src/cli/` — stateless CLI client, `tau chat`, `tau watch`, and reusable `http` daemon client; never auto-starts the daemon.
  - `apps/tau-assistant/` — standalone voice & hands-free assistant binary (imports only `protocol`, `http`, `tui`, `voice`, `devices`).
  - `apps/tau-imagine/` — standalone Art-Director CLI & Studio Web UI binary (imports only `protocol`, `http`) + CPU System-1 MCP sidecar (`sidecars/image_verifier/`).
  - `apps/tau-lang/` — standalone non-LLM `tau-lang` CLI & interactive REPL binary (imports only `protocol`, `lisp`, `voidfs`, `tui`, zero duplicated runtime logic).
  - `apps/tau-desktop/` — standalone client-side Wayland/Hyprland Computer Use driver & local IPC service (`tau-desktop.sock`, imports only `protocol`, `http`, keeping `tau daemon` headless & remote-ready).
- **No silent KV invalidation.** Position-0 system prompt is immutable; tool
  restrictions use `neutrino` `allowed_tools` / `tool_mode`.
- **Match the Zig allocator to the lifetime:**
  - HTTP requests & daemon RPCs (`daemon/routes.zig`): per-request / per-worker
    `ArenaAllocator` (`.reset(.retain_capacity)`) + stack `FixedBufferAllocator`
    for short JSON/headers/errors.
  - Hot loops (`llm/sse.zig` per-token, `tui/` 40 FPS redraw, `apps/tau-assistant`
    audio frames): **zero steady-state heap allocations** — typed JSON structs
    (never `std.json.Value` per SSE line) + reusable arena/scratch buffers
    (`.reset(.retain_capacity)` / `.clearRetainingCapacity()`).
  - Preserve sentinel types (`[:0]u8` from `currentPathAlloc`/`dupeZ`) until `free`.
- **Long-lived daemon hygiene & data structures:**
  - Every spawned worker thread must be joined or detached upon completion
    (never leaked until `deinit()`).
  - Bound all daemon-lifetime lists/caches (`TaskManager`, session caches) with
    explicit caps/rings; use `std.Io.Condition` instead of `sleep` poll loops.
  - Avoid `O(N²)` rescans (`store` merges, linear ID scans) and `orderedRemove(0)`
    on hot queues.
- **Deterministic unit tests (`std.testing.allocator`)** required for `core/`,
  `daemon/`, `store/`, `llm/`, `tui/`, and every app in `apps/` (including
  error/cancel paths) using mock clients/backends.
- **Logging:** use `std.log.scoped(.<module>)` for all diagnostics (never
  `std.debug.print` in production code; while full-screen TUI is active, route
  logs away from `stderr` via the custom `std_options.logFn`).
- **Explicit error sets & `///` doc comments on all public APIs.** Zero hidden
  allocations; pass allocators explicitly.
- **Keep docs in sync with code:** adding/renaming a `src/<module>/`,
  `apps/<app>/`, CLI subcommand (`src/cli/args.zig`), or `build.zig` option
  requires updating `AGENTS.md`, `docs/ai-onboarding.md`, and `docs/onboarding/`
  (`tools/doc_drift.py --strict` enforces this in `zig build qa` / `pre-push`).

## Commands

Run from repo root (`.zvm` pins Zig `0.17.1`; tickets live in `.tickets/` and are managed with `tools/ticket.py`):

```sh
zig build                                 # core single binary zig-out/bin/tau
zig build -Doptimize=ReleaseSafe          # stripped static release tau binary
zig build apps -Doptimize=ReleaseSafe     # standalone zig-out/bin/tau-{assistant,imagine,lang,desktop}
zig build tau-assistant                   # build tau-assistant only
zig build tau-imagine                     # build tau-imagine only
zig build tau-lang                        # build standalone tau-lang CLI & REPL only
zig build tau-desktop                     # build standalone tau-desktop Computer Use service only
zig build test                            # all unit, fuzz corpus, OOM, FD & contract tests (tau + apps)
zig build lint                            # zlinter (must pass with 0 errors and 0 warnings)
zig build fmt                             # format in place (src/ + apps/)
zig build check-targets                   # verify x86_64-linux-none + aarch64-macos (tau + apps)
zig build qa                              # fast QA suite (lint, ticket check, doc_drift, tests, cross-compile, file-size budget)
zig build qa-full                         # full QA suite (+ ReleaseSafe static builds for tau + apps)
```

Commit messages: `[TAG] scope: summary` (`[ADD]`, `[FIX]`, `[REFACTOR]`, `[DOC]`, `[CLEAN]`).
