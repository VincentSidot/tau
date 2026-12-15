# 05 — Development Guide

> For contributors modifying `tau`'s Zig source code.
> Read [AGENTS.md](../../AGENTS.md), [docs/SPEC.md](../SPEC.md), and [docs/STATE.md](../STATE.md) before changing module contracts.

---

## 1. Strict 10-Module Architecture

Acyclic dependency graph enforced by `build.zig`. Target `<= 800 L` per file, hard cap `<= 1,000 L` (`zig build qa`):

```text
src/
├── protocol/   # Shared JSON wire types (tau <-> daemon) & helpers; 0 business logic
├── store/      # Append-only JSONL session trees + atomic .refs.json (pure I/O)
├── llm/        # Streaming HTTP/1.1 + SSE client (neutrino / OpenAI) + MockClient
├── tools/      # 4 core primitives (read, edit, bash, fork_distill) + .zon loader + hooks
├── mcp/        # Zero-dep JSON-RPC 2.0 MCP stdio client
├── core/       # Pure agent loop + TaskManager (knows neither HTTP nor terminal)
├── daemon/     # Multi-threaded HTTP/1.1 + SSE server + client_tools + /v1/audio/* relay
├── tui/        # Shared pure-Zig ANSI/input/transcript library (chat + voice)
├── voice/      # PipeWire/PulseAudio/CoreAudio I/O, StyleTagFilter, WordFeeder, hands_free
└── cli/        # Thin stateless CLI + tau chat (never auto-starts daemon)
```

`src/core/` must never depend on HTTP sockets or terminal I/O so it remains 100% testable via `MockLlm` in `< 1 s`.

---

## 2. Developer Setup

```sh
git config core.hooksPath .githooks   # enable pre-commit + pre-push hooks
```

- `pre-commit`: `zig build lint` (0 warnings), `zig build test`, advisory `tools/doc_drift.py --staged`.
- `pre-push`: `python3 tools/qa.py --fast` (`lint`, `doc_drift.py --strict`, `test`, `check-targets`, file-size budget).

---

## 3. Non-Negotiable Engineering Rules

- **Zero external deps:** Zig `std` only — no libc on Linux (`x86_64-linux-none` static ELF), keep `aarch64-macos` green (`zig build check-targets`).
- **Lint & API:** `zig build fmt` before commit; `zig build lint` (**0 errors, 0 warnings**): `no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_literal_only_bool_expression`, `no_redundant_comptime`, `no_global_vars`, `require_doc_comment`, explicit error sets, plus custom `no_debug_print` (`std.log.scoped(.<module>)`, routed away from `stderr` in TUI) and `no_sse_json_value` (typed JSON structs only in SSE).
- **Allocator lifetimes:**
  - HTTP/RPC handlers (`daemon/routes.zig`): per-request `ArenaAllocator` (`.reset(.retain_capacity)`) + stack `FixedBufferAllocator` for bounded JSON/headers.
  - Hot loops (`llm/sse.zig`, `tui/` 40 FPS redraw, `voice/audio.zig` & `StyleTagFilter`): **0 steady-state heap allocations**.
  - Preserve sentinel slices (`[:0]u8`) from `currentPathAlloc`/`dupeZ` until `free`.
- **Daemon hygiene:** join/detach every worker thread on completion, bound all daemon caches/rings, use `std.Io.Condition` (no sleep-poll loops), avoid `O(N²)` rescans and `orderedRemove(0)` on hot queues.
- **Zero silent KV invalidation:** never mutate position-0 `system` nodes; enforce `allowed_tools` / `tool_mode` in both `core` and `neutrino`.

---

## 4. Testing, Docs & Commits

Every change in `core/`, `daemon/`, `store/`, `llm/`, `tui/`, or `voice/` requires deterministic `std.testing.allocator` + `MockLlm` tests (including error/cancel paths):

```sh
zig build test             # unit, fuzz, OOM, FD-leak, wire-contract tests
zig build qa               # fast QA (+ doc_drift --strict + cross-compile + <=1000L budget)
zig build qa-full          # + stripped ReleaseSafe binary
```

- Track non-trivial work in `.tickets/<id>/ticket.md` and keep `docs/STATE.md` / onboarding docs in sync (`python3 tools/doc_drift.py --strict`).
- Commit format: `[TAG] scope: summary` (`[ADD]`, `[FIX]`, `[REFACTOR]`, `[DOC]`, `[CLEAN]`).
