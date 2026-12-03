# Simulates "the organisation's GitLab": people, groups, the OIDC application
# Vault trusts, the acme/vault-config project with its guardrails, and a runner.
# In a real company this already exists and is owned by the GitLab admins.

terraform {
  required_version = ">= 1.11.0"
  required_providers {
    gitlab = { source = "gitlabhq/gitlab", version = "19.6.0" }
  }
  # Local state, kept with the other bootstrap secrets (it contains the
  # demo users' initial passwords and the OIDC client secret).
  backend "local" {
    path = "../../.secrets/tfstate/gitlab-bootstrap.tfstate"
  }
}

provider "gitlab" {
  base_url = "${var.gitlab_url}/api/v4/"
  token    = var.gitlab_token
}

# ---------------------------------------------------------------- instance hardening
resource "gitlab_application_settings" "this" {
  signup_enabled               = false
  default_project_visibility   = "private"
  default_group_visibility     = "private"
  default_snippet_visibility   = "private"
  restricted_visibility_levels = ["public"]
  usage_ping_enabled           = false

  # Everyone signs in with a second factor, immediately (no grace period).
  # scripts/gitlab-bootstrap.sh enrolls the demo users and root with TOTP.
  # Personal access tokens, CI job tokens and session cookies do not ask for it.
  require_two_factor_authentication       = true
  two_factor_grace_period                 = 0
  require_admin_two_factor_authentication = true
  # Admin Mode: an administrator's session is a regular user's until they
  # re-authenticate for admin actions; admin PATs need the admin_mode scope.
  admin_mode = true
}

# ---------------------------------------------------------------- groups
# Vault maps these group paths (the OIDC "groups" claim) to policies.
# Membership is inherited DOWNWARDS, so people go into the leaf groups only.
resource "gitlab_group" "acme" {
  name                    = "acme"
  path                    = "acme"
  visibility_level        = "private"
  request_access_enabled  = false
  project_creation_level  = "maintainer"
  subgroup_creation_level = "owner"
}

resource "gitlab_group" "team" {
  for_each = var.teams

  name                   = each.key
  path                   = each.key
  description            = each.value
  parent_id              = gitlab_group.acme.id
  visibility_level       = "private"
  request_access_enabled = false
}

# ---------------------------------------------------------------- people
resource "gitlab_user" "member" {
  for_each = var.users

  username          = each.key
  name              = each.value.name
  email             = "${each.key}@acme.example"
  password          = var.user_passwords[each.key]
  skip_confirmation = true
  reset_password    = false
  can_create_group  = false
  projects_limit    = 5
}

# A group share caps access at the member's own role in the shared group, so
# vault-admins must be Maintainers here to get Maintainer (= merge + apply) on
# acme/vault-config. Trade-off: they can also add members to vault-admins;
# membership is owned by this Terraform, so such drift shows up in `plan`
# (in production: IdP group sync, see design doc).
resource "gitlab_group_membership" "member" {
  for_each = { for u, v in var.users : u => v if v.team != null }

  group_id     = gitlab_group.team[each.value.team].id
  user_id      = gitlab_user.member[each.key].id
  access_level = each.value.team == "vault-admins" ? "maintainer" : "developer"
}

# ---------------------------------------------------------------- OIDC application for Vault
# Confidential client, minimum scopes (no API access). Marked "trusted" by
# scripts/gitlab-bootstrap.sh so users are not asked for consent.
resource "gitlab_application" "vault" {
  name         = "HashiCorp Vault"
  confidential = true
  scopes       = ["openid", "profile", "email"]
  redirect_url = join("\n", [
    "${var.vault_url}/ui/vault/auth/oidc/oidc/callback", # Vault UI
    "http://localhost:8250/oidc/callback",               # vault login -method=oidc
  ])
}

# ---------------------------------------------------------------- acme/vault-config
resource "gitlab_project" "vault_config" {
  name                   = "vault-config"
  namespace_id           = gitlab_group.acme.id
  description            = "Vault access configuration (Terraform). Changes via merge request only."
  visibility_level       = "private"
  initialize_with_readme = false
  auto_devops_enabled    = false
  shared_runners_enabled = true

  # Review guardrails
  only_allow_merge_if_pipeline_succeeds            = true
  only_allow_merge_if_all_discussions_are_resolved = true
  remove_source_branch_after_merge                 = true
  squash_option                                    = "default_on"

  # Pipeline guardrails
  ci_pipeline_variables_minimum_override_role = "no_one_allowed" # no ad-hoc TF_VAR_* injection
  ci_forward_deployment_enabled               = false            # outdated apply jobs cannot run
  public_jobs                                 = false
}

# vault-admins review and merge; everyone else may propose changes.
resource "gitlab_project_share_group" "admins" {
  project      = gitlab_project.vault_config.id
  group_id     = gitlab_group.team["vault-admins"].id
  group_access = "maintainer"
}

resource "gitlab_project_share_group" "contributors" {
  for_each = toset([for t in keys(var.teams) : t if t != "vault-admins"])

  project      = gitlab_project.vault_config.id
  group_id     = gitlab_group.team[each.key].id
  group_access = "developer"
}

# Enabled after the initial commit has been pushed (scripts/vault-bootstrap.sh).
resource "gitlab_branch_protection" "main" {
  count = var.protect_main ? 1 : 0

  project            = gitlab_project.vault_config.id
  branch             = "main"
  push_access_level  = "no one"
  merge_access_level = "maintainer"
  allow_force_push   = false
}

# Non-secret configuration for the pipeline.
resource "gitlab_project_variable" "oidc_client_id" {
  project   = gitlab_project.vault_config.id
  key       = "TF_VAR_gitlab_oidc_client_id"
  value     = gitlab_application.vault.application_id
  protected = false
  masked    = false
}

# ---------------------------------------------------------------- runner
resource "gitlab_user_runner" "kind" {
  runner_type = "instance_type"
  description = "kind cluster (kubernetes executor)"
  untagged    = true
  tag_list    = ["kind"]
  locked      = false
}
