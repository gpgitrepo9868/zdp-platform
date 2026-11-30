#!/usr/bin/env bash
# new-tenant.sh <name> [--residency eu|us|any] [--wave 4] [--cluster zdp-local] [--from prod-shared]
#
# Scaffolds deploy/stacks/tenant-<name>/ (stack.yaml, values.yaml, image.yaml)
# on a new branch and opens a PR. That PR is the ONE reviewed change:
#   - CI checks residency + renders the chart for the new stack
#   - on merge: stacks-apply.yml / terraform.yml create the database + queue +
#     secret; the cluster's Argo CD ApplicationSet discovers the stack and
#     deploys the digest currently running on --from (already proven in prod).
source "$(dirname "$0")/lib.sh"
need yq git

NAME=${1:?usage: new-tenant.sh <name> [--residency eu] [--wave 4] [--cluster zdp-local]}; shift
RES=any; WAVE=4; CLUSTER=zdp-local; FROM=prod-shared; PR=1
while [[ $# -gt 0 ]]; do
  case $1 in
    --residency) RES=$2; shift 2 ;;
    --wave) WAVE=$2; shift 2 ;;
    --cluster) CLUSTER=$2; shift 2 ;;
    --from) FROM=$2; shift 2 ;;
    --no-pr) PR=0; shift ;;
    *) die "unknown arg $1" ;;
  esac
done
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "name must be lowercase dns-safe"
STACK="tenant-$NAME"; DIR="$ROOT/deploy/stacks/$STACK"
[[ -e "$DIR" ]] && die "$STACK already exists"

git -C "$ROOT" switch -c "tenant/$NAME"
mkdir -p "$DIR"
cat > "$DIR/stack.yaml" <<EOF
# Stack metadata (read by Argo CD ApplicationSet, Terraform stacks layer, CI checks).
name: $STACK
cluster: $CLUSTER
wave: "$WAVE"
tier: dedicated
residency: $RES
stage: prod
owner: platform-team
requested: $(date -u +%FT%TZ)
EOF
cp "$ROOT/deploy/stacks/tenant-acme/values.yaml" "$DIR/values.yaml"
D=$(yq '.image.digest' "$ROOT/deploy/stacks/$FROM/image.yaml") yq '.image.digest = strenv(D) | .image.tag = ""' \
  "$ROOT/deploy/stacks/$FROM/image.yaml" > "$DIR/image.yaml"
sed -i '1i # Managed by scripts/promote.sh - do not edit by hand.' "$DIR/image.yaml"

"$ROOT/scripts/check-residency.sh" "$STACK"
git -C "$ROOT" add "$DIR"
git -C "$ROOT" commit -q -m "tenant: onboard $STACK (residency=$RES, wave=$WAVE, cluster=$CLUSTER)"
log "created $DIR on branch tenant/$NAME"
if (( PR )) && command -v gh >/dev/null; then
  git -C "$ROOT" push -q -u origin "tenant/$NAME"
  gh pr create --fill --title "Onboard tenant $NAME" \
    --body "New dedicated stack \`$STACK\` (residency: $RES, wave: $WAVE, cluster: $CLUSTER). Starts on the digest running in \`$FROM\`. Merge => data services + deployment are created automatically."
fi
