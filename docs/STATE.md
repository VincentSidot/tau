# State of `tau`

Current milestone: **M0 — Squelette** (2026-12-13).

## Implemented
- Single static pure-Zig (`0.17.1`, no libc) binary `tau` (`zig-out/bin/tau`).
- 7-module architecture scaffold (`protocol`, `store`, `llm`, `tools`, `core`, `daemon`, `cli`).
- `tau daemon` HTTP/1.1 server on Unix domain socket (`$XDG_RUNTIME_DIR/tau/taud.sock` or `--socket`) or TCP (`--listen host:port`) exposing `GET /health` and `GET /tools`.
- `tau health` / `tau --version` thin CLI client supporting `--socket`, `--host`, `--json`, and clear fail-fast when the daemon is not running (no auto-start).
- `zlinter` + `zig build fmt` + `.githooks/pre-commit` enabled.

## Next
- **M1 — Boucle agent V0**: JSONL `store/`, `neutrino` SSE `llm/` + `MockLlm`, `read`/`edit`/`bash` tools, pure `core/` loop, `tau new/send/ls/tree/rollback`.
