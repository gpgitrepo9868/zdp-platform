variable "stack" { type = string }

variable "dedicated" {
  type    = bool
  default = false
}

variable "residency" {
  type    = string
  default = "any"
}

variable "storage_class" {
  type    = string
  default = "standard"
}

variable "pg_storage" {
  type    = string
  default = "2Gi"
}

variable "secret_store_namespace" {
  type    = string
  default = "zdp-secrets"
}

variable "cluster_jurisdiction" {
  type        = string
  description = "Jurisdiction of the cluster (from the provider contract)."
}
