# Step-by-step implementation guide (Ubuntu)

This guide takes you from a fresh Ubuntu machine to a running platform on two targets, with every piece of evidence the assignment asks for. Follow the phases in order. Each step says **what** to run, **why**, and **how to check** it worked.

| Phase | Result | Time |
|---|---|---|
| 0 | Tools installed | 30 min |
| 1 | Code in your GitHub repo, first CI build | 30 min |
| 2 | Local platform on kind (layers 1-3) | 30 min |
| 3 | Self-hosted runner, first automated deploy, full release | 45 min |
| 4 | Evidence on the local target | 2-3 h |
| 5 | AWS target (second cloud target), evidence, teardown | 2-3 h |
| 6 | Docs, submission, change request addendum | 1 h |
| 7 | Review preparation | 1 h |

**Machine**: Ubuntu 22.04 or 24.04, **16 GB RAM recommended** - on WSL2 the VM only gets 50% of Windows RAM by default: set `memory=` in `%UserProfile%\.wslconfig` (11GB on a 16 GB laptop) or the API server will time out under the platform's load (see `evidence/2026-12-01-platform-incident.md`) (8 GB works if you delete `tenant-initech` and `staging` stack folders), 4+ CPU cores, 40 GB free disk.

---

## Phase 0 - Install the tools

```bash
# 0.1 base packages
sudo apt-get update
sudo apt-get install -y ca-certificates curl wget git make jq unzip gnupg lsb-release shellcheck asciinema

# 0.2 Docker (kind runs Kubernetes nodes as Docker containers)
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"
newgrp docker                    # or log out/in
docker run --rm hello-world      # check

# 0.3 kubectl
curl -LO "https://dl.k8s.io/release/$(curl -Ls https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
sudo install -m 0755 kubectl /usr/local/bin/kubectl && rm kubectl

# 0.4 kind CLI (Terraform creates the cluster; the CLI is for inspection/deletion)
curl -Lo kind https://kind.sigs.k8s.io/dl/v0.30.0/kind-linux-amd64
sudo install -m 0755 kind /usr/local/bin/kind && rm kind

# 0.5 Helm
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# 0.6 Terraform (official HashiCorp apt repo)
wget -O- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt-get update && sudo apt-get install -y terraform

# 0.7 Go (>= 1.24)
sudo snap install go --classic

# 0.8 yq - IMPORTANT: the mikefarah Go version. Ubuntu's apt "yq" is a different tool and the scripts will break.
sudo wget -qO /usr/local/bin/yq https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64
sudo chmod +x /usr/local/bin/yq

# 0.9 GitHub CLI
sudo apt-get install -y gh         # or see https://cli.github.com for the official repo

# 0.10 cosign (verifies image signatures during promotion) - same 2.6.x line as CI
curl -LO https://github.com/sigstore/cosign/releases/download/v2.6.5/cosign-linux-amd64
sudo install -m 0755 cosign-linux-amd64 /usr/local/bin/cosign && rm cosign-linux-amd64

# 0.11 AWS CLI v2
curl -s "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip -q awscliv2.zip && sudo ./aws/install && rm -rf aws awscliv2.zip

# 0.12 Argo Rollouts kubectl plugin (nice to watch canaries)
curl -LO https://github.com/argoproj/argo-rollouts/releases/latest/download/kubectl-argo-rollouts-linux-amd64
sudo install -m 0755 kubectl-argo-rollouts-linux-amd64 /usr/local/bin/kubectl-argo-rollouts && rm kubectl-argo-rollouts-linux-amd64

# 0.13 kind needs more inotify watches when many pods run
echo -e "fs.inotify.max_user_watches=524288\nfs.inotify.max_user_instances=512" | sudo tee /etc/sysctl.d/99-kind.conf
sudo sysctl --system >/dev/null
```

**Check**: unzip the repo and run `make tools-check` - everything must say `ok`.

---

## Phase 1 - Repository and first CI build

### 1.1 Create the GitHub repository
```bash
unzip zdp-platform.zip && cd zdp-platform
git init -b main
gh auth login                       # GitHub.com -> HTTPS -> login with browser
gh repo create zdp-platform --public --source=. --remote=origin
```
*Why public?* Argo CD can pull the repo without credentials and the container image can be public, so the cluster needs no pull secrets. (Private works too: add a repo credential to Argo CD and an image pull secret.)

### 1.2 Put your username into the code
```bash
scripts/configure.sh <your-github-username>
git grep -n "__GITHUB" || echo "all placeholders replaced"
```
This sets the image name (`ghcr.io/<you>/zdp-app`), the Argo CD repo URL, the cosign identity Kyverno trusts, and runbook links.

### 1.3 Lock Go dependencies and test the app
```bash
cd app
go mod tidy                 # creates go.sum (CI refuses to build without it)
go test -race ./...         # 3 packages pass
cd ..
make lint                   # terraform fmt, shellcheck, residency, migration rules
```

### 1.4 First push
```bash
git add -A
git commit -m "ZDP platform: initial import"
git push -u origin main
gh run watch                # follow the ci + lint workflows
```
**Check**: `ci` finishes `test` and `build` green (Trivy scan, SBOM, cosign signature in the job summary). `deploy-dev` is skipped - no runner yet. Copy the digest from the job summary (`ghcr.io/<you>/zdp-app@sha256:...`).

### 1.5 Make the image public (one-time GitHub UI step)
GitHub -> your profile -> **Packages** -> `zdp-app` -> **Package settings** -> **Change visibility** -> Public.
Verify the signature from your laptop:
```bash
D=sha256:<digest-from-1.4>
cosign verify ghcr.io/<you>/zdp-app@$D \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/<you>/zdp-platform/.github/workflows/ci.yml@refs/heads/main" | jq '.[0].optional.Subject'
```

### 1.6 GitHub environments (approval gate for production)
```bash
OWNER=<you>; ME=$(gh api user --jq .id)
for e in dev staging production-fleet; do gh api -X PUT repos/$OWNER/zdp-platform/environments/$e >/dev/null; done
for e in production aws; do
  gh api -X PUT repos/$OWNER/zdp-platform/environments/$e --input - <<EOF
{"reviewers":[{"type":"User","id":$ME}]}
EOF
done
```
`production` (prod-shared wave) and `aws` (Terraform apply) now wait for your approval.

---

## Phase 2 - Local platform on kind (three layers)

### 2.1 Layer 1 - provider (cluster)
```bash
make local-cluster          # ~3-4 min
kubectl config current-context                      # kind-zdp-local
kubectl get nodes -L topology.kubernetes.io/zone    # 1 control-plane + 3 workers in zone-a/b/c
kubectl -n cnpg-system get pods                     # Postgres operator running
```
State lives in `~/.zdp/state/local-cluster.tfstate` (outside the repo so the CI runner and you share it).

### 2.2 Layer 2 - platform (identical module used on AWS)
```bash
make local-platform         # ~8-12 min (Prometheus, Argo CD, ...)
kubectl get pods -A | grep -v Running | grep -v Completed     # should be (almost) empty
kubectl get gateway -A                                         # zdp-gateway PROGRAMMED=True
kubectl get clustersecretstore platform-secrets                # STATUS Valid, READY True
kubectl -n argocd get applicationset zdp-stacks
```

### 2.3 Layer 3 - per-stack data
```bash
make local-stacks           # ~2-3 min: one Postgres + Redis + secret per local stack
kubectl get cluster.postgresql.cnpg.io -A           # pg in every zdp-* namespace
kubectl -n zdp-secrets get secrets                  # zdp-<stack>-runtime (the "secret manager")
kubectl -n argocd get applications                  # zdp-dev, zdp-staging, zdp-prod-shared, zdp-tenant-*
kubectl -n zdp-dev get externalsecret               # SecretSynced
```
The Argo CD apps are Synced but contain no Rollouts yet - the chart only renders workloads once a digest is promoted.

### 2.4 Look around
```bash
make argocd-ui        # http://localhost:8081  (admin / printed password)
make grafana-ui       # http://localhost:3000  dashboard "ZDP - Stack overview"
```

---

## Phase 3 - Runner, first automated deploy, full release

### 3.1 Register your laptop as a self-hosted runner
The cluster runs on your laptop, so promotion jobs must run there. Only `push` / `workflow_dispatch` / `workflow_run` jobs use it - never pull requests (a public repo must not run fork code on your machine).
```bash
mkdir -p ~/actions-runner && cd ~/actions-runner
V=$(curl -s https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | tr -d v)
curl -sLo runner.tgz https://github.com/actions/runner/releases/download/v$V/actions-runner-linux-x64-$V.tar.gz
tar xzf runner.tgz
TOKEN=$(gh api -X POST repos/<you>/zdp-platform/actions/runners/registration-token --jq .token)
./config.sh --url https://github.com/<you>/zdp-platform --token "$TOKEN" --labels zdp --unattended --name laptop
sudo ./svc.sh install "$USER" && sudo ./svc.sh start     # runs as you: same kubeconfig, docker, tools
cd -
gh variable set LOCAL_RUNNER --body true
```
Settings -> Actions -> General -> "Fork pull request workflows from outside collaborators": **Require approval for all outside collaborators**.

### 3.2 Synthetic traffic (gates need real metrics)
```bash
make traffic-on        # ~2 rps per stack from a k6 pod in namespace loadgen
```

### 3.3 Trigger the pipeline
```bash
gh workflow run ci.yml && sleep 5 && gh run watch
```
`deploy-dev` now runs on your laptop: `promote.sh` verifies the signature, commits the digest to `deploy/stacks/dev/image.yaml`, Argo CD syncs, Rollouts become Healthy, then `gate.sh` checks real metrics. Watch:
```bash
kubectl argo rollouts get rollout zdp-api -n zdp-dev --watch
```

### 3.4 Release through the fleet
When `ci` succeeds, `release` starts automatically: **staging** (auto) -> **prod-shared** (waits for your approval: Actions -> run -> Review deployments -> Approve) -> **dedicated ring 1** (tenant-acme, tenant-globex in parallel) -> **ring 2** (tenant-initech) -> **regions** (eu1-shared, skipped while `zdp-eu1` is inactive).
```bash
git pull            # the bot committed digests to deploy/stacks/*/image.yaml
make status         # every stack's rollouts + scaled objects
curl -s -H 'Host: prod-shared.zdp.local' localhost:8080/version   # after: make app-port-forward (other terminal)
```
Download the gate logs: Actions -> release run -> Artifacts (`evidence-*`) and copy useful ones into `evidence/`.

---

## Phase 4 - Evidence on the local target

Record your terminal while running each one: `asciinema rec evidence/<name>.cast` (exit with Ctrl-D). Keep Grafana open on "ZDP - Stack overview".

### 4.1 15x load test (scale out and back, no dropped jobs)
```bash
make load-peak STACKS=prod-shared SCALE=0.2     # 30 rps -> 450 rps in 60 s, hold 8 min, back down; ~20 min
# second terminal:
kubectl -n zdp-prod-shared get hpa -w
```
Outputs: `evidence/loadtest-peak-*.log` (k6 summary: `http_req_failed`, p95) and `*-timeline.csv` (replicas and queue depth every 15 s). From the CSV note: time from surge to max API replicas (must be < 5 min) and that the queue returns to ~0. Then check no job was lost:
```bash
kubectl -n zdp-prod-shared exec pg-1 -- psql -U postgres -d app -c \
 "SELECT status, count(*) FROM jobs GROUP BY 1;"      # nothing stuck in 'running' once the queue drained
```
SCALE=0.2 keeps it laptop-sized; the 15x **ratio** and timing are what it proves. Say so in the evidence. (On AWS you can try `SCALE=0.5` or more.)

### 4.2 Deploy under load with zero errors
```bash
make deploy-under-load STACK=prod-shared     # k6 'deploy' profile (threshold: 0 failed requests) + full api & worker canary
```
PASS means k6 reported `http_req_failed: 0.00%` while the canary moved 5 -> 25 -> 50 -> 100%. Use `--digest <new digest>` instead of `--bump` (edit `scripts/deploy-under-load.sh` call) to do it with a real new image.

### 4.3 Automatic rollback of a bad release
```bash
make bad-release STACK=staging
```
The log shows the canary at 5%, the AnalysisRun measuring ~30% 5xx on canary pods, `abort=true`, weights back to `stable=100 canary=0` - usually within 60-90 s - and the revert commit.

### 4.4 Restore test
```bash
make restore-test STACK=prod-shared
```
Takes a fresh dump, restores it into a scratch Postgres, compares schema versions and row count/id checksum, prints RTO. Look for `VERIFY: PASS`.

### 4.5 New tenant in under 30 minutes (one reviewed change)
```bash
scripts/new-tenant.sh demo --residency eu --wave 4     # branch + PR (GitHub CLI)
gh pr checks --watch                                    # lint renders the chart + residency check
gh pr merge --squash --delete-branch && MERGED=$(date +%s)
git switch main && git pull
scripts/onboard-timer.sh tenant-demo "$MERGED"          # milestones until it serves traffic
```
`stacks-apply` (on your runner) creates the database, Redis and secret; Argo CD deploys the digest copied from prod-shared.

### 4.6 Residency guard (negative test - screenshot it)
```bash
git switch -c test/residency
yq -i '.cluster = "zdp-usw1"' deploy/stacks/tenant-globex/stack.yaml
scripts/check-residency.sh tenant-globex     # FAIL: residency=eu but cluster zdp-usw1 is in us
git checkout -- . && git switch main && git branch -D test/residency
```

### 4.7 Drift detection
```bash
kubectl -n zdp-secrets delete secret zdp-dev-runtime      # out-of-band change
make local-plan                                           # Terraform shows it will recreate it
gh workflow run drift.yml                                 # opens a "Drift detected" issue
make local-stacks                                         # repair
kubectl -n zdp-dev delete svc zdp-api-canary; sleep 20; kubectl -n zdp-dev get svc   # Argo CD selfHeal restored it
```

### 4.8 Fleet halt on failure
Inject a fault only into tenant-acme (`faultInjection.errorRate: "0.3"` in its values.yaml), commit, push, then `gh workflow run release.yml`. Ring 1 fails on tenant-acme, `fleet-rollout.sh` prints `HALT`, ring 2 and regions are skipped. Remove the fault afterwards.

Update `evidence/README.md` (Status column) and commit the logs.

---

## Phase 5 - AWS target (eu-central-1)

Cost: about **$0.40/hour** while everything runs (EKS control plane, 2 x m7i-flex.large, 1 NAT, db.t4g.micro, cache.t4g.micro). Free-plan credits cover a few days, but **run `make aws-down` the same day**. Free-plan accounts can only launch free-tier-eligible instance types; the defaults respect that.

### 5.1 Credentials (the only manual step)
1. Root user: enable MFA. 2. IAM -> create user `zdp-admin` with `AdministratorAccess`, create an access key (CLI). 3. Locally:
```bash
aws configure            # key, secret, region eu-central-1, output json
aws sts get-caller-identity
```

### 5.2 Bootstrap: state bucket + GitHub OIDC
```bash
make aws-bootstrap BUDGET_EMAIL=you@example.com
cat infra/live/aws/backend.hcl          # bucket + region (gitignored)
gh variable list                        # AWS_ENABLED, AWS_REGION, TF_STATE_BUCKET, AWS_*_ROLE_ARN
```
The bootstrap state is migrated into the bucket. CI now gets short-lived AWS credentials via OIDC - no keys in GitHub.

### 5.3 Provider -> platform -> stacks
```bash
make aws-cluster        # VPC + EKS 1.34 + node group (~15-20 min)
make aws-kubeconfig     # kube context "zdp-eu1"
kubectl --context zdp-eu1 get nodes -L topology.kubernetes.io/zone
make aws-platform       # SAME platform module as local (~10 min)
make aws-stacks         # RDS + ElastiCache + Secrets Manager for eu1-shared (~10-15 min)
kubectl --context zdp-eu1 -n argocd get applications
```

### 5.4 Activate the cluster and promote
```bash
yq -i '.clusters."zdp-eu1".active = true' deploy/clusters.yaml
git commit -am "activate zdp-eu1" && git push
D=$(yq '.image.digest' deploy/stacks/prod-shared/image.yaml)
scripts/promote.sh --stack eu1-shared --digest "$D"      # or run the release workflow (wave 5)
```

### 5.5 Evidence on AWS (optional but strong)
```bash
scripts/loadtest.sh synthetic-on eu1-shared
scripts/loadtest.sh peak eu1-shared 0.5
scripts/restore-test-aws.sh eu1-shared                   # point-in-time restore drill (~15 min, a few cents)
```
Also open a PR that touches `infra/` and show the `terraform-aws` plan job (OIDC, read-only role).

### 5.6 Teardown (stop paying)
```bash
make aws-down
yq -i '.clusters."zdp-eu1".active = false' deploy/clusters.yaml && git commit -am "deactivate zdp-eu1" && git push
aws resourcegroupstaggingapi get-resources --tag-filters Key=project,Values=zdp --region eu-central-1 --query 'ResourceTagMappingList[].ResourceARN'
aws ec2 describe-volumes --region eu-central-1 --filters Name=status,Values=available --query 'Volumes[].VolumeId'   # leftover PVC disks -> delete
gh variable set AWS_ENABLED --body false
# only when completely done (deletes the state bucket):
cd infra/bootstrap/aws && terraform init -backend-config=../../live/aws/backend.hcl && terraform destroy -var github_owner=<you>
```

---

## Phase 6 - Documents and submission

1. Fill the `__` placeholders in the README "Built vs described" table with what you ran, and on which target.
2. Re-read `docs/ARCHITECTURE.md`; replace assumptions in `docs/CAPACITY.md` with your measured per-pod rps (`make load-baseline` against a single pod).
3. PDF of the architecture doc (optional): open it on GitHub and print to PDF, or `pandoc docs/ARCHITECTURE.md -o architecture.pdf`.
4. Commit `evidence/` and tag: `git tag v1.0-submission && git push --tags`.
5. **Change request (after 24 h)**: submit `docs/CHANGE_REQUEST_ADDENDUM.md` as the one-page addendum. It is labelled "designed, not built"; keep it that way unless you build it.

---

## Phase 7 - Review preparation (questions you will likely get)

| Question | Short answer |
|---|---|
| Why canary for the API and not blue/green? | Small blast radius with real traffic, gates on the canary's own metrics, no 2x capacity at peak; the Gateway API plugin does not support blue/green. |
| How does the worker canary work without traffic? | Replica ratio (20/50/100% of pods). Analysis uses only canary pods' job failure ratio and restarts. |
| What exactly triggers rollback? | `AnalysisTemplate` every 30 s on canary pods (`rollouts_pod_template_hash`): 5xx > 1% or p95 > 400 ms, `failureLimit: 1` -> abort, weight 0, canary scaled down. |
| What if the canary gets no traffic? | Queries return empty -> not failed (min-RPS guard). Risk R4: synthetic traffic, and `gate.sh` fails if traffic < minimum. |
| Why GitOps pull? | No cluster credentials in CI, Git = audit log + rollback, selfHeal fixes drift, an EU cluster only pulls EU-assigned stacks. |
| How is "build once" guaranteed? | One image per commit, promotion copies the digest only; cosign signature checked by `promote.sh` and by Kyverno at admission. |
| Explain zero downtime for the API. | preStop sleep 5 (endpoint removal in parallel) -> SIGTERM -> readiness 503 -> 3 s -> drain in-flight; PDB; maxUnavailable 0. |
| A worker is OOM-killed mid-job. | Job ID stays in `processing:<pod>`; heartbeat expires (20 s); reaper moves it back to pending; at-least-once, jobs idempotent. |
| A migration drops a column. | Not allowed with code in one change: expand (N), switch (N+1), contract (N+2). Lint enforces; PreSync backup / PITR for the irreversible step. |
| How do you reach 15x in < 5 min? | KEDA on RPS (leading) + CPU; HPA +100%/15 s; pod start ~10 s; nodes via cluster-autoscaler 2-3 min; maths in CAPACITY.md. |
| Why KEDA queue depth for workers? | Backlog is the real demand signal; CPU of a sleeping/IO-bound worker is not. Second trigger keeps pods with in-flight work. |
| DB limits at peak? | 400-500 connections vs ~1,700 on r7g.large; ~2.3k QPS; RDS Proxy above 60% of connections. |
| How does EU data stay in the EU? | CI check, Terraform precondition (eu-* only), per-cluster Argo CD, data/backups/secrets/metrics in-region; prod: account per jurisdiction + SCP. |
| New tenant in < 30 min? | One PR adding a stack folder; on merge Terraform creates data services, ApplicationSet deploys the proven digest; measured by `onboard-timer.sh`. |
| What is not portable? | ARCHITECTURE.md section 10. |
| Why Envoy Gateway and not ingress-nginx? | ingress-nginx was retired in March 2026 (no more security fixes); Gateway API is the upstream successor and the Rollouts plugin speaks it. |
| What did you not build? | Change request (second cloud), Karpenter, per-jurisdiction accounts/SCP, TLS/DNS, RDS Proxy - all labelled. |
| Biggest risk? | R1 migrations and R3 readiness coupling (see ARCHITECTURE.md section 9). |

For every file, be able to say: what it does, why it exists, what breaks without it. Walk the code paths in this order: `app/cmd/*` -> `deploy/charts/zdp-app/templates/*` -> `infra/modules/platform` -> `scripts/promote.sh` + `gate.sh` -> workflows.

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `yq: Error: unknown command` or odd output | You have the Python yq from apt. Install mikefarah yq (step 0.8) and make sure `/usr/local/bin` comes first. |
| Pods `ImagePullBackOff` from ghcr.io | Package still private (step 1.5) or image name not lowercase (`configure.sh` handles it). |
| Pod creation blocked by Kyverno | Image not signed by `ci.yml@refs/heads/main` of *this* repo (repo renamed? manual build?). Temporarily: `terraform -chdir=infra/live/local/platform apply -var kyverno_enforce=false` (same backend flags as the Makefile). |
| Argo CD app OutOfSync on HTTPRoute during a canary | Expected only if `ignoreDifferences` was removed; it is set in the ApplicationSet. |
| `ExternalSecret` `SecretSyncedError` | Stack data not created yet (`make local-stacks` / `make aws-stacks`) or ESO not ready - `kubectl -n external-secrets logs deploy/external-secrets`. |
| KEDA ScaledObject not Ready | Prometheus not reachable or query empty before first traffic - `kubectl -n zdp-<s> describe scaledobject zdp-api`. |
| Argo Rollouts canary never shifts traffic | Plugin download failed (needs internet at controller start): `kubectl -n argo-rollouts logs deploy/argo-rollouts | grep -i plugin`. |
| kind: `too many open files` | Step 0.13 (inotify limits). |
| Low disk space | kind's local-path volumes don't reserve their requested size (only used bytes count). Biggest consumers: container images (`docker system df`) and Prometheus data (`prometheus_retention`, default 3d). Don't run `docker system prune` while the cluster is stopped - it can remove the kind node images. |
| Laptop out of memory | Delete `deploy/stacks/tenant-initech` and `staging` folders, `make local-stacks`, push. |
| EKS nodes never join / instance launch fails | Free plan only allows free-tier-eligible types - keep `m7i-flex.large` (or `c7i-flex.large`). |
| RDS: backup retention / Free-tier error | Keep `backup_retention_days = 1` on the free plan. |
| Many controllers restart together; kube-apiserver restarts | Leader-elected controllers exit when the API server is unavailable. Run `make platform-status` and read the apiserver termination reason. On WSL2, also check the VM's memory (`free -h`); raise it in `%UserProfile%\.wslconfig` (`[wsl2]` `memory=12GB`, `processors=8`) and run `wsl --shutdown` from Windows - the kind containers come back with their data. |
| `kyverno-migrate-resources`: serviceaccount not found | Chart hook bug on `helm upgrade` (its ServiceAccount is deleted before the Job runs). Disabled in `infra/modules/platform/main.tf` (`crds.migration.enabled=false`). The leftover failed Job can be removed with `kubectl -n kyverno delete job kyverno-migrate-resources` (a finished Job, no data). |
| `kyverno-reports-controller` using several CPU cores | Not needed for signature enforcement; disabled in the platform module. |
| `promote.sh`: cosign verify failed | Wrong owner/repo in identity, or digest built by a PR/branch run (only `main` builds are signed). |
