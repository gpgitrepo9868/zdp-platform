#!/usr/bin/env bash
# promote.sh --stack <name> --digest sha256:... [--soak 2m] [--no-gate]
#
# Promote ONE already-built, already-signed artifact (by digest) to ONE stack:
#   1. verify the cosign signature was made by this repo's CI on main
#   2. verify data residency (stack vs cluster jurisdiction)
#   3. write the digest to deploy/stacks/<stack>/image.yaml, commit, push (GitOps)
#   4. Argo CD syncs; Argo Rollouts runs the canary with in-cluster analysis
#   5. wait for api + worker Rollouts to become Healthy (or Degraded = aborted)
#   6. soak, then run gate.sh on real metrics
# On any failure the commit is reverted so Git again describes what is running.
source "$(dirname "$0")/lib.sh"
need kubectl yq jq curl git cosign

STACK=""; DIGEST=""; SOAK=${GATE_SOAK:-2m}; GATE=1
while [[ $# -gt 0 ]]; do
  case $1 in
    --stack) STACK=$2; shift 2 ;;
    --digest) DIGEST=$2; shift 2 ;;
    --soak) SOAK=$2; shift 2 ;;
    --no-gate) GATE=0; shift ;;
    *) die "unknown arg $1" ;;
  esac
done
[[ -n "$STACK" && "$DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]] || die "usage: promote.sh --stack <name> --digest sha256:<64 hex>"
[[ -f "$(stack_file "$STACK")" ]] || die "no such stack: $STACK"

LOG="$EVIDENCE_DIR/promote-$STACK-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOG") 2>&1
CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK")
REPO_IMG=$(yq '.image.repository' "$ROOT/deploy/charts/zdp-app/values.yaml")
REPO_SLUG=$(git -C "$ROOT" config --get remote.origin.url | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')
IMAGE_FILE="$ROOT/deploy/stacks/$STACK/image.yaml"

log "promote $REPO_IMG@$DIGEST -> $STACK (context=$CTX ns=$NS)"

# 1. supply chain: only digests signed by our CI workflow on main are promotable
cosign verify "$REPO_IMG@$DIGEST" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/$REPO_SLUG/.github/workflows/ci.yml@refs/heads/main" \
  >/dev/null || die "signature verification failed for $DIGEST"
log "signature OK (identity: $REPO_SLUG ci.yml@main)"

# 2. residency
"$ROOT/scripts/check-residency.sh" "$STACK" || die "residency check failed"

# 3. GitOps commit (under a lock: fleet waves promote several stacks in parallel)
commit_digest() {
  git -C "$ROOT" pull --rebase --quiet origin "$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
  D="$DIGEST" yq -i '.image.digest = strenv(D) | .image.tag = ""' "$IMAGE_FILE"
  git -C "$ROOT" add "$IMAGE_FILE"
  git -C "$ROOT" -c user.name="${GIT_AUTHOR_NAME:-zdp-bot}" -c user.email="${GIT_AUTHOR_EMAIL:-zdp-bot@users.noreply.github.com}" \
    commit --quiet -m "deploy($STACK): ${DIGEST:7:12} [skip ci]"
  git_push_with_retry
  git -C "$ROOT" log -1 --format=%H -- "$IMAGE_FILE"
}
revert_commit() {
  git -C "$ROOT" pull --rebase --quiet origin "$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
  git -C "$ROOT" -c user.name="${GIT_AUTHOR_NAME:-zdp-bot}" -c user.email="${GIT_AUTHOR_EMAIL:-zdp-bot@users.noreply.github.com}" \
    revert --no-edit "$1" >/dev/null
  git_push_with_retry
}

current=$(yq '.image.digest' "$IMAGE_FILE")
if [[ "$current" == "$DIGEST" ]]; then
  log "$STACK already at $DIGEST; re-running gate only"
  COMMIT=""
else
  COMMIT=$(git_locked commit_digest)
  log "pushed $COMMIT"
fi

rollback_git() {
  [[ -z "$COMMIT" ]] && return
  log "reverting $COMMIT so Git matches the (stable) running state"
  git_locked revert_commit "$COMMIT"
  argo_refresh "$CTX" "zdp-$STACK"
}

# 4/5. wait for Argo CD + Argo Rollouts
argo_refresh "$CTX" "zdp-$STACK"
log "waiting for Rollout spec to reference the new digest"
for _ in $(seq 1 60); do
  img=$(kubectl --context "$CTX" -n "$NS" get rollout zdp-api -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [[ "$img" == *"$DIGEST"* ]] && break
  sleep 5
done
[[ "$img" == *"$DIGEST"* ]] || { rollback_git; die "Argo CD did not apply the new digest within 5 min"; }

for r in zdp-api zdp-worker; do
  log "waiting for $r canary to complete"
  if wait_rollout "$CTX" "$NS" "$r" 1800; then
    log "$r Healthy"
  else
    rc=$?
    kubectl --context "$CTX" -n "$NS" get analysisrun -o wide 2>/dev/null | tail -5 || true
    rollback_git
    [[ $rc == 1 ]] && die "$r ABORTED by analysis (automatic rollback done by Argo Rollouts)"
    die "$r timed out"
  fi
done

# 6. post-deploy soak + gate on real metrics
if (( GATE )); then
  log "soaking $SOAK before gate"
  sleep "$SOAK"
  if ! "$ROOT/scripts/gate.sh" "$STACK" "$SOAK"; then
    log "gate failed: reverting to the previous digest (Argo rolls it out via canary)"
    rollback_git
    die "post-deploy gate failed for $STACK"
  fi
fi
log "PROMOTED $DIGEST to $STACK (log: $LOG)"
