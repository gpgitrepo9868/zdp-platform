# -----------------------------------------------------------------------------
# PROVIDER LAYER (local). Implements the same contract as provider-aws on a
# laptop: a multi-node kind cluster, a "secret store" (a locked-down namespace
# read by External Secrets Operator) and a database operator (CloudNativePG)
# standing in for RDS. Nodes are labelled with fake zones so topology spread
# and PodDisruptionBudgets behave like a 3-AZ cloud cluster.
# -----------------------------------------------------------------------------
locals {
  zones = ["zone-a", "zone-b", "zone-c"]
  label_patch = {
    for i in range(var.workers) : i => <<-YAML
      kind: JoinConfiguration
      nodeRegistration:
        kubeletExtraArgs:
          node-labels: "topology.kubernetes.io/zone=${local.zones[i % 3]},topology.kubernetes.io/region=${var.region}"
    YAML
  }
}

resource "kind_cluster" "this" {
  name            = var.name
  node_image      = var.node_image
  wait_for_ready  = true
  kubeconfig_path = pathexpand(var.kubeconfig_path)

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    node {
      role = "control-plane"
    }

    dynamic "node" {
      for_each = local.label_patch
      content {
        role                   = "worker"
        kubeadm_config_patches = [node.value]
      }
    }
  }
}

# Providers (helm, kubernetes) are configured by the calling root module from
# this module's outputs; reusable modules must not declare provider blocks.

# ---- database capability: CloudNativePG operator (local stand-in for RDS) ----
resource "helm_release" "cnpg" {
  name             = "cnpg"
  namespace        = "cnpg-system"
  create_namespace = true
  repository       = "https://cloudnative-pg.github.io/charts"
  chart            = "cloudnative-pg"
  version          = var.cnpg_chart_version
  wait             = true
}

# ---- secret-store capability -------------------------------------------------
# The namespace plays the role of AWS Secrets Manager: Terraform writes
# credentials here; only the ESO reader service account may read them.
resource "kubernetes_namespace_v1" "secret_store" {
  metadata {
    name   = "zdp-secrets"
    labels = { "zdp.io/role" = "secret-store" }
  }
  depends_on = [kind_cluster.this]
}

resource "kubernetes_service_account_v1" "eso_reader" {
  metadata {
    name      = "eso-reader"
    namespace = kubernetes_namespace_v1.secret_store.metadata[0].name
  }
}

resource "kubernetes_role_v1" "eso_reader" {
  metadata {
    name      = "eso-reader"
    namespace = kubernetes_namespace_v1.secret_store.metadata[0].name
  }
  rule {
    api_groups = [""]
    resources  = ["secrets"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding_v1" "eso_reader" {
  metadata {
    name      = "eso-reader"
    namespace = kubernetes_namespace_v1.secret_store.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.eso_reader.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.eso_reader.metadata[0].name
    namespace = kubernetes_namespace_v1.secret_store.metadata[0].name
  }
}

# ESO validates the store by asking "what may I do?" (SelfSubjectRulesReview).
resource "kubernetes_cluster_role_v1" "eso_review" {
  metadata { name = "zdp-eso-selfreview" }
  rule {
    api_groups = ["authorization.k8s.io"]
    resources  = ["selfsubjectrulesreviews"]
    verbs      = ["create"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "eso_review" {
  metadata { name = "zdp-eso-selfreview" }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.eso_review.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.eso_reader.metadata[0].name
    namespace = kubernetes_namespace_v1.secret_store.metadata[0].name
  }
}
