#!/usr/bin/env bash
# Packs a backend directory into a release tarball for scripts/fsr-push.sh.
#
#   scripts/fsr-pack.sh <dir> [--id <release-id>] [--out <dir>]
#
# <dir> must already hold everything the backend needs at runtime, node_modules included (installed with
# `npm ci --omit=dev`). The tarball is <out>/<id>.tar.gz with one top-level folder <id>/. Default id:
# <yyyymmdd-hhmmss>-<git short sha of the current directory, or "nogit">. Default out: the parent of <dir>.
#
# Refuses when the directory holds likely secrets (.env*, kubeconfig*, *.pem, *.key, id_rsa*, *token*, .git)
# or native Node modules (*.node: they would be built for this machine, not for node:*-alpine).
# Prints the tarball path as the last line.
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

SRC="${1:-}"; shift || true
[[ -n "$SRC" && -d "$SRC" ]] || die "usage: $0 <dir> [--id <release-id>] [--out <dir>]"
SRC="$(cd "$SRC" && pwd)"
ID=""; OUT="$(dirname "$SRC")"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --id) ID="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
if [[ -z "$ID" ]]; then
  ID="$(date +%Y%m%d-%H%M%S)-$(git rev-parse --short HEAD 2>/dev/null || echo nogit)"
fi
[[ "$ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "release id may only hold letters, digits, '.', '_' and '-'"

LEAKS="$(find "$SRC" \( -name '.env*' -o -name '*kubeconfig*' -o -name '*.pem' -o -name '*.key' \
  -o -name 'id_rsa*' -o -iname '*token*' -o -name '.git' \) -not -path '*/node_modules/*' -print)"
[[ -z "$LEAKS" ]] || die "likely secrets in $SRC, not packed:"$'\n'"$LEAKS"
if find "$SRC" -name '*.node' | grep -q .; then
  die "native Node module (*.node) found; install dependencies inside node:*-alpine instead"
fi

STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/$ID" "$OUT"
cp -R "$SRC"/. "$STAGE/$ID"/
# No macOS metadata (._* files, extended attributes) in the tarball.
COPYFILE_DISABLE=1 tar --no-mac-metadata --no-xattrs -C "$STAGE" -czf "$OUT/$ID.tar.gz" "$ID" 2>/dev/null \
  || COPYFILE_DISABLE=1 tar -C "$STAGE" -czf "$OUT/$ID.tar.gz" "$ID"
echo "$OUT/$ID.tar.gz"
