terraform {
  required_version = ">= 1.10"
  required_providers {
    kind       = { source = "tehcyx/kind", version = "~> 0.13" }
    helm       = { source = "hashicorp/helm", version = "~> 3.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.0" }
  }
}
