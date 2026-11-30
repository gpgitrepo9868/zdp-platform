output "grafana_admin_password" {
  value     = random_password.grafana.result
  sensitive = true
}

output "prometheus_url_in_cluster" {
  value = "http://kps-prometheus.monitoring.svc:9090"
}
