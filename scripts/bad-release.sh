#!/usr/bin/env bash
# bad-release.sh <stack> [error-rate]
# Evidence for "automatic rollback of a bad release":
#  1. ships a release whose API returns 5xx for a fraction of requests
#     (fault injection via values -> new pod template = new Rollout revision)
#  2. Argo Rollouts starts the canary at 5%; the AnalysisRun sees the canary's
#     5xx ratio exceed 1% and ABORTS: weight -> 0, canary scaled down
#  3. records the timeline + AnalysisRun, then reverts the commit in Git
# Keep traffic flowing during the test: scripts/loadtest.sh synthetic-on
source "$(dirname "$0")/lib.sh"
need kubectl yq git

STACK=${1:?usage: bad-release.sh <stack> [error-rate]}
RATE=${2:-0.3}
CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK"); K="kubectl --context $CTX -n $NS"
VALUES="$ROOT/deploy/stacks/$STACK/values.yaml"
OUT="$EVIDENCE_DIR/bad-release-$STACK-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$OUT") 2>&1

log "BAD RELEASE on $STACK: injecting ERROR_RATE=$RATE"
git -C "$ROOT" pull --rebase --quiet
R="$RATE" yq -i '.faultInjection.errorRate = strenv(R)' "$VALUES"
git -C "$ROOT" add "$VALUES"
git -C "$ROOT" commit -q -m "chaos($STACK): bad release, ERROR_RATE=$RATE [skip ci]"
git_push_with_retry
COMMIT=$(git -C "$ROOT" rev-parse HEAD)
argo_refresh "$CTX" "zdp-$STACK"

start=$(date +%s); result=timeout
while (( $(date +%s) - start < 900 )); do
  phase=$($K get rollout zdp-api -o jsonpath='{.status.phase}')
  step=$($K get rollout zdp-api -o jsonpath='{.status.currentStepIndex}')
  weights=$($K get httproute zdp-api -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.name}={.weight} {end}')
  abort=$($K get rollout zdp-api -o jsonpath='{.status.abort}')
  printf '%s t+%3ss phase=%-11s step=%-2s abort=%-5s weights: %s\n' "$(date -u +%T)" "$(( $(date +%s) - start ))" "$phase" "$step" "${abort:-false}" "$weights"
  if [[ "$abort" == "true" || "$phase" == "Degraded" ]]; then result=aborted; break; fi
  if [[ "$phase" == "Healthy" && $(( $(date +%s) - start )) -gt 60 ]]; then result=promoted; break; fi
  sleep 5
done

echo "---- AnalysisRun (latest) ----"
AR=$($K get analysisrun --sort-by=.metadata.creationTimestamp -o name | tail -1)
$K get "$AR" -o jsonpath='{range .status.metricResults[*]}{.name}: phase={.phase} failed={.failed} last={.measurements[-1:].value}{"\n"}{end}' || true
echo "---- Rollout events ----"
$K get events --field-selector involvedObject.name=zdp-api --sort-by=.lastTimestamp | tail -15 || true

log "reverting $COMMIT (Git back to the good release)"
git -C "$ROOT" revert --no-edit "$COMMIT" >/dev/null
git_push_with_retry
argo_refresh "$CTX" "zdp-$STACK"
wait_rollout "$CTX" "$NS" zdp-api 600 && log "Rollout Healthy on the stable revision again" || log "WARN: rollout not yet Healthy"

if [[ "$result" == aborted ]]; then
  log "RESULT: PASS - bad release was automatically aborted after $(( $(date +%s) - start ))s; stable kept serving"
else
  log "RESULT: FAIL - expected an automatic abort, got: $result"; exit 1
fi
