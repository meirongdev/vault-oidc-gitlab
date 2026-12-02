# Kafka trust anchors: the CA, the broker's identity and the identities CI uses
# to manage topics/ACLs. Client roles and ACLs (who may get CN=X, and what X may
# do) are layer 1, reviewed together in one MR.
#
# Kafka maps a client certificate's CN to the principal User:<CN>, so a PKI role
# that may issue CN=X is the right to act as X. Layer 1 may only manage
# pki-kafka/roles/* other than the three below (see policies/vault-config-*.hcl).

resource "vault_mount" "pki_kafka" {
  path                      = "pki-kafka"
  type                      = "pki"
  description               = "Kafka mTLS: broker and client certificates"
  default_lease_ttl_seconds = 3600
  max_lease_ttl_seconds     = 315360000 # 10y, for the CA itself
}

# Demo: a root CA whose key never leaves Vault. Production: an intermediate
# signed by an offline root, so the CA can be rotated without re-trusting.
resource "vault_pki_secret_backend_root_cert" "kafka" {
  backend     = vault_mount.pki_kafka.path
  type        = "internal"
  common_name = "acme Kafka CA"
  issuer_name = "kafka-ca"
  ttl         = "87600h"
  key_type    = "ec"
  key_bits    = 256
}

locals {
  kafka_broker_names = [var.kafka_host, "kafka.kafka.svc.cluster.local", "localhost"]
}

# The broker. CN=kafka-broker is a super user (k8s/kafka/kafka.yaml).
resource "vault_pki_secret_backend_role" "kafka_broker" {
  backend            = vault_mount.pki_kafka.path
  name               = "kafka-broker"
  issuer_ref         = vault_pki_secret_backend_root_cert.kafka.issuer_id
  allowed_domains    = concat(["kafka-broker"], local.kafka_broker_names)
  allow_bare_domains = true
  allow_subdomains   = false
  allow_glob_domains = false
  allow_localhost    = true
  allow_ip_sans      = false
  server_flag        = true
  client_flag        = true # the broker is also a client of its controller
  key_type           = "ec"
  key_bits           = 256
  ttl                = 30 * 24 * 3600 # seconds, as Vault returns them
  max_ttl            = 30 * 24 * 3600
}

# CI identities for Terraform's Kafka provider (vault-config/kafka.tf). Short
# certificates, not stored in Vault, client-only.
resource "vault_pki_secret_backend_role" "kafka_ci" {
  for_each = toset(["kafka-acl-admin", "kafka-acl-viewer"])

  backend            = vault_mount.pki_kafka.path
  name               = each.key
  issuer_ref         = vault_pki_secret_backend_root_cert.kafka.issuer_id
  allowed_domains    = [each.key]
  allow_bare_domains = true
  allow_subdomains   = false
  allow_localhost    = false
  allow_ip_sans      = false
  server_flag        = false
  client_flag        = true
  key_type           = "ec"
  key_bits           = 256
  ttl                = 15 * 60
  max_ttl            = 30 * 60
  no_store           = true
}

resource "vault_policy" "kafka_broker" {
  name   = "kafka-broker"
  policy = <<-EOT
    # Kafka broker pod (Vault Agent init container): its own certificate + the CA.
    path "${vault_mount.pki_kafka.path}/issue/${vault_pki_secret_backend_role.kafka_broker.name}" {
      capabilities = ["update"]
    }
    path "${vault_mount.pki_kafka.path}/cert/ca" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "kafka_broker" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "kafka-broker"
  bound_service_account_names      = ["kafka"]
  bound_service_account_namespaces = ["kafka"]
  audience                         = "vault"
  token_policies                   = [vault_policy.kafka_broker.name]
  token_ttl                        = 300
  token_max_ttl                    = 600
}
