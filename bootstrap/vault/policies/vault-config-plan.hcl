# Read-only view of everything vault-config (layer 1) manages.
# Used by MR/branch pipelines for `terraform plan`. No secret values, no creds.

# Mount accessor of the OIDC auth method (data source in vault-config).
path "sys/mounts/auth/oidc" {
  capabilities = ["read"]
}

path "sys/policies/acl" {
  capabilities = ["list"]
}
path "sys/policies/acl/*" {
  capabilities = ["read"]
}

path "identity/group/*" {
  capabilities = ["read", "list"]
}
path "identity/group-alias/*" {
  capabilities = ["read", "list"]
}

path "auth/oidc/role/*" {
  capabilities = ["read", "list"]
}
path "auth/kubernetes/role/*" {
  capabilities = ["read", "list"]
}

path "database/roles/*" {
  capabilities = ["read", "list"]
}
