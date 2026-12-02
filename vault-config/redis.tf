# Dynamic Redis ACL users on the "redis" connection (layer 0). Each read of
# database/creds/<role> runs ACL SETUSER for a new user; revocation runs ACL DELUSER.
# Redis ACLs have no delegation limit: the "vault" account could create any user,
# so these rules ARE the boundary. Review them like code.
locals {
  redis_roles = {
    # demo-app pods: read/write under demo:*, no admin or dangerous commands
    "cache-rw" = {
      rules       = ["~demo:*", "resetchannels", "-@all", "+@read", "+@write", "+@connection", "-@dangerous"]
      default_ttl = var.app_rw_default_ttl
      max_ttl     = var.app_rw_max_ttl
    }
    # people debugging (app-team, dba)
    "cache-ro" = {
      rules       = ["~demo:*", "resetchannels", "-@all", "+@read", "+@connection", "-@dangerous"]
      default_ttl = 3600
      max_ttl     = 14400
    }
  }
}

resource "vault_database_secret_backend_role" "redis" {
  for_each = local.redis_roles

  backend = "database"
  name    = each.key
  db_name = "redis"

  creation_statements = [jsonencode(each.value.rules)]

  default_ttl = each.value.default_ttl
  max_ttl     = each.value.max_ttl
}
