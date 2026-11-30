# Layer 3a (per-stack data) for the local target. One module instance per
# deploy/stacks/*/stack.yaml whose `cluster` is this cluster. Adding a tenant =
# adding a stack.yaml in a reviewed PR; CI (stacks-apply.yml) applies this layer.
terraform {
  required_version = ">= 1.10"
  backend "local" {}
  required_providers {
    helm       = { source = "hashicorp/helm", version = "~> 3.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.0" }
    random     = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

variable "state_dir" {
  type    = string
  default = "~/.zdp/state"
}

data "terraform_remote_state" "cluster" {
  backend = "local"
  config  = { path = pathexpand("${var.state_dir}/local-cluster.tfstate") }
}

locals {
  c          = data.terraform_remote_state.cluster.outputs
  stacks_dir = "${path.root}/../../../../deploy/stacks"
  all_stacks = { for f in fileset(local.stacks_dir, "*/stack.yaml") :
  dirname(f) => yamldecode(file("${local.stacks_dir}/${f}")) }
  stacks = { for k, s in local.all_stacks : k => s if s.cluster == local.c.cluster_name }
}

provider "helm" {
  kubernetes = {
    config_path    = local.c.kubeconfig_path
    config_context = local.c.kube_context
  }
}

provider "kubernetes" {
  config_path    = local.c.kubeconfig_path
  config_context = local.c.kube_context
}

module "data" {
  source        = "../../../modules/stack-data-kind"
  for_each      = local.stacks
  stack         = each.value.name
  dedicated     = each.value.tier == "dedicated"
  residency     = each.value.residency
  storage_class = local.c.storage_class

  cluster_jurisdiction = local.c.jurisdiction
}

output "stacks" { value = keys(local.stacks) }
