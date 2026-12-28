---
id: 58
title: MCP hardening for kerr: global pool scope, isError propagation & post-compaction instructions re-injection
status: CLOSED
priority: high
area: core
target: kerr-mcp
created: 2026-12-28
---

## Description

`tau` already has a persistent stdio `McpPool` (#24), append-only turn-1 `instructions` injection (`src/core/root.zig:279`), and `eval` `mcp/*` support. Wiring `kerr` (multi-layer Rust Knowledge Base with a local 400–620 MB `candle` embedding model and synchronous DLP/validation gates) exposed three concrete generic MCP gaps in `tau`.

All three are small, strictly generic (zero `kerr`-specific coupling in `tau`), and independent. Do not close this ticket until all three tests exist and `zig build qa` passes with 0 warnings.

### 1. Global pool scope (`scope: .cwd | .global`) in `mcp.zon` & `McpPool`

**Today**: `makeServerKey` (`src/core/mcp_pool.zig:269`) always keys pooled servers by `(spec.name, cwd, exec)`. Opening 5 `tau` sessions in 5 different repositories spawns 5 separate `kerr mcp` child processes, loading 5 duplicate copies of the local embedding model (~2–3 GB RAM) and paying cold warmup per directory.

**Wanted**:
- Add `McpScope = enum { cwd, global }` and `scope: McpScope = .cwd` to `McpServerSpec` in `src/tools/config.zig` (backward-compatible default `.cwd`).
- In `src/core/mcp_pool.zig`:
  - When `spec.scope == .global`, `makeServerKey` keys strictly by `(spec.name, spec.exec)` (omitting `cwd`) and spawns the child with empty/inherited `cwd`, sharing a single warm child process across all sessions, sub-agents (`delegate_async`), and suite apps (`tau-assistant`, `tau-imagine`).
  - When a project `<cwd>/.tau/mcp.zon` overrides `kerr` (e.g., passing `--project-overlay .kerr`), its distinct `exec` (or `.scope = .cwd`) naturally gets its own isolated pool entry.
- Update `docs/onboarding/` / `docs/ai-onboarding.md` if `mcp.zon` schema is documented there (`tools/doc_drift.py --strict`).

**Test**: `McpPool` with one `.scope = .global` server called via `syncAndSnapshot` from two different `cwd`s (`/tmp/a` and `/tmp/b`) keeps `pool.serverCount() == 1`; a `.scope = .cwd` server with the same two `cwd`s creates 2 entries.

### 2. Propagate MCP `result.isError: true` in `src/mcp/root.zig`

**Today**: `Client.callToolMultimodal` (`src/mcp/root.zig:191-246`) checks JSON-RPC top-level `"error"` (protocol error), but ignores MCP's `result.isError == true` tool-level error flag. When `kerr` rejects a proposal synchronously (e.g., DLP violation targeting `core`, broken link, unknown frontmatter key), `rmcp` returns `{"result":{"isError":true,"content":[{"type":"text","text":"..."}]}}`, and `tau` reports `exit_code = 0` (`:ok true` inside `eval`!).

**Wanted**:
- Add `is_error: bool = false` to `mcp.CallResult` in `src/mcp/root.zig`, set to `true` when `result.isError` is JSON boolean `true`.
- In `src/core/mcp_bridge.zig` and `src/core/mcp_pool.zig`, return `exit_code = if (res.is_error) 1 else 0` while preserving `res.output` (and `res.images`) unchanged so both direct tool calls and `eval` (`{:ok false :error "..."}`) surface the exact error text for LLM self-correction.
- Do **not** treat `result.isError == true` as a transport crash in `McpPool.callTool` (must NOT kill/reconnect the child process!).

**Test**: mock MCP stdio server returning `{"jsonrpc":"2.0","id":3,"result":{"isError":true,"content":[{"type":"text","text":"dlp_violation"}]}}`; assert `CallResult.is_error == true`, `McpPool.callTool` returns `exit_code == 1` with `"dlp_violation"`, and `reconnect_count` remains `0`.

### 3. Re-inject MCP `instructions` after `/compact` & `(ctx/compact ...)`

**Today**: `src/core/root.zig:279` appends `mcp_bridge.instructions` only when `owned_refs.refs.next_seq == 2` (turn 1 of a fresh session). After `/compact` or model-driven `(ctx/compact {...})` (`src/core/compact.zig`), the old KV namespace is evicted and replaced by a summary root, so `kerr`'s deterministic `essential: true` core and behavioral contract are compressed away across long sessions and `/loop` runs.

**Wanted**:
- After committing a compaction summary (both `runCompact` and `commitModelCompact` in `src/core/compact.zig`), if `mcp_bridge.instructions` is non-empty for the session's active `mcp.zon`, append it as a `.system` node right after the summary node on the new KV namespace.
- Zero extra KV invalidation (compaction already creates a fresh KV namespace and position-0 system prompt `n1` remains immutable).
- Guard against duplicating the instructions node if no MCP server advertises instructions.

**Test**: session with a mock MCP server advertising `instructions = "Essential rule X"`; run turn 1, then run both `runCompact` and `commitModelCompact`, and assert the post-compaction branch contains the verbatim `.system` node with `"Essential rule X"` right after the summary.

### Out of scope

- Any `kerr`-specific code or RAG logic inside `tau` core (strictly generic MCP primitives only).
- Adding `format: "json"` to `kerr-mcp`'s `knowledge` tool (tracked separately in the `kerr` repo).
- Global user config (`~/.config/tau/mcp.zon` and `~/.config/tau/skills/kerr/SKILL.md`).

## Log

- 2026-12-28 created (OPEN)
- 2026-12-28 OPEN -> CLOSED: Implemented global MCP pool scope, result.isError propagation without reconnect, and post-compaction instructions re-injection with full tests & docs.

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
