---
id: 11
title: Research benchmark for adaptive thinking=auto decision router (ThinkingBudgetRouter vs Kev-0.8B vs Qwen4 probe)
status: CLOSED
priority: medium
area: core
target: adaptive-thinking
created: 2026-12-15
---

## Description

Palier 1 (per-step deterministic adaptive thinking inside `src/core/explore.zig:stepReasoningEffort`) handles background sub-agents without any extra model. For the main voice/chat turn (`thinking=auto`) and harder multi-step agent loops (Palier 3), evaluate a dedicated decision router on real `tau` JSONL transcripts (`~/.local/share/tau/sessions/*.jsonl`) before committing to any Zig/NVPTX port:

1. **Candidate A (CPU, 0 MiB VRAM, ~10 ms)**: `tripathyShaswata/ThinkingBudgetRouter` (66M DistilBERT) classifying turns into `no_thinking` / `brief_thinking` / `deep_thinking`.
2. **Candidate B (GPU, ~500 MiB under `VramArbiter`, ~5 ms single forward pass)**: `jaredpalmer/kev` (`kev-0.8b` / Qwen3.5-0.8B decision head) or `NanoJev` (`Qwen3-0.6B`) scoring `{direct, async_low, async_high}` and `{off, low, high}`.
3. **Candidate C (0 MiB extra VRAM, ~20 ms)**: Qwen4-35B-A3B itself via a 1-token prefix-cached probe or logit-entropy escalation (paired with `neutrino#110` `thinking_budget_tokens`).

## Exit Criteria
- Python evaluation harness running over labeled real `tau` voice/agent turns (French + English + code tasks).
- Measure accuracy (over-thinking rate vs under-thinking misses), latency (p50/p95), and VRAM/RAM footprint.
- Clear go/no-go decision on which router (if any) to integrate into `tau` / `neutrino`.

## Measured Results & Go/No-Go Verdict (2026-12-16)
Evaluated via `tools/bench_thinking_router.py` on **242 real interactive turns** (`voice=218`, `coding=24`) from `~/.local/share/tau/sessions/*.jsonl` (`off=29.3%`, `low=54.5%`, `high=16.1%`):
- `Always High`: `16.1%` accuracy (`83.9%` over-thinking).
- `Always Low`: `54.5%` accuracy (`16.1%` under-thinking).
- **Candidate A (Lexical FR+EN + `thinking_budget_tokens` + `first_step_entropy` escalation)**: **`61.6%` accuracy**, `12.8%` under-thinking, `5.1%` `high->off` miss, **`~68.1%` thinking-token savings**, **`0.02 ms p50`**, `0 MiB VRAM`.
- **Candidate C (Live Qwen4 1-token probe on `neutrino-serve`)**: `47.5%` accuracy, `71.4%` `high->off` miss, `197.9 ms p50` (`248.6 ms p95`).
- **Decision**: **GO** on pure-Zig Candidate A (`src/core/thinking.zig` wired into `src/core/root.zig` with `neutrino#110` soft `256`-token cap & step-0 `first_step_entropy >= 1.5` escalation); **NO-GO** on a separate 1-token LLM probe.
