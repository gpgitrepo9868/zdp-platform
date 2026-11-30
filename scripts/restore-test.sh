#!/usr/bin/env bash
# restore-test.sh <stack>
# Backup + restore drill for the local target (measures RTO, verifies data):
#   1. take a fresh pg_dump into the stack's backup volume (same as the PreSync hook)
#   2. start an empty scratch Postgres (never touch production during a drill)
#   3. pg_restore the dump, time it
#   4. verify: schema versions identical, row count & id checksum for all rows in
#      the dump match the source
# AWS equivalent (point-in-time restore of RDS): scripts/restore-test-aws.sh
source "$(dirname "$0")/lib.sh"
need kubectl

STACK=${1:?usage: restore-test.sh <stack>}
CTX=$(stack_context "$STACK"); NS=$(stack_ns "$STACK"); K="kubectl --context $CTX -n $NS"
TS=$(date -u +%Y%m%dT%H%M%SZ); OUT="$EVIDENCE_DIR/restore-test-$STACK-$TS.log"
exec > >(tee -a "$OUT") 2>&1
PW=$(head -c 18 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9')

cleanup() { $K delete pod restore-drill restore-target --ignore-not-found --wait=false >/dev/null 2>&1 || true; $K delete svc restore-target --ignore-not-found >/dev/null 2>&1 || true; }
trap 'cleanup; cleanup_pf' EXIT

log "1/4 starting scratch Postgres (restore target)"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: { name: restore-target, labels: { app: restore-target } }
spec:
  containers:
    - name: pg
      image: postgres:17-alpine
      env: [{ name: POSTGRES_PASSWORD, value: "$PW" }]
      readinessProbe: { exec: { command: ["pg_isready", "-U", "postgres"] }, periodSeconds: 2 }
      resources: { requests: { cpu: 100m, memory: 128Mi } }
---
apiVersion: v1
kind: Service
metadata: { name: restore-target }
spec: { selector: { app: restore-target }, ports: [{ port: 5432 }] }
EOF
$K wait --for=condition=Ready pod/restore-target --timeout=180s >/dev/null

log "2/4 backup -> restore -> verify inside a drill pod"
cat <<'EOF' > /tmp/zdp-drill.sh
set -eu
FP="SELECT count(*) || ':' || coalesce(sum(id),0) FROM jobs WHERE id <= MAXID"
F=/backups/drill-$(date -u +%Y%m%dT%H%M%SZ).dump
t0=$(date +%s)
pg_dump --format=custom --no-owner --no-acl "$DATABASE_URL" -f "$F"
t1=$(date +%s)
echo "backup: $F size=$(du -h "$F" | cut -f1) took=$((t1-t0))s"
pg_restore --no-owner --no-acl -d "$TARGET_URL" "$F"
t2=$(date +%s)
echo "restore took=$((t2-t1))s"
MAXID=$(psql "$TARGET_URL" -tAc "SELECT coalesce(max(id),0) FROM jobs")
SRC=$(psql "$DATABASE_URL" -tAc "$(echo "$FP" | sed "s/MAXID/$MAXID/")")
DST=$(psql "$TARGET_URL" -tAc "$(echo "$FP" | sed "s/MAXID/$MAXID/")")
SRCV=$(psql "$DATABASE_URL" -tAc "SELECT string_agg(version, ',' ORDER BY version) FROM schema_migrations")
DSTV=$(psql "$TARGET_URL" -tAc "SELECT string_agg(version, ',' ORDER BY version) FROM schema_migrations")
echo "rows<=max_id($MAXID) count:sum  source=$SRC restored=$DST"
echo "schema versions source=[$SRCV] restored=[$DSTV]"
echo "RTO(logical restore)=$((t2-t1))s  RPO(at dump time)=0s for this drill"
[ "$SRC" = "$DST" ] && [ "$SRCV" = "$DSTV" ] && echo "VERIFY: PASS" || { echo "VERIFY: FAIL"; exit 1; }
EOF
$K create configmap restore-drill --from-file=drill.sh=/tmp/zdp-drill.sh --dry-run=client -o yaml | $K apply -f - >/dev/null
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: { name: restore-drill }
spec:
  restartPolicy: Never
  securityContext: { runAsUser: 70, fsGroup: 70 }
  containers:
    - name: drill
      image: postgres:17-alpine
      command: ["sh", "/drill/drill.sh"]
      env:
        - name: DATABASE_URL
          valueFrom: { secretKeyRef: { name: zdp-runtime, key: DATABASE_URL } }
        - { name: TARGET_URL, value: "postgres://postgres:$PW@restore-target:5432/postgres?sslmode=disable" }
      volumeMounts:
        - { name: backups, mountPath: /backups }
        - { name: drill, mountPath: /drill }
  volumes:
    - { name: backups, persistentVolumeClaim: { claimName: zdp-backups } }
    - { name: drill, configMap: { name: restore-drill } }
EOF
for _ in $(seq 1 120); do
  ph=$($K get pod restore-drill -o jsonpath='{.status.phase}')
  [[ "$ph" == Succeeded || "$ph" == Failed ]] && break; sleep 3
done
log "3/4 drill output:"
$K logs restore-drill
log "4/4 result"
[[ "$ph" == Succeeded ]] && log "RESTORE TEST: PASS (evidence: $OUT)" || { log "RESTORE TEST: FAIL"; exit 1; }
