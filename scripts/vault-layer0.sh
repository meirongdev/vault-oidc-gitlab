#!/usr/bin/env bash
# Apply layer 0 (bootstrap/vault). Requires a root token in VAULT_TOKEN:
# the initial one during bootstrap, or one from `make break-glass` later.
source "$(dirname "$0")/lib.sh"
require terraform vault

[ -n "${VAULT_TOKEN:-}" ] || die "VAULT_TOKEN must hold a root token (see: make break-glass)"
export VAULT_ADDR="$VAULT_URL"

TF_DIR="$ROOT_DIR/bootstrap/vault"
GITLAB_TF="$ROOT_DIR/bootstrap/gitlab"
mkdir -p "$SECRETS_DIR/tfstate"

log "Applying bootstrap/vault (layer 0: audit, auth methods, CI roles, DB connection)"
terraform -chdir="$TF_DIR" init -input=false >/dev/null

# Vault rewrites the whole OIDC config on every write, so the client secret is
# always passed (write-only + ephemeral: never stored in plan or state).
mysql_pw=""
[ -f "$SECRETS_DIR/mysql-vault-bootstrap-password" ] && mysql_pw="$(cat "$SECRETS_DIR/mysql-vault-bootstrap-password")"

TF_VAR_gitlab_oidc_client_id="$(terraform -chdir="$GITLAB_TF" output -raw oidc_client_id)" \
TF_VAR_gitlab_oidc_client_secret="$(terraform -chdir="$GITLAB_TF" output -raw oidc_client_secret)" \
TF_VAR_mysql_vault_password="${mysql_pw:-}" \
  terraform -chdir="$TF_DIR" apply -input=false -auto-approve
