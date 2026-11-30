#!/usr/bin/env bash
# restore-test-aws.sh <stack>     (AWS target; creates a temporary RDS instance => costs money)
# Point-in-time restore drill: restore the stack's RDS instance to the latest
# restorable time as a NEW instance, verify schema + data from inside the
# cluster, record RTO, delete the drill instance.
source "$(dirname "$0")/lib.sh"
need aws kubectl jq

STACK=${1:?usage: restore-test-aws.sh <stack>}
REGION=${AWS_REGION:-eu-central-1}
SRC="zdp-$STACK"; DRILL="zdp-$STACK-drill-$(date -u +%m%d%H%M)"
CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK")
OUT="$EVIDENCE_DIR/restore-test-aws-$STACK-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$OUT") 2>&1

info=$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$SRC" --query 'DBInstances[0]')
SUBNETS=$(echo "$info" | jq -r '.DBSubnetGroup.DBSubnetGroupName')
SGS=$(echo "$info" | jq -r '[.VpcSecurityGroups[].VpcSecurityGroupId] | join(" ")')
PG=$(echo "$info" | jq -r '.DBParameterGroups[0].DBParameterGroupName')
LATEST=$(echo "$info" | jq -r '.LatestRestorableTime')
log "restoring $SRC to $LATEST as $DRILL"
t0=$(date +%s)
# shellcheck disable=SC2086
aws rds restore-db-instance-to-point-in-time --region "$REGION" \
  --source-db-instance-identifier "$SRC" --target-db-instance-identifier "$DRILL" \
  --use-latest-restorable-time --db-subnet-group-name "$SUBNETS" \
  --vpc-security-group-ids $SGS --db-parameter-group-name "$PG" \
  --db-instance-class db.t4g.micro --no-multi-az --no-publicly-accessible >/dev/null
aws rds wait db-instance-available --region "$REGION" --db-instance-identifier "$DRILL"
t1=$(date +%s)
HOST=$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$DRILL" --query 'DBInstances[0].Endpoint.Address' --output text)
log "drill instance available after $((t1-t0))s: $HOST"

URL=$(kubectl --context "$CTX" -n "$NS" get secret zdp-runtime -o jsonpath='{.data.DATABASE_URL}' | base64 -d)
DRILL_URL=$(echo "$URL" | sed -E "s#@[^:/]+:#@$HOST:#")
kubectl --context "$CTX" -n "$NS" run restore-verify --rm -i --restart=Never --image=postgres:17-alpine \
  --env="SRC=$URL" --env="DST=$DRILL_URL" -- sh -ec '
  M=$(psql "$DST" -tAc "SELECT coalesce(max(id),0) FROM jobs")
  A=$(psql "$SRC" -tAc "SELECT count(*)||chr(58)||coalesce(sum(id),0) FROM jobs WHERE id<=$M")
  B=$(psql "$DST" -tAc "SELECT count(*)||chr(58)||coalesce(sum(id),0) FROM jobs WHERE id<=$M")
  echo "source=$A restored=$B (rows <= $M)"; [ "$A" = "$B" ] && echo VERIFY: PASS || { echo VERIFY: FAIL; exit 1; }'

log "RTO (PITR to available) = $((t1-t0))s; RPO <= 5 min (RDS transaction log upload interval)"
log "deleting drill instance $DRILL"
aws rds delete-db-instance --region "$REGION" --db-instance-identifier "$DRILL" --skip-final-snapshot --delete-automated-backups >/dev/null
log "RESTORE TEST (AWS): PASS"
