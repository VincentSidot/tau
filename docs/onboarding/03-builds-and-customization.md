# 03 — Builds & Customization

## 1. Build Options & Targets

| Flag | Default | Effect |
|---|---|---|
| `-Doptimize=Debug\|ReleaseSafe\|ReleaseFast\|ReleaseSmall` | `Debug` | Optimization / safety mode (`ReleaseSafe` recommended for daily use) |
| `-Dstrip=true\|false` | `true` for non-Debug | Strips symbols from built binaries (`tau`, `tau-assistant`, `tau-imagine`) |
| `-Dtarget=<triple>` | native (`.abi = .none` on Linux) | Cross-compile target (`x86_64-linux-none`, `aarch64-macos`) |

```sh
zig build -Doptimize=ReleaseSafe                            # core single static binary -> zig-out/bin/tau
zig build apps -Doptimize=ReleaseSafe                       # standalone zig-out/bin/tau-{assistant,imagine}
zig build tau-assistant -Doptimize=ReleaseSafe              # build tau-assistant only
zig build tau-imagine -Doptimize=ReleaseSafe                # build tau-imagine only
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe     # macOS arm64
zig build check-targets                                     # verify Linux static + macOS builds (tau + apps)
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
Zero-dep JSON-RPC 2.0 MCP stdio servers (`initialize` with `clientInfo`, `tools/list`, server `instructions` capture & post-compaction re-injection, dynamic instruction reload via `result._meta["<server>/instructions_rev"]` / `notifications/tools/list_changed` / `POST /mcp/:name/reload`, optional opt-in session attribution `params._meta` via `.source`, multimodal `tools/call` supporting `text` + `image` content blocks and `result.isError` propagation).

```zig
// ~/.config/tau/mcp.zon (or project override in <cwd>/.tau/mcp.zon)
.{
    .servers = .{
        .{
            .name = "kerr",
            .exec = .{ "kerr", "mcp" },
            .mode = .eval,            // .direct (default) | .eval (Lisp mcp/* only) | .both
            .scope = .global,         // .cwd (default, per-dir child) | .global (one shared warm child)
            .source = "kerr/source",  // optional: sends params._meta (never for private p-* sessions or titles)
        },
    },
}
```

Inspect merged tools anytime:

```sh
tau tools --cwd /path/to/project --json
```

See [apps/tau-imagine/sidecars/image_verifier/README.md](../../apps/tau-imagine/sidecars/image_verifier/README.md) for an example 0 MiB GPU VRAM CPU verifier MCP sidecar (`verify_ocr`, `detect_regions`, `score_candidates`, `scrub_web_refs`).

---

**Next:** [04 — Usage & Verification](04-usage-and-testing.md)
