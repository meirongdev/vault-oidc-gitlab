terraform {
  required_version = ">= 1.11.0"

  required_providers {
    vault = { source = "hashicorp/vault", version = "5.14.0" }
    kafka = { source = "Mongey/kafka", version = "0.13.2" }
  }

  # GitLab-managed Terraform state (locking + versioning). Configured through
  # TF_HTTP_* environment variables, see .gitlab-ci.yml.
  backend "http" {}
}
