# Kafka: who may obtain a client certificate for CN=X (PKI role) and what
# User:X may do (ACLs), reviewed together in one MR. The CA, the broker and the
# CI identities are layer 0 (bootstrap/vault/kafka.tf).
#
# Terraform talks to Kafka with a certificate it requests from Vault during the
# run (ephemeral resource below): the private key is never written to disk, the
# plan or the state. MR pipelines get User:kafka-acl-viewer (describe only,
# granted by scripts/kafka.sh, deliberately not managed here), protected main
# gets User:kafka-acl-admin.

locals {
  kafka_ci_identity = var.vault_jwt_role == "vault-config-plan" ? "kafka-acl-viewer" : "kafka-acl-admin"

  # Client identities. The role name is the CN and the principal (User:<name>).
  kafka_clients = {
    "demo-app" = { ttl = 600 } # production: hours, rotated by Vault Agent
  }

  # Prefixed patterns keep each app in its own namespace of topics. demo-app
  # reads without a consumer group, so it gets no Group ACL. An app that uses
  # groups gets { type = "Group", name = "<app>", pattern = "Prefixed", ops = ["Read"] }.
  kafka_acls = [
    { principal = "demo-app", type = "Topic", name = "demo.", pattern = "Prefixed", ops = ["Describe", "Read", "Write"] },
  ]

  kafka_acl_entries = {
    for e in flatten([
      for a in local.kafka_acls : [for op in a.ops : merge(a, { op = op })]
    ]) : "${e.principal}|${e.type}|${e.pattern}|${e.name}|${e.op}" => e
  }
}

ephemeral "vault_generic_endpoint" "kafka_ci_cert" {
  path         = "pki-kafka/issue/${local.kafka_ci_identity}"
  data_json    = jsonencode({ common_name = local.kafka_ci_identity, ttl = "10m" })
  write_fields = ["certificate", "private_key", "issuing_ca"]
}

resource "vault_pki_secret_backend_role" "kafka_client" {
  for_each = local.kafka_clients

  backend            = "pki-kafka"
  name               = each.key
  allowed_domains    = [each.key]
  allow_bare_domains = true
  allow_subdomains   = false
  allow_glob_domains = false
  allow_localhost    = false
  allow_ip_sans      = false
  server_flag        = false
  client_flag        = true
  key_type           = "ec"
  key_bits           = 256
  ttl                = each.value.ttl
  max_ttl            = each.value.ttl
  # Kafka checks no CRL: short certificates instead of revocation, so there is
  # nothing worth storing. Emergency stop: remove the client's ACLs.
  no_store = true
}

resource "kafka_topic" "demo_messages" {
  name               = "demo.messages"
  partitions         = 1
  replication_factor = 1
  config = {
    "cleanup.policy" = "delete"
    "retention.ms"   = tostring(7 * 24 * 3600 * 1000)
  }
}

resource "kafka_acl" "this" {
  for_each = local.kafka_acl_entries

  acl_principal                = "User:${each.value.principal}"
  acl_host                     = "*"
  acl_operation                = each.value.op
  acl_permission_type          = "Allow"
  resource_type                = each.value.type
  resource_name                = each.value.name
  resource_pattern_type_filter = each.value.pattern
}
