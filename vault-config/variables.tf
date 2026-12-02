variable "vault_url" {
  type    = string
  default = "http://vault.127.0.0.1.nip.io:8200"
}

variable "vault_jwt_role" {
  description = "vault-config-plan (MR/branches) or vault-config-apply (protected main). Set by CI."
  type        = string
  default     = null
}

variable "vault_ci_jwt" {
  description = "The job's GitLab id_token. Ephemeral: never written to plan or state."
  type        = string
  sensitive   = true
  ephemeral   = true
  default     = null
}

# Demo values so rotation is visible within minutes. Production: 1h / 24h.
variable "app_rw_default_ttl" {
  description = "Default lease of demo-app database credentials, in seconds"
  type        = number
  default     = 60
}

variable "app_rw_max_ttl" {
  description = "Max lease of demo-app database credentials, in seconds"
  type        = number
  default     = 300
}

variable "kafka_bootstrap_servers" {
  description = "Same address in CI (CoreDNS rewrite) and on a laptop (kubectl port-forward)"
  type        = list(string)
  default     = ["kafka.127.0.0.1.nip.io:9093"]
}
