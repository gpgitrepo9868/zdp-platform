#!/usr/bin/env bash
# check-migrations.sh [base-ref]
# Enforces expand/contract so every release stays rollback-safe:
#  1. Destructive / non-backward-compatible SQL (DROP, RENAME, ALTER TYPE,
#     SET NOT NULL, ...) is only allowed in files marked `-- zdp:phase=contract`.
#  2. A contract migration may NOT ship in the same change as application code:
#     the code that stops using the old column must be fully rolled out first
#     (release N), the contract runs in release N+1.
#  3. Migrations are append-only: an already-merged file may never be edited.
#  4. CREATE INDEX must be CONCURRENTLY (with -- zdp:no-transaction).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MIG_DIR=app/internal/store/migrations
BASE=${1:-origin/main}
cd "$ROOT"

fail=0
DESTRUCTIVE='DROP[[:space:]]+(TABLE|COLUMN|INDEX|CONSTRAINT|TYPE|SCHEMA)|RENAME[[:space:]]+(COLUMN|TO)|ALTER[[:space:]]+COLUMN[[:space:]]+[a-z_]+[[:space:]]+(TYPE|SET[[:space:]]+NOT[[:space:]]+NULL)|TRUNCATE'

for f in "$MIG_DIR"/*.sql; do
  phase=$(grep -m1 -oE 'zdp:phase=[a-z]+' "$f" | cut -d= -f2 || true)
  body=$(grep -v '^[[:space:]]*--' "$f" | tr '[:lower:]' '[:upper:]' | tr -s '[:space:]' ' ')
  if [[ -z "$phase" ]]; then echo "FAIL $f: missing '-- zdp:phase=expand|contract' header"; fail=1; fi
  if echo "$body" | grep -Eiq "$DESTRUCTIVE" && [[ "$phase" != "contract" ]]; then
    echo "FAIL $f: destructive statement in a non-contract migration"; fail=1
  fi
  if echo "$body" | grep -Eq 'CREATE( UNIQUE)? INDEX ' && ! echo "$body" | grep -q 'CONCURRENTLY'; then
    echo "FAIL $f: CREATE INDEX without CONCURRENTLY blocks writes"; fail=1
  fi
done

# Diff-based rules (only when a base ref is available, i.e. in PRs)
if git rev-parse --verify -q "$BASE" >/dev/null 2>&1; then
  changed=$(git diff --name-status "$BASE"...HEAD)
  if echo "$changed" | grep -E "^(M|R|D)[0-9]*[[:space:]]+$MIG_DIR/" ; then
    echo "FAIL: existing migrations were modified/renamed/deleted (append-only)"; fail=1
  fi
  added_contract=$(echo "$changed" | awk -v d="$MIG_DIR/" '$1=="A" && index($2,d)==1 {print $2}' | xargs -r grep -l 'zdp:phase=contract' || true)
  code_changed=$(echo "$changed" | awk '{print $NF}' | grep -E '^app/.*\.go$' | grep -v '_test.go' || true)
  if [[ -n "$added_contract" && -n "$code_changed" ]]; then
    echo "FAIL: contract migration ($added_contract) shipped together with code changes:"
    echo "$code_changed"; fail=1
  fi
fi

(( fail )) && exit 1
echo "migrations OK ($(ls "$MIG_DIR"/*.sql | wc -l) files)"
