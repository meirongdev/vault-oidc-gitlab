# Dynamic MySQL roles on the "mysql" connection (connection itself is layer 0).
# Each read of database/creds/<role> creates a brand-new MySQL account that is
# dropped when its lease expires or is revoked.
locals {
  db_roles = {
    # demo-app pods
    "app-rw" = {
      grants          = "SELECT, INSERT, UPDATE, DELETE"
      max_connections = 10
      default_ttl     = var.app_rw_default_ttl
      max_ttl         = var.app_rw_max_ttl
    }
    # people debugging (app-team, dba)
    "readonly" = {
      grants          = "SELECT"
      max_connections = 3
      default_ttl     = 3600
      max_ttl         = 14400
    }
    # just-in-time elevated access for DBAs
    "dba-admin" = {
      grants          = "ALL PRIVILEGES"
      max_connections = 3
      default_ttl     = 1800
      max_ttl         = 7200
    }
  }
}

resource "vault_database_secret_backend_role" "mysql" {
  for_each = local.db_roles

  backend = "database"
  name    = each.key
  db_name = "mysql"

  creation_statements = [
    "CREATE USER '{{name}}'@'%' IDENTIFIED BY '{{password}}' WITH MAX_USER_CONNECTIONS ${each.value.max_connections};",
    "GRANT ${each.value.grants} ON demo.* TO '{{name}}'@'%';",
  ]
  # Idempotent: a manually dropped account must not block lease revocation.
  revocation_statements = ["DROP USER IF EXISTS '{{name}}'@'%';"]

  default_ttl = each.value.default_ttl
  max_ttl     = each.value.max_ttl
}
