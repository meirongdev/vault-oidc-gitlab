# Dynamic ClickHouse users on the "clickhouse" connection (layer 0, community
# plugin). Users only receive roles the DBA created (k8s/clickhouse bootstrap.sql);
# the "vault" account can grant nothing else.
#
# default_ttl == max_ttl on purpose: the plugin does not move VALID UNTIL when a
# lease is renewed, so leases are never extended past it. VALID UNTIL is the
# safety net if Vault cannot revoke (ClickHouse rejects logins after it).
locals {
  clickhouse_roles = {
    # demo-app pods: INSERT/SELECT on demo.page_views
    "clickhouse-app" = { role = "app_rw", ttl = 300 }
    # people (app-team, dba): SELECT on demo.*
    "analytics-ro" = { role = "analyst_ro", ttl = 3600 }
  }
}

resource "vault_database_secret_backend_role" "clickhouse" {
  for_each = local.clickhouse_roles

  backend = "database"
  name    = each.key
  db_name = "clickhouse"

  creation_statements = [
    "CREATE USER '{{name}}' IDENTIFIED WITH sha256_password BY '{{password}}' VALID UNTIL '{{expiration}}' SETTINGS max_concurrent_queries_for_user = 10",
    "GRANT ${each.value.role} TO '{{name}}'",
  ]
  revocation_statements = ["DROP USER IF EXISTS '{{name}}'"]

  default_ttl = each.value.ttl
  max_ttl     = each.value.ttl
}
