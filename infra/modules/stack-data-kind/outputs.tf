output "runtime_secret" { value = kubernetes_secret_v1.runtime.metadata[0].name }
output "namespace" { value = kubernetes_namespace_v1.stack.metadata[0].name }
