# tau

Minimal, pure-Zig (`0.17.1`), **single static binary** agent harness built
*first* for `neutrino`: headless daemon (`tau daemon`) + thin scriptable CLI
(`tau`).

Read `docs/SPEC.md` for architecture and contracts, and `docs/STATE.md` for
current milestone status. For quick agent setup/operation see
`docs/ai-onboarding.md`; for human-paced guides see `docs/onboarding/README.md`.

## Principles & Guardrails

- **Simple-first, zero dependencies beyond `std`.** No external TUI framework,
  no SQLite, no embedded scripting VM. Custom tools are plain executables
  described by `.zon`.
- **Prove fast, then specialize — with cheap pass-1 guardrails.** Ship working
  features quickly and defer deep optimisation to a follow-up ticket in
  `.tickets/`, *but* keep pass-1 hygiene (shared helpers, right allocator
  lifetime, bounded daemon state, reaped threads) so prototypes stay clean.
- **Strict module boundaries (target `<= 800` lines/file; split past `~1,000` L
  or 3+ responsibilities):**
  - `src/protocol/` — shared JSON wire types (`tau <-> tau daemon`) + shared JSON helpers (`jsonEscape`), zero business logic.
  - `src/store/` — append-only JSONL session trees + atomic refs (pure I/O).
  - `src/llm/` — `neutrino-serve` HTTP/SSE client (+ OpenAI fallback) & `MockLlm`.
  - `src/tools/` — 4 core tools (`read`, `edit`, `bash`, `fork_distill`) + `.zon` loader + hooks.
  - `src/mcp/` — zero-dep JSON-RPC 2.0 MCP stdio client.
  - `src/core/` — pure agent loop + background `TaskManager` (`Store` + `Llm` + `Tools` -> `Events`); knows neither HTTP nor terminal.
  - `src/daemon/` — HTTP/1.1 + SSE server over Unix socket (or TCP) + `client_tools`.
  - `src/tui/` — shared pure-Zig terminal/ANSI/input/transcript library used by both `chat` and `voice`.
  - `src/voice/` — audio capture/playback, clause splitter, and full-duplex voice orchestrator.
  - `src/cli/` — stateless CLI client + `tau chat`; never auto-starts the daemon.
- **No silent KV invalidation.** Position-0 system prompt is immutable; tool
  restrictions use `neutrino` `allowed_tools` / `tool_mode`.
- **Match the Zig allocator to the lifetime:**
  - HTTP requests & daemon RPCs (`daemon/routes.zig`): per-request / per-worker
    `ArenaAllocator` (`.reset(.retain_capacity)`) + stack `FixedBufferAllocator`
    for short JSON/headers/errors.
  - Hot loops (`llm/sse.zig` per-token, `tui/` 40 FPS redraw, `voice/audio.zig`
    frames): **zero steady-state heap allocations** — typed JSON structs (never
    `std.json.Value` per SSE line) + reusable arena/scratch buffers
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
  `daemon/`, `store/`, `llm/`, and `tui/` (including error/cancel paths) using
  `MockLlm`.
- **Logging:** use `std.log.scoped(.<module>)` for all diagnostics (never
  `std.debug.print` in production code; while full-screen TUI is active, route
  logs away from `stderr` via the custom `std_options.logFn`).
- **Explicit error sets & `///` doc comments on all public APIs.** Zero hidden
  allocations; pass allocators explicitly.
- **Keep docs in sync with code:** adding/renaming a `src/<module>/`, CLI
  subcommand (`src/cli/args.zig`), or `build.zig` option requires updating
  `AGENTS.md`, `docs/ai-onboarding.md`, and `docs/onboarding/` (`tools/doc_drift.py --strict`
  enforces this in `zig build qa` / `pre-push`).

## Commands

Run from repo root (`.zvm` pins Zig `0.17.1`; tickets live in `.tickets/`):

```sh
zig build                          # static binary zig-out/bin/tau
zig build -Doptimize=ReleaseSafe   # stripped static release binary
zig build test                     # all unit, fuzz corpus, OOM, FD & contract tests
zig build lint                     # zlinter (must pass with 0 errors and 0 warnings)
zig build fmt                      # format in place
zig build check-targets            # verify x86_64-linux-none (static) + aarch64-macos builds
zig build qa                       # fast QA suite (lint, tests, cross-compile, file-size budget)
zig build qa-full                  # full QA suite (+ ReleaseSafe static build)
```

Commit messages: `[TAG] scope: summary` (`[ADD]`, `[FIX]`, `[REFACTOR]`, `[DOC]`, `[CLEAN]`).
