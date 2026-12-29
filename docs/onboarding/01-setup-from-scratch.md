# 01 — Setup & Quickstart

## 1. Requirements

| Dependency | Requirement |
|---|---|
| **OS / Arch** | Linux `x86_64` (pure static ELF, no libc) or macOS `aarch64` |
| **Zig** | **`0.17.1`** (`build.zig.zon`) |
| **LLM Backend** | Running `neutrino-serve` (default `http://127.0.0.1:8081`) or any OpenAI-compatible HTTP endpoint |
| **Audio *(optional, `tau chat --talk` & dictation)*** | `pw-cat` (PipeWire) or `pacat` (PulseAudio) on Linux; `sox` on macOS |

```sh
zig version        # 0.17.1
```

---

## 2. Build & Test

```sh
zig build test
zig build -Doptimize=ReleaseSafe          # -> zig-out/bin/tau (core single static binary)
zig build apps -Doptimize=ReleaseSafe     # -> zig-out/bin/tau-{imagine,lang,desktop}
./tools/install.sh                        # installs tau + apps into ~/.local/bin (removes retired ~/.local/bin/tau-assistant)
```

---

## 3. Start `tau daemon` & Run a Session

Neither `tau` nor any `tau-*` suite app auto-starts `tau daemon` (fail-fast). Launch it on the default Unix socket (`$XDG_RUNTIME_DIR/tau/taud.sock`, mode `0600`) or TCP:

```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:8081
# Or TCP:
./zig-out/bin/tau daemon --listen 127.0.0.1:7420 --neutrino http://127.0.0.1:8081
```

Sessions persist as append-only JSONL trees under `~/.local/share/tau/sessions/`.

Verify and run a turn:

```sh
tau health
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" "Summarize src/core/"
```

Interactive TUI & voice:

```sh
tau chat
tau chat --talk --voice amy
```

Standalone suite apps (connected to the same `tau daemon`):

```sh
tau-imagine studio --listen 127.0.0.1:7430
```

Ephemeral in-process mode (no daemon required):

```sh
tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Ping"
```

---

**Next:** [02 — Architecture & Concepts](02-concepts.md)
