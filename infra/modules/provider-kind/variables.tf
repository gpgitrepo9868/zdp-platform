variable "name" {
  type    = string
  default = "zdp"
}

variable "region" {
  type        = string
  default     = "local-eu"
  description = "Pretend region label for the local cluster."
}

variable "jurisdiction" {
  type    = string
  default = "eu"
}

variable "workers" {
  type    = number
  default = 3
}

variable "node_image" {
  type    = string
  default = "kindest/node:v1.34.0"
}

variable "kubeconfig_path" {
  type    = string
  default = "~/.kube/config"
}

variable "cnpg_chart_version" {
  type    = string
  default = "0.29.2"
}
