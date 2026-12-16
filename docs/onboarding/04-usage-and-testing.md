# 04 — Usage & Verification

## 1. CLI Reference

All subcommands support `--json` (strict JSON/NDJSON), `--socket <path>`, `--host <url>` (`TAU_HOST`), and `--log-level <spec>`. Exit codes: `0` OK, `1` runtime/LLM error, `2` bad args, `130` cancelled (`SIGINT` -> `POST /cancel`).

### Daemon & Inspection
```sh
tau daemon --neutrino http://127.0.0.1:8081      # Unix socket ($XDG_RUNTIME_DIR/tau/taud.sock)
tau daemon --listen 127.0.0.1:7420               # TCP listener
tau health [--json]
tau tools [--cwd <dir>] [--json]
tau vram [--free-mib N | --ceiling-mib N]
tau ls [--json]
```

### Sessions, Turns & Tree Control
```sh
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" "Explain src/core/"
git diff | tau send -s "$SID" --tool-mode none "Review this diff"
tau send -s "$SID" --allowed-tools read "Propose a refactor plan"
tau send -s "$SID" --image screen.png "What error is shown?"

tau distill -s "$SID" "Scan logs and return root cause only"
tau fork -s "$SID" --name alt
tau send -s "$SID" --branch alt "Try approach B"
tau tree -s "$SID"
tau show -s "$SID" n3
tau rollback -s "$SID" n2
tau compact -s "$SID"
tau cancel -s "$SID"
tau rm -s "$SID"
```

### Background Tasks, Events & Standalone
```sh
tau tasks [-s "$SID"]
tau task <task_id>
tau task-cancel <task_id>
tau events -s "$SID"

# Ephemeral in-process turn (no daemon; or set TAU_NEUTRINO):
tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Ping"
```

---

## 2. Interactive Frontends

- **`tau chat [-s "$SID"] [--show-thoughts]`** — streaming ANSI REPL, `Ctrl+C` cancels active turn cleanly, slash commands (`/fork`, `/compact`, `/tree`, `/rollback`, `/tools`).
- **`tau voice [--hands-free] [--voice amy] [--lang fr] [--speed 1.0]`** — full-duplex voice TUI (`Space` = mute/unmute; requires `neutrino-serve` built with `voice-1m` + `pw-cat`/`pacat` on Linux or `sox` on macOS):
  - Word-in/frame-out VoXtream3 TTS (`188–229 ms` warm TTFA), `[neutral]`/`[warm]`/`[excited]`/`[calm]`/`[serious]` style tags, exact UTF-8 `heard_bytes` barge-in, Jev-Tiny semantic EOU/barge-in/mood.
  - Headless/bench flags: `--bench-text`, `--bench-wav`, `--no-play`, `--once`.
- **`tau imagine [-s "$SID"] [--edit <base.png>] [--ref <img.png>] [--model auto|qwen-image-2.1|ideogram-4.6] [--steps N] "<request>"`** — multimodal Art-Director image generation & multi-ref editing loop (DSG checklist, SearXNG `search_reference`, blind pairwise `audit_image`, `thinking=off` `refine_image`, anti-drift DAG guard, Ideogram 4.6 JSON bbox linter).

---

## 3. Verification & Test Suites

### Deterministic suite (no GPU, no network, `< 2 s`)
Covers all 11 modules (`protocol`, `store`, `llm`, `tools`, `mcp`, `core`, `daemon`, `http`, `tui`, `voice`, `cli`): `MockLlm` loops & cancellation, `std.testing.fuzz`, `checkAllAllocationFailures` OOM checks, 40-frame 0-alloc `TuiRenderer`, malformed HTTP & 0-FD-leak daemon tests, and `tau <-> neutrino-serve` wire contracts.

```sh
zig build test
zig build check-targets    # x86_64-linux-none + aarch64-macos
zig build qa               # lint (0 warnings), doc_drift --strict, tests, cross-compile, <=1000L budget
zig build qa-full          # + stripped ReleaseSafe static binary
```

### Live E2E smoke test (with `neutrino-serve` + `tau daemon` running)
```sh
tau health --json
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" --allowed-tools read "Read build.zig.zon and report the package name."
tau tree -s "$SID" && tau rm -s "$SID"
```

---

## 4. Common Diagnostics

| Symptom | Cause & Fix |
|---|---|
| Connection refused / missing socket | `tau` never auto-starts the daemon; run `tau daemon` or pass `--no-daemon`. |
| `UnknownCommand` on bare prompt | Pass explicit subcommand: `tau send -s <SID> "..."` (or `tau chat`). |
| No audio in `tau voice` | Missing `pw-cat`/`pacat` (Linux) or `sox` (macOS), or `neutrino-serve` not built with `voice-1m`. |
| Tool denied unexpectedly | Check `pre_tool` hooks (`exit 2`) in `~/.config/tau/hooks.zon` / `<cwd>/.tau/hooks.zon`, or active `--allowed-tools` / `--tool-mode`. |
| Wrong Zig compiler version | Check `zig version`; `build.zig.zon` requires `0.17.1`. |

---

**Contributing?** See [05 — Development Guide](05-development.md).
