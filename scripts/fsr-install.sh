#!/usr/bin/env bash
# Installs or upgrades the runtime (this chart) in one namespace, only on the cluster you name.
#
#   scripts/fsr-install.sh --context <ctx> --namespace <ns> [--release <name>] [-f values.yaml ...] [helm args]
#
# --context and --namespace are required on purpose: an install never goes to whatever kubectl points at.
# Everything after them goes to `helm upgrade --install` unchanged (-f, --set, ...). The namespace is created
# when missing. Secrets the chart refers to (database, admin, envSecretName, secretMounts) are not created here.
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

CHART="$(cd "$(dirname "$0")/.." && pwd)"
CTX=""; NS=""; RELEASE=fsr; HELM_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --context) CTX="${2:-}"; shift 2 ;;
    --namespace) NS="${2:-}"; shift 2 ;;
    --release) RELEASE="${2:-}"; shift 2 ;;
    *) HELM_ARGS+=("$1"); shift ;;
  esac
done
[[ -n "$CTX" && -n "$NS" ]] || die "--context and --namespace are required"
kubectl config get-contexts "$CTX" >/dev/null 2>&1 || die "kubectl has no context named $CTX"

kubectl --context "$CTX" get namespace "$NS" >/dev/null 2>&1 || kubectl --context "$CTX" create namespace "$NS"
helm --kube-context "$CTX" upgrade --install "$RELEASE" "$CHART" -n "$NS" ${HELM_ARGS[@]+"${HELM_ARGS[@]}"}
