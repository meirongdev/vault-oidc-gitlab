# Write access to exactly what vault-config (layer 1) manages, nothing else.
# Notably NOT granted: sys/audit, sys/auth/* (enable/disable), auth/*/config,
# database/config/*, kv data, database/creds/*, sys/raw, sys/generate-root,
# and the layer-0 Kafka identities (broker, CI certificate roles).
# An exact path beats a glob in Vault, so the read-only entries below win.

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
path "sys/policies/acl/kafka-broker" {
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
path "auth/kubernetes/role/kafka-broker" {
  capabilities = ["read"]
}

path "database/roles/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

# Kafka client certificate roles. A role that may issue CN=X is the right to
# act as Kafka principal User:X, so the layer-0 identities stay read-only.
path "pki-kafka/roles/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "pki-kafka/roles/kafka-broker" {
  capabilities = ["read"]
}
path "pki-kafka/roles/kafka-acl-admin" {
  capabilities = ["read"]
}
path "pki-kafka/roles/kafka-acl-viewer" {
  capabilities = ["read"]
}
# Certificate for the Kafka provider: User:kafka-acl-admin (super user).
path "pki-kafka/issue/kafka-acl-admin" {
  capabilities = ["update"]
}
