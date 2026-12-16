---
id: 15
title: "tau imagine Palier 4: Lightweight Web UI wired directly to tau daemon (SSE feed, wipe diff, DAG fork, Ideogram bbox canvas & VRAM bars)"
status: CLOSED
priority: medium
area: ui
target: tau-imagine
depends: 12, 13
created: 2026-12-15
---

## Description

Provide a clean, zero-Python-backend Web UI for `tau imagine` wired directly to `tau daemon` HTTP + SSE routes (`/sessions/{id}/events`, `/turns`, `/fork`, `/rollback`, `/cancel`, `/capabilities`, `/llm/telemetry`) — repurposing/trimming the Svelte 5 frontend lessons from `[redacted]` without duplicating any backend logic:

1. **Live Session Feed & Controls**:
   - Prompt/brief input, mode selector (`generate` / `edit`), model picker populated dynamically from `GET /capabilities` (`auto`, `qwen-image-2.1`, `ideogram-4.6`), drag-and-drop reference images, foldable thinking/DSG checklist progress, and iteration gallery with System-1 badges (`OCR`, `Ref Sim`, `Audit`).
2. **Wipe Comparator**:
   - Interactive before/after slider (and keyboard nudge) between any two artifacts (`source 0`, `iter A`, `iter B`, `final`) to spot subtle edit drift immediately.
3. **First-Class DAG Controls**:
   - One-click **Fork from iter N** or **Rollback to iter N** directly on any gallery card (preserving `neutrino`'s exact KV cache prefix of that iteration) + branch switcher.
4. **Interactive Ideogram 4.6 BBox Canvas**:
   - Overlay `compositional_deconstruction.elements[].bbox` directly on the image; allow dragging/resizing boxes or editing literal `"text"` strings inline and clicking **Re-render (same seed)** to send a surgical JSON patch through `tau`.
5. **Live `VramArbiter` Telemetry Bar**:
   - Reuse `GET /llm/telemetry` (same atomic breakdown as `tau voice`: `core`, elastic `moe`, `kv`, `img`, `vis`, Host RAM) so the user sees VRAM arbitration live during generation.

## Relations
- **Depends on (`tau`)**: `#12` (Artifact Store, `/capabilities`, native image tools), `#13` (`tau imagine` Art-Director loop & events).
- **Depends on (cross-repo `neutrino`)**: `neutrino#111` (`GET /v1/capabilities`).
- **Unblocks (`tau`)**: `#16` (V2 Contact-Sheet Merge, RGBA layer view, Asset Lock UI).

## Exit Criteria
- Static build served cleanly (via `tau daemon` or lightweight dev server) with zero Python backend required; page refresh mid-run reattaches cleanly from session DAG/SSE.
- Verified end-to-end: start generation, drop a ref image, inspect wipe diff, fork from iter #1, move an Ideogram bbox and re-render with same seed, and watch live VRAM telemetry.
