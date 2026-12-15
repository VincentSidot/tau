# 03 — Builds & Customization

This guide shows how to compile the exact `tau` binary you need (Linux static, macOS, debug vs release) and how to customize `tau`'s tools, hooks, and MCP servers **without recompiling**.

---

## 1. Compiling Exactly What You Want

`tau` has zero external dependencies beyond Zig `std`, so every build is fast and self-contained.

### Build Options
| Flag | Default | Effect |
|---|---|---|
| `-Doptimize=Debug\|ReleaseSafe\|ReleaseFast\|ReleaseSmall` | `Debug` | Optimization & safety mode (`ReleaseSafe` recommended for daily use) |
| `-Dstrip=true\|false` | `true` for non-Debug | Strips debug info (`~1.1 MiB` static binary in `ReleaseSafe`) |
| `-Dtarget=<triple>` | `native` with `.abi = .none` on Linux | Cross-compile target (e.g. `x86_64-linux-none`, `aarch64-macos`) |

### Build Recipes

**Daily-driver static Linux binary (`~1.1 MiB`, zero libc, portable across distros):**
```sh
zig build -Doptimize=ReleaseSafe
```

**Fast debug build for local testing:**
```sh
zig build
```

**Cross-compile for macOS Apple Silicon (`aarch64-macos`):**
```sh
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe
```

**Verify both Linux static and macOS builds at once:**
```sh
zig build check-targets
```

---

## 2. Live Customization (No Recompilation)

`tau` does **not** require recompiling to add tools, safety guardrails, or MCP servers. On **every turn**, `tau daemon` merges configuration live from two directories (project-local overrides global):
1. Global: `~/.config/tau/`
2. Project-local: `<cwd>/.tau/`

### A. Custom Tools (`tools/*.zon`)
Drop any `.zon` descriptor into `~/.config/tau/tools/` or `<cwd>/.tau/tools/` pointing to any executable or script (Zig, Python, Bash, compiled binary):

```zig
// .tau/tools/blender_render.zon
.{
    .name = "blender_render",
    .description = "Render the active Blender scene and return the output PNG path.",
    .exec = .{ "python3", ".tau/scripts/blender_render.py" },
    .timeout_ms = 60_000,
    .gpu_vram_mib = 4096, // optional: asks neutrino-serve to free 4 GiB via /v1/vram/budget first!
    .parameters =
    \\{"type":"object","properties":{"samples":{"type":"integer"}},"required":[]}
    ,
}
```

**Execution contract:**
- `tau daemon` writes the tool arguments as JSON to the process's `stdin`.
- `TAU_SESSION_ID` and `TAU_CWD` are passed in the environment.
- `stdout` is returned to the model (safely truncated if huge). A non-zero exit code is returned to the model as a structured tool error.
- If `.gpu_vram_mib` is set, `tau` automatically shrinks `neutrino-serve`'s Elastic MoE VRAM budget before running the tool and restores it immediately after!

### B. Lifecycle Hooks (`hooks.zon`)
Create `~/.config/tau/hooks.zon` or `<cwd>/.tau/hooks.zon` to intercept tool calls or compaction:

```zig
// .tau/hooks.zon
.{
    .pre_tool = .{ ".tau/hooks/check_bash.sh" },
    .post_tool = .{},
    .on_compact = .{},
}
```

- **`pre_tool`:** receives tool call details; exit `0` to allow, or exit `2` to **deny** (its `stdout` is sent back to the model as the denial reason).
- **`post_tool`:** runs after a tool completes.
- **`on_compact`:** runs during `tau compact`.

### C. MCP Servers (`mcp.zon`)
Connect zero-dependency JSON-RPC 2.0 MCP stdio servers (such as `kerr` for long-term memory/RAG) by adding `mcp.zon` in `~/.config/tau/mcp.zon` or `<cwd>/.tau/mcp.zon`. `tau` automatically runs `initialize`, `tools/list`, captures server `instructions`, and bridges `tools/call`.

Verify all active tools (core + `.zon` + MCP) at any time:
```sh
tau tools
tau tools --cwd /path/to/project --json
```

---

**Next:** [04 — Usage & Testing](04-usage-and-testing.md)
