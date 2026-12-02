#!/usr/bin/env bash
# Called by bootstrap/vault (terraform_data.seed) before Terraform manages
# <mount>/config/<name>: creates the connection with the one-time bootstrap
# password, so the password never passes through Terraform. Vault rotates it
# right after (rotate-root). No-op when the connection already exists.
#   env CONNECTION_JSON  non-secret connection fields (from Terraform)
#   env VAULT_ADDR, VAULT_TOKEN  inherited from vault-layer0.sh
source "$(dirname "$0")/lib.sh"
require vault jq

name="${1:?usage: seed-db-connection.sh NAME MOUNT}"
mount="${2:?usage: seed-db-connection.sh NAME MOUNT}"
: "${CONNECTION_JSON:?}"

if vault read "$mount/config/$name" >/dev/null 2>&1; then
  ok "$mount/config/$name exists, not seeding"
  exit 0
fi
pw_file="$SECRETS_DIR/$name-vault-bootstrap-password"
[ -s "$pw_file" ] || die "$mount/config/$name does not exist and .secrets/$name-vault-bootstrap-password is missing"

log "Seeding $mount/config/$name with the bootstrap password (stdin)"
# No roles yet: allowed_roles comes with the Terraform write that follows.
jq -n --rawfile pw "$pw_file" --argjson cfg "$CONNECTION_JSON" \
  '$cfg + {password: ($pw | rtrimstr("\n")), allowed_roles: [], verify_connection: true}' |
  vault write "$mount/config/$name" - >/dev/null
ok "$mount/config/$name created; bootstrap password verified"
