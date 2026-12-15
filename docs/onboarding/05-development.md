# 05 — Development Onboarding

> This document is for **contributors and engineers** working on `tau`'s Zig source code.
> If you only want to install, customize, and run `tau`, see [01 — Setup From Scratch](01-setup-from-scratch.md) through [04 — Usage & Testing](04-usage-and-testing.md).

Before writing code, read:
- [AGENTS.md](../../AGENTS.md) — module boundaries, allocator/daemon hygiene, and commands.
- [docs/SPEC.md](../SPEC.md) — the 4 stable contracts (JSONL store, HTTP+SSE protocol, CLI ergonomics, tools/hooks/`client_tools`).
- [docs/STATE.md](../STATE.md) — current milestone status and implemented capabilities.

---

## 1. Strict 10-Module Architecture

`build.zig` enforces a clean acyclic dependency graph. Every source file has a **target of `<= 800` lines** and a **hard cap of `<= 1,000` lines** (enforced by `zig build qa`):

```text
src/
├── protocol/   # Shared JSON wire types (tau <-> daemon) & helpers; 0 business logic
├── store/      # Append-only JSONL session trees + atomic .refs.json (pure I/O)
├── llm/        # Streaming HTTP/1.1 + SSE client (neutrino / OpenAI) + MockClient
├── tools/      # 4 core primitives (read, edit, bash, fork_distill) + .zon loader + hooks
├── mcp/        # Zero-dep JSON-RPC 2.0 MCP stdio client
├── core/       # Pure agent loop + TaskManager (knows neither HTTP nor terminal)
├── daemon/     # Multi-threaded HTTP/1.1 + SSE server + client_tools + /v1/audio/* relay
├── tui/        # Shared pure-Zig ANSI/input/transcript library (used by chat & voice)
├── voice/      # PipeWire/PulseAudio/CoreAudio I/O, StyleTagFilter, WordFeeder, hands_free
└── cli/        # Thin stateless CLI + tau chat (never auto-starts daemon)
```

**Core boundary rule:** `src/core/` must remain completely independent of HTTP sockets and terminal I/O so it stays 100% testable in `< 1 s` via `MockLlm`.

---

## 2. First-Time Developer Setup

Enable repository git hooks once:

```sh
git config core.hooksPath .githooks
```

- `pre-commit` runs `zig build lint` (**0 errors, 0 warnings**) and `zig build test`.
- `pre-push` runs `python3 tools/qa.py --fast` (lint, tests, cross-compile check, `<= 1,000 L` file budget).

Check existing tickets in `.tickets/<id>/ticket.md`.

---

## 3. Non-Negotiable Engineering Rules

### Zero External Dependencies
- Only Zig `std` is allowed — no libc on Linux (`x86_64-linux-none` static ELF), no TUI framework, no SQLite, no embedded scripting VM.
- Keep macOS (`aarch64-macos`) compiling cleanly; verify with `zig build check-targets`.

### Lint & API Hygiene
- Run `zig build fmt` before committing.
- `zig build lint` (`zlinter`) must pass with **0 errors and 0 warnings**:
  - `no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_literal_only_bool_expression`, `no_redundant_comptime`, `no_global_vars`
  - `require_doc_comment` (`///` on all public APIs) and explicit error sets
  - Custom rules:
    - `no_debug_print` — use `std.log.scoped(.<module>)` everywhere (during full-screen TUI, `std_options.logFn` routes logs away from `stderr`).
    - `no_sse_json_value` — never parse `std.json.Value` per SSE line; decode into typed structs.

### Allocator Discipline
- **HTTP requests & daemon RPCs (`daemon/routes.zig`):** per-request / per-worker `ArenaAllocator` (`.reset(.retain_capacity)`) + stack `FixedBufferAllocator` for short JSON, headers, and errors.
- **Hot loops (`llm/sse.zig` per-token, `tui/` 40 FPS redraw, `voice/audio.zig` & `StyleTagFilter` frames):** **zero steady-state heap allocations** — reuse scratch buffers via `.reset(.retain_capacity)` / `.clearRetainingCapacity()`.
- **Sentinel slices:** preserve `[:0]u8` from `currentPathAlloc` / `dupeZ` until `free`.

### Long-Lived Daemon Hygiene
- Every spawned worker thread must be joined or detached on completion (never leaked until `deinit()`).
- Bound all daemon-lifetime caches/lists (`TaskManager`, session caches) with explicit caps/rings.
- Use `std.Io.Condition` instead of `sleep` polling loops.
- Avoid `O(N²)` rescans (`store` merges, linear ID scans) and `orderedRemove(0)` on hot queues.

### Zero Silent KV Invalidation
- Never mutate position-0 `system` prompt nodes.
- Enforce `allowed_tools` / `tool_mode` both in `core` at tool-execution time and in `neutrino`'s sampler mask.

---

## 4. Writing & Running Tests

Every change to `core/`, `daemon/`, `store/`, `llm/`, `tui/`, or `voice/` requires deterministic tests using `std.testing.allocator` and `MockLlm` (including error and cancellation paths):

```sh
zig build test             # all 11 test modules (unit, fuzz, OOM, FD-leak, wire contracts)
zig build lint             # zlinter (0 errors, 0 warnings)
zig build check-targets    # x86_64-linux-none + aarch64-macos
zig build qa               # fast QA suite
zig build qa-full          # full QA + ReleaseSafe static binary
```

---

## 5. Commits & Tickets

- Track non-trivial work in `.tickets/<id>/ticket.md` and keep `docs/STATE.md` accurate when milestones land.
- Commit format: `[TAG] scope: summary` (`[ADD]`, `[FIX]`, `[REFACTOR]`, `[DOC]`, `[CLEAN]`).
