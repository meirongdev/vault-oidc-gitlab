# ---------------------------------------------------------------- people (GitLab OIDC)
resource "vault_jwt_auth_backend_role" "gitlab" {
  backend   = "oidc"
  role_name = "gitlab"
  role_type = "oidc"

  # sub = immutable GitLab user id (usernames can be renamed); the readable
  # username/email are copied into alias metadata and show up in audit logs.
  user_claim = "sub"
  claim_mappings = {
    preferred_username = "username"
    email              = "email"
    name               = "name"
  }

  # "groups" comes from GitLab's userinfo endpoint: full paths, including
  # groups inherited from an ancestor (e.g. access/vault/dba).
  groups_claim = "groups"
  oidc_scopes  = ["openid", "profile", "email"]

  # Only members of a Vault authorization group may sign in at all; people in
  # code groups (acme/*) or in other tools' groups (access/argocd/*) may not.
  bound_claims_type = "glob"
  bound_claims = {
    groups = "access/vault/*"
  }

  allowed_redirect_uris = [
    "${var.vault_url}/ui/vault/auth/oidc/oidc/callback",
    "http://localhost:8250/oidc/callback",
  ]

  token_policies = ["default"] # everything else comes from group membership
  token_ttl      = 3600
  token_max_ttl  = 28800
}

# ---------------------------------------------------------------- workloads (Kubernetes)
resource "vault_kubernetes_auth_backend_role" "demo_app" {
  backend   = "kubernetes"
  role_name = "demo-app"

  bound_service_account_names      = ["demo-app"]
  bound_service_account_namespaces = ["demo-app"]
  # Only projected tokens minted for Vault are accepted, not the pod's API token.
  audience = "vault"

  token_policies = [vault_policy.this["demo-app"].name]
  token_ttl      = 3600
  token_max_ttl  = 14400
}
