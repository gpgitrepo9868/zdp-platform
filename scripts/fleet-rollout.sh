#!/usr/bin/env bash
# fleet-rollout.sh --digest sha256:... --wave <n> [--parallel 2]
#
# Rolls one artifact to every stack in a wave (only stacks on ACTIVE clusters).
# Rollout order across waves (driven by the release workflow):
#   0 dev -> 1 staging -> 2 prod-shared -> 3 dedicated ring 1 -> 4 ring 2 -> 5+ other regions
# HALT ON FAILURE: as soon as one stack fails, no further stacks are started;
# stacks already in flight finish (each is individually auto-rolled-back by its
# canary analysis), and the script exits non-zero so later waves never start.
source "$(dirname "$0")/lib.sh"

DIGEST=""; WAVE=""; PARALLEL=${PARALLEL:-2}
while [[ $# -gt 0 ]]; do
  case $1 in
    --digest) DIGEST=$2; shift 2 ;;
    --wave) WAVE=$2; shift 2 ;;
    --parallel) PARALLEL=$2; shift 2 ;;
    *) die "unknown arg $1" ;;
  esac
done
[[ -n "$DIGEST" && -n "$WAVE" ]] || die "usage: fleet-rollout.sh --digest <sha256:...> --wave <n>"

mapfile -t STACKS < <(stacks_in_wave "$WAVE")
if (( ${#STACKS[@]} == 0 )); then log "wave $WAVE: nothing to do"; exit 0; fi
log "wave $WAVE: ${STACKS[*]} (parallel=$PARALLEL)"

declare -A PIDS=()
FAILED=()
SUCCEEDED=()
reap() { # wait for any one job to finish and record its result
  local pid="" rc stack
  if wait -n -p pid "${PIDS[@]}"; then rc=0; else rc=$?; fi
  for stack in "${!PIDS[@]}"; do
    if [[ "${PIDS[$stack]}" == "$pid" ]]; then
      if (( rc == 0 )); then SUCCEEDED+=("$stack"); else FAILED+=("$stack"); fi
      unset 'PIDS[$stack]'
    fi
  done
}
# Note: `wait -n -p` needs bash >= 5.1 (Ubuntu 22.04+).

for s in "${STACKS[@]}"; do
  while (( ${#PIDS[@]} >= PARALLEL )); do reap; done
  if (( ${#FAILED[@]} > 0 )); then log "HALT: ${FAILED[*]} failed; not starting $s"; break; fi
  log "start $s"
  "$ROOT/scripts/promote.sh" --stack "$s" --digest "$DIGEST" &
  PIDS[$s]=$!
done
while (( ${#PIDS[@]} > 0 )); do reap; done

log "wave $WAVE summary: ok=[${SUCCEEDED[*]:-}] failed=[${FAILED[*]:-}]"
(( ${#FAILED[@]} == 0 )) || die "wave $WAVE halted"
