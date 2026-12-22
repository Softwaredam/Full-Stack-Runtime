#!/usr/bin/env bash
# Pushes a backend release onto the running pod and switches to it, with a health check and rollback.
#
#   scripts/fsr-push.sh --context <ctx> --namespace <ns> [options] <release.tar.gz>
#   scripts/fsr-push.sh --context <ctx> --namespace <ns> [options] --list
#   scripts/fsr-push.sh --context <ctx> --namespace <ns> [options] --rollback [<id>]
#
# Options:
#   --app <name>        backend.name of the release (pod label app=<name>), default api-backend
#   --entry <path>      the app's entry file inside the release, default index.js
#   --health <path>     path checked after the switch, default /api/health (the chart's probe path)
#   --keep <n>          releases kept on the PVC, default 5
#
# The tarball comes from scripts/fsr-pack.sh: one top-level folder <id>/ with the app and its node_modules.
# On the PVC (/app):
#   index.js                  one line: require('./releases/<id>/<entry>')
#   node_modules/.bin/nodemon the chart's process supervisor, installed on the first push
#   releases/<id>/            one folder per release
# A new release is unpacked next to the running one; /app/index.js is replaced with a single mv, so nodemon
# never starts a half-copied release. If the new release does not become healthy, the previous one is put back.
# --context and --namespace are required on purpose: a push never goes to whatever kubectl points at.
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '==> %s\n' "$*"; }

CTX=""; NS=""; APP=api-backend; ENTRY=index.js; HEALTH=/api/health; KEEP=5; MODE=push; TARGET=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --context) CTX="${2:-}"; shift 2 ;;
    --namespace) NS="${2:-}"; shift 2 ;;
    --app) APP="${2:-}"; shift 2 ;;
    --entry) ENTRY="${2:-}"; shift 2 ;;
    --health) HEALTH="${2:-}"; shift 2 ;;
    --keep) KEEP="${2:-}"; shift 2 ;;
    --list) MODE=list; shift ;;
    --rollback) MODE=rollback; shift; if [[ $# -gt 0 && "$1" != --* ]]; then TARGET="$1"; shift; fi ;;
    --*) die "unknown option: $1" ;;
    *) TARGET="$1"; shift ;;
  esac
done
[[ -n "$CTX" && -n "$NS" ]] || die "--context and --namespace are required"
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "--keep must be a positive number"
[[ "$ENTRY" =~ ^[A-Za-z0-9._/-]+$ && "$ENTRY" != *..* ]] || die "invalid --entry"

k() { kubectl --context "$CTX" -n "$NS" "$@"; }
POD="$(k get pod -l "app=$APP" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
[[ -n "$POD" ]] || die "no running pod with label app=$APP in namespace $NS (install the chart first)"
pexec() { k exec "$POD" -- sh -c "$1"; }

current() { pexec "sed -n \"s#.*releases/\\([^/]*\\)/.*#\\1#p\" /app/index.js 2>/dev/null" || true; }
releases() { pexec 'ls -1 /app/releases 2>/dev/null | sort' || true; }

switch_to() {
  local id="$1"
  pexec "test -f '/app/releases/$id/$ENTRY'" || die "release $id has no $ENTRY on the pod"
  pexec "printf \"require('./releases/$id/$ENTRY');\\n\" > /app/index.js.new && mv /app/index.js.new /app/index.js"
  say "index.js now points at $id; waiting for $HEALTH"
  for _ in $(seq 1 40); do
    if pexec "wget -qO- \"http://127.0.0.1:\${PORT:-3000}$HEALTH\"" >/dev/null 2>&1; then
      say "healthy: $id is running"
      return 0
    fi
    sleep 2
  done
  return 1
}

case "$MODE" in
  list)
    cur="$(current)"
    releases | while read -r r; do if [[ "$r" == "$cur" ]]; then echo "* $r"; else echo "  $r"; fi; done
    exit 0 ;;
  rollback)
    cur="$(current)"
    TARGET="${TARGET:-$(releases | grep -v "^$cur\$" | tail -1)}"
    [[ -n "$TARGET" ]] || die "no earlier release to go back to"
    say "rolling back from $cur to $TARGET (database migrations are not undone)"
    switch_to "$TARGET" || die "$TARGET does not become healthy; see: kubectl -n $NS logs $POD"
    exit 0 ;;
esac

[[ -f "$TARGET" ]] || die "release tarball not found: $TARGET"
ID="$(basename "$TARGET" .tar.gz)"
[[ "$ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "unexpected tarball name: $TARGET"
if tar -tzf "$TARGET" | grep -v '/node_modules/' | grep -E '(^|/)(\.env[^/]*|[^/]*kubeconfig[^/]*|[^/]*\.pem|[^/]*\.key|id_rsa[^/]*|\.git)/?$' >/dev/null; then
  die "the tarball holds likely secrets; push refused"
fi

say "copying $ID to $POD ($NS)"
pexec "mkdir -p /app/releases /tmp/upload"
k cp "$TARGET" "$POD:/tmp/upload/$ID.tar.gz"
pexec "rm -rf '/app/releases/$ID.tmp' && mkdir -p '/app/releases/$ID.tmp' && tar -xzf '/tmp/upload/$ID.tar.gz' -C '/app/releases/$ID.tmp' \
  && test -d '/app/releases/$ID.tmp/$ID' && rm -rf '/app/releases/$ID' && mv '/app/releases/$ID.tmp/$ID' '/app/releases/$ID' \
  && rm -rf '/app/releases/$ID.tmp' '/tmp/upload/$ID.tar.gz'"

if ! pexec 'test -x /app/node_modules/.bin/nodemon'; then
  say "first push: installing nodemon in /app"
  pexec 'cd /app && npm install --no-save --no-package-lock --no-audit --no-fund --loglevel=error nodemon@3'
fi

PREV="$(current)"
if ! switch_to "$ID"; then
  if [[ -n "$PREV" ]]; then
    say "not healthy; switching back to $PREV"
    switch_to "$PREV" || true
  fi
  die "release $ID does not become healthy; see: kubectl -n $NS logs $POD"
fi

say "keeping the last $KEEP releases"
pexec "cd /app/releases && ls -1 | sort | awk -v keep=$KEEP '{a[NR]=\$0} END {for (i = 1; i <= NR - keep; i++) print a[i]}' | grep -v '^$ID\$' | xargs -r rm -rf" || true
