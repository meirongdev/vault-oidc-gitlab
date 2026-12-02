# acme/vault-admins — operate Vault, review MRs. Read-only on configuration:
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
# Disable the Vault entity of someone who left, effective immediately.
path "identity/entity/id/*" {
  capabilities = ["read", "update"]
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
