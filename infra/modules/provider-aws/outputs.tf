# ---- PROVIDER CONTRACT -------------------------------------------------------
# provider-kind exposes the same names. The platform layer only consumes these.
output "cluster_name" { value = module.eks.cluster_name }
output "kube_host" { value = module.eks.cluster_endpoint }
output "kube_ca" { value = module.eks.cluster_certificate_authority_data } # base64
output "region" { value = var.region }
output "jurisdiction" { value = var.jurisdiction }
output "storage_class" { value = "gp2" } # EKS default; gp3 class is a roadmap item

output "secret_store" {
  description = "How External Secrets Operator reaches the secret store."
  value       = { kind = "aws", region = var.region }
}

output "autoscaler" {
  value = { kind = "cluster-autoscaler", cluster_name = module.eks.cluster_name, region = var.region }
}

# ---- AWS-specific, consumed by stack-data-aws -----------------------------------
output "vpc_id" { value = module.vpc.vpc_id }
output "database_subnet_group" { value = module.vpc.database_subnet_group_name }
output "elasticache_subnet_group" { value = module.vpc.elasticache_subnet_group_name }
output "data_security_group_id" { value = aws_security_group.data.id }
