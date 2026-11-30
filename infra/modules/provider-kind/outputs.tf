# ---- PROVIDER CONTRACT (same names as provider-aws) --------------------------
output "cluster_name" { value = kind_cluster.this.name }
output "kube_host" { value = kind_cluster.this.endpoint }
output "kube_context" { value = kind_cluster.this.context_name }
output "kubeconfig_path" { value = pathexpand(var.kubeconfig_path) }
output "region" { value = var.region }
output "jurisdiction" { value = var.jurisdiction }
output "storage_class" { value = "standard" } # kind's local-path provisioner

output "secret_store" {
  value = { kind = "kubernetes", namespace = "zdp-secrets", service_account = "eso-reader" }
}

output "autoscaler" {
  value = { kind = "none" } # fixed node count locally
}

# Credentials for the root module's helm/kubernetes provider blocks.
output "kube_client_certificate" {
  value     = kind_cluster.this.client_certificate
  sensitive = true
}
output "kube_client_key" {
  value     = kind_cluster.this.client_key
  sensitive = true
}
output "kube_ca_pem" {
  value     = kind_cluster.this.cluster_ca_certificate
  sensitive = true
}
