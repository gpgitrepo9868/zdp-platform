variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "github_owner" {
  type        = string
  description = "GitHub user or org that owns the repository."
}

variable "github_repo" {
  type    = string
  default = "zdp-platform"
}

variable "allow_destroy_state" {
  type        = bool
  default     = true
  description = "Let terraform destroy the state bucket even if it has objects (demo accounts only)."
}

variable "budget_usd" {
  type    = number
  default = 30
}

variable "budget_email" {
  type        = string
  default     = ""
  description = "If set, an AWS Budget alert is sent here at 80% of forecast spend."
}
