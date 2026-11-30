# Cost estimate and 90-day roadmap

## Monthly cost (AWS eu-central-1, on-demand list prices, USD)

> Estimates from approximate public on-demand prices; verify with the AWS Pricing Calculator before quoting.
> Scope: 1 production cluster in the EU (shared stack + 5 dedicated tenants), 1 non-prod cluster (dev + staging).

| Item | Steady state | Peak month (peak capacity sustained 24x7 - upper bound) | Notes |
|---|---:|---:|---|
| EKS control planes (2 x $0.10/h) | 146 | 146 | |
| Prod nodes, m7i.large (~$0.116/h) | 7 nodes = 592 | 21 nodes = 1,777 | CAPACITY.md section 4 |
| Non-prod nodes (3 x m7i.large spot ~ $0.04/h) | 88 | 88 | |
| RDS shared, db.r7g.large Multi-AZ + 100 GB gp3 | 435 | 435 | sized for peak already |
| RDS dedicated, 5 x db.m7g.large Multi-AZ + 50 GB | 1,465 | 1,465 | Multi-AZ needed for 99.95% |
| RDS non-prod, 2 x db.t4g.small | 55 | 55 | |
| ElastiCache shared (2 x cache.m7g.large) | 260 | 260 | primary + replica |
| ElastiCache dedicated (5 x 2 x cache.t4g.small) | 270 | 270 | |
| ElastiCache non-prod | 25 | 25 | |
| NAT gateways (3 prod + 1 non-prod) + processing | 210 | 260 | |
| Load balancers (NLB) + LCU | 80 | 180 | |
| Data transfer out (~2 KB/response) | 70 | 1,050 | 0.78 TB vs 11.7 TB |
| Observability (EBS for Prometheus, CloudWatch logs) | 200 | 400 | |
| Secrets Manager, KMS, S3 (state + backups), snapshots | 75 | 75 | |
| **Subtotal** | **3,971** | **6,486** | |
| Contingency 15% | 596 | 973 | |
| **Total** | **~4,570** | **~7,460** | budget 9,000 / 16,000 |

Realistic peak month (peak 2 h/day): ~4,900. Headroom (~4.4k steady) funds the change request (second cloud, US-West + US-East warm standby, ~2.5-3.5k - see CHANGE_REQUEST_ADDENDUM.md) and growth to ~10 dedicated tenants.
Levers: Compute Savings Plan (-30% nodes), Graviton nodes (-20%), spot for workers (jobs are retry-safe), RDS reserved instances (-35%).

**This assignment's actual spend**: local kind = $0. AWS demo (EKS + 2 x m7i-flex.large + 1 NAT + db.t4g.micro + cache.t4g.micro) ~ **$0.40/hour** - run it for a few hours, then `make aws-down`. Covered by Free-plan credits.

## 90-day roadmap

| Days | Theme | Deliverables |
|---|---|---|
| 0-30 | Harden what exists | AWS Organizations: account per environment and per jurisdiction, SCP region-deny (EU) - replaces config-only residency. Least-privilege CI role + permissions boundary. Pin all GitHub Actions by SHA + Renovate. TLS on the Gateway (cert-manager + DNS). Argo CD webhook + notifications (Slack). Karpenter + overprovisioning pods (faster 15x). RDS Proxy. Gateway (Envoy) metrics as the SLO source of truth. Reloader for secret rotation. |
| 31-60 | Scale + second cloud | `provider-gcp` module implementing the same contract (change request), multi-region DR (US-West active, US-East warm). k6 smoke test as a staging gate in `release.yml`. Thanos/Mimir for long-term, per-region metrics with tenant labels. OpenCost per-tenant cost reports. Shadow-DB migration test in CI (apply N, run N-1 tests). Ephemeral GitHub runners in-cluster (ARC) instead of a laptop runner. |
| 61-90 | Operate | Quarterly automated restore drills (scheduled workflow) + DR game day (region evacuation). Error-budget policy (freeze releases when budget is spent). Chaos tests (node drain, AZ loss) nightly in staging. Tenant self-service onboarding (Backstage template -> the same one-PR flow). SOC 2 / GDPR evidence automation (audit log = Git + Argo history). |
