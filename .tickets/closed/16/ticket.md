---
id: 16
title: "tau imagine V2: RGBA layered composition, Reverse Layout (Ref-to-JSON), Progressive Seed Pruning, Contact-Sheet Merge, Asset Lock & Taste Memory"
status: CLOSED
priority: low
area: core
target: tau-imagine-v2
depends: 13, 14, 15
created: 2026-12-15
---

## Description

Post-V1 high-leverage extensions identified during the 2024-2026 agentic image generation research survey, deferred cleanly out of V1 to keep V1 fast to ship:

1. **Native RGBA Layer Decomposition & Harmonization** (`Qwen-Image-2.1` `rgba=true`, inspired by `LayerDiffuse` / `Qwen-Image-Layered`):
   - Generate RGB backdrop and foreground subjects/props/badges as separate linked RGBA DAG nodes, composite deterministically on CPU, and run an optional low-denoise (`neutrino#112`) lighting/shadow harmonization pass -> zero drift on untouched layers across arbitrary follow-up edits.
2. **Reverse Layout (`Ref-to-JSON`)**:
   - Given a wireframe, poster, or screenshot reference, extract an Ideogram 4.6 `compositional_deconstruction` JSON (with exact `0-1000` bboxes via Qwen4 Vision + `tau#14` YOLO/RapidOCR) so the agent can restyle or replace elements while locking the exact composition.
3. **Progressive Seed Pruning (PSP, ECCV 2026)**:
   - Mid-trajectory $\hat{x}_0$ pruning (~40% steps, respecting `DOG-Trim` early-step bias guards + `DINOv2` diversity repulsion) to cut Best-of-8 DiT compute by ~2-3x.
4. **Interactive Contact Sheet, DAG Multi-Parent Merge, Asset Lock & User Taste Memory**:
   - Optional *"autonomy dial"* pausing after fast draft sweep to let the user pick or merge branches (*"blend composition of #1 with lighting of #3"* via multi-ref `Qwen-Image-2.1`).
   - **Lock Asset**: generate/pin an immutable RGBA hero portrait or 3-view turnaround sheet verified across shots with `ArcFace`/`DINOv2`.
   - **Taste Memory**: log starred vs discarded DAG branches (SigLIP2 embeddings + negative preferences) as soft priors for future sessions.
5. **Voice Co-Piloting (`tau voice` + `tau imagine` shared `session_id`)**:
   - Deferred explicitly out of V1 (no audio-to-image in V1); once V1 is solid, allow `tau voice` and the Web UI to attach to the same `tau daemon` `session_id` simultaneously.

## Relations
- **Depends on (`tau`)**: `#13` (Art-Director loop), `#14` (System-1 verifier sidecar), `#15` (Web UI).
- **Related (cross-repo `neutrino`)**: `neutrino#112` (low-denoise harmonization), `neutrino#114` (NVPTX `SigLIP 2` + `DINOv2` for fast PSP & Taste Memory).

## Exit Criteria
- Each sub-feature promoted into an executable implementation ticket with measurable latency/quality metrics once V1 (`tau#12..15` + `neutrino#111..113`) is proven in daily use.


## Log

- 2026-12-28 note: Superseded: tau-imagine frontend work is replaced by tau-studio (V2 Asset Lock, Taste Memory & Contact-Sheet already landed in cbfc315).
- 2026-12-28 OPEN -> CLOSED
