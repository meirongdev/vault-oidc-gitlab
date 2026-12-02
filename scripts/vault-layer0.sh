#!/usr/bin/env bash
# Apply layer 0 (bootstrap/vault). Requires a root token in VAULT_TOKEN:
# the initial one during bootstrap, or one from `make break-glass` later.
source "$(dirname "$0")/lib.sh"
require terraform vault jq kubectl docker

[ -n "${VAULT_TOKEN:-}" ] || die "VAULT_TOKEN must hold a root token (see: make break-glass)"
export VAULT_ADDR="$VAULT_URL" VAULT_TOKEN

TF_DIR="$ROOT_DIR/bootstrap/vault"
GITLAB_TF="$ROOT_DIR/bootstrap/gitlab"
mkdir -p "$SECRETS_DIR/tfstate"

log "Applying bootstrap/vault (layer 0: audit, auth methods, CI roles, DB connections, Kafka PKI)"
terraform -chdir="$TF_DIR" init -input=false >/dev/null

# Vault rewrites the whole OIDC config on every write, so the client secret is
# always passed (write-only + ephemeral: never stored in plan or state).
mysql_pw=""
[ -f "$SECRETS_DIR/mysql-vault-bootstrap-password" ] && mysql_pw="$(cat "$SECRETS_DIR/mysql-vault-bootstrap-password")"

TF_VAR_gitlab_oidc_client_id="$(terraform -chdir="$GITLAB_TF" output -raw oidc_client_id)" \
TF_VAR_gitlab_oidc_client_secret="$(terraform -chdir="$GITLAB_TF" output -raw oidc_client_secret)" \
TF_VAR_mysql_vault_password="${mysql_pw:-}" \
TF_VAR_clickhouse_plugin_sha256="$(plugin_sha256 vault-plugin-database-clickhouse)" \
  terraform -chdir="$TF_DIR" apply -input=false -auto-approve

# Every connection that exists now has had its root password rotated by Vault
# (rotate-root ran in the same apply). The bootstrap copies are useless from
# here on: delete them, and never recreate them (.<store>-root-rotated).
for store in mysql redis couchbase clickhouse; do
  [ -f "$SECRETS_DIR/.$store-root-rotated" ] && continue
  vault read "database/config/$store" >/dev/null 2>&1 || continue
  log "$store: 'vault' password rotated by Vault; deleting the bootstrap copies"
  k -n "$store" delete secret "$store-vault-bootstrap" --ignore-not-found >/dev/null
  rm -f "$SECRETS_DIR/$store-vault-bootstrap-password"
  touch "$SECRETS_DIR/.$store-root-rotated"
done
