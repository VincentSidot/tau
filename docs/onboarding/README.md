# `tau` — Documentation

Minimal, pure-Zig (`0.17.1`), **single static binary** (`~1.1 MiB`, zero libc on Linux, zero external deps) agent harness built for [`neutrino`](../../../neutrino/docs/onboarding/README.md).

## Setup, Builds, Customization & Operations

1. **[01 — Setup & Quickstart](01-setup-from-scratch.md)** — toolchain (`Zig 0.17.1`), static build, starting `tau daemon`, first session & standalone mode.
2. **[02 — Architecture & Concepts](02-concepts.md)** — headless daemon + stateless CLI, append-only JSONL session trees, zero KV invalidation, 4 core primitives, `delegate_async`, `client_tools`, `neutrino` extensions.
3. **[03 — Builds & Customization](03-builds-and-customization.md)** — Linux static & macOS cross-builds + live `.zon` tools (with GPU VRAM handoff), hooks, and MCP servers.
4. **[04 — Usage & Verification](04-usage-and-testing.md)** — full CLI reference, `tau chat`, full-duplex `tau voice`, deterministic test suites, and diagnostics.

## Development & Contributing

5. **[05 — Development Guide](05-development.md)** — strict 10-module layout (`<= 800 L` target / `<= 1,000 L` cap), allocator/daemon hygiene, `zlinter`, `MockLlm` + fuzz/OOM/FD-leak tests, and QA.

---

- **AI Agents:** [docs/ai-onboarding.md](../ai-onboarding.md) · [AGENTS.md](../../AGENTS.md)
- **Specification & Status:** [docs/SPEC.md](../SPEC.md) · [docs/STATE.md](../STATE.md)
- **Inference Engine (`neutrino`):** [../neutrino/docs/onboarding/README.md](../../../neutrino/docs/onboarding/README.md)
