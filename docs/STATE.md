# State of `tau`

All V0 milestones (**M0 → M4**) and post-M4 voice/QA tracks are implemented and verified (last update: 2026-12-15; 9/9 tickets closed).

## Implemented
- **Single static pure-Zig (`0.17.1`, no libc) binary** `tau` (`1.1 MiB` stripped ELF in `zig-out/bin/tau`).
- `src/protocol/`: shared wire types (`SessionNode`, `SessionRefs`, `BranchRef`, `TurnRequest`, `TurnEvent`, `ForkRequest`, `DistillRequest`, `CompactRequest`).
- `src/store/`: append-only JSONL session trees (`<id>.jsonl`) + atomic `<id>.refs.json` pointers (`createSession`, `appendNodeOnBranch`, `forkBranch`, `linearizeBranch`, `rollback`, `commitCompact`, `listSessions`, `deleteSession`).
- `src/tools/`:
  - 4 core primitives (`read`, `edit`, `bash`, `fork_distill`).
  - `src/tools/config.zig`: live per-turn merge of `~/.config/tau/` + `<cwd>/.tau/` (`.zon` custom tools with `gpu_vram_mib`, `hooks.zon` `pre_tool`/`post_tool`/`on_compact`, `mcp.zon`).
- `src/mcp/`: minimal zero-dependency JSON-RPC 2.0 MCP stdio client (`initialize`, `tools/list`, `tools/call`, server `instructions` capture) ready for `kerr`.
- `src/llm/`: streaming HTTP/1.1 + SSE client (`src/llm/sse.zig` + `HttpClient`, multimodal `image_url`, `tool_mode`, `allowed_tools`, `cache_namespace`, `cache_policy`, `DELETE /v1/cache/namespace/:ns`, `POST /v1/vram/budget`) + deterministic `MockClient`.
- `src/core/`: pure multi-step agent loop (`runTurn`, `runDistill`, `runCompact`, `fork_distill`, `pre_tool` deny enforcement, automatic VRAM handoff, MCP bridge).
- `src/daemon/`: multi-threaded HTTP/1.1 + SSE server over Unix socket or TCP (`/health`, `/tools`, `/sessions`, `/turns`, `/fork`, `/distill`, `/compact`, `/rollback`, `/cancel`).
- `src/cli/`: thin stateless CLI (`args.zig`, `http.zig`, `root.zig`) with fail-fast (no auto-start), `--json`, `--image`, `--branch`, `--tool-mode`, `--allowed-tools`, piped `stdin`.
- `zlinter`: **0 errors, 0 warnings** across all 8 modules.
- **Live GPU E2E verified** against `neutrino-serve` (`full-1m`, Qwen4-35B-A3B, RTX 3090, peak `22,298 MiB`, `1950 MHz`, `47.1 °C`): multi-step `read` (`cached 576/695`), custom `.zon` GPU tool with real `/v1/vram/budget` handoff (`GPU_HANDOFF_OK`), multimodal `--image test-1.jpeg` (*folded copy of The New York Times newspaper*), `tau distill` (1 clean parent node), and `tau compact` (`evicted_cache: true`, `* n13 <- n1 [compact]`).

## Post-M4 Additions (2026-12-14 → 2026-12-15)
- **Interactive frontends**: `tau chat` (streaming ANSI REPL + `Ctrl+C` turn cancel) and `tau voice` (full-screen TUI over shared `src/tui/`, PipeWire/PulseAudio on Linux + `sox` CoreAudio on macOS, continuous word-in/frame-out VoXtream3 TTS tunnel `/v1/audio/speech/stream`, `188–229 ms` warm E2E TTFA, exact UTF-8 `heard_bytes` barge-in, Spacebar mute/unmute).
- **Hands-free full-duplex voice (`src/voice/hands_free.zig`, Jev-Tiny)**: semantic End-of-Utterance (EOU), smart barge-in vs backchannel filtering, and French vocal mood detection via `neutrino-serve` `/v1/audio/decide` & `/v1/audio/transcriptions?mood=true`.
- **Async background tasks (`#76`, hardened in `#6`)**: `delegate_async` / `task_status` / `cancel_task` with automatic main-model wakeup (`source="task"`), anti-loop guard, orphan `tool_call` race fix, grounded `distill_prompt`, and 3-state voice interrupt policy.
- **Core execution-time tool enforcement (`#8`)**: `core` enforces `allowed_tools` / `tool_mode` directly at execution time on both main turns and sub-agents (in addition to `neutrino`'s sampler mask).
- **Cross-platform & standalone**: portable `std.posix` Linux (`x86_64` static ELF) + macOS (`aarch64-macos` Mach-O) builds, plus explicit ephemeral in-process `--no-daemon` (`--standalone`) mode (`--neutrino` / `TAU_NEUTRINO`).
- **Frontend `client_tools` protocol (HTTP/1.1 + SSE, zero WebSocket)**: session-pinned `client_tools` on `POST /sessions` (400 collision rejection against host tools & reserved orchestration builtins), parallel batch `tool_call_request` SSE events + `: ping` / `POLLHUP` heartbeat, `POST /sessions/:id/tool_result` with multimodal `images` support (`role: "tool"` `image_url` serialization), `timeout_ms: 0` unlimited wait, and synthetic `124`/`130` error nodes.
- **QA & code-quality hardening (`#9`, 2026-12-15)**: expanded `zlinter` (`no_hidden_allocations`, `require_errdefer_dealloc`, `no_panic`, `no_literal_only_bool_expression`, `no_redundant_comptime`, `no_global_vars`, plus custom `no_debug_print` & `no_sse_json_value`), `std.testing.fuzz` + `checkAllAllocationFailures` (caught & fixed a real `args`/slice OOM leak in `src/llm/sse.zig:finish`) + 40-frame 0-alloc `TuiRenderer` test + daemon malformed-HTTP / zero-FD-leak test + `tau <-> neutrino-serve` wire contract tests, `zig build check-targets` (`x86_64-linux-none` + `aarch64-macos`), `tools/qa.py` (`zig build qa` / `qa-full`), and strict 0-warning `.githooks/pre-commit` + `.githooks/pre-push`.
- **Voice expressive style tags & spoken-form UX (`#7`, 2026-12-15)**: zero-allocation streaming `StyleTagFilter` in `src/voice/splitter.zig` parsing `[neutral]`/`[warm]`/`[excited]`/`[calm]`/`[serious]` across split SSE deltas (preserving unknown `[foo]` verbatim and 1:1 `heard_bytes`), forwarding `style` over `/v1/audio/speech/stream` and `/v1/audio/speech` (aligned with `neutrino#105` 6-slot LRU), plus `Jev-Tiny` mood → style adaptation and French spoken-form rules in `default_voice_persona`.
