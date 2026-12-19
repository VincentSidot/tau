#!/usr/bin/env python3
"""Tiered QA runner for tau (#9).

Usage:
    python3 tools/qa.py [--fast | --full] [--no-cross] [--strict-size]

Checks (--fast, default):
1. `zig build lint` (0 errors and 0 warnings)
2. `tools/ticket.py check`
3. `tools/doc_drift.py --strict`
4. `zig build test` (unit, fuzz corpus, OOM injection, zero-alloc, FD hygiene, neutrino contracts)
5. `zig build check-targets` (x86_64-linux-none static + aarch64-macos cross-compile)
6. File-size guardrail per `AGENTS.md` (target <= 800 L, split past ~1 000 L)

Additional checks (--full):
7. `zig build -Doptimize=ReleaseSafe` (stripped release binary)
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
from typing import Dict, List, Tuple

WARN_RE = re.compile(r"^warning |^x [0-9]+ warning", re.MULTILINE)

# Per AGENTS.md: target <= 800 L, split past ~1000 L.
# Existing files already slightly past 1000 L are tracked here as ratchets so they
# cannot grow further while any other file crossing 1000 L fails immediately.
FILE_LINE_LIMIT = 1000
RATCHET_LIMITS: Dict[str, int] = {}


def run_step(label: str, cmd: List[str], fail_on_warn: bool = False) -> bool:
    t0 = time.monotonic()
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    elapsed = time.monotonic() - t0
    combined = (proc.stdout or "") + (proc.stderr or "")
    has_warn = bool(WARN_RE.search(combined)) if fail_on_warn else False
    ok = proc.returncode == 0 and not has_warn
    status = "PASS" if ok else "FAIL"
    print(f"[{status}] {label:<34} {elapsed:5.1f}s")
    if not ok:
        tail = "\n".join(combined.strip().splitlines()[-35:])
        if tail:
            print(tail, file=sys.stderr)
    return ok


def check_file_sizes(strict: bool) -> bool:
    t0 = time.monotonic()
    violations: List[Tuple[str, int, int]] = []
    warnings: List[Tuple[str, int]] = []

    for base in ("src", "apps"):
        if not os.path.isdir(base):
            continue
        for root, dirs, files in os.walk(base):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for fname in sorted(files):
                if not fname.endswith(".zig"):
                    continue
                rel = os.path.join(root, fname).replace(os.sep, "/")
                with open(rel, "r", encoding="utf-8", errors="replace") as fh:
                    lines = sum(1 for _ in fh)
                limit = FILE_LINE_LIMIT if strict else RATCHET_LIMITS.get(rel, FILE_LINE_LIMIT)
                if lines > limit:
                    violations.append((rel, lines, limit))
                elif lines > 800:
                    warnings.append((rel, lines))

    elapsed = time.monotonic() - t0
    ok = len(violations) == 0
    status = "PASS" if ok else "FAIL"
    print(f"[{status}] {'file-size budget (<=1000L)':<34} {elapsed:5.1f}s  ({len(warnings)} over 800L target)")
    for rel, lines, limit in violations:
        print(f"  FAIL: {rel}: {lines} lines > {limit} line ceiling", file=sys.stderr)
    return ok


def main() -> int:
    parser = argparse.ArgumentParser(description="Tiered QA suite for tau.")
    parser.add_argument("--fast", action="store_true", help="Run fast pre-push checks (default).")
    parser.add_argument("--full", action="store_true", help="Run full QA including ReleaseSafe build.")
    parser.add_argument("--no-cross", action="store_true", help="Skip Linux+macOS cross-compile check.")
    parser.add_argument("--strict-size", action="store_true", help="Enforce <=1000L with no ratchets.")
    args = parser.parse_args()

    ok = True
    ok &= run_step("zig build lint (0 warnings)", ["zig", "build", "lint"], fail_on_warn=True)
    ok &= run_step("tools/ticket.py check", ["python3", "tools/ticket.py", "check"])
    ok &= run_step("tools/doc_drift.py --strict", ["python3", "tools/doc_drift.py", "--strict"])
    ok &= run_step("zig build test", ["zig", "build", "test"])
    if not args.no_cross:
        ok &= run_step("cross-compile (linux + macos)", ["zig", "build", "check-targets"])
    ok &= check_file_sizes(args.strict_size)

    if args.full:
        ok &= run_step("ReleaseSafe static build (tau)", ["zig", "build", "-Doptimize=ReleaseSafe"])
        ok &= run_step("ReleaseSafe static build (apps)", ["zig", "build", "apps", "-Doptimize=ReleaseSafe"])

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
