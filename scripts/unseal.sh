#!/usr/bin/env bash
# Unseal Vault with 2 of the 3 key shares (needed after every Vault pod restart).
# Keys are sent on stdin to the HTTP API, never as process arguments.
source "$(dirname "$0")/lib.sh"
require curl jq

init="$SECRETS_DIR/vault-init.json"
[ -s "$init" ] || die "no .secrets/vault-init.json"

if [ "$(curl -fsS "$VAULT_URL/v1/sys/seal-status" | jq -r .sealed)" = "false" ]; then
  ok "Vault already unsealed"
  exit 0
fi

threshold="$(curl -fsS "$VAULT_URL/v1/sys/seal-status" | jq -r .t)"
for i in $(seq 0 $((threshold - 1))); do
  jq -c --argjson i "$i" '{key: .keys_base64[$i]}' "$init" |
    curl -fsS -X PUT --data @- "$VAULT_URL/v1/sys/unseal" >/dev/null
done

[ "$(curl -fsS "$VAULT_URL/v1/sys/seal-status" | jq -r .sealed)" = "false" ] || die "Vault is still sealed"
ok "Vault unsealed with $threshold key shares"
