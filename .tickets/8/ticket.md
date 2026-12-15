---
id: 8
title: Enforce allowed_tools / tool_mode at execution time in core (today only the neutrino sampler mask stands between a restricted session and bash)
status: CLOSED
priority: high
area: core
target: hardening
created: 2026-12-15
---

## Description

**Finding.** `allowed_tools` and `tool_mode` are forwarded to the LLM server and nowhere else. When a completion comes back, `core` executes every tool call it contains, whatever the request allowed. A session restricted to a few tools therefore relies on one layer only: the sampler mask of `neutrino-serve` (`src/serve/tool_mask.zig` in neutrino, `#70` there).

**Where (at `c55227f`).**
- `src/core/root.zig:314-324` (`runTurn`): `req.tool_mode` and `req.allowed_tools` go into `client.completeStream` and are not read again.
- `src/core/root.zig:380-457`: the dispatch loop. Client tools are matched by name (`:381`), then `fork_distill`, `delegate_async`, `task_status`, `cancel_task`, MCP tools, and finally `executeToolGuarded` (`:457`) for everything else, which is where `read`, `edit` and `bash` run. No branch compares `tc.name` with `req.allowed_tools`, and `tool_mode == "none"` does not stop the loop either.
- `src/core/root.zig:962-1003` (`buildToolSchemas`): the built-in definitions (`read`, `edit`, `bash`, ...) are always part of the schemas sent to the model, so the model knows these tools exist even in a session meant to have client tools only.
- `src/core/root.zig:859-861` and `:906-929` (`runEphemeralExploration`, used by `fork_distill`, `distill` and `delegate_async`): `eff_allowed` (default `read`, `bash`) is sent to the server (`:873`), then `self.tools_reg.execute` (`:919`) runs whatever name comes back, `edit` included.
- Same function, `:919`: sub-agents call `tools_reg.execute` directly, not `executeToolGuarded` (`:625-662`). The `pre_tool` deny hooks, the `post_tool` hooks, custom `.zon` tools and the VRAM handoff are all skipped on that path. A project that blocks commands with `.tau/hooks.zon` does not block them for `fork_distill` / `delegate_async`.

**Trigger.** Any of:
- the server ignores the two fields: the documented OpenAI fallback (`docs/SPEC.md`, section 4, "Fallback propre") has no such mask;
- the mask has a hole. Not reviewed here; two things to check on the neutrino side: `ToolMask.isEnabled` (`tool_mask.zig:87-89`) is false when `tool_call_start_id` is null, and neutrino commit `e361c9b` already fixed one "unspellable fallback" in it;
- the model emits a tool call for a name outside the list for any other reason (a tool-call parser accepting text the mask did not see as a call).

**Effect.** A session created with client tools only runs `bash`, `edit` or `read` on the host with the daemon's rights. Concrete case: `~/void/poke-tau` creates every session (commander, pilots, skill builder, planner) with `allowed_tools` set to its `emu_*` tools; nothing in `tau` keeps those sessions away from the shell.

**Direction.**
1. In `runTurn`, before dispatching a call: if `req.allowed_tools` is set and does not contain `tc.name`, or if `req.tool_mode` is `"none"`, do not execute. Append a `.tool` node with a structured error (`error: tool '<name>' is not allowed in this turn`, a dedicated exit code) so the JSONL tree stays valid and the model can recover. Apply it to every branch of the dispatch (client tools, orchestration builtins, MCP, host tools).
2. Same check in `runEphemeralExploration` against `eff_allowed`.
3. Route sub-agent tool calls through `executeToolGuarded` so hooks apply there too (or state in `docs/SPEC.md` why they must not).
4. Optional, costs KV prefix reuse so decide separately: a session-level switch (for instance `host_tools: false` on `POST /sessions`) that leaves the built-ins out of `buildToolSchemas` for frontends that only want client tools.

**What holds.** `validateClientTools` (`:178-216`) rejects client tools that shadow builtins or host tools. Nested delegation is refused in sub-agents (`:908-918`). `pre_tool` hooks do run on the main-turn path (`:635`).

Source: read-only review of 2026-12-15 at `c55227f` (nothing compiled, nothing run). The neutrino mask itself was not read beyond the lines cited.

## Exit Criteria
- Unit test with `MockClient`: a turn with `allowed_tools = ["read"]` whose completion returns a `bash` call writes a `.tool` error node, runs nothing (a marker file is not created), and the turn continues.
- Unit test: `tool_mode = "none"` with a returned tool call executes nothing.
- Unit test: `runEphemeralExploration` with the default tools refuses a returned `edit` call.
- Unit test: a `pre_tool` hook exiting `2` blocks a `bash` call made by a `fork_distill` sub-agent.
- `zig build test` and `zig build lint` (`0` warnings) pass.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 OPEN -> CLOSED: Enforced `isToolAllowed(tool_mode, allowed_tools, name)` at execution time across every dispatch branch in `core.Engine.runTurn` (including client-tool pre-registration) and `explore.runEphemeralExploration`, emitting structured `.tool` error nodes (`exit_code = 126`). Routed sub-agent tool execution through `executeToolGuarded` so `pre_tool` deny hooks, `post_tool` hooks, custom `.zon` tools, and VRAM handoff apply in `fork_distill` / `delegate_async`. Verified with 4 deterministic unit tests (allowed_tools, tool_mode=none, sub-agent edit denial, sub-agent pre_tool exit-2 hook), `zig build test` (11/11), `zig build lint` (`No issues!`), and ReleaseSafe rebuild.
