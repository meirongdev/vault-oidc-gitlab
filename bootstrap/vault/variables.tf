variable "vault_url" {
  type    = string
  default = "http://vault.127.0.0.1.nip.io:8200"
}

variable "gitlab_url" {
  description = "GitLab external URL = OIDC issuer for both humans and CI id_tokens"
  type        = string
  default     = "http://gitlab.127.0.0.1.nip.io:8929"
}

variable "vault_config_project" {
  description = "GitLab project whose pipelines may configure Vault"
  type        = string
  default     = "acme/vault-config"
}

variable "gitlab_oidc_client_id" {
  type = string
}

# Write-only + ephemeral: sent to Vault, never stored in plan or state.
# NOTE: Vault rewrites the whole OIDC config on every write, so any re-apply of
# the oidc backend must supply the secret again (scripts/vault-bootstrap.sh does).
variable "gitlab_oidc_client_secret" {
  type      = string
  sensitive = true
  ephemeral = true
  default   = null
}

variable "gitlab_oidc_client_secret_version" {
  description = "Bump to push a rotated client secret"
  type        = number
  default     = 1
}

variable "mysql_address" {
  type    = string
  default = "mysql.mysql.svc.cluster.local:3306"
}

# Only needed for the very first apply; Vault rotates it straight away.
variable "mysql_vault_password" {
  type      = string
  sensitive = true
  ephemeral = true
  default   = null
}

variable "mysql_vault_password_version" {
  type    = number
  default = 1
}

variable "clickhouse_plugin_version" {
  description = "Version the ClickHouse plugin reports (plugins/Dockerfile CLICKHOUSE_PLUGIN_VERSION)"
  type        = string
  default     = "v0.1.4-0.20260619151344-9ca33fa4c4da"
}

variable "clickhouse_plugin_sha256" {
  description = "Reviewed sha256 for the node's architecture, from plugins/SHA256SUMS (set by vault-layer0.sh)"
  type        = string
  validation {
    condition     = can(regex("^[0-9a-f]{64}$", var.clickhouse_plugin_sha256))
    error_message = "Must be a hex sha256."
  }
}

variable "kafka_host" {
  description = "Kafka bootstrap host, same inside and outside the cluster (CoreDNS rewrite)"
  type        = string
  default     = "kafka.127.0.0.1.nip.io"
}

# Where the CI identities may log in from: the kind node's pod range
# (10.244.0.0/24), except 10.244.0.1. That is the node address that NodePort
# traffic from the host is masqueraded to, so a CI JWT stolen out of a job and
# replayed from the laptop (or any client outside the cluster) is refused.
# Production: the runners' own subnet, with source IPs preserved up to Vault.
variable "ci_runner_cidrs" {
  description = "Source CIDRs allowed to use the vault-config CI roles (login and token use)"
  type        = list(string)
  default = [
    "10.244.0.2/31", "10.244.0.4/30", "10.244.0.8/29", "10.244.0.16/28",
    "10.244.0.32/27", "10.244.0.64/26", "10.244.0.128/25",
  ]
}
