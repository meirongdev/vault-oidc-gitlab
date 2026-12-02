# Workload policy for the demo-app service account (Kubernetes auth).
# One short-lived identity per data store, each scoped to the app's own data.

path "database/creds/app-rw" {
  capabilities = ["read"]
}
path "database/creds/cache-rw" {
  capabilities = ["read"]
}
path "database/creds/couchbase-app" {
  capabilities = ["read"]
}
path "database/creds/clickhouse-app" {
  capabilities = ["read"]
}
# Kafka client certificate, CN=demo-app only (role kafka.tf).
path "pki-kafka/issue/demo-app" {
  capabilities = ["update"]
}
path "kv/data/demo-app/config" {
  capabilities = ["read"]
}
