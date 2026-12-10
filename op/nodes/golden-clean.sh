#!/usr/bin/env bash
# clean-golden.sh
# Remove the golden master directory. Best-effort: missing dir is not an error.
# Golden masters are created as root (read-only), so fall back to sudo if a
# plain rm is denied.
set -euo pipefail
SCRIPT_NAME=clean-golden
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
source "$SCRIPT_DIR/../lib.sh"
source "$SCRIPT_DIR/../config.sh"

usage() {
  echo "usage: $0 [--force|-f] [<version>]" >&2
  echo "  omit <version> to remove all golden images; --force skips the prompt" >&2
}

# Optional version: clean only $GOLDEN_DIR/<version>; omit to clean everything.
FORCE=false
GOLDEN_VERSION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--force) FORCE=true ;;
    -h|--help) usage; exit 0 ;;
    -*) usage; die "unknown option: $1" ;;
    *)
      [[ -z "$GOLDEN_VERSION" ]] || { usage; die "unexpected argument: $1"; }
      GOLDEN_VERSION="$1"
      ;;
  esac
  shift
done

if [[ -n "$GOLDEN_VERSION" ]]; then
  target="$(golden_dir "$GOLDEN_VERSION")"
else
  target="$(golden_base_dir)"
fi

if [[ ! -d "$target" ]]; then
  log "no golden dir at $target (nothing to clean)"
  exit 0
fi

if [[ "$FORCE" != true ]]; then
  if [[ -n "$GOLDEN_VERSION" ]]; then
    echo "This will remove golden image '$GOLDEN_VERSION' at $target"
  else
    echo "This will remove ALL golden images under $target:"
    ls -1 "$target" 2>/dev/null | sed 's/^/  /' || true
  fi
  "$SCRIPT_DIR/../confirm-op.sh" || exit 1
fi

if rm -rf "$target" 2>/dev/null; then
  log "removed golden dir $target"
elif sudo rm -rf "$target"; then
  log "removed golden dir $target (via sudo)"
else
  err "failed to remove golden dir $target (continuing anyway)"
fi
