# Layer 0 — Vault "trust anchors".
#
# Everything here decides WHO can authenticate and WHAT is audited, or holds a
# root-level credential. The pipeline's token cannot change it directly, so this
# layer is applied once at bootstrap with the initial root token and afterwards
# only through `make break-glass` (a quorum of unseal-key holders). This is not
# a full boundary: the layer-1 apply role can write other policies and bind them
# to identities, i.e. escalate indirectly (design doc, "威胁模型与安全加固").
#
# Day-2 access management (policies, roles, group mappings, TTLs) lives in
# ../../vault-config and is changed through merge requests + CI.

terraform {
  required_version = ">= 1.11.0"
  required_providers {
    vault = { source = "hashicorp/vault", version = "5.14.0" }
  }
  # No secrets end up in this state: the OIDC client secret and the MySQL
  # password are write-only arguments fed from ephemeral variables; the other
  # stores' bootstrap passwords never pass through Terraform (datastores.tf).
  backend "local" {
    path = "../../.secrets/tfstate/vault-bootstrap.tfstate"
  }
}

# Token comes from VAULT_TOKEN (initial root token, or a break-glass root token).
provider "vault" {
  address          = var.vault_url
  skip_child_token = true
}

# ---------------------------------------------------------------- audit
# Every request and response, HMAC'd. stdout => `kubectl logs vault-0`.
resource "vault_audit" "stdout" {
  type        = "file"
  path        = "stdout"
  description = "Audit log to container stdout (ship to a SIEM in production)"
  options = {
    file_path = "stdout"
  }
}

# ---------------------------------------------------------------- auth: humans
resource "vault_jwt_auth_backend" "oidc" {
  path               = "oidc"
  type               = "oidc"
  description        = "People: sign in with GitLab"
  oidc_discovery_url = var.gitlab_url
  bound_issuer       = var.gitlab_url
  oidc_client_id     = var.gitlab_oidc_client_id

  oidc_client_secret_wo         = var.gitlab_oidc_client_secret
  oidc_client_secret_wo_version = var.gitlab_oidc_client_secret_version

  default_role = "gitlab" # defined in vault-config (layer 1)

  tune {
    listing_visibility = "unauth"
    default_lease_ttl  = "1h"
    max_lease_ttl      = "8h"
    token_type         = "default-service"
  }
}

# ---------------------------------------------------------------- auth: pipelines
resource "vault_jwt_auth_backend" "gitlab_ci" {
  path               = "gitlab-ci"
  type               = "jwt"
  description        = "Pipelines: GitLab CI id_tokens"
  oidc_discovery_url = var.gitlab_url
  bound_issuer       = var.gitlab_url
}

# ---------------------------------------------------------------- auth: workloads
resource "vault_auth_backend" "kubernetes" {
  type        = "kubernetes"
  path        = "kubernetes"
  description = "Workloads: Kubernetes service accounts"
}

# Vault runs in the same cluster: it uses its own service-account token and CA
# for TokenReview, so no long-lived reviewer JWT is stored in Vault.
resource "vault_kubernetes_auth_backend_config" "this" {
  backend         = vault_auth_backend.kubernetes.path
  kubernetes_host = "https://kubernetes.default.svc:443"
}

# ---------------------------------------------------------------- secrets engines
resource "vault_mount" "kv" {
  path        = "kv"
  type        = "kv"
  options     = { version = "2" }
  description = "Static secrets. Values are managed in Vault, never in Git or Terraform state."
}

resource "vault_mount" "database" {
  path                      = "database"
  type                      = "database"
  description               = "Dynamic credentials: MySQL, Redis, Couchbase, ClickHouse"
  default_lease_ttl_seconds = 3600
  max_lease_ttl_seconds     = 86400
}

resource "vault_database_secret_backend_connection" "mysql" {
  backend = vault_mount.database.path
  name    = "mysql"
  # Roles are defined in layer 1 (reviewed MRs). Their blast radius is capped by
  # the MySQL grants of the "vault" account: CREATE USER + ALL ON demo.* only.
  allowed_roles     = ["*"]
  verify_connection = true

  mysql {
    connection_url          = "{{username}}:{{password}}@tcp(${var.mysql_address})/"
    username                = "vault"
    password_wo             = var.mysql_vault_password
    password_wo_version     = var.mysql_vault_password_version
    max_open_connections    = 4
    max_connection_lifetime = 300
  }
}

# Immediately rotate the bootstrap password: from here on only Vault knows it.
resource "vault_generic_endpoint" "mysql_rotate_root" {
  path           = "${vault_mount.database.path}/rotate-root/${vault_database_secret_backend_connection.mysql.name}"
  data_json      = "{}"
  disable_read   = true
  disable_delete = true

  lifecycle {
    replace_triggered_by = [vault_database_secret_backend_connection.mysql]
  }
}
