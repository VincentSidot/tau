---
id: 11
title: Research benchmark for adaptive thinking=auto decision router (ThinkingBudgetRouter vs Kev-0.8B vs Qwen4 probe)
status: OPEN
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
