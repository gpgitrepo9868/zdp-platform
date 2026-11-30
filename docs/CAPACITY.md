# Capacity maths

Inputs (assignment): 150 req/s baseline, **2,250 req/s peak (15x)**, **20,000 jobs/h**, jobs up to **60 s**, p95 < 400 ms.
Assumptions are marked **(A)** - replace them with your own measurements from `make load-baseline` before the review.

## 1. API

| Quantity | Value | How |
|---|---|---|
| Sustainable rps per pod **(A)** | 250 rps at 500m CPU, p95 ~ 60 ms | measure: `SCALE=1 make load-baseline` against 1 pod, raise until p95 > 200 ms |
| Target rps per pod (KEDA) | **150** | 60% of sustainable => headroom for the 15-60 s scaling lag |
| Pods at baseline | 150 / 150 = 1 -> **min 3** | one per AZ (HA), PDB `maxUnavailable: 1` |
| Pods at peak | 2,250 / 150 = **15** (+33% headroom => max 20) | |
| In-flight requests at peak (Little) | 2,250 x 0.06 s = 135 (900 at the 0.4 s worst case) | |
| Burst covered before scaling | 3 pods x 250 = 750 rps (33% of peak) | prod-shared `minReplicas` 5 => 1,250 rps if peaks are sudden |

## 2. Worker

Arrival rate at peak: lambda = 20,000 / 3,600 = **5.56 jobs/s**. Mean job time S unknown **(A) 20 s**, max 60 s.

| Quantity | Mean case (S = 20 s) | Worst case (all 60 s) |
|---|---|---|
| Concurrent jobs L = lambda x S | 111 | 333 |
| Pods at 10 concurrent jobs/pod | 12 | 34 |
| With 20% headroom | 14 | **40 (= maxReplicas)** |
| KEDA queue target | 20 pending/pod | |
| Backlog drain after a 60 s surge at 0 extra capacity | 5.56 x 60 = 333 jobs -> 17 extra pods for one cycle | |

Scale-in safety: `terminationGracePeriodSeconds: 90` > 60 s max job; in-flight trigger keeps `replicas >= ceil(in_flight / 10)`; scale-down at most -20%/min after a 5 min window; a SIGKILLed pod's jobs come back via the reaper in <= 35 s (20 s heartbeat TTL + 15 s reaper interval). Delivery is at-least-once, so jobs must be idempotent (stand-in: status updates are idempotent).

## 3. Time to 15x (target < 5 min)

| t | Event |
|---|---|
| 0 s | traffic jumps 150 -> 2,250 rps |
| 15-30 s | Prometheus scrape (15 s) + `rate([1m])` shows > 50% of new rate; KEDA polls (15 s) |
| ~30 s | HPA: 3 -> 6 -> 12 -> 20 pods (+100% per 15 s) |
| ~75 s | pods Ready (Go distroless, image cached: ~5-10 s incl. DB ping) **if nodes have room** |
| 60-180 s | if not: cluster-autoscaler sees Pending pods (~10-30 s), EC2 boot + join (~60-120 s) |
| **<= 4 min** | full peak capacity worst case; ~90 s with spare node capacity (overprovisioning, roadmap) |

Workers follow the same curve driven by queue depth; the queue absorbs the gap (jobs wait, none dropped).

## 4. Nodes (production sizing, m7i.large = 2 vCPU / 8 GiB, ~1.9 vCPU allocatable)

| | CPU requests | Nodes |
|---|---|---|
| Steady: shared (3 api x 0.5 + 4 workers x 0.25) + 5 dedicated tenants (each 2 api x 0.5 + 2 workers x 0.25) + platform (~2 vCPU) | 2.5 + 7.5 + 2 = 12 vCPU | **7** (min 3 per AZ spread) |
| Peak (shared 15x + tenants 3x) | (20 x 0.5 + 40 x 0.25) + 5 x (4 x 0.5 + 6 x 0.25) + 2 = 20 + 17.5 + 2 = 39.5 vCPU | **21** |

(Local kind values use 100m/50m requests so everything fits on a laptop; the ratios, not absolute numbers, are what the local evidence proves.)

## 5. Database limits

| Limit | Peak demand | Capacity (shared prod: db.r7g.large Multi-AZ, 2 vCPU / 16 GiB) | Headroom |
|---|---|---|---|
| Connections | 20 api x 10 + 40 workers x 5 = 400; +25% canary surge = 500 | `max_connections` = LEAST(RAM/9,531,392, 5000) ~ 1,700 | 3.4x; add RDS Proxy/PgBouncer above 60% |
| Queries | 2,250 indexed reads/s + 5.6 inserts/s + 11 updates/s | ~10-20k simple QPS on 2 vCPU **(A)** | ~5x; next step: read replica for `GET /api/jobs` |
| Write IOPS | ~20 writes/s x WAL | gp3 3,000 IOPS baseline | large |
| Storage growth | 20k jobs/h x ~150 B incl. index ~ 70 MB/day | 100 GB gp3, autoscaling to 200 GB | monthly partitioning + retention (roadmap) |
| Redis | ~6 LPUSH + ~6 BLMOVE + ~6 LREM per s; 1M backlog ~ 50 MB | cache.m7g.large | trivial |

Dedicated tenants (assumed <= 10% of shared load each): db.m7g.large Multi-AZ (~850 connections) - 4 api x 10 + 8 workers x 5 = 80 connections at their peak.
