# dba (GitLab access/vault/dba) — just-in-time database access and visibility into the engine.
# Role definitions themselves are changed through MRs.

path "database/creds/dba-admin" {
  capabilities = ["read"]
}
path "database/creds/readonly" {
  capabilities = ["read"]
}
path "database/creds/cache-ro" {
  capabilities = ["read"]
}
path "database/creds/analytics-ro" {
  capabilities = ["read"]
}

# Connection settings of every store (never the password).
path "database/config/*" {
  capabilities = ["read"]
}
path "database/roles" {
  capabilities = ["list"]
}
path "database/roles/*" {
  capabilities = ["read"]
}

path "sys/leases/lookup" {
  capabilities = ["update"]
}
path "sys/leases/lookup/database/creds/*" {
  capabilities = ["list", "sudo"]
}
path "sys/leases/revoke/database/creds/*" {
  capabilities = ["update"]
}
path "sys/leases/revoke-prefix/database/creds/*" {
  capabilities = ["update", "sudo"]
}
