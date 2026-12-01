# ZDP - Cloud-agnostic, automated, zero-downtime deployment platform

Senior DevOps assignment. One platform that provisions infrastructure on **two targets** (local **kind** and **AWS EKS, eu-central-1**), delivers a black-box API + queue worker through **build-once / promote-by-digest** pipelines with **metric-gated canaries and automatic rollback**, scales **15x in under 5 minutes** on request rate and queue depth, and runs **one shared stack plus dedicated tenant stacks from a single template**, with EU data residency enforced three ways.

- Architecture (5 pages, decisions, risks, non-portable list): [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
- Step-by-step implementation guide (Ubuntu): [`docs/GUIDE.md`](docs/GUIDE.md)
- Capacity maths: [`docs/CAPACITY.md`](docs/CAPACITY.md) | Cost + 90-day roadmap: [`docs/COST_AND_ROADMAP.md`](docs/COST_AND_ROADMAP.md)
- Runbooks: [`docs/RUNBOOKS.md`](docs/RUNBOOKS.md) | Change request addendum: [`docs/CHANGE_REQUEST_ADDENDUM.md`](docs/CHANGE_REQUEST_ADDENDUM.md)
- Evidence index: [`evidence/README.md`](evidence/README.md)

## Built vs described

**Submission status (2026-12-01) - read this first.**
- **Built and statically validated:** everything in the table below (Terraform validate of all 7 roots, chart rendered + schema-validated for every stack, PromQL via promtool, shellcheck, actionlint, Go unit tests, CI build/scan/sign workflow).
- **Running locally (kind on WSL2):** cluster (layer 1) and per-stack Postgres + Redis for all 6 stacks (layer 3).
- **Not finished locally:** the platform layer (layer 2). Root cause found and documented with logs: the WSL2 VM had 7.5 GiB, memory/IO pressure made etcd and the API server time out, Helm installs failed. Fix applied (WSL memory raised), not yet verified - see `evidence/2026-12-01-platform-incident.md`.
- **Consequence:** no application stack is deployed yet, so the runtime evidence (deploy under load, auto-rollback, 15x load test, restore drill, tenant onboarding) has **not been produced**. Each item has a one-command, reproducible procedure (`evidence/README.md`); none of it is claimed as done.
- **AWS target: code complete and validated, deliberately not deployed** (personal account, cost). Procedure and expected cost are in `docs/GUIDE.md` Phase 5.

Legend: **Built** = code in this repo. **Run** = executed with evidence in `evidence/` (fill in the date/target as you run each item). **Described** = design only, not built.

| Requirement | Status | Where |
|---|---|---|
| Provider / platform / app layers, provider contract | Built | `infra/modules/{provider-kind,provider-aws,platform,stack-data-*}` |
| Two targets: kind + AWS EKS | Built. kind: layers 1 + 3 running, layer 2 incomplete (root cause + fix in `evidence/2026-12-01-platform-incident.md`). AWS: validated, not deployed (cost) | `infra/live/{local,aws}` |
| Empty account -> platform, no console steps | Built | `scripts/aws-bootstrap.sh`, `make aws-up` (only `aws configure` is manual) |
| Remote state + locking | Built | S3 backend with `use_lockfile` (no DynamoDB) |
| Drift detection | Built | `.github/workflows/drift.yml` (Terraform) + Argo CD selfHeal (cluster) |
| Secrets manager | Built | External Secrets -> AWS Secrets Manager / local store |
| Build once, scan, SBOM, sign, promote by digest | Built | `.github/workflows/ci.yml`, `scripts/promote.sh` |
| Gates on real metrics | Built | `scripts/gate.sh`, Argo Rollouts `AnalysisTemplate`s |
| API canary + worker canary + auto rollback | Built (rollback evidence: __) | `deploy/charts/zdp-app/templates/{api,worker,analysis}.yaml` |
| GitOps pull, rollout order shared -> rings -> regions | Built | `release.yml`, `fleet-rollout.sh`, `stack.yaml: wave` |
| Graceful shutdown, probes, PDBs, worker drain, reaper | Built | app + chart |
| Expand/contract migration rules, pre-deploy backup | Built | `scripts/check-migrations.sh`, PreSync backup Job |
| Autoscaling 15x (KEDA RPS + queue depth), capacity maths | Built (load evidence: __) | `autoscaling.yaml`, `docs/CAPACITY.md` |
| One template for shared + dedicated stacks, tenant in 1 PR | Built (onboarding evidence: __) | `deploy/stacks/`, `scripts/new-tenant.sh` |
| Fleet rollout with halt on failure | Built | `scripts/fleet-rollout.sh` |
| EU residency | Built | `check-residency.sh`, Terraform preconditions, per-cluster Argo CD |
| SLOs, burn-rate alerts, per-tenant dashboards, runbooks | Built | `monitoring.yaml`, Grafana dashboard, `docs/RUNBOOKS.md` |
| Backups + restore test | Built (restore evidence: __) | `restore-test.sh`, `restore-test-aws.sh` |
| Cost estimate + 90-day roadmap | Described | `docs/COST_AND_ROADMAP.md` |
| Change request: second cloud, US-West + US-East failover | **Described only** | `docs/CHANGE_REQUEST_ADDENDUM.md` |
| Karpenter, per-jurisdiction accounts/SCPs, TLS, RDS Proxy | Described (roadmap) | `docs/COST_AND_ROADMAP.md` |

The application is a **stand-in** (`app/`) that implements the black-box contract (port 8080, `/healthz`, `/readyz`, `/metrics`, Redis-queue worker with jobs up to 60 s, Postgres migrations on startup). The platform depends only on that contract.

## Static validation done before any cluster existed

Labelled honestly: these checks prove the code is well-formed, not that it works on a live cluster - the evidence runs do that.
- `go vet` + `go test -race` for the app (RESP client against an in-process fake Redis, metrics exposition, migration parsing).
- `validate` of all 7 Terraform roots (bootstrap, local x3, aws x3) with OpenTofu 1.10 against the pinned provider and module versions (run `make lint` / the lint workflow for Terraform itself).
- App chart rendered for every stack and validated with `kubeconform -strict` against Kubernetes 1.34 and CRD schemas (Rollout, AnalysisTemplate, ScaledObject, ExternalSecret, HTTPRoute, PodMonitor, PrometheusRule, ApplicationSet, ClusterPolicy).
- All PromQL (SLO rules, canary analysis, KEDA triggers, gate queries, dashboard) checked with `promtool`.
- `shellcheck` on every script, `actionlint` on the workflows, k6 script syntax.
- `promote.sh` + `fleet-rollout.sh` exercised end-to-end against a local Git remote with stubbed kubectl/cosign and a mock Prometheus: parallel promotions commit serially, a failed gate reverts its commit and halts the wave.

## Repository map

```
app/                      stand-in API + worker (Go, stdlib + pgx), Dockerfile, migrations
infra/bootstrap/aws       state bucket, GitHub OIDC, CI roles, budget alarm
infra/modules/            provider-kind | provider-aws | platform | stack-data-kind | stack-data-aws
infra/live/{local,aws}/   cluster -> platform -> stacks (one state each)
deploy/charts/zdp-app     the single app template (Rollouts, KEDA, PDB, SLO rules, analysis, backup)
deploy/stacks/<name>/     stack.yaml (cluster/wave/tier/residency) + values.yaml + image.yaml (digest)
deploy/clusters.yaml      cluster registry (jurisdiction, kube context, active)
.github/workflows/        ci, release, lint, terraform-aws, drift, stacks-apply
scripts/                  promote, gate, fleet-rollout, new-tenant, loadtest, bad-release, restore-test, ...
loadtest/k6/              k6 profiles (baseline, 15x peak, deploy-under-load, synthetic)
docs/                     architecture, guide, capacity, cost/roadmap, runbooks, addendum
evidence/                 logs produced by the evidence scripts
```

## Quick start (local)

```bash
scripts/configure.sh <your-github-user>      # once
(cd app && go mod tidy && go test ./...)
make local-up                                 # kind + platform + stack data (~15 min)
git push                                      # CI builds, scans, signs; self-hosted runner deploys dev
make traffic-on                               # synthetic traffic for gates/analysis
make load-peak STACKS=prod-shared SCALE=0.2   # 15x evidence
```

Full walkthrough, including the AWS target and the self-hosted runner: [`docs/GUIDE.md`](docs/GUIDE.md).
