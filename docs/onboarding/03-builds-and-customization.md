# 03 — Builds & Customization

## 1. Build Options & Targets

| Flag | Default | Effect |
|---|---|---|
| `-Doptimize=Debug\|ReleaseSafe\|ReleaseFast\|ReleaseSmall` | `Debug` | Optimization / safety mode (`ReleaseSafe` recommended for daily use) |
| `-Dstrip=true\|false` | `true` for non-Debug | Strips symbols (`~1.1 MiB` static binary in `ReleaseSafe`) |
| `-Dtarget=<triple>` | native (`.abi = .none` on Linux) | Cross-compile target (`x86_64-linux-none`, `aarch64-macos`) |

```sh
zig build -Doptimize=ReleaseSafe                            # static Linux ELF (~1.1 MiB, zero libc)
zig build                                                   # Debug
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe     # macOS arm64
zig build check-targets                                     # verify both targets
```

---

## 2. Live Configuration (No Recompile)

Loaded per turn by merging `~/.config/tau/` (global) with `<cwd>/.tau/` (project-local overrides):

### Custom Tools (`tools/*.zon`)
Point to any executable or script:

```zig
// .tau/tools/blender_render.zon
.{
    .name = "blender_render",
    .description = "Render the active Blender scene and return the output PNG path.",
    .exec = .{ "python3", ".tau/scripts/blender_render.py" },
    .timeout_ms = 60_000,
    .gpu_vram_mib = 4096, // optional: shrinks neutrino via /v1/vram/budget before running, restores after
    .parameters =
    \\{"type":"object","properties":{"samples":{"type":"integer"}},"required":[]}
    ,
}
```

Execution contract: JSON args on `stdin`, `TAU_SESSION_ID` / `TAU_CWD` in env, `stdout` returned to the model (capped), non-zero exit returned as structured tool error.

### Lifecycle Hooks (`hooks.zon`)
```zig
// .tau/hooks.zon
.{
    .pre_tool = .{ ".tau/hooks/check_bash.sh" }, // exit 0 = allow, exit 2 = deny (stdout -> model)
    .post_tool = .{},
    .on_compact = .{},
}
```

### MCP Servers (`mcp.zon`)
Zero-dep JSON-RPC 2.0 MCP stdio servers (`initialize`, `tools/list`, server `instructions` capture, `tools/call`). Inspect merged tools anytime:

```sh
tau tools --cwd /path/to/project --json
```

---

**Next:** [04 — Usage & Verification](04-usage-and-testing.md)
