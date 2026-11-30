#!/usr/bin/env bash
# deploy-under-load.sh <stack> (--digest sha256:... | --bump) [scale]
# Evidence for "deploy under load with no errors":
#   k6 'deploy' profile (2x baseline reads + jobs, threshold: 0 failed requests)
#   runs while a full canary (api + worker) rolls through the stack.
#   --digest  promote a new CI-built image (real release)
#   --bump    change a pod annotation (new revision, same image) - repeatable
source "$(dirname "$0")/lib.sh"

STACK=${1:?usage: deploy-under-load.sh <stack> (--digest D | --bump) [scale]}; MODE=${2:?}; shift 2
DIGEST=""; [[ "$MODE" == --digest ]] && { DIGEST=$1; shift; }
SCALE=${1:-0.2}
CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK")

DURATION=${DURATION:-20m} "$ROOT/scripts/loadtest.sh" deploy "$STACK" "$SCALE" &
LT=$!
log "load running; waiting 90 s for a steady baseline before releasing"
sleep 90

if [[ -n "$DIGEST" ]]; then
  "$ROOT/scripts/promote.sh" --stack "$STACK" --digest "$DIGEST" --soak 1m
else
  V="$ROOT/deploy/stacks/$STACK/values.yaml"
  git -C "$ROOT" pull --rebase --quiet
  T=$(date -u +%FT%TZ) yq -i '.podAnnotations."zdp.io/released-at" = strenv(T)' "$V"
  git -C "$ROOT" add "$V"; git -C "$ROOT" commit -q -m "release($STACK): revision bump under load [skip ci]"
  git_push_with_retry; argo_refresh "$CTX" "zdp-$STACK"
  sleep 20
  wait_rollout "$CTX" "$NS" zdp-api 1500 && wait_rollout "$CTX" "$NS" zdp-worker 1500 || die "rollout did not complete"
  log "api + worker canaries completed"
fi

log "release done; waiting for k6 to finish"
if wait "$LT"; then log "RESULT: PASS - zero failed requests during the release"; else log "RESULT: FAIL - see evidence/loadtest-deploy-*.log"; exit 1; fi
