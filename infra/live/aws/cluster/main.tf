# Layer 1 (provider) for AWS, EU region. Remote state in S3 (created by bootstrap).
#   make aws-cluster   (terraform init -backend-config=../backend.hcl && apply)
terraform {
  required_version = ">= 1.10"
  backend "s3" {
    key          = "aws/eu1/cluster.tfstate"
    use_lockfile = true # S3-native state locking, no DynamoDB table needed
    encrypt      = true
  }
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

variable "region" {
  type    = string
  default = "eu-central-1"
}
variable "cluster_name" {
  type    = string
  default = "zdp-eu1"
}
variable "api_allowed_cidrs" {
  type    = list(string)
  default = ["0.0.0.0/0"]
}

provider "aws" {
  region = var.region
  default_tags { tags = { project = "zdp", layer = "provider", managed-by = "terraform" } }
}

module "provider" {
  source            = "../../../modules/provider-aws"
  name              = var.cluster_name
  region            = var.region
  jurisdiction      = "eu"
  api_allowed_cidrs = var.api_allowed_cidrs
}

output "cluster_name" { value = module.provider.cluster_name }
output "kube_host" { value = module.provider.kube_host }
output "kube_ca" { value = module.provider.kube_ca }
output "region" { value = module.provider.region }
output "jurisdiction" { value = module.provider.jurisdiction }
output "storage_class" { value = module.provider.storage_class }
output "secret_store" { value = module.provider.secret_store }
output "autoscaler" { value = module.provider.autoscaler }
output "database_subnet_group" { value = module.provider.database_subnet_group }
output "elasticache_subnet_group" { value = module.provider.elasticache_subnet_group }
output "data_security_group_id" { value = module.provider.data_security_group_id }
