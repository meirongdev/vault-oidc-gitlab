#!/usr/bin/env bash
# Step 5: MySQL 8.4 with a localhost-only root and a bootstrap "vault" account.
source "$(dirname "$0")/lib.sh"
require kubectl

log "Deploying MySQL"
if ! k -n mysql get secret mysql-root >/dev/null 2>&1; then
  secret_get_or_create mysql-root-password 32 >/dev/null
  k -n mysql create secret generic mysql-root --from-file=password="$SECRETS_DIR/mysql-root-password"
fi
# Bootstrap password for the "vault" account: deleted once Vault has rotated it.
bootstrap_secret mysql mysql-vault-bootstrap mysql
k apply -f "$ROOT_DIR/k8s/mysql/mysql.yaml"
k -n mysql rollout status statefulset/mysql --timeout=5m
ok "MySQL ready"
