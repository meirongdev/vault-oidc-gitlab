# In CI the provider logs in with the job's GitLab id_token (JWT) — no static
# Vault token exists anywhere in GitLab. Locally (initial bootstrap or break
# glass) leave vault_jwt_role unset and export VAULT_TOKEN instead.
provider "vault" {
  address          = var.vault_url
  skip_child_token = true

  dynamic "auth_login_jwt" {
    for_each = var.vault_jwt_role == null ? [] : [var.vault_jwt_role]
    content {
      mount = "gitlab-ci"
      role  = auth_login_jwt.value
      jwt   = var.vault_ci_jwt
    }
  }
}
