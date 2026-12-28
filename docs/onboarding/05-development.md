# 05 — Development Guide

> For contributors modifying `tau` or suite apps under `apps/`.
> Read [AGENTS.md](../../AGENTS.md), [docs/SPEC.md](../SPEC.md), and [docs/STATE.md](../STATE.md) before changing module contracts.

---

## 1. Strict Kernel & Suite Architecture

Acyclic dependency graph enforced at compile time by `build.zig` (`src/` **never** imports `apps/*`). Target `<= 800 L` per file, hard cap `<= 1,000 L` (`zig build qa`):

```text
src/                             # Core single static binary (`tau`)
├── protocol/   # Shared JSON wire types (tau <-> daemon), endpoint resolution & helpers
├── store/      # Append-only JSONL session trees + atomic .refs.json (pure I/O)
├── llm/        # Streaming HTTP/1.1 + SSE client (neutrino / OpenAI) + MockClient
├── tools/      # Core host primitives (read, edit, bash, fork_distill, tasks) + .zon loader + hooks
├── mcp/        # Zero-dep JSON-RPC 2.0 MCP stdio client (text + multimodal image blocks)
├── lisp/       # Pure-Zig Clojure-EDN data-oriented runtime (bounded eval, linear NFA regex, ImageRef)
├── voidfs/     # In-RAM /void/ VFS & /proc multi-agent workspace (MediaStore, ValueStore, streaming history)
├── core/       # Pure agent loop + TaskManager + thinking=auto router (no HTTP, no terminal)
├── voice/      # Shared host-agnostic voice conversation engine (VAD/DSP, EOU/barge-in, WordFeeder, HeardMapper)
├── devices/    # Microphone & loudspeaker of the client machine, shared by tau chat and tau-assistant
├── daemon/     # Multi-threaded HTTP/1.1 + SSE + WebSocket server + client_tools + /complete + media/audio/voice
├── tui/        # Shared pure-Zig ANSI/input/transcript library (tau chat + tau-assistant)
└── cli/        # Thin stateless CLI, tau chat, and reusable `http` daemon client

apps/                            # Standalone suite binaries
├── apps/tau-assistant/   # Voice & hands-free assistant (imports only protocol, http, tui, voice, devices)
├── apps/tau-imagine/     # Art-Director CLI + Studio Web UI (imports only protocol, http) + CPU verifier sidecar
├── apps/tau-lang/        # Standalone non-LLM tau-lang CLI & REPL (imports only protocol, lisp, voidfs)
└── apps/tau-desktop/     # Client-side Wayland/Hyprland Computer Use driver & IPC service (imports only protocol, http)
```

`src/core/` must never depend on HTTP sockets or terminal I/O so it remains 100% testable via `MockClient` in `< 1 s`.

---

## 2. Developer Setup

```sh
git config core.hooksPath .githooks   # enable pre-commit + pre-push hooks
```

- `pre-commit`: `zig build lint` (0 warnings), `tools/ticket.py check` (blocking), `zig build test`, advisory `tools/doc_drift.py --staged`.
- `pre-push`: `python3 tools/qa.py --fast` (`lint`, `ticket.py check`, `doc_drift.py --strict`, `test`, `check-targets`, file-size budget).

---

## 3. Non-Negotiable Engineering Rules

- **Zero external deps:** Zig `std` only — no libc on Linux (`x86_64-linux-none` static ELF), keep `aarch64-macos` green (`zig build check-targets`).
- **Kernel purity:** Never add vertical UI/product logic to `src/`. Expose generic primitives on `tau daemon` (`client_tools`, `/complete`, media proxies, `/sessions/:id/artifacts*`) and build domain apps under `apps/tau-*`.
- **Lint & API:** `zig build fmt` before commit; `zig build lint` (**0 errors, 0 warnings**): `no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_literal_only_bool_expression`, `no_redundant_comptime`, `no_global_vars`, `require_doc_comment`, explicit error sets, plus custom `no_debug_print` (`std.log.scoped(.<module>)`, routed away from `stderr` in TUI) and `no_sse_json_value` (typed JSON structs only in SSE).
- **Allocator lifetimes:**
  - HTTP/RPC handlers (`daemon/routes.zig`): per-request `ArenaAllocator` (`.reset(.retain_capacity)`) + stack `FixedBufferAllocator` for bounded JSON/headers.
  - Hot loops (`llm/sse.zig`, `tui/` 40 FPS redraw, `apps/tau-assistant` audio & `StyleTagFilter`): **0 steady-state heap allocations**.
  - Preserve sentinel slices (`[:0]u8`) from `currentPathAlloc`/`dupeZ` until `free`.
- **Daemon hygiene:** join/detach every worker thread on completion, bound all daemon caches/rings, use `std.Io.Condition` (no sleep-poll loops), avoid `O(N²)` rescans and `orderedRemove(0)` on hot queues.
- **Zero silent KV invalidation:** never mutate position-0 `system` nodes; enforce `allowed_tools` / `tool_mode` in both `core` and `neutrino`.

---

## 4. Testing, Docs & Commits

Every change in `src/` or `apps/` requires deterministic `std.testing.allocator` mock tests (including error/cancel paths):

```sh
zig build test             # unit, fuzz, OOM, FD-leak, wire-contract tests (tau + apps)
zig build qa               # fast QA (+ doc_drift --strict + cross-compile + <=1000L budget)
zig build qa-full          # + stripped ReleaseSafe static binaries (tau + apps)
```

- Track non-trivial work in `.tickets/<id>/ticket.md` via `tools/ticket.py` (`list`, `new`, `promote`, `set`, `close`, `check`) and keep `docs/STATE.md` / onboarding docs in sync (`python3 tools/doc_drift.py --strict`).
- Commit format: `[TAG] scope: summary` (`[ADD]`, `[FIX]`, `[REFACTOR]`, `[DOC]`, `[CLEAN]`).
