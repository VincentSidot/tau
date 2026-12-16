---
id: 17
title: "Architecture Option B: split tau single-binary kernel from standalone apps/ (tau-assistant, tau-imagine)"
status: CLOSED
priority: high
area: core
target: tau-suite
created: 2026-12-16
closed: 2026-12-16
---

## Description

Separate `tau` cleanly into a single-binary generic agent kernel + standalone vertical apps in the same monorepo (`apps/`):

1. **`tau` (single binary, `src/`)**:
   - Generic `tau daemon` + CLI + TUI (`tau chat`).
   - Owns all AI model primitives so downstream apps never talk to `neutrino-serve` directly:
     - Sessions DAG (`/sessions/*`, SSE turns, `client_tools` with multimodal `images`, `fork`, `distill`, `compact`, `rollback`, `heard`, `tasks`)
     - Stateless ephemeral 1-shot LLM/VLM (`POST /complete`)
     - Audio proxy (`/v1/audio/*`), Image & Vision proxy (`/v1/images/generations`, `/v1/images/edits`, `/v1/vision/score`)
     - Generic session Artifact Store (`/sessions/:id/artifacts*`, including `PUT` for remote TCP clients)
     - Multimodal MCP stdio bridge (`type: "image"` blocks -> `ToolResult.images`)
     - `/capabilities`, `/vram`, `/llm/telemetry`
   - Zero vertical product logic (`voice/` and `imagine*` removed from `src/`).

2. **`tau-assistant` (`apps/tau-assistant/`)**:
   - Standalone binary extracted from `src/voice/` (hands-free/PTT voice TUI + headless benchmark), importing only `protocol`, `http`, `tui`.

3. **`tau-imagine` (`apps/tau-imagine/`)**:
   - Standalone binary extracted from `imagine` tools, PNG codec, Art-Director guardrails, V2 tools, CLI, embedded Studio Web UI (`tau-imagine studio`), and CPU System-1 MCP sidecar (`apps/tau-imagine/sidecars/image_verifier/`).
   - Talks exclusively to `tau daemon` (registers tools via `client_tools`, executes image/vision/1-shot LLM calls via `/v1/images/*`, `/v1/vision/score`, `/complete`, `/sessions/:id/artifacts*`).

## Exit Criteria
- `zig build` builds the clean single-binary `tau` with zero `voice` or `imagine` code.
- `zig build apps` (or `zig build tau-assistant` / `zig build tau-imagine`) builds the standalone suite binaries.
- `src/` never imports `apps/*` (enforced at compile time in `build.zig`).
- `README.md`, `AGENTS.md`, `docs/STATE.md`, `docs/ai-onboarding.md`, `docs/onboarding/*.md`, `tools/doc_drift.py`, and `tools/qa.py` are fully updated and `python3 tools/qa.py --full` passes 100%.
