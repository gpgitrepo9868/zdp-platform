#!/usr/bin/env bash
# gate.sh <stack> [window]
# Promotion gate based on REAL metrics of the stack over the last <window>:
#   - API 5xx ratio        <= GATE_MAX_ERROR_RATIO (default 1%)
#   - API p95 latency      <= GATE_MAX_P95 seconds (default 0.4)
#   - worker failure ratio <= GATE_MAX_JOB_FAILURE (default 5%)
#   - no firing page/ticket alerts for the stack
#   - api + worker Rollouts Healthy
#   - minimum traffic (GATE_MIN_RPS) so "no data" can never pass silently
# Exit 0 = pass, 1 = fail. Output is suitable for evidence logs.
source "$(dirname "$0")/lib.sh"
need kubectl yq jq curl

STACK=${1:?usage: gate.sh <stack> [window]}
WINDOW=${2:-${GATE_WINDOW:-5m}}
MAX_ERR=${GATE_MAX_ERROR_RATIO:-0.01}
MAX_P95=${GATE_MAX_P95:-0.4}
MAX_JOBFAIL=${GATE_MAX_JOB_FAILURE:-0.05}
MIN_RPS=${GATE_MIN_RPS:-0.5}

CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK")
with_prometheus "$CTX"
SEL="namespace=\"$NS\",component=\"api\",route=~\"/api/.*\""

rps=$(promq "sum(rate(http_requests_total{$SEL}[$WINDOW]))")
err=$(promq "sum(rate(http_requests_total{$SEL,code=~\"5..\"}[$WINDOW])) / sum(rate(http_requests_total{$SEL}[$WINDOW]))")
p95=$(promq "histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{$SEL}[$WINDOW])))")
jobfail=$(promq "sum(rate(worker_jobs_total{namespace=\"$NS\",result=\"failed\"}[$WINDOW])) / sum(rate(worker_jobs_total{namespace=\"$NS\"}[$WINDOW]))")
alerts=$(promq "count(ALERTS{alertstate=\"firing\",stack=\"$STACK\",severity=~\"page|ticket\"})")
api_phase=$(kubectl --context "$CTX" -n "$NS" get rollout zdp-api -o jsonpath='{.status.phase}' 2>/dev/null || echo missing)
wrk_phase=$(kubectl --context "$CTX" -n "$NS" get rollout zdp-worker -o jsonpath='{.status.phase}' 2>/dev/null || echo missing)

fail=0
check() { # name value op threshold
  local ok=FAIL
  case "$3" in
    le) [[ "$2" == "NaN" ]] && ok="PASS (no data)" || { le "$2" "$4" && ok=PASS; } ;;
    ge) [[ "$2" != "NaN" ]] && le "$4" "$2" && ok=PASS ;;
    eq) [[ "$2" == "$4" ]] && ok=PASS ;;
  esac
  [[ "$ok" == FAIL ]] && fail=1
  printf '  %-26s %-14s %-3s %-10s %s\n' "$1" "$2" "$3" "$4" "$ok"
}

echo "GATE stack=$STACK window=$WINDOW time=$(date -u +%FT%TZ)"
check "api_rps"              "$rps"     ge "$MIN_RPS"
check "api_5xx_ratio"        "$err"     le "$MAX_ERR"
check "api_p95_seconds"      "$p95"     le "$MAX_P95"
check "worker_failure_ratio" "$jobfail" le "$MAX_JOBFAIL"
[[ "$alerts" == "NaN" ]] && alerts=0
check "firing_alerts"        "$alerts"  eq 0
check "rollout_api"          "$api_phase" eq Healthy
check "rollout_worker"       "$wrk_phase" eq Healthy

if (( fail )); then echo "GATE RESULT: FAIL"; exit 1; fi
echo "GATE RESULT: PASS"
