# Write access to exactly what vault-config (layer 1) manages, nothing else.
# Notably NOT granted: sys/audit, sys/auth/* (enable/disable), auth/*/config,
# database/config/*, kv data, database/creds/*, sys/raw, sys/generate-root.

path "sys/mounts/auth/oidc" {
  capabilities = ["read"]
}

path "sys/policies/acl" {
  capabilities = ["list"]
}
path "sys/policies/acl/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
# The pipeline's own policies are owned by layer 0: read-only here.
path "sys/policies/acl/vault-config-*" {
  capabilities = ["read"]
}
path "sys/policies/acl/default" {
  capabilities = ["read"]
}

path "identity/group" {
  capabilities = ["create", "update"]
}
path "identity/group/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "identity/group-alias" {
  capabilities = ["create", "update"]
}
path "identity/group-alias/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "identity/lookup/group" {
  capabilities = ["update"]
}

path "auth/oidc/role/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "auth/kubernetes/role/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "database/roles/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
