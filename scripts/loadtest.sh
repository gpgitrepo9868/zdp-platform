#!/usr/bin/env bash
# loadtest.sh <profile> [stack[,stack...]] [scale]
#   profile: baseline | peak | deploy | synthetic-on | synthetic-off
# Runs k6 as a Kubernetes Job next to the gateway (no laptop network in the
# path) and stores the full k6 output plus a replica/queue timeline under evidence/.
source "$(dirname "$0")/lib.sh"
need kubectl

PROFILE=${1:?usage: loadtest.sh <baseline|peak|deploy|synthetic-on|synthetic-off> [stacks] [scale]}
STACKS=${2:-prod-shared}
SCALE=${3:-${SCALE:-0.2}}
FIRST=${STACKS%%,*}
CTX=$(stack_context "$FIRST")
K="kubectl --context $CTX"
HOSTS=$(echo "$STACKS" | sed 's/\([^,]*\)/\1.zdp.local/g')
K6_IMAGE=${K6_IMAGE:-grafana/k6:2.4.0}

$K create namespace loadgen --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n loadgen create configmap zdp-k6 --from-file=zdp.js="$ROOT/loadtest/k6/zdp.js" --dry-run=client -o yaml | $K apply -f - >/dev/null
GW=$($K -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=zdp-gateway -o jsonpath='{.items[0].metadata.name}')
[[ -n "$GW" ]] || die "gateway service not found"
TARGET="http://$GW.envoy-gateway-system.svc:80"

if [[ "$PROFILE" == synthetic-off ]]; then $K -n loadgen delete deployment synthetic --ignore-not-found; exit 0; fi

if [[ "$PROFILE" == synthetic-on ]]; then
  # low, constant traffic to every local stack so canary analysis and gates have data
  ALL=$(for f in "$ROOT"/deploy/stacks/*/stack.yaml; do
          [[ "$(yq '.cluster' "$f")" == "$(stack_field "$FIRST" cluster)" ]] && echo "$(yq '.name' "$f").zdp.local"; done | paste -sd, -)
  cat <<EOF | $K apply -f -
apiVersion: apps/v1
kind: Deployment
metadata: { name: synthetic, namespace: loadgen }
spec:
  replicas: 1
  selector: { matchLabels: { app: synthetic } }
  template:
    metadata: { labels: { app: synthetic } }
    spec:
      containers:
        - name: k6
          image: $K6_IMAGE
          args: ["run", "--quiet", "/scripts/zdp.js"]
          env:
            - { name: PROFILE, value: synthetic }
            - { name: TARGET, value: "$TARGET" }
            - { name: HOSTS, value: "$ALL" }
            - { name: JOB_MS_MAX, value: "5000" }
          resources: { requests: { cpu: 50m, memory: 64Mi }, limits: { memory: 256Mi } }
          volumeMounts: [{ name: s, mountPath: /scripts }]
      volumes: [{ name: s, configMap: { name: zdp-k6 } }]
EOF
  log "synthetic traffic running against: $ALL"; exit 0
fi

TS=$(date -u +%Y%m%dT%H%M%SZ)
JOB="k6-$PROFILE-$TS"; JOB=$(echo "$JOB" | tr 'A-Z' 'a-z')
OUT="$EVIDENCE_DIR/loadtest-$PROFILE-$TS.log"
TIMELINE="$EVIDENCE_DIR/loadtest-$PROFILE-$TS-timeline.csv"

cat <<EOF | $K apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata: { name: $JOB, namespace: loadgen }
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: $K6_IMAGE
          args: ["run", "/scripts/zdp.js"]
          env:
            - { name: PROFILE, value: "$PROFILE" }
            - { name: SCALE, value: "$SCALE" }
            - { name: TARGET, value: "$TARGET" }
            - { name: HOSTS, value: "$HOSTS" }
            - { name: DURATION, value: "${DURATION:-15m}" }
          resources: { requests: { cpu: "1", memory: 512Mi }, limits: { memory: 2Gi } }
          volumeMounts: [{ name: s, mountPath: /scripts }]
      volumes: [{ name: s, configMap: { name: zdp-k6 } }]
EOF
log "k6 job $JOB started (profile=$PROFILE scale=$SCALE stacks=$STACKS) -> $OUT"

# Timeline: every 15 s record desired/ready replicas + queue depth per stack
(
  echo "time,stack,api_replicas,api_ready,worker_replicas,worker_ready,queue_pending,nodes"
  while $K -n loadgen get job "$JOB" -o jsonpath='{.status.active}' 2>/dev/null | grep -q 1; do
    nodes=$($K get nodes --no-headers 2>/dev/null | wc -l)
    for s in ${STACKS//,/ }; do
      ns=$(stack_ns "$s")
      a=$($K -n "$ns" get rollout zdp-api -o jsonpath='{.status.replicas},{.status.readyReplicas}' 2>/dev/null)
      w=$($K -n "$ns" get rollout zdp-worker -o jsonpath='{.status.replicas},{.status.readyReplicas}' 2>/dev/null)
      q=$($K -n "$ns" exec redis-0 -- sh -c 'redis-cli -a "$REDIS_PASSWORD" --no-auth-warning LLEN jobs:pending' 2>/dev/null || echo NA)
      echo "$(date -u +%T),$s,$a,$w,$q,$nodes"
    done
    sleep 15
  done
) > "$TIMELINE" &
TL_PID=$!

$K -n loadgen wait --for=condition=Ready pod -l job-name="$JOB" --timeout=180s >/dev/null || true
$K -n loadgen logs -f "job/$JOB" | tee "$OUT" || true
wait "$TL_PID" 2>/dev/null || true
if $K -n loadgen get job "$JOB" -o jsonpath='{.status.succeeded}' | grep -q 1; then
  log "PASS: k6 thresholds met. Evidence: $OUT , $TIMELINE"
else
  log "FAIL: k6 thresholds breached (see $OUT)"; exit 1
fi
