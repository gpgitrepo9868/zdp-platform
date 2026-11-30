variable "name" {
  type        = string
  description = "Cluster name; also used as a prefix for every resource."
}

variable "region" {
  type = string
}

variable "jurisdiction" {
  type        = string
  description = "Data-residency jurisdiction this cluster belongs to (eu, us, ...)."
  validation {
    condition     = contains(["eu", "us", "apac"], var.jurisdiction)
    error_message = "jurisdiction must be eu, us or apac."
  }
}

variable "kubernetes_version" {
  type    = string
  default = "1.34"
}

variable "vpc_cidr" {
  type    = string
  default = "10.40.0.0/16"
}

variable "az_count" {
  type    = number
  default = 3
}

variable "single_nat_gateway" {
  type    = bool
  default = true
}

variable "api_allowed_cidrs" {
  type        = list(string)
  default     = ["0.0.0.0/0"]
  description = "CIDRs allowed to reach the public EKS API endpoint. Narrow this to your IP."
}

variable "node_instance_types" {
  type    = list(string)
  default = ["m7i-flex.large"]
}

variable "node_capacity_type" {
  type    = string
  default = "ON_DEMAND"
}

variable "node_min" {
  type    = number
  default = 2
}

variable "node_max" {
  type    = number
  default = 5
}

variable "node_desired" {
  type    = number
  default = 2
}

variable "tags" {
  type    = map(string)
  default = {}
}
