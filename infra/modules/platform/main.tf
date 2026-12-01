# -----------------------------------------------------------------------------
# PLATFORM LAYER: identical on every cloud. Consumes only the provider
# contract (cluster_name, region, jurisdiction, storage_class, secret_store,
# autoscaler) and installs the shared platform services:
#
#   envoy-gateway       Gateway API data plane (ingress-nginx is retired)
#   argo-rollouts       canary controller + Gateway API traffic-router plugin
#   keda                event-driven autoscaling (queue depth, RPS)
#   kube-prometheus     Prometheus, Alertmanager, Grafana (SLOs, analysis)
#   external-secrets    secret store -> Kubernetes Secret sync
#   argo-cd             GitOps (pull) delivery of all stacks
#   kyverno             admission: only signed images from our CI may run
#   metrics-server      CPU metrics for autoscaling
#   cluster-autoscaler  node scaling (clouds only)
#   platform-config     our own chart: Gateway, ClusterSecretStore, AppProject,
#                       ApplicationSet, image-signature policy, dashboards
# -----------------------------------------------------------------------------
locals {
  cosign_identity = "https://github.com/${var.github_owner}/${var.github_repo}/.github/workflows/ci.yml@refs/heads/main"
}

resource "random_password" "grafana" {
  length  = 20
  special = false
}

resource "helm_release" "metrics_server" {
  name       = "metrics-server"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = var.versions.metrics_server
  # kind kubelets use self-signed serving certs
  set = var.secret_store.kind == "kubernetes" ? [{ name = "args[0]", value = "--kubelet-insecure-tls" }] : []
}

resource "helm_release" "envoy_gateway" {
  name             = "eg"
  namespace        = "envoy-gateway-system"
  create_namespace = true
  repository       = "oci://docker.io/envoyproxy"
  chart            = "gateway-helm"
  version          = var.versions.envoy_gateway
  wait             = true
}

resource "helm_release" "kube_prometheus" {
  name             = "kps"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = var.versions.kube_prometheus
  timeout          = 900
  values = [templatefile("${path.module}/values/kube-prometheus.yaml", {
    cluster          = var.cluster_name
    storage_class    = var.storage_class
    grafana_password = random_password.grafana.result
    is_local         = var.secret_store.kind == "kubernetes"
    retention        = var.prometheus_retention
  })]
}

resource "helm_release" "keda" {
  name             = "keda"
  namespace        = "keda"
  create_namespace = true
  repository       = "https://kedacore.github.io/charts"
  chart            = "keda"
  version          = var.versions.keda
  values = [yamlencode({
    prometheus = {
      operator     = { enabled = true, serviceMonitor = { enabled = true } }
      metricServer = { enabled = true, serviceMonitor = { enabled = true } }
    }
  })]
  depends_on = [helm_release.kube_prometheus]
}

resource "helm_release" "argo_rollouts" {
  name             = "argo-rollouts"
  namespace        = "argo-rollouts"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-rollouts"
  version          = var.versions.argo_rollouts
  values = [yamlencode({
    controller = {
      replicas = 2 # leader election; a controller restart must not stall a rollout
      trafficRouterPlugins = [{
        name     = "argoproj-labs/gatewayAPI"
        location = "https://github.com/argoproj-labs/rollouts-plugin-trafficrouter-gatewayapi/releases/download/${var.versions.gatewayapi_plugin}/gatewayapi-plugin-linux-amd64"
      }]
      metrics = { enabled = true, serviceMonitor = { enabled = true } }
    }
    dashboard = { enabled = true }
  })]
  depends_on = [helm_release.kube_prometheus]
}

resource "helm_release" "external_secrets" {
  name             = "external-secrets"
  namespace        = "external-secrets"
  create_namespace = true
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = var.versions.external_secrets
  # SA name must match the EKS Pod Identity association in provider-aws
  values = [yamlencode({ serviceAccount = { name = "external-secrets" } })]
  wait   = true
}

resource "helm_release" "kyverno" {
  count            = var.enable_kyverno ? 1 : 0
  name             = "kyverno"
  namespace        = "kyverno"
  create_namespace = true
  repository       = "https://kyverno.github.io/kyverno/"
  chart            = "kyverno"
  version          = var.versions.kyverno
  wait             = true
  # The platform uses Kyverno for ONE thing: admission-time verification of
  # image signatures (failureAction Enforce). That needs only the admission
  # controller. Observed on the local cluster (2026-12-01): the reports
  # controller used ~3.9 CPU cores and the background controller crash-looped
  # while kube-apiserver kept restarting. Policy reports, background scans,
  # generate/mutate-existing and cleanup policies are not used, so those
  # controllers are switched off.
  # crds.migration: the chart's post-upgrade hook deletes its own
  # ServiceAccount (hook-succeeded) before the migration Job (higher weight)
  # starts, so every `helm upgrade` left a Job failing with
  # "serviceaccount kyverno-migrate-resources not found". Fresh installs have
  # nothing to migrate.
  values = [yamlencode({
    crds                 = { migration = { enabled = false } }
    backgroundController = { enabled = false }
    cleanupController    = { enabled = false }
    reportsController    = { enabled = false }
    features = {
      admissionReports = { enabled = false }
      backgroundScan   = { enabled = false }
      policyReports    = { enabled = false }
    }
    admissionController = {
      container = {
        resources = {
          requests = { cpu = "100m", memory = "128Mi" }
          limits   = { memory = "384Mi" }
        }
      }
    }
  })]
}

resource "helm_release" "cluster_autoscaler" {
  count      = var.autoscaler.kind == "cluster-autoscaler" ? 1 : 0
  name       = "cluster-autoscaler"
  namespace  = "kube-system"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  version    = var.versions.cluster_autoscaler
  values = [yamlencode({
    cloudProvider = "aws"
    awsRegion     = var.region
    autoDiscovery = { clusterName = var.cluster_name }
    rbac          = { serviceAccount = { name = "cluster-autoscaler" } }
    extraArgs = {
      "scale-down-unneeded-time"      = "5m"
      "scale-down-delay-after-add"    = "5m"
      "max-node-provision-time"       = "5m"
      "balance-similar-node-groups"   = "true"
      "expander"                      = "least-waste"
      "skip-nodes-with-local-storage" = "false"
    }
  })]
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.versions.argocd
  timeout          = 600
  values = [yamlencode({
    configs = {
      params = { "server.insecure" = true } # TLS terminates at port-forward / gateway
      cm = {
        "timeout.reconciliation" = "60s" # poll Git every minute (webhook is a roadmap item)
        # Rollouts are healthy only when fully promoted; Argo CD has this built in.
      }
    }
    dex           = { enabled = false }
    notifications = { enabled = false }
    controller    = { metrics = { enabled = true, serviceMonitor = { enabled = true } } }
  })]
  depends_on = [helm_release.kube_prometheus]
}

# ---- our platform configuration (needs the CRDs above) --------------------------
resource "helm_release" "platform_config" {
  name      = "platform-config"
  namespace = "argocd"
  chart     = "${path.module}/charts/platform-config"
  values = [yamlencode({
    cluster     = { name = var.cluster_name, region = var.region, jurisdiction = var.jurisdiction }
    secretStore = var.secret_store
    gitops      = { repoURL = var.gitops_repo_url, revision = var.gitops_revision }
    imagePolicy = {
      enabled = var.enable_kyverno
      enforce = var.kyverno_enforce
      image   = "ghcr.io/${lower(var.github_owner)}/zdp-app*"
      subject = local.cosign_identity
      issuer  = "https://token.actions.githubusercontent.com"
    }
  })]
  depends_on = [
    helm_release.envoy_gateway, helm_release.argocd, helm_release.external_secrets,
    helm_release.kyverno, helm_release.kube_prometheus, helm_release.argo_rollouts, helm_release.keda,
  ]
}
