#!/usr/bin/env bash
# Couchbase Server CE 8.0: single node, bucket "demo", bootstrap "vault" user.
source "$(dirname "$0")/lib.sh"
require kubectl

log "Deploying Couchbase"
k apply -f "$ROOT_DIR/k8s/namespaces.yaml" >/dev/null
k apply -f "$ROOT_DIR/k8s/couchbase/couchbase.yaml"
k -n couchbase rollout status statefulset/couchbase --timeout=5m

# Built-in Administrator: break-glass only. The vault user's password is handed
# to Vault by scripts/vault-layer0.sh and rotated straight away.
admin_pw="$(secret_get_or_create couchbase-admin-password 32)"
vault_pw=""
if [ ! -f "$SECRETS_DIR/.couchbase-root-rotated" ]; then
  vault_pw="$(secret_get_or_create couchbase-vault-bootstrap-password 32)"
fi
printf '%s\n%s\n' "$admin_pw" "$vault_pw" | k -n couchbase exec -i couchbase-0 -- bash /config/bootstrap.sh
ok "Couchbase ready (bucket demo)"
