# ---- provider contract inputs --------------------------------------------------
variable "cluster_name" { type = string }
variable "region" { type = string }
variable "jurisdiction" { type = string }
variable "storage_class" { type = string }

variable "secret_store" {
  type        = map(string)
  description = "From the provider layer: {kind=aws,region=...} or {kind=kubernetes,namespace=...,service_account=...}."
}

variable "autoscaler" {
  type    = map(string)
  default = { kind = "none" }
}

# ---- GitOps / supply chain ----------------------------------------------------
variable "gitops_repo_url" {
  type        = string
  description = "HTTPS URL of this repository (Argo CD pulls deploy/ from here)."
}

variable "gitops_revision" {
  type    = string
  default = "main"
}

variable "github_owner" { type = string }

variable "github_repo" {
  type    = string
  default = "zdp-platform"
}

variable "enable_kyverno" {
  type    = bool
  default = true
}

variable "kyverno_enforce" {
  type        = bool
  default     = true
  description = "Enforce = reject unsigned images; false = Audit (report only)."
}

variable "prometheus_retention" {
  type    = string
  default = "3d"
}

variable "versions" {
  type = map(string)
  default = {
    metrics_server     = "3.14.0"
    envoy_gateway      = "v1.10.0"
    kube_prometheus    = "94.2.2"
    keda               = "2.21.1"
    argo_rollouts      = "2.43.12"
    gatewayapi_plugin  = "v0.18.0"
    external_secrets   = "2.15.0"
    kyverno            = "3.9.2"
    cluster_autoscaler = "9.60.1"
    argocd             = "10.20.0"
  }
}
