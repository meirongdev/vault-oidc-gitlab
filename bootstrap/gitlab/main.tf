# Simulates "the organisation's GitLab": people, the authorization group tree
# Vault trusts (access/), the code collaboration group (acme/), the OIDC
# application, the acme/vault-config project with its guardrails, and two
# runners. In a real company this already exists and is owned by the GitLab admins.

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
  # require_two_factor_authentication and two_factor_grace_period = 0 are set
  # by gitlab-bootstrap.sh through the API: when Terraform creates this
  # resource, the provider leaves out attributes set to 0, and GitLab refuses
  # to require 2FA without two_factor_grace_period (HTTP 400 on a fresh
  # instance; this resource does not support import). make verify checks both.
  require_admin_two_factor_authentication = true
  # Admin Mode: an administrator's session is a regular user's until they
  # re-authenticate for admin actions; admin PATs need the admin_mode scope.
  admin_mode = true

  # A stolen session cookie is good for at most one working day: 8 hours from
  # sign-in, not extended by activity.
  session_expire_delay     = 480
  session_expire_from_init = true

  # Group paths are authorization subjects (access/vault/admins -> Vault
  # vault-admins). Only instance admins create top-level groups, so nobody can
  # recreate a deleted or renamed authorization group under the same path.
  can_create_group = false

  # Feed tokens (RSS, calendar) never expire and can read private activity.
  disable_feed_token = true
}

# ---------------------------------------------------------------- authorization groups
# access/ is the one place tools read authorization from (shared with Argo CD,
# which uses access/argocd/). Vault admits access/vault/* and maps each leaf to
# policies (vault-config/teams.tf). Rules (design doc, "统一授权组树"):
#  - membership is inherited DOWNWARDS and the OIDC "groups" claim includes
#    inherited groups, so access/ and access/vault/ have no human members and
#    people join leaf groups only;
#  - the claim does not carry the role, so members are Guests: nobody in an
#    authorization group can add anyone;
#  - Vault matches the path string: never rename, move or delete these groups.
# The formal Owner of access/ is a group access token (scripts/gitlab-bootstrap.sh);
# this Terraform manages members as an instance admin (Admin Mode).
resource "gitlab_group" "access" {
  name                    = "access"
  path                    = "access"
  description             = "Authorization groups only. Membership here is access to tools."
  visibility_level        = "private"
  request_access_enabled  = false
  project_creation_level  = "noone"
  subgroup_creation_level = "owner"
}

# GitLab needs an Owner on a top-level group, and whoever creates it through the
# API (root) becomes one. An Owner of access/ inherits every authorization group,
# Vault admin included, so the Owner is a dedicated account instead: blocked
# (no web sign-in, no tokens, no OIDC) with a random password nobody knows.
# GitLab does not count bot users (group access tokens) as Owners, so a token
# cannot take this role. Members are managed here by an instance admin (Admin
# Mode), which needs no membership. gitlab-bootstrap.sh then removes root.
resource "gitlab_user" "access_owner" {
  username              = "access-owner"
  name                  = "access/ owner (blocked, holds the Owner role only)"
  email                 = "access-owner@acme.example"
  force_random_password = true
  skip_confirmation     = true
  reset_password        = false
  state                 = "blocked"
  can_create_group      = false
  projects_limit        = 0
  note                  = "Owner of access/ so root can leave it. Never unblock: whoever signs in as this account gets every authorization group."
}

resource "gitlab_group_membership" "access_owner" {
  group_id     = gitlab_group.access.id
  user_id      = gitlab_user.access_owner.id
  access_level = "owner"
}

resource "gitlab_group" "access_vault" {
  name                    = "vault"
  path                    = "vault"
  description             = "Vault: bound_claims = access/vault/*"
  parent_id               = gitlab_group.access.id
  visibility_level        = "private"
  request_access_enabled  = false
  project_creation_level  = "noone"
  subgroup_creation_level = "owner"
}

resource "gitlab_group" "vault_role" {
  for_each = var.vault_roles

  name                    = each.key
  path                    = each.key
  description             = each.value
  parent_id               = gitlab_group.access_vault.id
  visibility_level        = "private"
  request_access_enabled  = false
  project_creation_level  = "noone"
  subgroup_creation_level = "owner"
}

# ---------------------------------------------------------------- code collaboration
# acme/ holds projects and code groups. It is never an authorization source:
# being in acme/* gives no access to Vault or Argo CD.
resource "gitlab_group" "acme" {
  name                    = "acme"
  path                    = "acme"
  visibility_level        = "private"
  request_access_enabled  = false
  project_creation_level  = "maintainer"
  subgroup_creation_level = "owner"
}

resource "gitlab_group" "code" {
  for_each = toset([for u in values(var.users) : u.code_group if u.code_group != null])

  name                   = each.key
  path                   = each.key
  description            = "Code collaboration only; not an authorization group"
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

# Authorization: leaf groups only, Guest (the lowest role; cannot manage members).
resource "gitlab_group_membership" "vault_role" {
  for_each = { for u, v in var.users : u => v if v.vault_role != null }

  group_id     = gitlab_group.vault_role[each.value.vault_role].id
  user_id      = gitlab_user.member[each.key].id
  access_level = "guest"
}

resource "gitlab_group_membership" "code" {
  for_each = { for u, v in var.users : u => v if v.code_group != null }

  group_id     = gitlab_group.code[each.value.code_group].id
  user_id      = gitlab_user.member[each.key].id
  access_level = "reporter"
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

# Who may propose (Developer) and who may merge and apply (Maintainer) is
# granted on the project itself, separately from Vault access: a Maintainer
# here cannot add anyone to an authorization group.
resource "gitlab_project_membership" "vault_config" {
  for_each = { for u, v in var.users : u => v if v.vault_config != null }

  project      = gitlab_project.vault_config.id
  user_id      = gitlab_user.member[each.key].id
  access_level = each.value.vault_config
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

# ---------------------------------------------------------------- runners
# Two runners in two namespaces (scripts/runner.sh). Branch and MR pipelines run
# code their author controls; jobs on protected branches hold the write role.
# They never share a runner, pods or caches.
resource "gitlab_user_runner" "kind" {
  runner_type  = "instance_type"
  description  = "kind cluster: branches and merge requests (namespace gitlab-runner)"
  untagged     = true
  tag_list     = ["kind"]
  locked       = false
  access_level = "not_protected"
}

# Picks up jobs of protected branches only (access_level), and only when they
# ask for it (tag): a job an MR author tags kind-protected is never run here.
resource "gitlab_user_runner" "kind_protected" {
  runner_type  = "instance_type"
  description  = "kind cluster: protected branches only (namespace gitlab-runner-protected)"
  untagged     = false
  tag_list     = ["kind-protected"]
  locked       = false
  access_level = "ref_protected"
}
