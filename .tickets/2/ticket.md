---
id: 2
title: Hot-path Zig allocators & data structures (zero-alloc TUI/SSE, per-request daemon Arena, Store O(1) heard-merge & session cache)
status: CLOSED
priority: medium
area: runtime
target: audit-memory
created: 2026-12-15
---

## Description

Companion ticket to `neutrino#77` covering concrete allocator and data-structure bottlenecks found during the 2026-12-15 audit of `tau` (`FixedBufferAllocator = 0`, `StackFallbackAllocator = 0`, `ArenaAllocator.reset(.retain_capacity) = 0`, `57` `std.json.parseFromSlice` calls):

1. **Zero-alloc TUI frame rendering (`src/voice/tui.zig:294-468`)** — *highest CPU/allocator churn*
   - `renderFrame()` currently allocates a fresh `out: ArrayList(u8)`, a fresh `lines: ArrayList([]u8)`, and heap-dupes every wrapped transcript line across the **entire** conversation history on every 25–40 FPS redraw, freeing all of them at frame end.
   - **Fix**: introduce a persistent `TuiRenderer` owning a reusable `ArenaAllocator` (`.reset(.retain_capacity)` per frame) + reused `out: ArrayList(u8)` (`.clearRetainingCapacity()`) + dirty/version check so idle frames do `0` work and active frames do `0` steady-state heap allocations.

2. **Zero-alloc typed SSE parser (`src/llm/sse.zig:95-187`)**
   - `feedLine()` currently calls `std.json.parseFromSlice(std.json.Value, self.gpa, payload, .{})` on **every streamed token** (200–400 tok/s from `neutrino`), allocating a fresh arena + dynamic `StringHashMap` tree per line.
   - **Fix**: parse into a minimal typed struct (`SseDeltaFrame` with `.ignore_unknown_fields = true`) using a reusable `line_arena: ArenaAllocator` (`.reset(.retain_capacity)`) or `StackFallbackAllocator(2048)` on `StreamAccumulator`.

3. **Per-request Arena + stack FBA in `src/daemon/routes.zig:30-140`**
   - Replace per-field `gpa.dupe` (`path`, `query`, decoded params, JSON response formatting) with a request-scoped `ArenaAllocator` (or per-worker reusable arena) + stack `FixedBufferAllocator` (`1–2 KiB`) for `/health`, errors, and short headers.

4. **`src/store/root.zig:358-468` — Eliminate `O(H*N)` `.heard` scan & full-JSONL re-parse**
   - Use `all.arena.allocator()` (not `self.gpa`) for temporary `by_id` maps in `linearizeBranch()` and `recordHeard()`.
   - Replace the `O(N)` inner scan `for (clean.items)` applying `.heard` annotations (`L400-408`) with an `O(1)` index map (`clean_idx_by_id`).
   - Add a small bounded LRU cache of linearized active sessions in `Store` (invalidated on append/compact/rollback/delete) so voice turns and interruptions do not re-read & re-parse the full JSONL from disk every turn.

## Exit Criteria
- `TuiRenderer` and `StreamAccumulator.feedLine` perform `0` steady-state heap allocations after warmup (verified with a counting allocator unit test).
- `Store` `.heard` linearization is `O(N + H)` and verified bit-exact against existing session tests.
- `zig build test` (with `std.testing.allocator` leak checks) and `zig build lint` pass with `0` warnings.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed (CLOSED): Delivered zero-steady-state-allocation `TuiRenderer` (in `#4`), replaced `std.json.Value` per-line SSE parsing in `src/llm/sse.zig` with typed `SseDeltaFrame` + `BufferFirstAllocator(4096)` + `line_arena` fallback (0 steady-state heap allocs verified by `CountingAllocator` test), added per-request `ArenaAllocator` + `BufferFirstAllocator(2048)` in `src/daemon/routes.zig`, and eliminated `O(H*N)` `.heard` scans + added an 8-entry bounded LRU cache of linearized sessions in `src/store/root.zig`.
