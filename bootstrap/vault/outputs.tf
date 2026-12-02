output "oidc_accessor" {
  value = vault_jwt_auth_backend.oidc.accessor
}

output "mounts" {
  value = {
    oidc       = vault_jwt_auth_backend.oidc.path
    gitlab_ci  = vault_jwt_auth_backend.gitlab_ci.path
    kubernetes = vault_auth_backend.kubernetes.path
    kv         = vault_mount.kv.path
    database   = vault_mount.database.path
  }
}
