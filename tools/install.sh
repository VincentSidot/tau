#!/usr/bin/env bash
# Build and atomically install all tau binaries (tau + apps/*) into ~/.local/bin.
# Discovers every built binary in zig-out/bin/ automatically so no app is missed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFIX="${HOME}/.local/bin"
OPTIMIZE="ReleaseSafe"
DO_BUILD=1
DO_RESTART=0

usage() {
  cat <<'EOF'
Usage: tools/install.sh [options]

Builds `tau` and all suite apps (`apps/*`) and atomically installs every binary
in `zig-out/bin/` into `~/.local/bin` (safe while `tau.service` is running).
Also removes retired binaries (e.g. `~/.local/bin/tau-assistant`, replaced by
`tau chat --talk`).

Options:
  --prefix <dir>       Install destination directory (default: ~/.local/bin)
  --optimize <mode>    Zig optimize mode (default: ReleaseSafe)
  --no-build           Skip `zig build` and install existing zig-out/bin/*
  --restart            Restart `tau.service` after install if active (note: locks RAM vault)
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)
      PREFIX="${2:?--prefix requires a directory}"
      shift 2
      ;;
    --optimize)
      OPTIMIZE="${2:?--optimize requires a mode}"
      shift 2
      ;;
    --no-build)
      DO_BUILD=0
      shift
      ;;
    --restart)
      DO_RESTART=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "install.sh: unknown argument '$1' (try --help)" >&2
      exit 2
      ;;
  esac
done

cd "$ROOT"

if [[ "$DO_BUILD" -eq 1 ]]; then
  echo "==> Building tau + all apps (-Doptimize=${OPTIMIZE})..."
  rm -rf zig-out/bin
  zig build install apps "-Doptimize=${OPTIMIZE}"
fi

if [[ ! -d zig-out/bin ]]; then
  echo "install.sh: zig-out/bin does not exist (run without --no-build)" >&2
  exit 1
fi

mkdir -p "$PREFIX"

installed=0
for bin in zig-out/bin/*; do
  [[ -f "$bin" && -x "$bin" ]] || continue
  name="$(basename "$bin")"
  tmp="${PREFIX}/.${name}.tmp.$$"
  install -m 0755 "$bin" "$tmp"
  mv -f "$tmp" "${PREFIX}/${name}"
  size="$(du -h "${PREFIX}/${name}" | awk '{print $1}')"
  printf "  installed %-18s -> %s (%s)\n" "$name" "${PREFIX}/${name}" "$size"
  installed=$((installed + 1))
done

if [[ "$installed" -eq 0 ]]; then
  echo "install.sh: no executable binaries found in zig-out/bin/" >&2
  exit 1
fi

# Remove retired binaries that are no longer built.
for retired in tau-assistant; do
  if [[ -e "${PREFIX}/${retired}" || -L "${PREFIX}/${retired}" ]]; then
    rm -f "${PREFIX}/${retired}"
    printf "  removed  %-18s (retired; use \`tau chat --talk\`)\n" "${PREFIX}/${retired}"
  fi
done

echo "==> Installed ${installed} binary(ies) into ${PREFIX}."

if command -v systemctl >/dev/null 2>&1 && systemctl --user is-active --quiet tau.service 2>/dev/null; then
  if [[ "$DO_RESTART" -eq 1 ]]; then
    echo "==> Restarting tau.service..."
    systemctl --user restart tau.service
    systemctl --user is-active tau.service
  else
    echo "note: tau.service is running (kept alive to preserve unlocked RAM vault; pass --restart to reload it)."
  fi
fi
