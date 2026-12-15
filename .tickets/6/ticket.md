---
id: 6
title: Harden delegate_async sub-agents against hallucinations (fix orphan tool_call race & ground distill_prompt)
status: CLOSED
priority: high
area: core
target: reliability
created: 2026-12-15
---

## Description

Live hands-free voice session (`s-6b207e38-1.jsonl`, 2026-12-15) surfaced two agent reliability issues around `delegate_async` (`src/core/root.zig`):

1. **Sub-agent hallucination without tool calls (`t-2`, `n40 -> n43`)**:
   - Asked to inspect `<repo>` for the VAD gate threshold, sub-agent `t-2` (`reasoning_effort = "high"`) returned in `5 s` with **0 tool calls**, fabricating non-existent files (`src/audio/vad.zig`, `src/audio/config.zig`, `src/audio/pipeline.zig`) and constants (`rms_threshold = 0.015`, `open_hysteresis = 3.0`).
   - On the follow-up `t-3` (`n46 -> n49`, `24 s`), the sub-agent actually executed `bash`/`read`, noticed `src/audio/` did not exist, and reported the exact real code (`src/voice/audio.zig` `ContinuousRing`, `0.014`, `2.8`).

2. **Root causes identified in `src/core/root.zig`**:
   - **Orphan `tool_call` race (`execDelegateAsync` L716 + `runEphemeralExploration` L832)**: `execDelegateAsync` spawns the background worker thread *during* tool execution, **before** the parent turn appends the `.tool` result node for `delegate_async` to the session store. When `runEphemeralExploration` immediately calls `store.linearizeHead(session_id)`, `scratch_nodes` can end with an `assistant` node containing an unresolved `tool_call` followed directly by the `[DISPOSABLE BRANCH]` `user` node, breaking the expected Qwen tool-call chat template structure right before step 0.
   - **Inherited voice persona + under-constrained `distill_prompt` (`L840-845`)**: the disposable branch inherits the parent's concise spoken voice persona (*"Réponds en français parlé clair et bref (1 à 3 phrases)"*) while `distill_prompt` does not explicitly forbid citing file paths, symbols, or numeric constants without first inspecting them via `bash`/`read`.
   - **Note on temperature (`L1015-1020`)**: `defaultTemperatureForEffort("high")` returns `1.0`. **Do not blindly lower temperature** — verify against official Qwen3.5/Qwen4 thinking-mode recommendations first (`temperature = 1.0` is the recommended default in reasoning mode to avoid repetition loops). Fix the structural template bug and grounding prompt first, then measure.

3. **Secondary observation (`thinking=off` parent turn, `n15 -> n16`)**:
   - In `n16`, the fast voice model (`thinking=off`) replied *"Ok, je regarde le code."* **without emitting `delegate_async`**, requiring a manual follow-up (`n19`) before the tool call actually fired. Review voice persona phrasing / tool-use prompting so the parent never claims it started a lookup unless it actually emits `delegate_async` in the same turn.

### Scope
1. **Sanitize `scratch_nodes` tail in `runEphemeralExploration` (`src/core/root.zig`)**:
   - Before appending `distill-0`, strip or pop any trailing `assistant` node with unresolved `tool_calls` (or synthesize/wait for the matching `delegate_async` tool result) so the chat template sent to `neutrino-serve` is always 100 % well-formed (`assistant(tool_calls)` always paired with `.tool`).
2. **Ground `distill_prompt` for factual tool-backed exploration**:
   - Explicitly instruct the disposable branch that it is a factual background investigator (overriding the parent's "1-3 short spoken sentences" voice brevity rule during tool use) and MUST verify file paths, symbols, and numbers via `bash`/`read` before citing them — never guess from memory.
3. **Optional observability / guardrail**:
   - Record `tool_calls_executed` in `ExplorationResult` / `TaskInfo` (or log via scoped `.tasks` logger from `#5`) so `0`-tool-call code searches are immediately visible.
4. **Voice persona polish (`src/voice/root.zig`)**:
   - Clarify in `default_voice_persona` never to say "je regarde / je vérifie" without emitting the tool call in the same response.
5. **Unit tests**:
   - Add a deterministic test in `src/core/root.zig` proving `runEphemeralExploration` never sends an orphan `assistant(tool_calls)` node followed by `.user` to `llm.Client`.

## Exit Criteria
- Unit test verifies `scratch_nodes` passed to `llm.Client` in `runEphemeralExploration` has zero unresolved trailing `tool_calls`.
- `distill_prompt` explicitly requires tool-backed verification before citing paths/constants; `temperature` stays aligned with official Qwen reasoning-mode guidance.
- `zig build test` and `zig build lint` (`0` warnings) pass.

## Log

- 2026-12-15 created (OPEN)
- 2026-12-15 closed (CLOSED): Added `sanitizeTrailingOrphanToolCalls` in `runEphemeralExploration` so unresolved trailing `assistant(tool_calls)` are stripped before `distill-0`, grounded `distill_prompt` to enforce tool-backed verification while preserving `temperature = 1.0` for thinking turns, added `tool_calls_executed` observability on `ExplorationResult`/`TaskInfo`, tightened `default_voice_persona` tool-call rule, and added a deterministic regression test.
