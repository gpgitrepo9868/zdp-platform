#!/usr/bin/env bash
# Shared helpers. Requires: kubectl, yq (mikefarah v4), jq, curl, git.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EVIDENCE_DIR="${EVIDENCE_DIR:-$ROOT/evidence}"
mkdir -p "$EVIDENCE_DIR"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "missing tool: $c"; done; }

stack_file() { echo "$ROOT/deploy/stacks/$1/stack.yaml"; }
stack_field() { yq ".$2" "$(stack_file "$1")"; }
cluster_field() { yq ".clusters.\"$1\".$2" "$ROOT/deploy/clusters.yaml"; }
stack_context() { cluster_field "$(stack_field "$1" cluster)" context; }
stack_ns() { echo "zdp-$1"; }

# Value from the stack's values.yaml, falling back to the chart default.
stack_value() {
  local stack=$1 path=$2 v
  v=$(yq "$path" "$ROOT/deploy/stacks/$stack/values.yaml")
  [[ "$v" == "null" ]] && v=$(yq "$path" "$ROOT/deploy/charts/zdp-app/values.yaml")
  echo "$v"
}

stacks_in_wave() { # wave -> stack names whose cluster is active
  local wave=$1 f name cluster
  for f in "$ROOT"/deploy/stacks/*/stack.yaml; do
    [[ "$(yq '.wave' "$f")" == "$wave" ]] || continue
    name=$(yq '.name' "$f"); cluster=$(yq '.cluster' "$f")
    if [[ "$(cluster_field "$cluster" active)" != "true" ]]; then
      log "skip $name: cluster $cluster inactive"; continue
    fi
    echo "$name"
  done
}

# Start a port-forward to Prometheus for a kube context (unless PROMETHEUS_URL
# is already set) and export PROM. Cleaned up on exit.
PF_PIDS=()
cleanup_pf() { for p in "${PF_PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; }
trap cleanup_pf EXIT

with_prometheus() {
  local ctx=$1
  if [[ -n "${PROMETHEUS_URL:-}" ]]; then PROM=$PROMETHEUS_URL; return; fi
  local port=$(( 20000 + RANDOM % 20000 ))
  kubectl --context "$ctx" -n monitoring port-forward svc/kps-prometheus "$port:9090" >/dev/null 2>&1 &
  PF_PIDS+=($!)
  PROM="http://127.0.0.1:$port"
  for _ in $(seq 1 30); do curl -fs "$PROM/-/ready" >/dev/null 2>&1 && return; sleep 1; done
  die "Prometheus port-forward failed for context $ctx"
}

# promq '<expr>' -> first sample value or "NaN" if the result is empty
promq() {
  curl -fsS --get "$PROM/api/v1/query" --data-urlencode "query=$1" |
    jq -r 'if (.data.result | length) == 0 then "NaN" else .data.result[0].value[1] end'
}

# float comparison: le A B  => true if A <= B (NaN counts as "no data")
le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a <= b) }'; }

# Wait for a Rollout to finish. Returns 0 Healthy, 1 Degraded/aborted, 2 timeout.
wait_rollout() {
  local ctx=$1 ns=$2 name=$3 timeout=${4:-1800} start phase stable current
  start=$(date +%s)
  while true; do
    phase=$(kubectl --context "$ctx" -n "$ns" get rollout "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    stable=$(kubectl --context "$ctx" -n "$ns" get rollout "$name" -o jsonpath='{.status.stableRS}' 2>/dev/null || true)
    current=$(kubectl --context "$ctx" -n "$ns" get rollout "$name" -o jsonpath='{.status.currentPodHash}' 2>/dev/null || true)
    case "$phase" in
      Healthy) [[ -n "$stable" && "$stable" == "$current" ]] && return 0 ;;
      Degraded) return 1 ;;
    esac
    (( $(date +%s) - start > timeout )) && return 2
    sleep 10
  done
}

argo_refresh() { # ctx app
  kubectl --context "$1" -n argocd annotate application "$2" argocd.argoproj.io/refresh=normal --overwrite >/dev/null 2>&1 || true
}

# Parallel promotions (fleet waves) share one checkout: serialise every
# "pull -> edit -> commit -> push" section with an flock on the .git dir.
git_locked() { ( flock 9; "$@" ) 9>"$ROOT/.git/zdp-promote.lock"; }

git_push_with_retry() {
  local i
  for i in 1 2 3 4 5; do
    local b; b=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
    git -C "$ROOT" pull --rebase --quiet origin "$b" && git -C "$ROOT" push --quiet origin "HEAD:$b" && return 0
    log "push conflict, retry $i"; sleep $(( i * 3 ))
  done
  die "git push failed after retries"
}
