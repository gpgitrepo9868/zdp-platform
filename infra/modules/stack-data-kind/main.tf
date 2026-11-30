# -----------------------------------------------------------------------------
# Per-stack data services, local flavour: a CloudNativePG Postgres cluster and
# a Redis (AOF-persisted) in the stack's namespace, plus the runtime secret
# written to the local secret store. Same output contract as stack-data-aws:
# secret "zdp-<stack>-runtime" with DATABASE_URL / REDIS_ADDR / REDIS_PASSWORD.
# -----------------------------------------------------------------------------
locals {
  ns = "zdp-${var.stack}"
}

resource "terraform_data" "residency_guard" {
  lifecycle {
    precondition {
      condition     = var.residency == "any" || var.residency == var.cluster_jurisdiction
      error_message = "Stack ${var.stack} requires ${var.residency} residency but this cluster is in ${var.cluster_jurisdiction}."
    }
  }
}

resource "random_password" "db" {
  length  = 24
  special = false
}

resource "random_password" "redis" {
  length  = 24
  special = false
}

resource "kubernetes_namespace_v1" "stack" {
  depends_on = [terraform_data.residency_guard]
  metadata {
    name = local.ns
    labels = {
      "zdp.io/stack"         = var.stack
      "zdp.io/verify-images" = "true"
      "zdp.io/residency"     = var.residency
    }
  }
  lifecycle {
    # Argo CD manages extra namespace metadata; don't fight it.
    ignore_changes = [metadata[0].annotations, metadata[0].labels]
  }
}

resource "helm_release" "data" {
  name      = "data"
  namespace = kubernetes_namespace_v1.stack.metadata[0].name
  chart     = "${path.module}/chart"
  # no --wait: kind's local-path StorageClass binds PVCs only when a pod uses
  # them (WaitForFirstConsumer), so the backups PVC stays Pending until the
  # first pre-deploy backup runs. Apps retry until Postgres/Redis are ready.
  wait    = false
  timeout = 600
  values = [yamlencode({
    postgres = {
      instances    = var.dedicated ? 2 : 1 # dedicated: primary + sync-capable replica
      storage      = var.pg_storage
      storageClass = var.storage_class
      password     = random_password.db.result
    }
    redis = {
      password     = random_password.redis.result
      storage      = "1Gi"
      storageClass = var.storage_class
    }
  })]
}

resource "kubernetes_secret_v1" "runtime" {
  metadata {
    name      = "zdp-${var.stack}-runtime"
    namespace = var.secret_store_namespace
    labels    = { "zdp.io/stack" = var.stack }
  }
  data = {
    DATABASE_URL   = "postgres://app:${random_password.db.result}@pg-rw.${local.ns}.svc:5432/app?sslmode=require"
    REDIS_ADDR     = "redis.${local.ns}.svc:6379"
    REDIS_PASSWORD = random_password.redis.result
    REDIS_TLS      = "false"
  }
}
