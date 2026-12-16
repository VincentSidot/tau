#!/usr/bin/env python3
"""Lightweight documentation drift checker for tau.

Checks that `README.md`, `AGENTS.md`, `docs/ai-onboarding.md`, and
`docs/onboarding/*.md` stay aligned with the codebase:
1. Zig version in `build.zig.zon` (`minimum_zig_version`) matches `README.md`,
   `AGENTS.md`, `docs/ai-onboarding.md`, and `docs/onboarding/01-setup-from-scratch.md`.
2. Every top-level `src/<dir>/` module is documented in `AGENTS.md`,
   `docs/ai-onboarding.md`, and `docs/onboarding/05-development.md`.
3. Every user-facing CLI subcommand in `src/cli/args.zig` (`parseArgs`) is
   documented in `docs/onboarding/04-usage-and-testing.md`.
4. Every `b.option(...)` in `build.zig` is documented in
   `docs/onboarding/03-builds-and-customization.md`.
5. Zero broken local Markdown links across `README.md`, `AGENTS.md`,
   `docs/ai-onboarding.md`, and `docs/onboarding/*.md`.
6. `--staged` mode (used as a non-blocking advisory in `.githooks/pre-commit`):
   warns when staged changes add a new `src/<dir>/` module or modify CLI
   subcommands / build options without touching the corresponding docs.

Exit code:
- Default (advisory) and `--staged`: always 0 (prints concise warnings).
- `--strict`: exits 1 if any drift is detected.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

README_PATH = "README.md"
AGENTS_PATH = "AGENTS.md"
AI_ONBOARDING_PATH = "docs/ai-onboarding.md"
ONBOARDING_DIR = "docs/onboarding"
ONBOARDING_SETUP_PATH = "docs/onboarding/01-setup-from-scratch.md"
ONBOARDING_BUILDS_PATH = "docs/onboarding/03-builds-and-customization.md"
ONBOARDING_USAGE_PATH = "docs/onboarding/04-usage-and-testing.md"
ONBOARDING_DEV_PATH = "docs/onboarding/05-development.md"
CLI_ARGS_SRC = "src/cli/args.zig"

INTERNAL_CLI_SUBCOMMANDS = {
    "--help",
    "-h",
    "help",
    "--version",
    "-V",
    "version",
    "heard",  # internal voice barge-in helper
}

BUILD_OPT_RE = re.compile(r'b\.option\([^,]+,\s*"([a-z0-9-]+)"')
PARSE_ARGS_BLOCK_RE = re.compile(r"pub fn parseArgs\(.*?\n\}", re.DOTALL)
SUBCMD_RE = re.compile(r'std\.mem\.eql\(u8,\s*sub,\s*"([^"]+)"\)')
MIN_ZIG_VER_RE = re.compile(r'\.minimum_zig_version\s*=\s*"([^"]+)"')
MD_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")


def repo_root() -> str:
    out = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
        check=True,
    )
    return out.stdout.strip()


def read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read()


def check_zig_version(root: str, docs: dict[str, str]) -> list[str]:
    zon_path = os.path.join(root, "build.zig.zon")
    if not os.path.isfile(zon_path):
        return []
    m = MIN_ZIG_VER_RE.search(read_text(zon_path))
    if not m:
        return []
    zig_ver = m.group(1).strip()
    warns: list[str] = []
    for doc_rel in (README_PATH, AGENTS_PATH, AI_ONBOARDING_PATH, ONBOARDING_SETUP_PATH):
        if zig_ver not in docs.get(doc_rel, ""):
            warns.append(f"Zig version '{zig_ver}' from build.zig.zon is not mentioned in {doc_rel}")
    return warns


def check_src_modules(root: str, docs: dict[str, str]) -> list[str]:
    warns: list[str] = []
    src_dir = os.path.join(root, "src")
    if os.path.isdir(src_dir):
        for entry in sorted(os.listdir(src_dir)):
            if entry.startswith("."):
                continue
            if os.path.isdir(os.path.join(src_dir, entry)):
                for doc_rel in (AGENTS_PATH, AI_ONBOARDING_PATH, ONBOARDING_DEV_PATH):
                    if f"{entry}/" not in docs.get(doc_rel, ""):
                        warns.append(f"module 'src/{entry}/' is not documented in {doc_rel}")
    apps_dir = os.path.join(root, "apps")
    if os.path.isdir(apps_dir):
        for entry in sorted(os.listdir(apps_dir)):
            if entry.startswith("."):
                continue
            if os.path.isdir(os.path.join(apps_dir, entry)):
                for doc_rel in (AGENTS_PATH, AI_ONBOARDING_PATH, ONBOARDING_DEV_PATH):
                    if f"apps/{entry}/" not in docs.get(doc_rel, ""):
                        warns.append(f"suite app 'apps/{entry}/' is not documented in {doc_rel}")
    return warns


def check_cli_subcommands(root: str, usage_doc: str) -> list[str]:
    src_path = os.path.join(root, CLI_ARGS_SRC)
    if not os.path.isfile(src_path):
        return []
    m = PARSE_ARGS_BLOCK_RE.search(read_text(src_path))
    if not m:
        return [f"could not locate parseArgs() in {CLI_ARGS_SRC}"]
    warns: list[str] = []
    for sub in sorted(set(SUBCMD_RE.findall(m.group(0))) - INTERNAL_CLI_SUBCOMMANDS):
        if f"tau {sub}" not in usage_doc:
            warns.append(
                f"CLI subcommand 'tau {sub}' ({CLI_ARGS_SRC}) is not documented in {ONBOARDING_USAGE_PATH}"
            )
    return warns


def check_build_options(root: str, builds_doc: str) -> list[str]:
    build_zig = os.path.join(root, "build.zig")
    if not os.path.isfile(build_zig):
        return []
    warns: list[str] = []
    for opt in sorted(set(BUILD_OPT_RE.findall(read_text(build_zig)))):
        if f"-D{opt}" not in builds_doc:
            warns.append(f"build option '-D{opt}' is not documented in {ONBOARDING_BUILDS_PATH}")
    return warns


def check_markdown_links(root: str) -> list[str]:
    doc_files = [README_PATH, AGENTS_PATH, AI_ONBOARDING_PATH]
    odir = os.path.join(root, ONBOARDING_DIR)
    if os.path.isdir(odir):
        for name in sorted(os.listdir(odir)):
            if name.endswith(".md"):
                doc_files.append(f"{ONBOARDING_DIR}/{name}")
    warns: list[str] = []
    for rel in doc_files:
        full_doc = os.path.join(root, rel)
        if not os.path.isfile(full_doc):
            continue
        base_dir = os.path.dirname(full_doc)
        text = read_text(full_doc)
        for m in MD_LINK_RE.finditer(text):
            target = m.group(1).strip()
            if not target or target.startswith(("http://", "https://", "mailto:", "#")):
                continue
            target_path = target.split("#", 1)[0]
            if not target_path:
                continue
            resolved = os.path.normpath(os.path.join(base_dir, target_path))
            if resolved != root and not resolved.startswith(root + os.sep):
                warns.append(f"link escapes repository root in {rel}: ({target})")
            elif not os.path.exists(resolved):
                warns.append(f"broken link in {rel}: ({target})")
    return warns


def check_staged(root: str) -> list[str]:
    out = subprocess.run(
        ["git", "-C", root, "diff", "--cached", "--name-status"],
        capture_output=True,
        text=True,
        check=True,
    )
    staged_paths: set[str] = set()
    added_src_dirs: set[str] = set()

    for line in out.stdout.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        status = parts[0]
        path = parts[-1]
        staged_paths.add(path)

        if path.startswith("src/") and status.startswith("A"):
            segs = path.split("/")
            if len(segs) >= 3:
                sub = segs[1]
                exists = subprocess.run(
                    ["git", "-C", root, "ls-tree", "-d", "--name-only", "HEAD", f"src/{sub}"],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if exists.returncode == 0 and not exists.stdout.strip():
                    added_src_dirs.add(f"src/{sub}/")

    warns: list[str] = []
    agents_touched = AGENTS_PATH in staged_paths
    onboarding_touched = any(
        p == AI_ONBOARDING_PATH or p.startswith(f"{ONBOARDING_DIR}/") for p in staged_paths
    )

    if added_src_dirs and (not agents_touched or not onboarding_touched):
        warns.append(
            f"staged commit introduces new module(s) {', '.join(sorted(added_src_dirs))} "
            f"without updating {AGENTS_PATH}/onboarding docs"
        )
    if CLI_ARGS_SRC in staged_paths and ONBOARDING_USAGE_PATH not in staged_paths:
        diff = subprocess.run(
            ["git", "-C", root, "diff", "--cached", "--", CLI_ARGS_SRC],
            capture_output=True,
            text=True,
            check=False,
        )
        if 'std.mem.eql(u8, sub,' in diff.stdout:
            warns.append(
                f"staged commit changes CLI subcommands in {CLI_ARGS_SRC}; "
                f"check if {ONBOARDING_USAGE_PATH} needs an update"
            )
    if "build.zig" in staged_paths and ONBOARDING_BUILDS_PATH not in staged_paths:
        diff = subprocess.run(
            ["git", "-C", root, "diff", "--cached", "--", "build.zig"],
            capture_output=True,
            text=True,
            check=False,
        )
        if "b.option(" in diff.stdout:
            warns.append(
                f"staged commit changes build options in build.zig; "
                f"check if {ONBOARDING_BUILDS_PATH} needs an update"
            )
    return warns


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Check tau docs for drift.")
    parser.add_argument(
        "--staged",
        action="store_true",
        help="Check staged git changes only (advisory pre-commit mode)",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit with code 1 if any drift warning is found",
    )
    args = parser.parse_args(argv)
    root = repo_root()

    if args.staged:
        warns = check_staged(root)
        for w in warns:
            print(f"doc-drift (advisory): {w}")
        return 1 if (args.strict and warns) else 0

    docs: dict[str, str] = {}
    for rel in (
        README_PATH,
        AGENTS_PATH,
        AI_ONBOARDING_PATH,
        ONBOARDING_SETUP_PATH,
        ONBOARDING_BUILDS_PATH,
        ONBOARDING_USAGE_PATH,
        ONBOARDING_DEV_PATH,
    ):
        full = os.path.join(root, rel)
        docs[rel] = read_text(full) if os.path.isfile(full) else ""

    warns: list[str] = []
    warns.extend(check_zig_version(root, docs))
    warns.extend(check_src_modules(root, docs))
    warns.extend(check_cli_subcommands(root, docs[ONBOARDING_USAGE_PATH]))
    warns.extend(check_build_options(root, docs[ONBOARDING_BUILDS_PATH]))
    warns.extend(check_markdown_links(root))

    if warns:
        for w in warns:
            print(f"doc-drift: {w}")
        return 1 if args.strict else 0

    print("doc-drift: OK (zig version, modules, CLI subcommands, build options & links in sync)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
