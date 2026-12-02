# Workload policy for the demo-app service account (Kubernetes auth).

path "database/creds/app-rw" {
  capabilities = ["read"]
}
path "kv/data/demo-app/config" {
  capabilities = ["read"]
}
