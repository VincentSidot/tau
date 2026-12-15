# 04 — Usage & Testing

This guide covers every `tau` operating mode (CLI, REPL, Voice, Standalone) and how to test and verify your installation.

---

## 1. Scriptable CLI (`tau`)

Every command supports `--json` (strict JSON / NDJSON output for scripts), `--socket <path>`, `--host <url>` (or `TAU_HOST`), and `--log-level <spec>`.

### Daemon & Inspection
```sh
tau daemon --neutrino http://127.0.0.1:8081      # start daemon on Unix socket
tau daemon --listen 127.0.0.1:7420               # start daemon on TCP
tau health                                       # daemon + neutrino-serve status
tau tools                                        # list active core + .zon + MCP tools
tau vram                                         # inspect / adjust neutrino VRAM budget
tau ls                                           # list all sessions & branches
```

### Sessions, Turns & Context Control
```sh
# Create a session and capture its ID
SID=$(tau new --cwd . --quiet)

# Send a turn (supports piped stdin!)
tau send -s "$SID" "Explain the layout of src/core/"
git diff | tau send -s "$SID" --tool-mode none "Review this diff briefly"

# Read-only mode without invalidating KV cache (0 ms re-prefill)
tau send -s "$SID" --allowed-tools read "Propose a refactoring plan"

# Multimodal turn (image sent to neutrino Vision encoder)
tau send -s "$SID" --image screenshot.png "What error is shown here?"

# Read-Distill-Drop (explore in a disposable CoW branch, keep only the summary)
tau distill -s "$SID" "Scan zig-out/ logs and extract the root cause"

# Branching, inspection, rollback & surgical compaction
tau fork -s "$SID" --name try-idea
tau send -s "$SID" --branch try-idea "Try approach B"
tau tree -s "$SID"
tau show -s "$SID" n3
tau rollback -s "$SID" n2
tau compact -s "$SID"
tau cancel -s "$SID"
tau rm -s "$SID"
```

### Async Background Tasks & Events
```sh
tau tasks [-s "$SID"]          # list background sub-agent tasks
tau task <task_id>             # inspect one task
tau task-cancel <task_id>      # cancel a running background task
tau events -s "$SID"           # tail session events
```

### Standalone Ephemeral Mode (No Daemon)
Run directly against `neutrino-serve` (or any OpenAI endpoint) without starting `tau daemon`:
```sh
tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Hello!"
```
You can also set `TAU_NEUTRINO=http://127.0.0.1:8081` in your environment.

**Exit codes:** `0` OK, `1` runtime/LLM error, `2` invalid arguments, `130` cancelled (`SIGINT` sends `POST /cancel`).

---

## 2. Interactive Terminal REPL (`tau chat`)

```sh
tau chat
tau chat -s "$SID" --show-thoughts
```
- Streams reasoning and assistant tokens in real time.
- Press `Ctrl+C` during generation to cancel the active turn cleanly without exiting.
- Supports slash commands (e.g. `/fork`, `/compact`, `/tree`, `/rollback`, `/tools`).

---

## 3. Full-Duplex Voice TUI (`tau voice`)

Requires:
- `neutrino-serve` built with `-Dprofile=voice-1m` (STT + TTS + Jev-Tiny configured).
- `pw-cat` / `pacat` on Linux, or `sox` on macOS.

```sh
# Push-to-talk / toggle mode (Space = mute/unmute)
tau voice --voice amy --lang en

# Full hands-free mode powered by Jev-Tiny (semantic EOU, smart barge-in, mood)
tau voice --hands-free --voice amy --lang fr --speed 1.0
```

Notable voice features:
- **Word-in / frame-out streaming TTS** (`188–229 ms` warm TTFA) with automatic French/English spoken-form cleaning.
- **Expressive `[style]` modulation:** `[neutral]`, `[warm]`, `[excited]`, `[calm]`, `[serious]` tags are parsed cleanly across split SSE deltas and forwarded to VoXtream3.
- **Exact UTF-8 `heard_bytes` barge-in:** interrupting the assistant records exactly how far you heard so the model knows where it was cut off.
- **Headless / benchmark flags:** `--bench-text`, `--bench-wav`, `--no-play`, `--once`.

---

## 4. Testing & Verification

### Level 1 — Full Deterministic Test Suite (No GPU, No Network, `< 2 s`)
Runs unit tests across all 11 test modules (`protocol`, `store`, `llm`, `tools`, `mcp`, `core`, `daemon`, `http`, `tui`, `voice`, `cli`), including:
- `MockLlm` end-to-end agent loops & cancellation paths
- `std.testing.fuzz` corpus & `checkAllAllocationFailures` OOM leak checks
- 40-frame zero-allocation `TuiRenderer` verification
- Daemon malformed-HTTP & zero-FD-leak tests
- `tau <-> neutrino-serve` wire-contract tests

```sh
zig build test
```

### Level 2 — QA & Cross-Platform Verification
```sh
zig build check-targets    # verify x86_64-linux-none (static) + aarch64-macos
zig build qa               # lint (0 warnings) + tests + cross-compile + <=1000L file budget
zig build qa-full          # full QA + stripped ReleaseSafe static binary
```

### Level 3 — Live End-to-End Smoke Test Against `neutrino-serve`
With `neutrino-serve` running on `http://127.0.0.1:8081` and `tau daemon` running:
```sh
tau health --json
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" --allowed-tools read "Read build.zig.zon and report the package name."
tau tree -s "$SID"
tau rm -s "$SID"
```

---

## 5. Troubleshooting

| Symptom | Cause & Fix |
|---|---|
| Connection refused / socket not found | `tau` never auto-starts the daemon. Run `tau daemon --neutrino http://127.0.0.1:8081` first, or use `--no-daemon`. |
| `UnknownCommand` when passing a bare prompt | Use the explicit subcommand: `tau send -s <SID> "your prompt"` (or `tau chat`). |
| `tau voice` has no audio input/output | Install `pw-cat` (PipeWire) or `pacat` (PulseAudio) on Linux, or `sox` on macOS, and confirm `neutrino-serve` was built with `voice-1m`. |
| Tool denied unexpectedly | Check `~/.config/tau/hooks.zon` and `<cwd>/.tau/hooks.zon` (`pre_tool` exit `2`), or check active `--allowed-tools` / `--tool-mode`. |
| Wrong Zig compiler version | Run `zig version` from the `tau` repo root; `.zvm` requires `0.17.1`. |

---

**Want to contribute to `tau`?** Continue to [05 — Development Onboarding](05-development.md).
