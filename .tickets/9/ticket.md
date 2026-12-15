---
id: 9
title: QA & code-quality suite: expanded zlinter + custom rules, fuzz/OOM/zero-alloc & daemon FD/thread resilience tests, Linux+macOS cross-compile & neutrino contract checks, tiered hooks
status: CLOSED
priority: medium
area: core
target: hardening
created: 2026-12-15
---

## Description

Harden `tau`'s quality assurance beyond basic `zlinter` + unit tests, aligned with the sibling `neutrino` QA suite:

1. **Static analysis & hooks**: enable additional `zlinter` rules (`require_errdefer_dealloc`, `no_hidden_allocations`, `no_global_vars`, `no_redundant_comptime`, `no_literal_only_bool_expression`, plus custom `no_debug_print` / no `std.json.Value` in `src/llm/sse.zig`), exclude `.worktrees/` in `build.zig` & `.gitignore`, and align `.githooks/pre-commit` to fail on `zlinter` warnings + add `.githooks/pre-push`.
2. **Robustness tests**: `std.testing.fuzz` targets on parsers (`llm/sse`, `store` JSONL, `mcp` JSON-RPC, `tools/config` ZON, `tui/ansi`, `cli/args`), `std.testing.checkAllAllocationFailures` on key request/init paths, `FailingAllocator` zero-steady-state-allocation tests on hot loops (`llm/sse`, `tui/`, `voice/`), and daemon thread/FD hygiene tests.
3. **Platform & cross-repo checks**: Linux static (`x86_64-linux-none`) + macOS (`aarch64-macos`) compile check, plus `tau <-> neutrino-serve` OpenAI/SSE/`allowed_tools`/`tool_mode` contract tests.
4. **Orchestration & structural guardrails**: `tools/qa.py` tiered runner (file-size budget per `AGENTS.md` `<= 1000` L, cross-compile check, `ReleaseSafe` build, fuzz smoke).

## Exit Criteria
- `zig build lint` passes with 0 errors and 0 warnings with expanded rules.
- `zig build test` passes including fuzz smoke, OOM injection, zero-alloc, FD/thread hygiene, and neutrino contract tests.
- `python3 tools/qa.py --fast` passes (including Linux static + `aarch64-macos` compile check).
