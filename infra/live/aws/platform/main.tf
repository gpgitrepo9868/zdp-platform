# Layer 2 (platform) for AWS. Same module as the local target.
terraform {
  required_version = ">= 1.10"
  backend "s3" {
    key          = "aws/eu1/platform.tfstate"
    use_lockfile = true
    encrypt      = true
  }
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 6.0" }
    helm   = { source = "hashicorp/helm", version = "~> 3.0" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

variable "state_bucket" { type = string }
variable "region" {
  type    = string
  default = "eu-central-1"
}
variable "github_owner" { type = string }
variable "github_repo" {
  type    = string
  default = "zdp-platform"
}

data "terraform_remote_state" "cluster" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "aws/eu1/cluster.tfstate"
    region = var.region
  }
}

locals { c = data.terraform_remote_state.cluster.outputs }

provider "aws" { region = var.region }

provider "helm" {
  kubernetes = {
    host                   = local.c.kube_host
    cluster_ca_certificate = base64decode(local.c.kube_ca)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", local.c.cluster_name, "--region", var.region]
    }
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
}

output "grafana_admin_password" {
  value     = module.platform.grafana_admin_password
  sensitive = true
}
