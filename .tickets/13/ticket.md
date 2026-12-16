---
id: 13
title: "tau imagine Palier 2: Art-Director loop (DSG checklist, Researcher/SearXNG, blind pairwise Auditor, Refiner & DAG anti-drift)"
status: CLOSED
priority: high
area: core
target: tau-imagine
depends: 12
created: 2026-12-15
---

## Description

Implement the complete multimodal agentic image-generation product loop (`tau imagine`) on top of `tau`'s DAG sessions (`fork`, `distill`, `rollback`, `compact`) — incorporating hard-won lessons from `[redacted]` and 2024-2026 SOTA research (V1: CLI/daemon + Web UI, no audio-to-image):

1. **KV-cache-optimal DAG architecture**:
   - Director branch stays **strictly append-only** (100% KV prefix hit across iterations; zero retro-pruning).
   - `Researcher`, `Auditor`, `Refiner`, and exploratory `inspect_region` passes run on **`fork_distill` ephemeral branches** (zero visual bloat in the director prefix).
   - Iteration ledger compaction (`tau compact` template) for long runs: preserves original brief, standing constraints, `#N | seed | model | prompt | audit` ledger, and durable refs.
2. **Canonical Scene Spec + DSG Atomic Checklist**:
   - Upfront planning decomposes the user request into a concise structured Scene Spec (slot-patched across turns to prevent prompt bloat/oscillation; directly mapped to `compositional_deconstruction` JSON for Ideogram 4.6) + an atomic Yes/No **Davidson Scene Graph (DSG) anti-regression checklist** verified on every round.
3. **Swap-Minimized Macro-Batching & Cross-Model Routing**:
   - Route automatically between `Ideogram 4.6` (layout/posters/typography/JSON bbox) and `Qwen-Image-2.1` (photoreal/multi-ref/edit/RGBA), plus optional cross-model chaining (`Ideogram 4.6` layout -> `Qwen-Image-2.1` multi-ref transfer).
   - Run **Best-of-N (`K=4..6`) fast drafts** (`DiCache`/`TaylorSeer` + `0 ms` TE `PromptCondCache`, via `neutrino#112`) in one `VramArbiter` window, prune with System-1 (`tau#14`), and polish top-2 diverse candidates.
4. **Gap-Triggered `search_reference` Researcher (`fork_distill` + SearXNG)**:
   - Triggered only when the request involves real-world/niche/specific visual facts (`RealRAG` / `Gen-Searcher` principle — skip on purely creative prompts).
   - Sub-dimensional web + image search via self-hosted SearXNG (`[redacted]`), CPU pre-scrubbing (`tau#14`), visual inspection by the researcher, returning compact visual facts + 1-3 normalized `ref_rNN.png` with explicit **role tags** for multi-ref `edit_image`.
5. **Blind Pairwise Auditor (`fork_distill`) & Anti-Drift DAG Policy**:
   - Isolated context (never sees director reasoning -> kills VLM sycophancy); evaluates with `VIEScore`/`EditScore` rubric `sqrt(SC * min(PQ, RC))`, randomized A/B pairwise comparison on top-2 candidates, and auto-cropped faces/hands/text regions.
   - **Hard anti-drift rule**: cap linear edit depth at `<= 2`; on drift or regression, **auto-fork from the last clean DAG ancestor** with `[clean_ancestor, target_refs]`. Stop rule: max 3 refinement rounds, or 2 consecutive rejects without new issues -> finish best or `ask_user`.
6. **Self-Enhancement Refiner (`thinking=off`)**:
   - One short bounded call describes the winning image factually (quoting exact readable text verbatim, no new inventions) before running the final high-quality / low-denoise (`neutrino#112`) pass.
7. **CLI entry point (`tau imagine`)**:
   - `tau imagine "<request>" [--ref img.png ...] [--edit base.png] [--model auto|qwen-image-2.1|ideogram-4.6] [--iters 4] [--budget-drafts 4]`.

## Relations
- **Depends on (`tau`)**: `#12` (capability discovery, `ToolResult.images`, Artifact Store, native image tools).
- **Depends on / Enhanced by (cross-repo `neutrino`)**: `neutrino#111` (required: dual-model + capabilities), `neutrino#112` (enables low-denoise Refiner & single-window multi-seed macro-batching), `neutrino#113` (enables 1-pass `VQAScore` on DSG checklist).
- **Enhanced by (`tau`)**: `#14` (CPU System-1 verifier sidecar plugs cleanly into draft pruning, OCR/bbox verification, and SearXNG scrubbing).
- **Blocks (`tau`)**: `#15` (`tau imagine` Web UI), `#16` (V2 RGBA layers / PSP / Reverse Layout).

## Exit Criteria
- `tau imagine` runs end-to-end in both `generate` (with optional `search_reference`) and `edit` / `ref-to-image` modes, producing `iters/`, audit reports, and `final.png` with strictly append-only director KV prefix.
- Unit tests verify DSG checklist tracking, anti-drift ancestor auto-fork (`depth > 2`), duplicate `(prompt, seed, aspect)` rejection, and JSON-patch prompt updates.
- `python3 tools/qa.py --full` passes (0 warnings).
