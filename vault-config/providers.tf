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

# mTLS with a certificate issued by Vault for this run only (kafka.tf).
provider "kafka" {
  bootstrap_servers = var.kafka_bootstrap_servers
  tls_enabled       = true
  skip_tls_verify   = false
  ca_cert           = ephemeral.vault_generic_endpoint.kafka_ci_cert.write_data["issuing_ca"]
  client_cert       = ephemeral.vault_generic_endpoint.kafka_ci_cert.write_data["certificate"]
  client_key        = ephemeral.vault_generic_endpoint.kafka_ci_cert.write_data["private_key"]
}
