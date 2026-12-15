# `tau` — Human Onboarding Guide

Welcome to **`tau`**, a minimal, pure-Zig (`0.17.1`), **single static binary** (`~1.1 MiB`, zero libc, zero external dependencies) agent harness built *first* for [`neutrino`](../../../neutrino).

This documentation is split into two independent tracks so you only read what you need:

## Track 1 — Setup, Builds, Customization & Usage (Users / Operators)

Follow these four guides in order to build `tau`, connect it to `neutrino-serve`, customize it with `.zon` tools/hooks/MCP, and use all of its modes:

1. **[01 — Setup From Scratch](01-setup-from-scratch.md)**
   Install Zig `0.17.1` (and optional audio utilities for `tau voice`), compile `tau`, start `tau daemon`, and run your first agent turn.
2. **[02 — Core Concepts](02-concepts.md)**
   Understand `tau`'s mental model: headless daemon + stateless CLI, append-only JSONL session trees (`fork`, `distill`, `compact`, `rollback`), zero KV invalidation, 4 core primitives, async sub-agents, `client_tools`, and `neutrino` superpowers.
3. **[03 — Builds & Customization](03-builds-and-customization.md)**
   Compile exactly the binary you want (Debug, stripped `~1.1 MiB` static Linux ELF, macOS `aarch64` cross-build) and extend `tau` *without recompiling* using `.zon` custom tools (with automatic GPU VRAM handoff), lifecycle hooks, and MCP servers.
4. **[04 — Usage & Testing](04-usage-and-testing.md)**
   Master every CLI subcommand, `tau chat`, full-duplex `tau voice` (`--hands-free`, expressive `[style]` tags), standalone `--no-daemon` mode, and how to test & verify your setup.

## Track 2 — Development & Contributing (Engineers)

Ready to modify `tau`'s modules, add daemon routes, or work on the TUI/voice pipeline? Start here:

5. **[05 — Development Onboarding](05-development.md)**
   Strict 10-module architecture (`<= 800 L` target / `<= 1,000 L` cap), allocator & daemon hygiene, zero-warning `zlinter` rules, deterministic `MockLlm` + fuzz/OOM/FD-leak tests, git hooks, and QA workflow.

---

## Other Entry Points

- **AI Agents:** See [docs/ai-onboarding.md](../ai-onboarding.md) and [AGENTS.md](../../AGENTS.md).
- **Architecture Specification & Status:** See [docs/SPEC.md](../SPEC.md) and [docs/STATE.md](../STATE.md).
- **Inference Engine (`neutrino`):** See [../neutrino/docs/onboarding/README.md](../../../neutrino/docs/onboarding/README.md).
