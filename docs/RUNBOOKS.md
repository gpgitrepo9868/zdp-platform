# Runbooks

Conventions: `S=<stack>`, `NS=zdp-$S`, `CTX` from `deploy/clusters.yaml`. Dashboard: Grafana -> "ZDP - Stack overview" -> `stack=$S`.

## ZdpErrorBudgetFastBurn
**Meaning**: 1 h and 5 min error ratio both above 14.4x the error budget (2% of the monthly budget gone in 1 h).
1. Is a rollout in progress? `kubectl -n $NS get rollout zdp-api` - if `Progressing/Paused`, abort: `kubectl argo rollouts abort zdp-api -n $NS` (traffic returns to stable immediately), then `git revert` the deploy commit.
2. If no rollout: check dependency health (`/readyz` failures => DB/Redis). `kubectl -n $NS logs -l component=api --tail=100 | grep -i error`.
3. DB saturation? Panel "DB open connections"; RDS: CPU, connections, `pg_stat_activity`.
4. Mitigate first (scale out: raise `api.minReplicas` in `deploy/stacks/$S/values.yaml`), investigate second.

## ZdpErrorBudgetSlowBurn
Ticket. Correlate with releases (`git log deploy/stacks/$S`), dependency latency, one noisy route. Fix within the business day.

## ZdpLatencyP95High
1. Pods at `maxReplicas`? -> `kubectl -n $NS get hpa`. Raise max or node capacity.
2. Pending pods? -> node autoscaling (cluster-autoscaler logs in kube-system).
3. Slow queries: RDS Performance Insights / `log_min_duration_statement=500`.

## ZdpQueueBacklog
1. Workers at max? Raise `worker.maxReplicas` (check DB connection budget: +1 worker = +5 connections).
2. Workers crash-looping? `kubectl -n $NS get pods -l component=worker`.
3. Orphaned processing lists? `redis-cli --scan --pattern 'jobs:processing:*'` - the reaper re-queues lists whose heartbeat expired; if the reaper is stuck, check `jobs:reaper-lock` TTL.

## ZdpApiNoReadyPods
1. `kubectl -n $NS describe pods -l component=api` - ImagePull? Kyverno rejection (unsigned image)? ExternalSecret not synced (`kubectl -n $NS get externalsecret`)?
2. All pods unready because `/readyz` fails on DB/Redis (risk R3): fix the dependency; temporary relief: none at platform level (app behaviour).

## ZdpRolloutAborted
Expected behaviour when analysis fails. 1. `kubectl argo rollouts get rollout zdp-api -n $NS` and the failed AnalysisRun (`kubectl -n $NS get analysisrun`). 2. Make Git match reality: revert the deploy commit (promote.sh does this automatically). 3. Never "retry" a failed canary without a code/config change.

## R6 Restore after an irreversible (contract) migration or data loss
- **Local**: dumps in PVC `zdp-backups` (PreSync before every sync). Scale workers to 0 (`worker.minReplicas: 0` via Git), restore into a NEW CNPG cluster or database, verify with `scripts/restore-test.sh` logic, switch `DATABASE_URL` in the secret store, roll pods.
- **AWS**: `aws rds restore-db-instance-to-point-in-time --use-latest-restorable-time` (or `--restore-time` just before the release) to a new instance; verify; update secret `zdp-$S-runtime` with the new host; ESO refreshes within 15 min (force: `kubectl -n $NS annotate externalsecret zdp-runtime force-sync=$(date +%s) --overwrite`), restart pods. RPO <= 5 min, RTO = restore time (measure with `restore-test-aws.sh`).

## R7 Fleet rollout halted
`fleet-rollout.sh` stopped at stack X. Stacks before X run the new digest, X was auto-rolled back, later stacks untouched. Decide: fix forward (new digest through the whole pipeline) or roll the earlier stacks back (`promote.sh --stack <s> --digest <previous>`; previous digest = `git log -p deploy/stacks/<s>/image.yaml`).

## R8 New tenant onboarding stuck
1. Terraform (stacks-apply / terraform-aws) succeeded? 2. Secret exists in the store (`zdp-<stack>-runtime`)? 3. Argo CD app `zdp-<stack>` exists (ApplicationSet selector = cluster name)? 4. Residency check failures show up in the PR checks.

## R9 Region failover (dedicated US stack, change request)
See CHANGE_REQUEST_ADDENDUM.md section "Failover procedure".
