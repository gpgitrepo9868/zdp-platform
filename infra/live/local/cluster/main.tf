# Layer 1 (provider) for the local target. State: ~/.zdp/state/local-cluster.tfstate
#   make local-cluster
terraform {
  required_version = ">= 1.10"
  backend "local" {} # path supplied with -backend-config (see Makefile)
  required_providers {
    kind       = { source = "tehcyx/kind", version = "~> 0.13" }
    helm       = { source = "hashicorp/helm", version = "~> 3.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.0" }
  }
}

variable "cluster_name" {
  type    = string
  default = "zdp-local"
}

variable "workers" {
  type    = number
  default = 3
}

module "provider" {
  source       = "../../../modules/provider-kind"
  name         = var.cluster_name
  workers      = var.workers
  region       = "local-eu"
  jurisdiction = "eu"
}

provider "kind" {}

provider "helm" {
  kubernetes = {
    host                   = module.provider.kube_host
    client_certificate     = module.provider.kube_client_certificate
    client_key             = module.provider.kube_client_key
    cluster_ca_certificate = module.provider.kube_ca_pem
  }
}

provider "kubernetes" {
  host                   = module.provider.kube_host
  client_certificate     = module.provider.kube_client_certificate
  client_key             = module.provider.kube_client_key
  cluster_ca_certificate = module.provider.kube_ca_pem
}

output "cluster_name" { value = module.provider.cluster_name }
output "kube_context" { value = module.provider.kube_context }
output "kubeconfig_path" { value = module.provider.kubeconfig_path }
output "region" { value = module.provider.region }
output "jurisdiction" { value = module.provider.jurisdiction }
output "storage_class" { value = module.provider.storage_class }
output "secret_store" { value = module.provider.secret_store }
output "autoscaler" { value = module.provider.autoscaler }
