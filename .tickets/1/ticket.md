---
id: 1
title: Fix TaskManager pthread leak, bound daemon entries/events, replace sleep poll with Condition & add unit tests
status: CLOSED
priority: high
area: core
target: daemon-hardening
created: 2026-12-15
---

## Description

Audit of `src/core/tasks.zig` (`440` lines, currently `0` unit tests) identified a real OS resource leak and unbounded memory growth over multi-day `tau daemon` uptime:

1. **Unjoined `pthread` leak (`L233`, `L128-142`)**:
   - `entry.thread = th` is stored on spawn and **never joined or detached** when `workerMain` finishes — threads are only joined in `TaskManager.deinit()`.
   - Over long daemon uptime, each finished `delegate_async` task retains its `pthread` descriptor / stack reservation until `SpawnFailed` (`ENOMEM`/`EAGAIN`).
   - **Fix**: reap finished threads (`th.join()` + `entry.thread = null`) on spawn/evict/periodic tick (or detach safely once state ownership is synchronized without dangling `entry` pointers).
2. **Unbounded growth & double string copies (`L114-115`, `L409`)**:
   - `entries: ArrayList(*TaskEntry)` and `events: ArrayList(TaskDoneEvent)` grow without bound for the lifetime of the daemon, and `summary`/`err_msg` are duplicated into both `TaskEntry` and `TaskDoneEvent`.
   - **Fix**: enforce bounded retention (e.g. ring/cap of last `256` completed tasks & events, never evicting `.running` tasks), index tasks by numeric `u64` ID (avoiding string linear scans), and avoid duplicating large summaries across both arrays.
3. **Busy-sleep polling (`L314-332`)**:
   - Replace the `5 ms` `io.sleep` polling loop in `waitUntilDone()` with a `std.Io.Condition` signalled in `finishEntry()`.
4. **Unit tests (`std.testing.allocator`)**:
   - Add deterministic tests covering spawn, completion, cancellation, error path, bounded eviction, thread reaping, and `0` memory leaks under `std.testing.allocator`.

## Exit Criteria
- Finished worker threads are reaped promptly (verified by spawning > 500 short mock tasks in a test with flat RSS and `0` leaked threads/memory).
- `entries` and `events` stay strictly bounded under sustained task churn.
- `zig build test` and `zig build lint` pass with `0` errors / `0` warnings.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed (CLOSED): Reaped finished worker threads promptly via `reapFinished()`, bounded completed entries (256) and `EventRing` (256) with shared ref-counted `TaskEntry` (zero duplicate summary/error copies) and `u64` ID map, replaced 5 ms sleep polling in `waitUntilDone` with `std.Io.Condition`, fixed `SpawnFailed` double-free, and added leak-checked unit tests (>500 tasks + running-never-evicted + cancel/error paths).
