---
id: 5
title: Scoped std.log & custom zero-alloc std_options.logFn (TAU_LOG per-scope filtering + TUI-safe sink redirection)
status: CLOSED
priority: medium
area: runtime
target: maintainability
created: 2026-12-15
---

## Description

Audit of logging in `tau` (2026-12-15) confirmed `0` `std.debug.print` calls in production code (great!), `102` `std.log.*` calls across `11` files, `0` `std.log.scoped(...)`, and `0` custom `std_options.logFn`.

### Problem
1. **Raw-mode TUI corruption in `tau voice`**: `src/voice/*.zig` has **46 `std.log.*` calls** (`voice/root.zig` 38, `audio.zig` 4, `tui.zig` 2, `screen.zig` 2) that currently write directly to `stderr` while the terminal is in full-screen raw ANSI mode, corrupting the display whenever a `warn`/`err` fires.
2. **All 102 logs emit under `[default]`**: no per-subsystem scopes and no runtime level/scope filtering (`TAU_LOG` / `--log-level`).

### Scope
1. **Per-module `std.log.scoped(...)`**:
   - Adopt module-level `const log = std.log.scoped(.<name>);` across `.daemon`, `.routes`, `.core`, `.tasks`, `.store`, `.llm`, `.mcp`, `.tools`, `.voice`, `.audio`, `.tui`, `.chat`.
2. **Custom zero-alloc `std_options.logFn` in `src/main.zig`**:
   - Compile with `.log_level = .debug` and filter at runtime via atomic level + per-scope overrides (`--log-level` / `TAU_LOG=info,voice=debug,daemon=debug`).
   - Format into a stack `[1024]u8` buffer (`0` heap allocations) with compact timestamps (`HH:MM:SS.mmm`) and level/scope tags.
   - **Switchable sink for TUI mode** (integrates with `#4` `src/tui/`): while full-screen TUI is active, route `logFn` to a log file (e.g. `~/.cache/tau/voice.log`) or an in-memory ring buffer rendered in the TUI notice/log overlay so `0` stray bytes hit `stderr`.

## Exit Criteria
- `0` raw `std.log.*` `[default]` calls remain across `tau/src/`; every subsystem uses `std.log.scoped(...)`.
- `tau voice` never writes stray log lines to `stderr` while raw-mode TUI is active.
- `TAU_LOG=warn,voice=debug` filters scopes dynamically at runtime without recompiling; unit tests verify filter parsing and `0` heap allocations in `logFn`.
- `zig build test` and `zig build lint` (`0` warnings) pass.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed (CLOSED): Migrated all 15 source files from raw `std.log.*` to `std.log.scoped(...)` (`.store`, `.llm`, `.tools`, `.core`, `.tasks`, `.mcp`, `.daemon`, `.routes`, `.voice`, `.audio`, `.tui`, `.chat`), added zero-allocation `src/protocol/log.zig` with `TAU_LOG`/`--log-level` per-scope filtering, `[1024]u8` stack formatting, and TUI-safe sink redirection (`~/.cache/tau/voice.log` + static ring buffer, 0 bytes to `stderr`), wired `std_options.logFn` in `src/main.zig`, and added unit tests.
