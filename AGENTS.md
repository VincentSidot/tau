# tau

Minimal, pure-Zig (`0.17.1`), **single static binary** agent harness built
*first* for `neutrino`: headless daemon (`tau daemon`) + thin scriptable CLI
(`tau`).

Read `docs/SPEC.md` for architecture and contracts, and `docs/STATE.md` for
current milestone status.

## Principles & Guardrails

- **Simple-first, zero dependencies beyond `std`.** No TUI framework, no SQLite,
  no embedded scripting VM. Custom tools are plain executables described by `.zon`.
- **Strict module boundaries (target `<= 500` lines/file):**
  - `src/protocol/` — shared JSON wire types (`tau <-> tau daemon`), zero business logic.
  - `src/store/` — append-only JSONL session trees + atomic refs (pure I/O).
  - `src/llm/` — `neutrino-serve` HTTP/SSE client (+ OpenAI fallback) & `MockLlm`.
  - `src/tools/` — 4 core tools (`read`, `edit`, `bash`, `fork_distill`) + `.zon` loader + hooks.
  - `src/core/` — pure agent loop (`Store` + `Llm` + `Tools` -> `Events`); knows neither HTTP nor terminal.
  - `src/daemon/` — HTTP/1.1 + SSE server over Unix socket (or TCP).
  - `src/cli/` — stateless CLI client; never auto-starts the daemon.
- **No silent KV invalidation.** Position-0 system prompt is immutable; tool
  restrictions use `neutrino` `allowed_tools` / `tool_mode`.
- **Every `core/` feature ships with deterministic unit tests** using `MockLlm`.
- **Explicit error sets & `///` doc comments on all public APIs.** Zero hidden
  allocations; pass allocators explicitly.

## Commands

Run from repo root (`.zvm` pins Zig `0.17.1`):

```sh
zig build                # static binary zig-out/bin/tau
zig build -Doptimize=ReleaseSafe   # stripped static release binary
zig build test           # all unit tests
zig build lint           # zlinter (must pass with 0 errors)
zig build fmt            # format in place
```

Commit messages: `[TAG] scope: summary` (`[ADD]`, `[FIX]`, `[REFACTOR]`, `[DOC]`, `[CLEAN]`).
