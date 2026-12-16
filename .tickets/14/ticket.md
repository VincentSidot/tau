---
id: 14
title: "tau imagine Palier 3: CPU System-1 Image Decision & Verifier Sidecar (0 VRAM: RapidOCR, YOLOv8n, SigLIP2, DINOv2, DreamSim)"
status: CLOSED
priority: medium
area: tools
target: tau-imagine
depends: 12
created: 2026-12-15
---

## Description

Add a lightweight **0 MiB VRAM CPU** System-1 decision/verification sidecar (exposed as a local stdio MCP server configured via `mcp.zon`) that runs in `< 250 ms` **while the DiT stays hot in RTX 3090 VRAM**, eliminating VLM blind spots and enabling fast Best-of-N pruning before waking Qwen4 Vision:

1. **Deterministic Text & Ideogram BBox Verifier — `RapidOCR` (`PP-OCRv4` ONNX, ~10 MB, 15-50 ms)**:
   - Reads rendered text + exact `0-1000 [y0,x0,y1,x1]` bboxes.
   - For Ideogram 4.6 JSON prompts (`tau#12`): compares every `"type": "text"` element's planned bbox & exact string against OCR output (`edit_distance` + `IoU`).
   - Also screens SearXNG web candidates for heavy watermarks / text clutter.
2. **Deterministic Region & Anatomy Grounding — `YOLOv8n` (~18 MB total, ~150-200 ms)**:
   - Reuses existing weights in `[redacted]` (`face_yolov8n.pt`, `hand_yolov8n.pt`, `person_yolov8n-seg.pt`) + optional `Florence-2-base` INT8 ONNX for open-vocabulary queries.
   - Pre-injects exact boxes & counts into the Auditor brief (`tau#13`) and produces proactive **auto-crops** (`[overview, face_crop, hand_crop, text_crop]`) so Qwen4 Vision catches micro-defects at a fraction of visual tokens.
3. **Fast Semantic Alignment, Reference Drift & Diversity Guard — `SigLIP 2-Base` + `DINOv2-S/B` (+ optional `DreamSim` single-branch / capped `PickScore`)**:
   - **Best-of-N pruning**: ranks `K=4..8` fast `DiCache` drafts and enforces a minimum pairwise `DINOv2` distance between the top-2 survivors (preventing near-duplicate clones; caps aesthetic weight to prevent reward hacking).
   - **Reference & Edit Drift Score**: computes `cos(DINOv2)` / `DreamSim` between `source 0` / `ref_rNN` and `iter N` to trigger `tau#13`'s auto-fork anti-drift rule objectively.
   - **SearXNG Pre-Scrubbing**: ranks/filters raw web image candidates by resolution + `SigLIP 2` entity similarity before downloading or sending to Qwen4 Vision.
4. **System-1 -> System-2 Cascade**:
   - Combines CPU System-1 signals with `neutrino#113` (`POST /v1/vision/score` 1-pass `VQAScore`) for calibrated stop / refine / escalate decisions, and shares upstream prompt-routing findings with `tau#11`.

## Relations
- **Depends on (`tau`)**: `#12` (`ToolResult.images`, Artifact Store, MCP bridge).
- **Feeds (`tau`)**: `#13` (`tau imagine` Art-Director loop), `#16` (V2 Progressive Seed Pruning & Taste Memory).
- **Related (`tau`)**: `#11` (upstream text decision router for `Direct vs Research vs Ideogram vs Qwen-Image`).
- **Pairs with / Specialized by (cross-repo `neutrino`)**: `neutrino#113` (1-pass `VQAScore` System-2), `neutrino#114` (Pass 2 pure-Zig NVPTX GPU port of `SigLIP 2` + `DINOv2` once validated here).

## Exit Criteria
- Local stdio MCP server exposes `verify_ocr`, `detect_regions`, `score_candidates` (SigLIP2 + DINOv2 + diversity filter), and `scrub_web_refs` at `0 MiB` GPU VRAM (`nvidia-smi` delta = `0`).
- End-to-end latency `<= 300 ms` per image on CPU for OCR + YOLO + SigLIP2/DINOv2; validated on real `Qwen-Image-2.1` and `Ideogram 4.6` outputs (text accuracy, ref-drift detection, and Ideogram planned-vs-detected bbox IoU).
- Transparent fallback when sidecar is not configured (`tau imagine` still works cleanly with VLM-only tools).
