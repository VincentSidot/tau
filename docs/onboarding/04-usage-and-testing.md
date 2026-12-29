# 04 — Usage & Verification

## 1. `tau` CLI Reference

All subcommands support `--json` (strict JSON/NDJSON), `--socket <path>`, `--host <url>` (`TAU_HOST`), and `--log-level <spec>`. Exit codes: `0` OK, `1` runtime/LLM error, `2` bad args, `130` cancelled (`SIGINT` -> `POST /cancel`).

### Daemon & Inspection
```sh
tau daemon --neutrino http://127.0.0.1:13703     # Unix socket ($XDG_RUNTIME_DIR/tau/taud.sock)
tau daemon --listen 127.0.0.1:7420               # TCP listener
tau health [--json]
tau models [use <id> | unload] [--force] [--json]
tau modes [--json]
tau profiles <model> [--json]
tau crons [--json]
tau tools [--cwd <dir>] [--json]
tau skills [show <name>] [--cwd <dir>] [--json]
tau vram [--free <MiB> | --ceiling <MiB> | --auto | --no-auto]
tau ls [--json]
tau sessions [--json]
tau search <words> [--project <p>] [--kind user|assistant|tool|title] [--regex] [--limit <n>] [--json]
```

### Sessions, Turns & Tree Control
```sh
SID=$(tau new --cwd . --quiet)
tau new --private --quiet                         # RAM-only session (no_disk_cache=true)
tau new --plain --quiet                           # cleartext opt-in when vault is enabled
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

### Session Vault (Encryption at Rest)
```sh
tau vault status [--json]
tau vault init [--label <name>] [--passphrase <pw>] [--json]
tau vault unlock [--passphrase <pw> | --os-keyring | --kek-b64 <b64>] [--slot <id>]
tau vault lock
tau vault migrate [--json]
tau vault add-slot --kind passphrase|os_keyring|webauthn_prf [--label <name>]
tau vault rm-slot <slot_id>
tau vault export-session -s "$SID" [--passphrase <pw>]
tau vault grant -s "$SID" [--ttl 30m] [--frozen] [--label <name>]
tau vault grants [--json]
tau vault revoke <grant_id>
tau vault orphans [--delete <sid> --yes] [--json]
```

### Interactive TUI, Background Tasks, Events & Standalone
```sh
tau chat [-s "$SID"] [--private|-p] [--plain] [--reasoning auto|off|low|high] [--thoughts]
tau watch [-s "$SID"] [--interval 800]
tau tasks [-s "$SID"]
tau task <task_id>
tau task-cancel <task_id>
tau events -s "$SID"

# Ephemeral in-process turn (no daemon; or set TAU_NEUTRINO):
tau send --no-daemon --neutrino http://127.0.0.1:13703 -s scratch "Ping"
```

In `tau chat`:

| Keys | What they do |
|---|---|
| `Ctrl+P` | Everything tau chat can do, by name |
| `F1` … `F6` | Chat, Imagine, sessions, models, usage, knowledge, from anywhere the bar is shown, a conversation included; the page that is left waits as it was |
| `F7`, `Ctrl+X n`, `/new` | another thread, or another picture in Imagine; the line being written comes along, a turn at work goes on in the daemon |
| `Tab` / `Shift+Tab`, then `Enter`, `Space` or `↓` | On the start screens: goes round the line and the parts of the sentence, one way or the other; opens the list of what a part can be. In the list: `↑` `↓`, `Enter`, `Esc`; type to search a long one, or a number where there is one |
| `Tab` in a thread | The same sentence for this thread: its tools, who decides, how much it thinks, its folder. `Esc` puts it back |
| In the list of the tools: `Enter` or `Space` on a server | Turns that MCP server on or off; the list stays open |
| In the list of the folders: a name, or a path like `~/` | Finds a folder; `Tab` goes into it, `Enter` works there. Nothing moves while a turn runs |
| `Ctrl+X` then `i` / `o` / `l` / `u` / `w` | Imagine / sessions / models / usage / knowledge; the other letters show under the line |
| Hold `Space` / `Ctrl+N` | Dictates at the cursor until the key is let go / until any key. `Esc` drops it. Nothing is sent before `Enter` |
| `Ctrl+O` | Starts and ends a spoken conversation in this thread. Meanwhile `Esc` quiets tau, then ends it; `M` mutes the microphone, `T` shows the thread (a wide window shows both), `R` says the last answer again, `Tab` changes the voice, the pace, the screen, the tools |
| Click a picture, or `Alt+I`, arrows, `Enter` | Makes it large; a click, `Esc` or `Q` puts it back. Wheel, `+` `-`, double click: nearer; drag, wheel button or arrows: around in it; `0`: all of it; `←` `→`: the others of the group. Under it: its size, what it was reduced from when there was no room, its model and its seed |
| In the models (`F4`): `←` `→`, `Enter` | Picks a version, loads it; on another one than those of the chat, `Enter` says when it may be on the card |
| In the models: `+` `-` / `P` / `U` / `F` | Moves the limit of the card / who comes first / frees the card / goes on even if something runs |
| `Ctrl+T` | Opens the steps of the turns |
| `Shift+Tab` in a thread / `Alt+R` / `Alt+A` / `Alt+M` | Who decides / how much tau thinks / agents / formulas |
| `Enter` / `Esc` while tau works | Tells it something / stops it |

- Closing the window or losing the SSH link lets the turn finish on the daemon; `Ctrl+C` or `Esc` stops it.
- Pictures (`F2`, `/imagine`) are drawn by `tau-imagine studio`, found at `TAU_IMAGINE_URL` (default `http://127.0.0.1:7430`). Without it the start screen says so. The model and its LoRAs are chosen in one list that stays open (`Enter` or space takes one, left and right set its strength); each model keeps its own. A LoRA that does not go with those taken is greyed with the reason; what its file suggests is only used when you take it, and tau keeps it then. Steps and guidance stay within what the model and the LoRAs allow. The size is the usual one (`megapixels: null` when the picture starts from yours, whose size it keeps; 1 for a new one) or 1 to 4 megapixels, as far as the card can hold them now. "Forgets the picture" writes nothing on the disk: the session goes when it is left, or with the window.
- Models (`F4`) shows the card of neutrino as small squares colored by who uses them, asked once a second while it is on the screen (`GET /vram/status`). Going to a row keeps its squares lit. Modes, limit and presets are those of tau studio (`POST /vram/policy`).
- Knowledge (`F6`) is what kerr keeps, asked on `KERR_UNIX_SOCKET` or its usual address: from three letters the search reads the texts too. What agents propose comes first; `y` accepts exactly the text that was read, `n` refuses it with a reason. A conflict is settled in tau studio.
- `TAU_MOTION=off|small|all` (default `all`): `small` keeps the line alive without the films, `off` moves nothing. Over SSH, with `NO_COLOR` or without the focus, films never play.
- `TAU_SOUND=off` keeps it silent. Sounds are baked in the binary (`tools/bake_sounds.mjs`) and played by `pw-cat`, `pacat` or `play`; without them, over SSH, without the focus, or while someone talks with tau in any window, there is no sound.
- A thread works in the folder `tau chat` was started from, or in `--cwd`. When the daemon runs on a computer that does not have it, it is the daemon's own default folder.
- Dictation is written down by the daemon (`POST /v1/audio/transcriptions`) from what `pw-cat`, `parec` or `sox` records; no sound is kept. Dictated words are underlined with dots, and typed again once corrected; a message says which ones it has (`dictated`). Over SSH there is none: the microphone is on the other side.
- A conversation goes through `GET /sessions/:id/voice` of the daemon, which hears, decides and speaks; `tau chat` only records and plays. It needs a voice engine behind the daemon (`tau` says so when there is none).
- tau sees the screen only when the sentence of a conversation says so (`Tab`): off at each start of one, written in orange as long as it is on, and one picture for each time somebody speaks (`grim` on Wayland, `screencapture` on macOS). An agent that comes back during a conversation is announced aloud.
- `tau chat --talk [--voice amy] [--lang fr] [--speed 1.1] [--hold] [--thinking low] [--persona <text>] [--once]` starts with a conversation, in a new thread or in the one of `-s`; any of the options of the voice is enough. `--once` leaves after one answer and writes it on the standard output. What is changed during a conversation (voice, language, pace, hands free) is kept in `$XDG_STATE_HOME/tau/talk.json` (`~/.local/state/tau/talk.json`).
- In the sessions (`F3`): `Ctrl+F` pins or unpins, `Ctrl+R` renames in place, `Ctrl+A` archives (`Ctrl+Z` brings it back, and so does `Ctrl+A` on an archived one found by its words), `Tab` shows the archived ones (`Ctrl+A` takes one out), `Ctrl+D` deletes for good after a yes in the row, and says so when the session is at work. tau does it, so tau studio shows the same at once.
- What tau announces (`GET /events`, `notify`) is marked as seen when somebody is in front of the window, so that no other device rings: nothing more is said for the thread on the screen, one line for another. The focus is that of the terminal; where it is not told, a key in the last minute counts. Back at the window, what was missed is told in one line.
- A session nothing was said in is not kept when `tau chat` ends.
- In the knowledge (`F6`), `E` edits a proposal or an entry in your own editor: `$VISUAL`, else `$EDITOR`, else `vim`, `vi` or `nano`. It gets one Markdown file, head and text, in `$XDG_RUNTIME_DIR` (`0600`, deleted after). Written and closed, it goes to kerr; left with an error (`:cq`), nothing is sent. What kerr refuses stays, with the reason, and `E` opens it again; it is lost only when `tau chat` ends. Editing is never a yes: `Y` stays apart. `Ctrl+X v` opens the line one is writing in the same way.
- While tau works, one line above the one where you write says what it does, how far it is and for how long: in line, making room, loading, reading a picture, rereading the thread, thinking, a command, writing. A number shows only when the daemon gave one.
- From 150 columns a second panel stands on the right: the film or the cloud, else the agents, the pictures, the step under way with its command and what came out, or tau at rest.
- Pictures need the Kitty graphics protocol; elsewhere (tmux, plain terminals) they are drawn with quarter blocks, also when large (a move then draws the cells again, which is heavier over SSH).

---

## 2. Standalone Suite Apps (`zig build apps`)

Suite apps talk **exclusively** to a running `tau daemon` (`--socket`, `--host`, `TAU_SOCKET`, or `TAU_HOST`):

- **`tau-imagine [options] "<request>"`** & **`tau-imagine studio [--listen 127.0.0.1:7430]`** — multimodal Art-Director CLI & embedded Studio Web UI:
  - Flags: `[-s "$SID"] [--edit <base.png>] [--ref <img.png>] [--model auto|qwen-image-2.1-turbo|ideogram-4.6] [--steps N] [--drafts N] [--rounds N] [--no-check] [--json]`.
  - Registers all 15 Art-Director tools (`set_plan`, `leave_defect`, `generate_image`, `edit_image`, `inspect_region`, `compare_images`, `search_reference`, `audit_image`, `refine_image`, `finish_imagine`, `compose_layers`, `extract_layout_json`, `merge_candidates`, `lock_asset`, `taste_memory`) as `client_tools` on `tau daemon`.

---

## 3. Verification & Test Suites

### Deterministic suite (no GPU, no network, `< 2 s`)
Covers all core modules (`protocol`, `store`, `llm`, `tools`, `mcp`, `lisp`, `voidfs`, `core`, `voice`, `devices`, `daemon`, `http`, `tui`, `cli`) plus all suite apps (`tau-imagine`, `tau-lang`, `tau-desktop`): mock agent loops & cancellation, `std.testing.fuzz`, `checkAllAllocationFailures` OOM checks, 40-frame 0-alloc `TuiRenderer`, malformed HTTP & 0-FD-leak daemon tests, `/complete` & artifacts `PUT`/`GET`, multimodal MCP images, and `tau <-> neutrino-serve` wire contracts.

```sh
zig build test
zig build bench-talk -- --text "What time is it?" --runs 3   # a spoken turn on the running daemon: heard, first words, first sound
zig build check-targets    # x86_64-linux-none + aarch64-macos (tau + apps)
zig build qa               # lint (0 warnings), doc_drift --strict, tests, cross-compile, <=1000L budget
zig build qa-full          # + stripped ReleaseSafe static binaries (tau + apps)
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
| Connection refused / missing socket | Neither `tau` nor `tau-*` auto-starts the daemon; run `tau daemon` (or pass `--no-daemon` to `tau`). |
| `UnknownCommand` on bare prompt | Pass explicit subcommand: `tau send -s <SID> "..."` (or `tau chat`). |
| No audio in `tau chat --talk` | Missing `pw-cat`/`pacat` (Linux) or `sox` (macOS), or `neutrino-serve` not built with `voice-1m`. |
| Tool denied unexpectedly | Check `pre_tool` hooks (`exit 2`) in `~/.config/tau/hooks.zon` / `<cwd>/.tau/hooks.zon`, or active `--allowed-tools` / `--tool-mode`. |
| Wrong Zig compiler version | Check `zig version`; `build.zig.zon` requires `0.17.1`. |

---

**Contributing?** See [05 — Development Guide](05-development.md).
