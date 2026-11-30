#!/usr/bin/env bash
# onboard-timer.sh <stack> [since-epoch]
# Measures "new tenant in < 30 minutes": from PR merge (or now) until the new
# stack serves traffic through the gateway and its rollouts are Healthy.
source "$(dirname "$0")/lib.sh"
STACK=${1:?usage: onboard-timer.sh <stack> [merge-epoch]}
START=${2:-$(date +%s)}
CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK")
OUT="$EVIDENCE_DIR/onboard-$STACK-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$OUT") 2>&1
GW=$(kubectl --context "$CTX" -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=zdp-gateway -o jsonpath='{.items[0].metadata.name}')

milestone() { log "t+$(( $(date +%s) - START ))s  $*"; }
until kubectl --context "$CTX" get ns "$NS" >/dev/null 2>&1; do sleep 5; done; milestone "namespace exists"
until kubectl --context "$CTX" -n "$NS" get secret zdp-runtime >/dev/null 2>&1; do sleep 5; done; milestone "runtime secret synced from secret store"
until [[ "$(kubectl --context "$CTX" -n "$NS" get rollout zdp-api -o jsonpath='{.status.phase}' 2>/dev/null)" == Healthy ]]; do sleep 5; done; milestone "api Healthy"
until kubectl --context "$CTX" -n "$NS" run probe-$RANDOM --rm -i --restart=Never --image=curlimages/curl:8.10.1 --quiet -- \
  curl -fsS -H "Host: $STACK.zdp.local" "http://$GW.envoy-gateway-system.svc/api/jobs" >/dev/null 2>&1; do sleep 5; done
milestone "serving traffic through the gateway"
T=$(( $(date +%s) - START ))
(( T < 1800 )) && log "RESULT: PASS - tenant live in ${T}s (< 1800s)" || log "RESULT: FAIL - ${T}s"
