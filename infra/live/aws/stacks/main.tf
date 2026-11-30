# Layer 3a (per-stack data) for AWS: RDS + ElastiCache + Secrets Manager per
# stack whose stack.yaml targets this cluster.
terraform {
  required_version = ">= 1.10"
  backend "s3" {
    key          = "aws/eu1/stacks.tfstate"
    use_lockfile = true
    encrypt      = true
  }
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 6.0" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

variable "state_bucket" { type = string }
variable "region" {
  type    = string
  default = "eu-central-1"
}

data "terraform_remote_state" "cluster" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "aws/eu1/cluster.tfstate"
    region = var.region
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = { project = "zdp", layer = "stacks", managed-by = "terraform" } }
}

locals {
  c          = data.terraform_remote_state.cluster.outputs
  stacks_dir = "${path.root}/../../../../deploy/stacks"
  all_stacks = { for f in fileset(local.stacks_dir, "*/stack.yaml") :
  dirname(f) => yamldecode(file("${local.stacks_dir}/${f}")) }
  stacks = { for k, s in local.all_stacks : k => s if s.cluster == local.c.cluster_name }
}

module "data" {
  source    = "../../../modules/stack-data-aws"
  for_each  = local.stacks
  stack     = each.value.name
  residency = each.value.residency
  dedicated = each.value.tier == "dedicated"
  # production: multi_az for every prod stack; demo default comes from stack.yaml
  multi_az                 = try(each.value.data.multiAz, false)
  db_instance_class        = try(each.value.data.dbInstanceClass, "db.t4g.micro")
  cache_node_type          = try(each.value.data.cacheNodeType, "cache.t4g.micro")
  database_subnet_group    = local.c.database_subnet_group
  elasticache_subnet_group = local.c.elasticache_subnet_group
  data_security_group_id   = local.c.data_security_group_id
}

output "stacks" { value = { for k, m in module.data : k => { secret = m.runtime_secret, db = m.db_identifier } } }
