# acme/app-team — self-service for the demo-app's static configuration and
# short-lived read-only database access for debugging.

path "kv/data/demo-app/*" {
  capabilities = ["create", "read", "update", "delete"]
}
path "kv/delete/demo-app/*" {
  capabilities = ["update"]
}
path "kv/undelete/demo-app/*" {
  capabilities = ["update"]
}
path "kv/metadata/" {
  capabilities = ["list"]
}
path "kv/metadata/demo-app" {
  capabilities = ["list"]
}
path "kv/metadata/demo-app/*" {
  capabilities = ["read", "list"]
}

path "database/creds/readonly" {
  capabilities = ["read"]
}
# Let people clean up their debugging credentials early.
path "sys/leases/revoke/database/creds/readonly/*" {
  capabilities = ["update"]
}
