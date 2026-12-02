# acme/dba — just-in-time database access and visibility into the engine.
# Role definitions themselves are changed through MRs.

path "database/creds/dba-admin" {
  capabilities = ["read"]
}
path "database/creds/readonly" {
  capabilities = ["read"]
}

path "database/config/mysql" {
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
