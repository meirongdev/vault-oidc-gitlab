# Who gets what: GitLab authorization group (OIDC "groups" claim) -> Vault policies.
# Only the leaf groups under access/vault/ count; code groups under acme/ never
# do (design doc, "统一授权组树"). Onboarding and offboarding happen in GitLab;
# this file only changes when a team or its permissions change. Aliases match the
# group path as a string: renaming a GitLab group silently breaks the mapping.
locals {
  teams = {
    "access/vault/admins" = {
      name     = "vault-admins"
      policies = ["vault-operator"]
    }
    "access/vault/dba" = {
      name     = "dba"
      policies = ["dba"]
    }
    "access/vault/app-team" = {
      name     = "app-team"
      policies = ["app-developer"]
    }
  }
}

# Mount accessor of the oidc auth method (created in layer 0).
data "vault_auth_backend" "oidc" {
  path = "oidc"
}

resource "vault_identity_group" "team" {
  for_each = local.teams

  name     = each.value.name
  type     = "external"
  policies = each.value.policies
  metadata = {
    source       = "gitlab"
    gitlab_group = each.key
  }

  depends_on = [vault_policy.this]
}

resource "vault_identity_group_alias" "team" {
  for_each = local.teams

  name           = each.key
  mount_accessor = data.vault_auth_backend.oidc.accessor
  canonical_id   = vault_identity_group.team[each.key].id
}
