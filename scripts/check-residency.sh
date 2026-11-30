#!/usr/bin/env bash
# check-residency.sh [stack...]   (no args = all stacks; runs in CI on every PR)
# Rule: a stack with residency=<j> may only target a cluster whose
# jurisdiction is <j>. Also enforced by Terraform preconditions (data layer)
# and by per-cluster Argo CD (an EU cluster only pulls stacks assigned to it).
source "$(dirname "$0")/lib.sh"

mapfile -t STACKS < <(if (( $# )); then printf '%s\n' "$@"; else
  for f in "$ROOT"/deploy/stacks/*/stack.yaml; do yq '.name' "$f"; done; fi)

bad=0
for s in "${STACKS[@]}"; do
  f=$(stack_file "$s")
  [[ "$(basename "$(dirname "$f")")" == "$s" ]] || { echo "FAIL $s: directory name must equal stack name"; bad=1; continue; }
  res=$(yq '.residency' "$f"); cl=$(yq '.cluster' "$f")
  jur=$(cluster_field "$cl" jurisdiction)
  if [[ "$jur" == "null" ]]; then echo "FAIL $s: unknown cluster '$cl'"; bad=1; continue; fi
  for k in name cluster wave tier residency; do
    [[ "$(yq ".$k" "$f")" != "null" ]] || { echo "FAIL $s: missing field '$k'"; bad=1; }
  done
  if [[ "$res" != "any" && "$res" != "$jur" ]]; then
    echo "FAIL $s: residency=$res but cluster $cl is in jurisdiction $jur"; bad=1
  else
    echo "ok   $s: residency=$res cluster=$cl ($jur)"
  fi
done
exit $bad
