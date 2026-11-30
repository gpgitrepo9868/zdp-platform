variable "stack" { type = string }

variable "residency" {
  type    = string
  default = "any"
}

variable "dedicated" {
  type    = bool
  default = false
}

variable "multi_az" {
  type    = bool
  default = false
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro" # free-plan friendly; production sizing in docs/CAPACITY.md
}

variable "cache_node_type" {
  type    = string
  default = "cache.t4g.micro"
}

variable "backup_retention_days" {
  type        = number
  default     = 1
  description = "Free-plan accounts may cap this; production uses 7-35 days."
}

variable "deletion_protection" {
  type    = bool
  default = false
}

variable "database_subnet_group" { type = string }
variable "elasticache_subnet_group" { type = string }
variable "data_security_group_id" { type = string }

variable "tags" {
  type    = map(string)
  default = {}
}
