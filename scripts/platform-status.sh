#!/usr/bin/env bash
# platform-status.sh [kube-context]
# READ-ONLY health report of the local platform. Changes nothing: no apply,
# no restarts, no deletes. Output goes to the terminal and to
# evidence/platform-status-<UTC timestamp>.log so it can be attached to the
# submission or shared for troubleshooting.
#
# Sections: host resources, Terraform state of the platform layer, Helm
# releases, unhealthy pods, API server restarts and their reason, previous
# logs of crash-looping pods, recent warning events, Kyverno report volume.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTX=${1:-kind-zdp-local}
STATE_DIR=${STATE_DIR:-$HOME/.zdp/state}
mkdir -p "$ROOT/evidence"
OUT="$ROOT/evidence/platform-status-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee "$OUT") 2>&1
K="kubectl --context $CTX"
section() { printf '\n===== %s =====\n' "$*"; }

section "host"
date -u; uname -r; nproc; free -h
sysctl fs.inotify.max_user_watches fs.inotify.max_user_instances 2>/dev/null
df -h / /var/lib/docker 2>/dev/null
cat /proc/pressure/memory /proc/pressure/io 2>/dev/null
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' 2>/dev/null | grep -E 'NAME|zdp-local'

section "terraform state: platform layer (which Helm releases Terraform created)"
if [[ -f "$STATE_DIR/local-platform.tfstate" ]]; then
  terraform -chdir="$ROOT/infra/live/local/platform" init -input=false -reconfigure \
    -backend-config=path="$STATE_DIR/local-platform.tfstate" >/dev/null 2>&1
  terraform -chdir="$ROOT/infra/live/local/platform" state list 2>&1
else
  echo "no state file at $STATE_DIR/local-platform.tfstate"
fi

section "helm releases (STATUS must be 'deployed')"
helm --kube-context "$CTX" list -A 2>&1

section "pods that are not Running/Completed and fully ready"
$K get pods -A --no-headers 2>/dev/null | awk '{split($3,r,"/"); if ($4!="Completed" && ($4!="Running" || r[1]!=r[2])) print}'

section "argocd / platform-config objects (expected after a complete platform apply)"
$K get ns argocd 2>&1 | tail -1
$K get gateway -A 2>&1 | tail -3
$K get clustersecretstore 2>&1 | tail -3
$K -n argocd get applicationset,applications 2>&1 | tail -10

section "kube-apiserver: restarts, last termination reason, previous log"
$K -n kube-system get pod kube-apiserver-zdp-local-control-plane \
  -o jsonpath='restarts={.status.containerStatuses[0].restartCount} last={.status.containerStatuses[0].lastState.terminated.reason} exit={.status.containerStatuses[0].lastState.terminated.exitCode} finished={.status.containerStatuses[0].lastState.terminated.finishedAt}{"\n"}' 2>&1
docker exec zdp-local-control-plane crictl ps -a --name 'kube-apiserver|etcd' 2>&1
PREV=$(docker exec zdp-local-control-plane crictl ps -a --name kube-apiserver -q 2>/dev/null | sed -n 2p)
[[ -n "$PREV" ]] && docker exec zdp-local-control-plane crictl logs --tail 30 "$PREV" 2>&1 | cut -c1-300
echo "-- etcd slow requests (last 200 lines)"
$K -n kube-system logs etcd-zdp-local-control-plane --tail=200 2>&1 | grep -ciE 'took too long|slow' | sed 's/^/slow-request lines: /'

section "previous logs of crash-looping containers"
$K get pods -A --no-headers 2>/dev/null | awk '$4=="CrashLoopBackOff" || $4=="Error" {print $1" "$2}' | while read -r ns pod; do
  for c in $($K -n "$ns" get pod "$pod" -o jsonpath='{range .status.containerStatuses[?(@.ready==false)]}{.name}{" "}{end}' 2>/dev/null); do
    echo "--- $ns/$pod [$c] last state:"
    $K -n "$ns" get pod "$pod" -o jsonpath="{.status.containerStatuses[?(@.name==\"$c\")].lastState.terminated.reason}{\" exit=\"}{.status.containerStatuses[?(@.name==\"$c\")].lastState.terminated.exitCode}{\"\n\"}" 2>&1
    $K -n "$ns" logs "$pod" -c "$c" --previous --tail=15 2>&1 | cut -c1-300
  done
done

section "warning events (last 40)"
$K get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -40 | cut -c1-260

section "kyverno"
$K get clusterpolicies,policies -A 2>&1 | head -5
echo "ephemeralreports: $($K get ephemeralreports.reports.kyverno.io -A --no-headers 2>/dev/null | wc -l)"
echo "policyreports:    $($K get policyreports.wgpolicyk8s.io -A --no-headers 2>/dev/null | wc -l)"

section "top"
$K top nodes 2>&1
$K top pods -A --sort-by=cpu 2>&1 | head -12

section "OOM kills (needs passwordless sudo; skipped otherwise)"
sudo -n dmesg -T 2>/dev/null | grep -iE 'oom-kill|killed process' | tail -10 || echo "skipped (run: sudo dmesg -T | grep -i oom)"

echo; echo "report saved to $OUT"
