---
id: 12
title: "tau imagine Palier 1: Capability discovery, multimodal ToolResult.images, Artifact Store & native image tools"
status: CLOSED
priority: high
area: core
target: tau-imagine
created: 2026-12-15
---

## Description

Build the shared foundation in `tau` so the agent can discover image capabilities from `neutrino`, visually inspect images returned by tools, manage per-session image artifacts, and drive both `Qwen-Image-2.1` and `Ideogram 4.6` directly (V1 scope: **no audio-to-image**, native `neutrino` image backends only):

1. **Capability discovery (`neutrino` -> `tau`)**:
   - Poll/cache `neutrino`'s `GET /v1/capabilities` and expose it on `tau daemon` (`GET /capabilities` / `/health`).
   - Automatically register native image tools only when `capabilities.image.enabled == true`, injecting model metadata (`qwen-image-2.1` `natural_text` + `rgba`, `ideogram-4.6` `json_bbox`) into tool schemas/instructions.
2. **Multimodal `ToolResult.images` (`src/tools/root.zig`, `src/core/root.zig`, `src/core/mcp_bridge.zig`)**:
   - Extend `ToolResult` with optional `images: [][]const u8` (data URIs) attached directly to `.tool` DAG nodes — matching the existing `client_tools` path (`src/core/root.zig:430-439`) so built-in, custom `.zon`, and MCP tools can return images directly into Qwen4 Vision's context.
3. **Per-session Artifact Store (`~/.local/share/tau/sessions/<id>/artifacts/`)**:
   - Deterministic layout: `refs/` (user uploads & web refs `ref_rNN.png`), `iters/` (`iter_NN.png` + JSON metadata: prompt/spec, seed, model, parent source, timings), `crops/`, `final.png`.
   - Stable addressing across tools: `source 0` (edit base image), `iter N`, `ref_rNN`.
4. **Native V1 image tools + Ideogram 4.6 JSON bbox linter**:
   - `generate_image` (supports `model`, `prompt`, `aspect`/`size`, `seed`/`seeds`, `steps`, `acceleration: "draft"|"quality"`, `rgba`).
   - `edit_image` (multi-ref `sources: [0, "ref_r01", ...]`, `denoise`, `model`).
   - `inspect_region` (crop & zoom on `0-1000 [y0,x0,y1,x1]` grid with anti-re-zoom guard `IoU > 0.6`).
   - `compare_images` (side-by-side labelled A/B PNG composite).
   - **Static Ideogram 4.6 JSON bbox validator (0 ms pre-GPU)**: validates `compositional_deconstruction.elements` (`bbox` within `[0,1000]`, matching `aspect_ratio`, literal text isolated in `"text"`, accidental overlap warning between `"text"` boxes) before spending any GPU time.

## Relations
- **Depends on (cross-repo `neutrino`)**: `neutrino#111` (`GET /v1/capabilities` & dual-model `Qwen-Image-2.1` + `Ideogram 4.6`).
- **Blocks (`tau`)**: `#13` (Art-Director loop & Researcher/Auditor/Refiner), `#14` (CPU System-1 verifier sidecar), `#15` (`tau imagine` Web UI).

## Exit Criteria
- Unit tests cover `ToolResult.images` persistence/LLM serialization, Artifact Store addressing, `inspect_region` IoU anti-loop, `compare_images` A/B composite, and Ideogram JSON bbox linter.
- Live E2E test against `neutrino-serve` generates an image, sees it via Qwen4 Vision in the same turn, and runs `inspect_region` / `edit_image`.
- `python3 tools/qa.py --full` passes (0 warnings, all files within line budgets).
