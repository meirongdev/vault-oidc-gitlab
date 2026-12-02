#!/usr/bin/env bash
# Step 5: MySQL 8.4 with a localhost-only root and a bootstrap "vault" account.
source "$(dirname "$0")/lib.sh"
require kubectl

log "Deploying MySQL"
if ! k -n mysql get secret mysql-root >/dev/null 2>&1; then
  secret_get_or_create mysql-root-password 32 >/dev/null
  k -n mysql create secret generic mysql-root --from-file=password="$SECRETS_DIR/mysql-root-password"
fi
# The bootstrap password for the "vault" account is only needed until Vault has
# rotated it (bootstrap/vault -> database/rotate-root). After that the Secret is
# deleted and never recreated.
if [ ! -f "$SECRETS_DIR/.mysql-root-rotated" ] && ! k -n mysql get secret mysql-vault-bootstrap >/dev/null 2>&1; then
  secret_get_or_create mysql-vault-bootstrap-password 32 >/dev/null
  k -n mysql create secret generic mysql-vault-bootstrap \
    --from-file=password="$SECRETS_DIR/mysql-vault-bootstrap-password"
fi

k apply -f "$ROOT_DIR/k8s/mysql/mysql.yaml"
k -n mysql rollout status statefulset/mysql --timeout=5m
ok "MySQL ready"
