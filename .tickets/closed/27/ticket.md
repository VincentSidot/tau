---
id: 27
title: Multi-model discovery, selection & live hot-swap against Neutrino Unified AI Daemon (:13703)
status: CLOSED
priority: high
area: core
target: neutrino-daemon
created: 2026-12-19
---

## Description

Support model discovery, per-session/CLI selection, and live hot-swapping against the **Neutrino Unified AI Daemon** (`neutrino.service` on `http://127.0.0.1:13703`, shipped in `neutrino` `#147`–`#149`).

### Neutrino Unified AI Daemon Contract (`127.0.0.1:13703`)
- **Mutually exclusive LLM residency**: at most one LLM is loaded in VRAM at a time (`unloaded` | `nemochonk-nano-95b-a7b` | `qwen4-35b-a3b`), while all auxiliary engines (STT, TTS, Jev, ImageGen 1+2, RAG Embed/Rerank, CPU Guard) remain continuously available at `0 MiB` VRAM at rest.
- **Zero autoload on `GET`**:
  - `GET /v1/models` (alias `GET /models`): returns configured presets with `id`, `source: "preset"`, `architecture`, `max_model_len`, `capabilities.vision`, `description`, `vram_mib` (when loaded), and `status: { "value": "loaded" | "loading" | "unloaded" }`.
  - `GET /health` & `GET /v1/metrics`: return `"model": "none"` when unloaded (`max_ctx: 0`), never triggering autoload.
- **Explicit lifecycle control**:
  - `POST /v1/models/load` (`{"model": "<id>"}`) → unloads active LLM (reclaiming VRAM + Linux page cache, preserving L3 NVMe KV), loads `<id>`, returns `{"success": true, "model": "<id>"}`. Returns `409 Conflict` if requests are in flight, `404` on unknown ID, `500` on load failure.
  - `POST /v1/models/unload` (`{"model": "<id>", "force": false}` or `{}`) → returns `{"success": true}` (`force: true` cancels in-flight generation before unloading).
- **Inference-time autoload & errors**:
  - `POST /v1/chat/completions` with `"model": "<id>"` automatically loads/swaps to `<id>` when `autoload_on_request = true` (when idle).
  - Returns `503 Service Unavailable` when unloaded with `default_model = null` and no `"model"` specified, or `409 Conflict` if a swap is blocked by another active turn.

### Scope in `tau`

1. **Default Neutrino daemon URL (`:13703`)**:
   - Update default `neutrino_url` from `http://127.0.0.1:8081` to `http://127.0.0.1:13703` across `src/daemon/root.zig`, `src/cli/args.zig`, `src/cli/root.zig`, and tests (still overridable via `--neutrino` / `TAU_NEUTRINO`).
2. **Neutrino model catalog & lifecycle client (`src/llm/`)**:
   - Add typed `ModelEntry` (`id`, `architecture`, `max_model_len`, `vision`, `status: loaded|loading|unloaded`, `vram_mib`, `description`) and HTTP helpers in `src/llm/root.zig`:
     - `listModels()` → `GET /v1/models`
     - `loadModel(id)` → `POST /v1/models/load` (generous timeout `>= 120 s` for cold Qwen4/NemoChonk swaps)
     - `unloadModel(id_opt, force)` → `POST /v1/models/unload`
   - Always forward the selected `model` ID in `POST /v1/chat/completions` payloads (`src/llm/encode.zig`) instead of omitting it or hardcoding a single server-reported name, so Neutrino's `autoload_on_request` knows which preset to load when booting unloaded!
   - Handle `503` (no model loaded) and `409` (model busy during swap) cleanly with actionable messages in `tau`.
3. **Daemon routes & session model state (`src/daemon/`)**:
   - Expose daemon endpoints (e.g. `GET /models`, `POST /models/load`, `POST /models/unload`) forwarding to Neutrino and broadcasting model-change / loading status updates to connected `tau chat` clients.
   - Track the active/preferred model in daemon state and refresh `max_ctx` + capabilities (`vision`, `max_slots`, `judge`, `latent_steps`) after every model load/swap (critical because `nemochonk-nano-95b-a7b` has `max_slots = 1` whereas `qwen4-35b-a3b` has `max_slots = 8` and different `max_ctx`!).
   - Guard against mid-turn swaps: warn/block `/model switch` if sub-agents or turns are running unless `--force` is passed (cancelling active turns cleanly first).
4. **CLI & TUI UX (`src/cli/args.zig`, `src/cli/slash.zig`, `src/cli/chat_tui*.zig`)**:
   - CLI flags: `tau chat --model <id>` (and `tau models` / `tau models use <id>` / `tau models unload` subcommands or equivalents).
   - Slash commands in `tau chat` (`src/cli/slash.zig`):
     - `/model` (no args): list available presets from `GET /v1/models` with status (`loaded` / `unloaded`, arch, ctx, VRAM) — or open a compact interactive TUI picker modal (similar to permissions/agents modal).
     - `/model <id>` (or `/model switch <id>`): trigger `POST /v1/models/load {"model":"<id>"}` with non-blocking loading indicator in the TUI status bar (`loading qwen4-35b-a3b...`), then refresh `ctx` / capabilities / status bar once loaded.
     - `/model unload [--force]`: trigger `POST /v1/models/unload` to free VRAM back to `0 MiB` LLM.
   - Handle unloaded daemon gracefully on `tau chat` startup: do NOT crash when `GET /health` reports `model = "none"` and `max_ctx = 0`; show `model: unloaded` in the status bar and either prompt `/model <id>` or auto-select the configured/default model.

### Exit Criteria
- `tau daemon` connects to `http://127.0.0.1:13703` by default even when Neutrino is booted unloaded (`model = "none"`).
- `tau chat` lists presets via `/model`, hot-swaps between `nemochonk-nano-95b-a7b` and `qwen4-35b-a3b` via `/model <id>` without restarting `tau`, updates status bar `model` & `max_ctx` & capabilities live, and cleanly unloads via `/model unload`.
- Unit tests cover `GET /v1/models` parsing, `POST /v1/models/{load,unload}`, `503`/`409` handling, unloaded boot (`max_ctx = 0`), and slash-command parsing (`zig build qa` green).

## Log

- 2026-12-19 created (OPEN)
- 2026-12-28 note: Shipped in 3a3be6a (Neutrino :13703 multi-model discovery, /model picker & live hot-swap).
- 2026-12-28 OPEN -> CLOSED

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
