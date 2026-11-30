# Layer 2 (platform) for the local target. Reads layer 1 outputs from its state.
#   make local-platform GITHUB_OWNER=<you>
terraform {
  required_version = ">= 1.10"
  backend "local" {}
  required_providers {
    helm   = { source = "hashicorp/helm", version = "~> 3.0" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

variable "state_dir" {
  type    = string
  default = "~/.zdp/state"
}
variable "github_owner" { type = string }
variable "github_repo" {
  type    = string
  default = "zdp-platform"
}
variable "kyverno_enforce" {
  type    = bool
  default = true
}

data "terraform_remote_state" "cluster" {
  backend = "local"
  config  = { path = pathexpand("${var.state_dir}/local-cluster.tfstate") }
}

locals { c = data.terraform_remote_state.cluster.outputs }

provider "helm" {
  kubernetes = {
    config_path    = local.c.kubeconfig_path
    config_context = local.c.kube_context
  }
}

module "platform" {
  source          = "../../../modules/platform"
  cluster_name    = local.c.cluster_name
  region          = local.c.region
  jurisdiction    = local.c.jurisdiction
  storage_class   = local.c.storage_class
  secret_store    = local.c.secret_store
  autoscaler      = local.c.autoscaler
  gitops_repo_url = "https://github.com/${var.github_owner}/${var.github_repo}.git"
  github_owner    = var.github_owner
  github_repo     = var.github_repo
  kyverno_enforce = var.kyverno_enforce
}

output "grafana_admin_password" {
  value     = module.platform.grafana_admin_password
  sensitive = true
}
