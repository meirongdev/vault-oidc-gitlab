# CI identities for acme/vault-config live in layer 0 on purpose: a merged MR
# cannot widen the pipeline's own bound claims or policies.

locals {
  ci_claim_mappings = {
    user_login   = "user_login"
    project_path = "project_path"
    ref          = "ref"
    pipeline_id  = "pipeline_id"
    job_id       = "job_id"
  }
}

resource "vault_policy" "vault_config_plan" {
  name   = "vault-config-plan"
  policy = file("${path.module}/policies/vault-config-plan.hcl")
}

resource "vault_policy" "vault_config_apply" {
  name   = "vault-config-apply"
  policy = file("${path.module}/policies/vault-config-apply.hcl")
}

# Any branch / MR pipeline of acme/vault-config: read-only, for `terraform plan`.
# MR pipelines run code the MR author controls, so they never get write access.
resource "vault_jwt_auth_backend_role" "vault_config_plan" {
  backend         = vault_jwt_auth_backend.gitlab_ci.path
  role_name       = "vault-config-plan"
  role_type       = "jwt"
  user_claim      = "user_login"
  bound_audiences = [var.vault_url]
  bound_claims = {
    project_path = var.vault_config_project
  }
  claim_mappings    = local.ci_claim_mappings
  token_policies    = [vault_policy.vault_config_plan.name]
  token_bound_cidrs = var.ci_runner_cidrs
  token_ttl         = 600
  token_max_ttl     = 900
  token_type        = "batch"
}

# Only pipelines on the protected main branch may change Vault.
resource "vault_jwt_auth_backend_role" "vault_config_apply" {
  backend         = vault_jwt_auth_backend.gitlab_ci.path
  role_name       = "vault-config-apply"
  role_type       = "jwt"
  user_claim      = "user_login"
  bound_audiences = [var.vault_url]
  bound_claims = {
    project_path  = var.vault_config_project
    ref           = "main"
    ref_type      = "branch"
    ref_protected = "true"
  }
  claim_mappings    = local.ci_claim_mappings
  token_policies    = [vault_policy.vault_config_apply.name]
  token_bound_cidrs = var.ci_runner_cidrs
  token_ttl         = 900
  token_max_ttl     = 1800
  token_type        = "batch"
}
