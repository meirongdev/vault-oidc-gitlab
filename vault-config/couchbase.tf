# Dynamic Couchbase users on the "couchbase" connection (layer 0).
# Community Edition has three roles (admin, ro_admin, bucket_full_access) and a
# 20-user limit: apps get bucket_full_access on their own bucket, people get
# nothing (ro_admin would show every bucket's settings). Enterprise: scope- or
# collection-level data_reader / data_writer.
locals {
  couchbase_roles = {
    "couchbase-app" = {
      roles       = [{ role = "bucket_full_access", bucket_name = "demo" }]
      default_ttl = 300 # users are cluster-wide and limited: keep churn low
      max_ttl     = 900
    }
  }
}

resource "vault_database_secret_backend_role" "couchbase" {
  for_each = local.couchbase_roles

  backend = "database"
  name    = each.key
  db_name = "couchbase"

  creation_statements = [jsonencode({ Roles = each.value.roles })]

  default_ttl = each.value.default_ttl
  max_ttl     = each.value.max_ttl
}
