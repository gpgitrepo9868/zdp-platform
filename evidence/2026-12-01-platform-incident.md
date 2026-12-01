# Incident note - local platform unstable (2026-12-01)

**Source data:** `2026-12-01-local-cluster-snapshot.log` (kubectl output captured on the
laptop, WSL2 kernel 6.18, kind cluster `zdp-local`, Kubernetes v1.34.0).
**Status of the fix:** code change committed; **NOT YET VERIFIED** on the cluster
(re-run `make local-platform`, then `make platform-status`, and attach the new log).

## What the snapshot shows

| Observation | Value in the log |
|---|---|
| Nodes | 4/4 Ready |
| Stack data (layer 3) | `pg-*` + `redis-0` Running in all 6 `zdp-*` namespaces |
| Missing from layer 2 | no `argocd` namespace, no Envoy proxy pod (no Gateway), no `alert-sink` (platform-config) |
| kube-apiserver | 2 restarts within 19 min of being recreated (last 53 s before capture), 1,043 Mi |
| Synchronised restarts | controller-manager, scheduler, both argo-rollouts pods, 4 kyverno pods, keda: all ~2m32s-2m37s ago |
| Top CPU | `kyverno-reports-controller` 3,889m (10x the next pod); node `zdp-local-worker` 5,317m |
| Kyverno migration hook | `serviceaccount "kyverno-migrate-resources" not found`, Job from 21 h ago still retrying |
| Grafana | kubelet `failed to sync secret cache: timed out waiting for the condition` |
| `zdp-backups` PVCs | WaitForFirstConsumer - expected, not an error |

## Root cause (confirmed by `platform-status-20261201T153216Z.log`)

**The WSL2 VM ran out of memory.** VM total 7.5 GiB (Windows default: 50% of 15.4 GB),
82 MiB free, swap in use; memory pressure `some avg10=73 / full=21`, IO pressure
`some=79 / full=11`. CPU was not the limit (16 cores, nodes at 2-14%). Chain observed in
the logs:

1. memory pressure -> swap/page-cache thrashing -> slow disk -> etcd requests time out
   (58 slow-request lines, etcd liveness/readiness failures, `etcdserver: request timed out`);
2. kube-apiserver `Handler timeout` / `context deadline exceeded`, then killed by the
   kubelet after failed liveness probes (`Error exit=137`, not OOMKilled);
3. every leader-elected controller exits: `leader election lost` (KEDA, CNPG, Envoy
   Gateway, kube-controller-manager, kube-scheduler), `failed to renew lease`
   (Argo Rollouts); Grafana/kube-state-metrics/metrics-server failures are the same
   API-server unavailability;
4. Helm installs time out during the instability: `argocd`, `argo-rollouts`, `keda`
   are `failed` in Helm and absent from Terraform state (orphans: the next apply needs
   `terraform import`, not a delete); `kyverno` revision 2 failed on the migration hook.

The Kyverno reports controller (1.8-3.9 cores with zero policies and zero reports) is a
contributing load on the API server, not the root cause.

**Fix (in progress):** `%UserProfile%\.wslconfig` -> `memory=11GB` (file written and
verified 2026-12-01; WSL restart done; resulting memory/stability **not yet recorded**).

## Initial analysis (before the status report)

1. **Leader-elected controllers crash together when kube-apiserver restarts.** Lease
   renewal fails, the process exits; this explains the restart counts of
   controller-manager, scheduler, argo-rollouts, CNPG, KEDA and kyverno, and the
   kubelet/sidecar "timed out waiting for the condition" errors in Grafana.
2. **Most likely load source: Kyverno reports controller** (~3.9 cores with no
   ClusterPolicy installed). Confirmed fact: the CPU usage. Not yet confirmed: that it
   is the cause of the API server restarts (the termination reason of the previous
   kube-apiserver container was not captured - `make platform-status` collects it).
3. **Kyverno chart migration hook is broken on `helm upgrade`.** The hook's
   ServiceAccount has `hook-delete-policy: hook-succeeded` at weight 100 and the Job
   runs at weight 200, so the account is gone when the Job starts. The hook only runs on
   *upgrade*, which shows the platform layer was applied twice (first apply did not
   finish).
4. **The platform layer never completed** - Argo CD and platform-config are absent,
   which is why no API/worker pods exist in any stack namespace.
5. **Placeholders were never replaced** (`scripts/configure.sh` not run): the app chart
   pointed at `ghcr.io/__github_owner__/zdp-app`. Even a completed platform would have
   produced ImagePullBackOff.

## Changes made

- `scripts/configure.sh gpgitrepo9868 zdp-platform` applied.
- Kyverno reduced to the admission controller (the only part image-signature
  enforcement needs); reports, background and cleanup controllers off; CRD-migration
  hook off; admission controller requests/limits set.
- `make local-platform` applies with `-parallelism=3` (fewer simultaneous Helm installs
  against a laptop API server).
- `scripts/platform-status.sh` / `make platform-status`: read-only report (Terraform
  state, Helm release status, apiserver termination reason, previous logs of crashing
  pods, warnings, Kyverno report volume) saved under `evidence/`.

## Verification still required

- [x] `make platform-status` (before the fix) - apiserver termination reason recorded (exit 137, liveness kill)
- [ ] WSL VM shows ~10 GiB after restart; memory pressure < 10; control-plane restart counts flat for 10 min
- [ ] `terraform import` of the orphaned `argocd`, `argo-rollouts`, `keda` releases
- [ ] `make local-platform` succeeds; `helm list -A` all `deployed`
- [ ] 30 min with zero new restarts of kube-apiserver / controller-manager
- [ ] `argocd` namespace, Gateway `PROGRAMMED=True`, ClusterSecretStore `Ready`
