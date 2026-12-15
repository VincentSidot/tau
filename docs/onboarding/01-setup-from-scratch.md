# 01 — Setup From Scratch

This guide takes you from a fresh checkout of `tau` to a running daemon and your first agent session.

---

## 1. Prerequisites

| Requirement | Details |
|---|---|
| **OS** | Linux `x86_64` (pure static ELF, no libc) or macOS `aarch64` |
| **Zig** | **`0.17.1`** exact (pinned in `.zvm`) |
| **LLM Backend** | A running `neutrino-serve` (default `http://127.0.0.1:8081`) — see [../neutrino/docs/onboarding/01-setup-from-scratch.md](../../../neutrino/docs/onboarding/01-setup-from-scratch.md) — or any OpenAI-compatible HTTP endpoint |
| **Audio I/O *(optional, only for `tau voice`)*** | `pw-cat` (PipeWire) or `pacat` (PulseAudio) on Linux; `sox` on macOS |

Verify Zig `0.17.1` from the `tau` repository root:

```sh
cd /path/to/tau
zig version
# Expected: 0.17.1
```

> **Note (`zvm`):** `.zvm` pins Zig `0.17.1` per directory. Always run `zig` from the repo root so `zvm` picks the right compiler version.

---

## 2. Build & Run Unit Tests

Build a stripped static release binary (`~1.1 MiB`) and verify all unit tests pass:

```sh
zig build test
zig build -Doptimize=ReleaseSafe
```

The single binary is installed at `zig-out/bin/tau`. You can symlink or copy it anywhere on your `PATH` (for example `~/.local/bin/tau`).

---

## 3. Start `tau daemon`

`tau` separates its long-lived state (`tau daemon`) from its thin CLI (`tau`). The CLI **never auto-starts** the daemon, so start it in a terminal (or as a `systemd --user` service):

```sh
./zig-out/bin/tau daemon --neutrino http://127.0.0.1:8081
```

By default, the daemon listens on a Unix domain socket (`$XDG_RUNTIME_DIR/tau/taud.sock`, mode `0600`) and stores session trees under `~/.local/share/tau/sessions/`.

To listen on TCP instead (e.g. for remote clients or VMs):

```sh
./zig-out/bin/tau daemon --listen 127.0.0.1:7420 --neutrino http://127.0.0.1:8081
```

---

## 4. Verify & Run Your First Turn

In a second terminal, check daemon health (and its connection to `neutrino-serve`):

```sh
./zig-out/bin/tau health
```

Create a session in your current directory and send a first message:

```sh
SID=$(./zig-out/bin/tau new --cwd . --quiet)
./zig-out/bin/tau send -s "$SID" "List the top-level directories here and summarize what this repo does."
```

Or launch the interactive streaming terminal REPL:

```sh
./zig-out/bin/tau chat
```

Or try a quick one-shot turn **without** running `tau daemon` (ephemeral in-process mode):

```sh
./zig-out/bin/tau send --no-daemon --neutrino http://127.0.0.1:8081 -s scratch "Hello from standalone tau!"
```

---

**Next:** [02 — Core Concepts](02-concepts.md)
