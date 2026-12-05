#!/bin/bash
# Idempotent macOS (Apple Silicon) build & install script for rexchrome.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PREFIX="${PREFIX:-$HOME/.local}"
APPDIR="${APPDIR:-$HOME/Applications}"
REX_CONFIG_DIR="${REX_CONFIG_DIR:-$HOME/.config/rex}"
RUN_DOCTOR=1

for arg in "$@"; do
  case "$arg" in
    --no-doctor) RUN_DOCTOR=0 ;;
    -h|--help)
      cat <<'EOF'
Usage: ./install.sh [--no-doctor]

Environment variables:
  PREFIX          CLI symlink prefix (default: ~/.local)
  APPDIR          Application install directory (default: ~/Applications)
  REX_CONFIG_DIR  Rex configuration directory (default: ~/.config/rex)
EOF
      exit 0
      ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

die() { echo "Error: $*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "rexchrome requires macOS."
[ "$(uname -m)" = "arm64" ] || die "rexchrome currently targets Apple Silicon (arm64); detected $(uname -m)."

for tool in swiftc cmake jq curl tar shasum; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done
command -v rex >/dev/null 2>&1 || die "rex CLI not found on PATH. Install Rex first: https://www.superlogical.com/rex"

echo "==> Fetching/verifying pinned CEF binary distribution..."
"$ROOT/scripts/fetch-cef.sh"

echo "==> Running unit tests..."
make -C "$ROOT" test

echo "==> Building and installing RexChrome.app to $APPDIR ..."
make -C "$ROOT" PREFIX="$PREFIX" APPDIR="$APPDIR" REX_CONFIG_DIR="$REX_CONFIG_DIR" install

case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "Note: add $PREFIX/bin to your PATH to invoke 'rexchrome' directly." ;;
esac

INIT_LUA="$REX_CONFIG_DIR/init.lua"
if [ -f "$INIT_LUA" ] && grep -q 'rexchrome' "$INIT_LUA" 2>/dev/null; then
  echo "==> Rex init.lua already references rexchrome ($INIT_LUA)"
else
  echo ""
  echo "To enable Ctrl-Shift-Cmd-B and command palette actions in Rex, add this to $INIT_LUA:"
  echo '  local ok, rexchrome = pcall(require, "rexchrome")'
  echo '  if ok then rexchrome.setup{} end'
  echo "Then run: rex config check && rex config reload"
fi

if [ "$RUN_DOCTOR" = 1 ]; then
  echo ""
  echo "==> Running rexchrome doctor..."
  "$PREFIX/bin/rexchrome" doctor || true
fi
