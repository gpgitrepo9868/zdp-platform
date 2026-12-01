# ZDP platform - task runner. `make help` lists targets.
SHELL := /bin/bash
.DEFAULT_GOAL := help

GITHUB_OWNER ?= $(shell git config --get remote.origin.url 2>/dev/null | sed -E 's#(git@github.com:|https://github.com/)##; s#/.*##')
GITHUB_REPO  ?= zdp-platform
STATE_DIR    ?= $(HOME)/.zdp/state
AWS_REGION   ?= eu-central-1
STACK        ?= prod-shared
STACKS       ?= prod-shared
SCALE        ?= 0.2
LOCAL_CTX    := kind-zdp-local
# Fewer concurrent Helm installs = less load on a laptop API server (WSL2).
TF_PARALLELISM ?= 3
TF           := terraform
AWS_BUCKET    = $(shell sed -n 's/^bucket *= *"\(.*\)"/\1/p' infra/live/aws/backend.hcl 2>/dev/null)

export TF_VAR_github_owner := $(GITHUB_OWNER)
export TF_VAR_github_repo  := $(GITHUB_REPO)

help: ## Show this help
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-20s\033[0m %s\n",$$1,$$2}'

# ---------------------------------------------------------------- setup ------
tools-check: ## Verify required CLIs are installed
	@for t in docker kind kubectl helm terraform go git gh yq jq cosign aws; do \
	  printf '%-10s' $$t; command -v $$t >/dev/null && echo ok || echo MISSING; done
	@kubectl argo rollouts version >/dev/null 2>&1 && echo "kubectl-argo-rollouts ok" || echo "kubectl-argo-rollouts MISSING (optional)"

configure: ## Replace placeholders with your GitHub owner (GITHUB_OWNER=...)
	scripts/configure.sh $(GITHUB_OWNER) $(GITHUB_REPO)

test: ## Unit tests for the stand-in app
	cd app && go vet ./... && go test -race -count=1 ./...

lint: ## Local static checks (fmt, shellcheck, residency, migrations)
	$(TF) fmt -check -recursive infra
	shellcheck -x -P scripts -S warning scripts/*.sh
	scripts/check-residency.sh
	scripts/check-migrations.sh

# ---------------------------------------------------------------- local ------
define tf_local
	mkdir -p $(STATE_DIR)
	$(TF) -chdir=infra/live/local/$(1) init -input=false -reconfigure -backend-config=path=$(STATE_DIR)/local-$(1).tfstate >/dev/null
	$(TF) -chdir=infra/live/local/$(1) $(2) -input=false $(3)
endef

local-cluster: ## Layer 1: kind cluster + CNPG + local secret store
	$(call tf_local,cluster,apply,-auto-approve)

local-platform: ## Layer 2: gateway, argo, rollouts, keda, prometheus, eso, kyverno
	$(call tf_local,platform,apply,-auto-approve -parallelism=$(TF_PARALLELISM))

local-stacks: ## Layer 3: per-stack Postgres/Redis/secrets from deploy/stacks
	$(call tf_local,stacks,apply,-auto-approve)

local-up: local-cluster local-platform local-stacks ## Empty laptop -> running platform
	@echo "Platform up. Next: push to GitHub so CI builds + deploys (see docs/GUIDE.md)."

local-plan: ## Plan all local layers (drift check)
	$(call tf_local,cluster,plan,-detailed-exitcode) || true
	$(call tf_local,platform,plan,-detailed-exitcode) || true
	$(call tf_local,stacks,plan,-detailed-exitcode) || true

local-down: ## Delete the kind cluster and local state
	kind delete cluster --name zdp-local
	rm -f $(STATE_DIR)/local-*.tfstate*

platform-status: ## Read-only health report of the platform layer (Terraform state, Helm, pods, API server)
	scripts/platform-status.sh

status: ## Argo CD apps + rollouts across all stacks
	kubectl --context $(LOCAL_CTX) -n argocd get applications
	@for ns in $$(kubectl --context $(LOCAL_CTX) get ns -l zdp.io/stack -o name | cut -d/ -f2); do \
	  echo "== $$ns"; kubectl --context $(LOCAL_CTX) -n $$ns get rollouts,scaledobjects 2>/dev/null; done

argocd-ui: ## Argo CD UI on http://localhost:8081 (user: admin)
	@echo "password: $$(kubectl --context $(LOCAL_CTX) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
	kubectl --context $(LOCAL_CTX) -n argocd port-forward svc/argocd-server 8081:80

grafana-ui: ## Grafana on http://localhost:3000 (user: admin)
	@echo "password: $$(cd infra/live/local/platform && $(TF) output -raw grafana_admin_password)"
	kubectl --context $(LOCAL_CTX) -n monitoring port-forward svc/kps-grafana 3000:80

prometheus-ui: ## Prometheus on http://localhost:9090
	kubectl --context $(LOCAL_CTX) -n monitoring port-forward svc/kps-prometheus 9090:9090

rollouts-ui: ## Argo Rollouts dashboard on http://localhost:3100
	kubectl --context $(LOCAL_CTX) -n argo-rollouts port-forward svc/argo-rollouts-dashboard 3100:3100

app-port-forward: ## Call a stack from your laptop: curl -H 'Host: prod-shared.zdp.local' localhost:8080/api/jobs
	kubectl --context $(LOCAL_CTX) -n envoy-gateway-system port-forward \
	  svc/$$(kubectl --context $(LOCAL_CTX) -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=zdp-gateway -o jsonpath='{.items[0].metadata.name}') 8080:80

# ------------------------------------------------------------- evidence ------
traffic-on: ## Low synthetic traffic to all local stacks (feeds canary analysis + gates)
	scripts/loadtest.sh synthetic-on

traffic-off: ## Stop synthetic traffic
	scripts/loadtest.sh synthetic-off

load-baseline: ## k6 baseline (STACKS=..., SCALE=0.2 => 30 rps)
	scripts/loadtest.sh baseline $(STACKS) $(SCALE)

load-peak: ## k6 15x surge and scale-in (STACKS=..., SCALE=...)
	scripts/loadtest.sh peak $(STACKS) $(SCALE)

deploy-under-load: ## Full canary while k6 asserts zero errors (STACK=...)
	scripts/deploy-under-load.sh $(STACK) --bump $(SCALE)

bad-release: ## Ship a faulty release and show automatic rollback (STACK=...)
	scripts/bad-release.sh $(STACK)

restore-test: ## Backup + restore drill with verification (STACK=...)
	scripts/restore-test.sh $(STACK)

evidence-pack: ## Tarball of everything in evidence/
	tar czf evidence-$$(date -u +%Y%m%dT%H%M%SZ).tgz evidence/

# ------------------------------------------------------------------ aws ------
aws-bootstrap: ## Empty AWS account -> state bucket + GitHub OIDC roles
	scripts/aws-bootstrap.sh $(GITHUB_OWNER) $(GITHUB_REPO) $(BUDGET_EMAIL)

define tf_aws
	$(TF) -chdir=infra/live/aws/$(1) init -input=false -reconfigure -backend-config=../backend.hcl >/dev/null
	TF_VAR_state_bucket=$(AWS_BUCKET) TF_VAR_region=$(AWS_REGION) $(TF) -chdir=infra/live/aws/$(1) $(2) -input=false $(3)
endef

aws-cluster: ## AWS layer 1: VPC + EKS + data networking (~15 min)
	$(call tf_aws,cluster,apply,-auto-approve)

aws-kubeconfig: ## Add kube context "zdp-eu1"
	aws eks update-kubeconfig --region $(AWS_REGION) --name zdp-eu1 --alias zdp-eu1

aws-platform: ## AWS layer 2: same platform module as local
	$(call tf_aws,platform,apply,-auto-approve)

aws-stacks: ## AWS layer 3: RDS + ElastiCache + Secrets Manager per stack
	$(call tf_aws,stacks,apply,-auto-approve)

aws-up: aws-cluster aws-kubeconfig aws-platform aws-stacks ## Whole AWS target

aws-down: ## Destroy AWS stacks -> platform -> cluster (stop paying)
	-$(call tf_aws,stacks,destroy,-auto-approve)
	-$(call tf_aws,platform,destroy,-auto-approve)
	$(call tf_aws,cluster,destroy,-auto-approve)

.PHONY: help tools-check configure test lint local-cluster local-platform local-stacks local-up local-plan local-down platform-status status \
  argocd-ui grafana-ui prometheus-ui rollouts-ui app-port-forward traffic-on traffic-off load-baseline load-peak \
  deploy-under-load bad-release restore-test evidence-pack aws-bootstrap aws-cluster aws-kubeconfig aws-platform aws-stacks aws-up aws-down
