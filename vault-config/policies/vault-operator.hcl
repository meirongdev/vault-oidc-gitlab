# vault-admins (GitLab access/vault/admins) — operate Vault, review MRs. Read-only on configuration:
# every configuration change goes through acme/vault-config.
# No access to secret values (kv/data/*) or credentials (database/creds/*).

# ---- inspect configuration
path "sys/auth" {
  capabilities = ["read", "sudo"]
}
path "sys/auth/*" {
  capabilities = ["read", "sudo"]
}
path "sys/mounts" {
  capabilities = ["read"]
}
path "sys/mounts/*" {
  capabilities = ["read"]
}
path "sys/audit" {
  capabilities = ["read", "sudo"]
}
path "sys/policies/acl" {
  capabilities = ["list"]
}
path "sys/policies/acl/*" {
  capabilities = ["read"]
}
path "auth/+/config" {
  capabilities = ["read"]
}
path "auth/+/role" {
  capabilities = ["list"]
}
path "auth/+/role/*" {
  capabilities = ["read"]
}
path "identity/*" {
  capabilities = ["read", "list"]
}
path "database/config/*" {
  capabilities = ["read", "list"]
}
path "database/roles" {
  capabilities = ["list"]
}
path "database/roles/*" {
  capabilities = ["read"]
}
path "kv/metadata/*" {
  capabilities = ["list"]
}
path "pki-kafka/roles" {
  capabilities = ["list"]
}
path "pki-kafka/roles/*" {
  capabilities = ["read"]
}
path "pki-kafka/cert/ca" {
  capabilities = ["read"]
}
# Registered plugins and their pinned sha256 (root-protected paths: reading
# needs sudo). No create/update: registering a plugin is layer 0.
path "sys/plugins/catalog" {
  capabilities = ["read", "sudo"]
}
path "sys/plugins/catalog/*" {
  capabilities = ["read", "list", "sudo"]
}

# ---- incident response
path "sys/leases/lookup" {
  capabilities = ["update"]
}
path "sys/leases/lookup/*" {
  capabilities = ["list", "sudo"]
}
path "sys/leases/revoke/*" {
  capabilities = ["update"]
}
path "sys/leases/revoke-prefix/database/creds/*" {
  capabilities = ["update", "sudo"]
}
# Disable the Vault entity of someone who left, effective immediately. Only the
# disabled flag: an update may otherwise set the entity's policies, and an
# operator could give their own entity any policy (vault-config-apply included),
# bypassing the merge request.
path "identity/entity/id/*" {
  capabilities = ["read", "update"]
  allowed_parameters = {
    "disabled" = []
  }
}
# Lock someone out (make gitlab-lockout): find the tokens of their entity and
# revoke them, together with every lease they hold. An accessor is not a token:
# this can end someone's session, not use it.
path "auth/token/accessors" {
  capabilities = ["list", "sudo"]
}
path "auth/token/lookup-accessor" {
  capabilities = ["update"]
}
path "auth/token/revoke-accessor" {
  capabilities = ["update"]
}

# ---- health and backups
path "sys/health" {
  capabilities = ["read"]
}
path "sys/storage/raft/configuration" {
  capabilities = ["read"]
}
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
