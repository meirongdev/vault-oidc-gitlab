#!/usr/bin/env bash
# Step 6: Vault via Helm, then init (Shamir 3 shares / threshold 2) and unseal.
source "$(dirname "$0")/lib.sh"
require helm kubectl curl jq

# Plugin binaries are copied in by an init container (helm/vault-values.yaml).
"$ROOT_DIR/scripts/plugins.sh"

log "Installing Vault"
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
helm repo update hashicorp >/dev/null
# Client-side apply: the injector patches its own webhook caBundle at runtime,
# which conflicts with Helm 4's server-side apply on upgrades.
helm upgrade --install vault hashicorp/vault \
  --kube-context "$KUBE_CONTEXT" --namespace vault --server-side=false \
  --version 0.35.0 -f "$ROOT_DIR/helm/vault-values.yaml"

# The chart's StatefulSet uses updateStrategy OnDelete: roll vault-0 by hand when
# its spec changed. It comes back sealed (unsealed below).
update_rev="$(k -n vault get statefulset vault -o jsonpath='{.status.updateRevision}')"
pod_rev="$(k -n vault get pod vault-0 -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null || true)"
if [ -n "$pod_rev" ] && [ "$pod_rev" != "$update_rev" ]; then
  log "Vault pod spec changed; restarting vault-0 (it will need unsealing)"
  k -n vault delete pod vault-0 --wait=true >/dev/null
fi
# On a first install helm returns before the StatefulSet has created vault-0,
# and `kubectl wait` fails at once on a pod that does not exist yet.
wait_for "pod vault-0 created" 120 k -n vault get pod vault-0
k -n vault wait --for=jsonpath='{.status.phase}'=Running pod/vault-0 --timeout=300s
wait_for "Vault API reachable at $VAULT_URL" 180 curl -fsS "$VAULT_URL/v1/sys/seal-status"

if [ "$(curl -fsS "$VAULT_URL/v1/sys/init" | jq -r .initialized)" != "true" ]; then
  [ ! -s "$SECRETS_DIR/vault-init.json" ] || die ".secrets/vault-init.json exists but Vault is not initialised; refusing to overwrite"
  log "Initialising Vault (3 key shares, threshold 2)"
  # Production: auto-unseal with a cloud KMS/HSM, and PGP-encrypt each recovery
  # key share for a different key holder.
  curl -fsS -X PUT "$VAULT_URL/v1/sys/init" \
    -d '{"secret_shares": 3, "secret_threshold": 2}' >"$SECRETS_DIR/vault-init.json"
  ok "Unseal keys and initial root token saved to .secrets/vault-init.json"
fi

"$ROOT_DIR/scripts/unseal.sh"
k -n vault wait --for=condition=Ready pod/vault-0 --timeout=180s
k -n vault rollout status deployment/vault-agent-injector --timeout=180s
ok "Vault ready"
