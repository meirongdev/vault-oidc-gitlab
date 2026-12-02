# Connections to Redis, Couchbase and ClickHouse on the "database" mount.
#
# Same model as MySQL: each store has one account ("vault") that only Vault knows.
# Its one-time bootstrap password is handed over and rotated right away.
#
# Why not vault_database_secret_backend_connection: for redis/couchbase the
# provider has no write-only password, so the password would land in this state,
# and every later update would push that stale value over the rotated one,
# locking Vault out. Instead:
#   1. terraform_data.seed runs scripts/seed-db-connection.sh once: it creates the
#      connection with the bootstrap password from .secrets/, sent to Vault on
#      stdin (never in argv, plan or state). It is a no-op if the connection exists.
#   2. vault_generic_endpoint manages every non-secret field. Vault merges a
#      config update into the stored one, so the password is kept.
#   3. rotate-root replaces the bootstrap password; vault-layer0.sh then deletes
#      the bootstrap copies (Kubernetes Secret, .secrets/ file).
#
# allowed_roles is a name prefix per store, so a layer-1 role cannot accidentally
# point at another store's connection. What a role can do is capped by the
# "vault" account's own rights in each store (see k8s/<store>/<store>.yaml).

locals {
  db_connections = {
    redis = {
      plugin_name   = "redis-database-plugin"
      host          = "redis.redis.svc.cluster.local"
      port          = 6379
      username      = "vault"
      tls           = false # production: tls = true + ca_cert
      allowed_roles = ["cache-*"]
    }
    couchbase = {
      plugin_name = "couchbase-database-plugin"
      # The node's name in the cluster map, so the SDK and Vault agree on it.
      hosts         = "couchbase://couchbase-0.couchbase.couchbase.svc.cluster.local"
      username      = "vault"
      bucket_name   = "demo"
      tls           = false # production (Enterprise): couchbases:// + base64_pem
      allowed_roles = ["couchbase-*"]
    }
    clickhouse = {
      plugin_name          = vault_plugin.clickhouse.name
      plugin_version       = vault_plugin.clickhouse.version
      connection_url       = "clickhouse://clickhouse.clickhouse.svc.cluster.local:9000"
      username             = "vault"
      max_open_connections = 2
      allowed_roles        = ["clickhouse-*", "analytics-*"]
    }
  }
}

# Third-party plugin (plugins/Dockerfile). Vault only runs the binary if its
# sha256 matches the reviewed value in plugins/SHA256SUMS.
resource "vault_plugin" "clickhouse" {
  type    = "database"
  name    = "clickhouse-database-plugin"
  command = "vault-plugin-database-clickhouse"
  version = var.clickhouse_plugin_version
  sha256  = var.clickhouse_plugin_sha256
}

resource "terraform_data" "seed" {
  for_each = local.db_connections

  input = each.key
  # Runs once per connection (re-runs only if this resource is replaced).
  provisioner "local-exec" {
    command = "${path.module}/../../scripts/seed-db-connection.sh ${each.key} ${vault_mount.database.path}"
    environment = {
      CONNECTION_JSON = jsonencode(each.value)
    }
  }
}

resource "vault_generic_endpoint" "db_connection" {
  for_each = local.db_connections

  path = "${vault_mount.database.path}/config/${each.key}"
  # Only compare the fields Vault returns at the top level (plugin, roles).
  ignore_absent_fields = true
  data_json = jsonencode(merge(each.value, {
    verify_connection = true
  }))

  depends_on = [terraform_data.seed]
}

resource "vault_generic_endpoint" "db_rotate_root" {
  for_each = local.db_connections

  path           = "${vault_mount.database.path}/rotate-root/${each.key}"
  data_json      = "{}"
  disable_read   = true
  disable_delete = true

  depends_on = [vault_generic_endpoint.db_connection]
  lifecycle {
    replace_triggered_by = [terraform_data.seed[each.key]]
  }
}
