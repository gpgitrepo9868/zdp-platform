# Addendum - Change request: second dedicated stack on a different cloud (US-West, failover to US-East)

**Status: DESIGNED, NOT BUILT** (cluster `zdp-usw1` is registered as `active: false` in `deploy/clusters.yaml`).

**Request.** A dedicated tenant stack on a second cloud provider, primary in US-West, failing over to US-East. US tenant data stays in the US.

**Choice: Google Cloud** (GKE, Cloud SQL for PostgreSQL, Memorystore for Redis, Secret Manager) - primary `us-west1`, standby `us-east1`.

**What changes (and what does not).**

| Layer | Change |
|---|---|
| Provider | **New module `provider-gcp`** implementing the same contract: VPC + regional GKE (3 zones) per region, Workload Identity for ESO, `jurisdiction = "us"`, `secret_store = {kind = "gcp", project}`, `autoscaler = {kind = "gke"}` (GKE cluster autoscaler, nothing to install). Two instances: `zdp-usw1`, `zdp-use1`. |
| Platform | **Unchanged module.** Only additions: a `gcp` branch in the ClusterSecretStore template (`gcpsm`), and skipping `cluster-autoscaler` when `autoscaler.kind = gke`. |
| Stack data | **New module `stack-data-gcp`**: Cloud SQL Postgres 17 HA (regional) in us-west1 + **cross-region read replica in us-east1**; Memorystore Redis in each region; Secret Manager secret `zdp-<stack>-runtime` replicated to both US regions only (user-managed replication: `us-west1`, `us-east1`). Precondition: residency `us` => region `us-*`. |
| App / GitOps | **Unchanged chart.** New stack `deploy/stacks/tenant-umbrella-us/` with `cluster: zdp-usw1, residency: us, wave: "5"`. The standby copy `tenant-umbrella-us-dr` targets `zdp-use1` with `api.minReplicas: 2, worker.minReplicas: 0` (warm standby, workers off so they cannot consume from the wrong Redis). |
| Pipeline | Unchanged: the wave-5 job in `release.yml` deploys both copies after the EU fleet. Promotion logic, signature checks and gates are identical; `clusters.yaml` gives the kube contexts. CI gets a GCP Workload Identity Federation provider for GitHub OIDC (no keys), mirroring the AWS bootstrap. |

**Traffic and failover.** Global DNS name `umbrella.api.example.com` with health-checked failover records (Cloud DNS routing policy or an external DNS provider; TTL 30 s), primary = us-west1 gateway LB, secondary = us-east1. Health check = synthetic `GET /api/jobs` through the gateway.

**Failover procedure (RTO target 15 min, RPO <= 1 min from async replica lag)**
1. Alert: us-west1 health check failing > 3 min, or region incident declared.
2. Promote the us-east1 Cloud SQL replica to primary (`gcloud sql instances promote-replica`), ~2-5 min.
3. Update secret `zdp-tenant-umbrella-us-dr-runtime` to point at the promoted instance (pre-staged second secret version - one command), ESO force-sync.
4. Git PR: `worker.minReplicas: 2` for the DR stack (and `0` for the primary) - Argo CD applies within a minute.
5. DNS fails over automatically; jobs that were only in us-west1 Redis are rebuilt from Postgres (`status='queued'` rows re-enqueued by a reconciler job - the API writes to Postgres before Redis, so no job is lost beyond the replication lag).
6. Fail back later in the reverse order, after re-seeding a replica in us-west1.

**Data residency.** Both regions are in the US; no EU stack can target `zdp-usw1/zdp-use1` (jurisdiction `us`) - blocked by `check-residency.sh` and Terraform preconditions. Backups, logs, metrics stay in US regions.

**Cost (approx.)**: 2 regional GKE control planes ~$146, nodes 3 + 2 x e2-standard-4 ~$490, Cloud SQL HA db-custom-2-8192 + cross-region replica ~$650, Memorystore 2 x 5 GB standard ~$420, LB/DNS/egress ~$150 => **~$1.9k/month**, inside the remaining budget headroom.

**Not portable / new work**: Cloud SQL and Memorystore specifics (replica promotion, AUTH/TLS), GCP IAM/Workload Identity, GKE LB annotations, DNS failover configuration, a queue reconciler job (small, chart-level CronJob).

**Effort**: ~3-4 days (provider-gcp + stack-data-gcp 2 days, DNS failover + runbook + game day 1-2 days).
