# ZDP - Architecture (cloud-agnostic, automated, zero-downtime platform)

> Max 5 pages. Build status of every item is in the README table ("Built & run" vs "Built, not run" vs "Described").

## 1. Overview

```mermaid
flowchart LR
  dev[Developer PR] --> gh[GitHub]
  subgraph CI[GitHub Actions]
    t[test + migration lint] --> b[build once] --> s[Trivy scan] --> sb[SBOM] --> sg[cosign sign]
  end
  gh --> CI
  sg -->|digest| ghcr[(GHCR)]
  sg -->|promote.sh commits digest| git[(Git: deploy/stacks/*/image.yaml)]
  subgraph C1["Cluster zdp-local (kind) / zdp-eu1 (EKS) - same platform module"]
    argo[Argo CD + ApplicationSet] --> ro[Argo Rollouts]
    ro --> gw[Envoy Gateway<br/>HTTPRoute weights]
    ro --> an[AnalysisRuns -> Prometheus]
    keda[KEDA] --> ro
    kyv[Kyverno: signed images only]
    eso[External Secrets] --> ss[(Secret store)]
    subgraph stacks[Stacks = namespaces]
      sh[prod-shared] ; t1[tenant-acme] ; t2[tenant-globex EU]
    end
  end
  git -->|pull| argo
  ghcr --> stacks
  stacks --> db[(Postgres per stack)] & rq[(Redis per stack)]
```

**Three layers, one contract** (`infra/`):

| Layer | What | Local target | AWS target |
|---|---|---|---|
| 1 Provider | network, Kubernetes, data networking, secret-store identity | `provider-kind`: kind (3 zones faked by labels), CloudNativePG operator, `zdp-secrets` namespace | `provider-aws`: VPC (3 AZ), EKS 1.34 + managed node group, SGs, Pod Identity roles |
| 2 Platform | Envoy Gateway, Argo CD, Argo Rollouts (+Gateway API plugin), KEDA, kube-prometheus-stack, External Secrets, Kyverno, metrics-server, cluster-autoscaler | **same module** `platform` | **same module** `platform` |
| 3 Stacks | per-stack data (`stack-data-*`) + app (Helm chart `zdp-app` via ApplicationSet) | CNPG Postgres + Redis StatefulSet + secret in local store | RDS PostgreSQL 17 + ElastiCache Redis (TLS) + Secrets Manager |

The provider contract (`outputs.tf` of both provider modules): `cluster_name, region, jurisdiction, storage_class, secret_store{kind,...}, autoscaler{kind,...}`. The platform layer and the app chart consume nothing else; the app always reads ClusterSecretStore `platform-secrets`, key `zdp-<stack>-runtime`.

**Stacks.** One Helm chart, one directory per stack: `deploy/stacks/<name>/{stack.yaml,values.yaml,image.yaml}`. `stack.yaml` = cluster, wave, tier, residency. A shared stack (`prod-shared`), dedicated tenants (`tenant-*`, own namespace + own Postgres + own Redis + own SLO) and dev/staging all come from the same template.

## 2. Delivery: build once, promote by digest

1. `ci.yml`: unit tests + migration lint -> **one** multi-binary image (api + worker) -> push to GHCR -> Trivy (fail on fixable HIGH/CRITICAL) -> SPDX SBOM attestation -> **cosign keyless signature** (identity = `ci.yml@refs/heads/main`).
2. `promote.sh` (run by CI on a self-hosted runner that can reach the cluster): `cosign verify` -> residency check -> write digest to `image.yaml` -> commit/push -> Argo CD syncs -> wait for both Rollouts -> soak -> `gate.sh` on **real Prometheus metrics** (5xx ratio, p95, worker failure ratio, firing alerts, min traffic). Failure => `git revert`.
3. `release.yml`: waves **dev(0) -> staging(1) -> prod-shared(2, manual approval) -> dedicated ring 1(3) -> ring 2(4) -> other regions(5)**. `fleet-rollout.sh` halts a wave on first failure; `needs:` stops every later wave.
4. Kyverno admission rejects any pod in a stack namespace whose image is not signed by our CI - a pushed-but-failed image can never run.

## 3. Deployment strategy

| | API | Worker |
|---|---|---|
| Strategy | **Canary** with traffic routing (Argo Rollouts + Gateway API plugin -> Envoy HTTPRoute weights) | **Canary by replica ratio** (no traffic to split) |
| Steps | 5% -> 25% -> 50% -> 100%, pause 2 min each in prod (45 s dev) | 20% -> 50% -> 100% of pods |
| Gates (every 30 s, canary pods only via `rollouts_pod_template_hash`) | 5xx ratio <= 1% (with >= 0.2 rps sample), p95 <= 400 ms | job failure ratio <= 5%, zero container restarts |
| Rollback | `failureLimit: 1` => 2nd bad sample aborts: weight -> 0, canary scaled down after 30 s; stable never stopped | abort -> canary RS scaled to 0; in-flight jobs finish (graceful), unfinished ones re-queued |

Why not blue/green: needs 2x capacity at 15x peak (budget), all-or-nothing traffic switch, and the Gateway plugin does not support it. Why not plain rolling: no traffic control, no metric gate, rollback = another full rollout.
**GitOps (pull)** with one Argo CD per cluster: clusters need no inbound access from CI, Git is the audit log, drift is self-healed, and an EU cluster only ever pulls stacks assigned to it.

## 4. Zero downtime

- **API shutdown**: pod deletion starts endpoint removal *and* `preStop: sleep 5` (native, no shell in distroless); then SIGTERM -> app flips `/readyz` to 503, serves `SHUTDOWN_DELAY` (3 s), `http.Server.Shutdown` drains in-flight requests (<= 20 s); grace 45 s.
- **Probes**: startup (`/healthz`, up to 120 s for migrations), readiness (`/readyz`: DB+Redis, 5 s x2), liveness (`/healthz`, 10 s x3).
- **PDBs** `maxUnavailable: 1` (api, worker) + zone/host topology spread; canary `maxUnavailable: 0, maxSurge: 25%`.
- **Worker draining**: reliable queue (`BLMOVE pending -> processing:<pod>`; ack = `LREM`). SIGTERM -> stop fetching, finish current job (<= 60 s), exit; grace 90 s. Killed pods: heartbeat key expires (20 s) -> reaper moves their processing list back to pending. Jobs are durable in Postgres first, so Redis is a rebuildable index.
- **Migrations** (run on startup under `pg_advisory_lock`, `lock_timeout 5s`): **expand/contract** enforced by `check-migrations.sh` - destructive SQL only in `phase=contract` files, never in the same change as app code, migrations append-only, indexes `CONCURRENTLY`. Release N expands (old + new code both work), release N+1 switches reads/writes, release N+2 contracts. **Rollback after a migration**: after an expand, roll back the code only (schema stays, backward compatible). After a contract (irreversible), roll forward; last resort = restore the PreSync `pg_dump` (local) / RDS PITR to a new instance and repoint the secret (runbook R6).

## 5. Autoscaling to 15x (details: docs/CAPACITY.md)

- API: KEDA = Prometheus RPS per pod (target 150; a pod sustains ~250) + CPU 70%. Worker: KEDA Redis list length (20 pending/pod) + in-flight jobs (never scale below running work).
- HPA behaviour: up = no stabilisation, +100% or +10 pods per 15 s; down = 5 min window, -20%/min. Nodes: cluster-autoscaler (AWS) with 5 min scale-down delay; roadmap Karpenter + overprovisioning pods.
- Timeline to 15x: metric visible <= 30 s, 3 -> 20 API pods in ~60 s, pod ready ~10 s; if new nodes are needed +2-3 min => **< 5 min**. Scale-in never drops jobs (drain + reaper + in-flight trigger).
- DB: peak connections = 20 api x 10 + 40 workers x 5 = 400 (+25% surge = 500) vs ~1,700 max on db.r7g.large.

## 6. Multi-deployment & residency

New tenant = **one PR** adding `deploy/stacks/tenant-x/` (`scripts/new-tenant.sh`): CI validates residency + renders the chart; on merge Terraform creates Postgres/Redis/secret (`stacks-apply.yml`, `terraform.yml`) and the cluster's ApplicationSet deploys the digest already proven in prod-shared. Measured with `onboard-timer.sh` (target < 30 min; RDS + ElastiCache creation dominates on AWS ~15 min).
EU data never leaves the EU: (1) CI `check-residency.sh` (stack residency must equal cluster jurisdiction), (2) Terraform preconditions refuse to create an EU stack's data outside an `eu-*` region / EU cluster, (3) per-cluster pull-based Argo CD, (4) data, backups, secrets and metrics stay in the stack's region (no cross-region replication configured). Production adds an account per jurisdiction with an SCP denying non-EU regions (roadmap).

## 7. Operations

SLOs per stack in `PrometheusRule` (`slo.availability`: 99.9% shared / 99.95% dedicated; p95 < 400 ms): multi-window burn-rate alerts (page: 1h & 5m > 14.4x budget; ticket: 6h & 30m > 6x), latency, queue backlog, no ready pods, rollout aborted. Every series carries `stack` and `tier` labels -> per-tenant Grafana dashboard (`$stack` variable) and per-tenant alert routing. Runbooks: docs/RUNBOOKS.md. Backups: PreSync `pg_dump` (local) / RDS automated backups + PITR (AWS); restore drills: `restore-test.sh`, `restore-test-aws.sh`.

## 8. Key decisions (with rejected alternatives)

| # | Decision | Rejected alternatives and why |
|---|---|---|
| D1 | **Terraform, 3 layers + provider contract**, separate state per layer | *Crossplane* (needs a management cluster before the first cluster exists; harder bootstrap from empty account). *Pulumi* (fine, but team/tooling familiarity and plan-in-PR workflow favour Terraform). *One big state* (slow plans, blast radius). |
| D2 | **GitOps pull: Argo CD per cluster + ApplicationSet (git files generator)** | *Pipeline push (helm upgrade from CI)*: CI would need cluster-admin creds for every cluster incl. EU, no continuous drift repair. *Hub-and-spoke Argo CD*: one control plane holding all cluster credentials, cross-jurisdiction dependency. |
| D3 | **Canary (Argo Rollouts) for API with Gateway API traffic split; replica-ratio canary for worker** | *Blue/green*: 2x capacity at peak, big-bang switch. *Rolling*: no metric gate or traffic control. *Flagger*: comparable; Rollouts has first-class analysis runs, dashboard and kubectl plugin. |
| D4 | **Envoy Gateway (Gateway API)** | *ingress-nginx*: retired by Kubernetes SIG Network in March 2026 (no security fixes). *Service mesh (Istio)*: sidecars/ambient add cost and complexity not needed for north-south canaries. |
| D5 | **KEDA**: RPS (Prometheus) for API, Redis list length for workers | *CPU-only HPA*: lags behind load, and worker CPU says nothing about backlog. *Custom metrics adapter*: KEDA gives both triggers and scale-to-target-on-CRD (Rollout) in one component. |
| D6 | **Dedicated tenant = own namespace + own DB + own Redis on a shared cluster** (cluster per tenant only when contract requires) | *Schema/RLS in the shared DB*: noisy neighbours, one restore affects all, weak isolation story for 99.95%. *Cluster per tenant*: ~USD 73/month control plane + platform overhead each; breaks the 30-minute onboarding target. |
| D7 | **Build once, sign keyless (cosign 2.6.x + GitHub OIDC), verify at promotion and admission (Kyverno)** | *Rebuild per environment*: what was tested is not what runs. *Key-pair signing (KMS)*: key management/rotation burden; keyless binds the signature to the workflow identity. |
| D8 | **External Secrets + platform secret store** | *Sealed Secrets/SOPS in Git*: secrets-in-Git rotation pain, cloud-specific KMS anyway. *CSI secret store*: mounts only, no Secret for envFrom/KEDA auth. |

## 9. Top 5 risks

| Risk | Impact | Mitigation (built / planned) |
|---|---|---|
| R1 A non-backward-compatible migration slips past the heuristic lint | canary + stable on incompatible schema -> errors, or irreversible data change | lint + "contract never with code" rule, PR review, PreSync backup, canary aborts on 5xx; planned: shadow-DB migration test in CI, squawk linter |
| R2 Instant 15x step faster than node provisioning | p95 breach for 1-3 min | min replicas sized for burst, KEDA aggressive scale-up; planned: Karpenter + overprovisioning pods + KEDA cron pre-scaling for known peaks |
| R3 `/readyz` depends on DB+Redis (black-box behaviour) | a short dependency blip marks every pod unready -> full outage instead of partial errors | short probe period/threshold, Multi-AZ data; planned: ask app team for degraded-mode readiness, Envoy retry/outlier detection |
| R4 Canary with low traffic (small dedicated tenants) passes on "no data" | bad release reaches a tenant | min-RPS guard in analysis, synthetic traffic, `gate.sh` requires minimum traffic; ring order puts low-risk tenants first |
| R5 Residency enforced by config, not by account boundaries (demo) | mis-configuration could place EU data elsewhere | 3 independent checks (CI, Terraform precondition, per-cluster Argo); planned: per-jurisdiction AWS accounts + region-deny SCPs, EU-only log/metric sinks |

## 10. What is not portable

Provider modules themselves (VPC/EKS/RDS/ElastiCache/Secrets Manager vs kind/CNPG/namespace store); workload identity (EKS Pod Identity vs GKE Workload Identity); LoadBalancer annotations for the Envoy service; StorageClass names; node autoscaler config (cluster-autoscaler AWS provider, Karpenter = AWS-only); managed-DB features (Multi-AZ, PITR, parameter groups, `rds.force_ssl`), ElastiCache TLS/auth tokens; backup mechanism (RDS snapshots vs pg_dump PVC); Terraform state backend (S3); DNS/TLS certificates (not built); AWS Free-plan instance-type limits. Portable: app chart, platform module, Argo/Rollouts/KEDA/ESO/Kyverno config, pipelines, scripts, SLO rules, the contract.
