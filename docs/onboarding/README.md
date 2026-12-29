# `tau` — Documentation

Minimal, pure-Zig (`0.17.1`), **single static binary** agent kernel (`tau`) built for `neutrino`, paired with standalone vertical suite apps in `apps/` (`tau-imagine`, `tau-lang`, `tau-desktop`) that run strictly on top of `tau daemon`.

## Setup, Builds, Customization & Operations

1. **[01 — Setup & Quickstart](01-setup-from-scratch.md)** — toolchain (`Zig 0.17.1`), building `tau` and `apps/`, starting `tau daemon`, first session & standalone mode.
2. **[02 — Architecture & Concepts](02-concepts.md)** — single-binary `tau` kernel vs standalone `tau-*` suite apps, append-only JSONL session trees, zero KV invalidation, `client_tools`, multimodal daemon gateways, and `neutrino` extensions.
3. **[03 — Builds & Customization](03-builds-and-customization.md)** — Linux static & macOS cross-builds (`tau` + `apps/*`) + live `.zon` tools (with GPU VRAM handoff), hooks, and multimodal MCP servers.
4. **[04 — Usage & Verification](04-usage-and-testing.md)** — full `tau` CLI reference, `tau chat` (including `--talk` voice), standalone `tau-imagine`, deterministic test suites, and diagnostics.

## Development & Contributing

5. **[05 — Development Guide](05-development.md)** — strict 9-module kernel + `apps/` boundary (`<= 800 L` target / `<= 1,000 L` cap), allocator/daemon hygiene, `zlinter`, mock tests + fuzz/OOM/FD-leak checks, and QA.

---

- **AI Agents:** [docs/ai-onboarding.md](../ai-onboarding.md) · [AGENTS.md](../../AGENTS.md)
- **Specification & Status:** [docs/SPEC.md](../SPEC.md) · [docs/STATE.md](../STATE.md)
- **Inference Engine:** `neutrino` (separate repository; see `docs/onboarding/README.md` in `neutrino`)
