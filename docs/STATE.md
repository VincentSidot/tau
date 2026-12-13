# State of `tau`

All V0 milestones (**M0 → M4**) are implemented and verified (2026-12-13).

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
