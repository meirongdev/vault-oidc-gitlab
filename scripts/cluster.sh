#!/usr/bin/env bash
# Step 1: kind cluster, CoreDNS rewrite for the canonical hostnames, namespaces.
source "$(dirname "$0")/lib.sh"
require kind kubectl docker

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  ok "kind cluster $CLUSTER_NAME already exists"
else
  log "Creating kind cluster $CLUSTER_NAME"
  kind create cluster --config "$ROOT_DIR/kind/cluster.yaml" --wait 120s
fi

log "Applying namespaces (Pod Security Admission labels)"
k apply -f "$ROOT_DIR/k8s/namespaces.yaml"

# In-cluster, *.127.0.0.1.nip.io would resolve to the pod itself. Rewrite the two
# canonical hostnames to their Services so the SAME URL works inside and outside
# the cluster (the OIDC issuer and JWT audience must match exactly).
log "Configuring CoreDNS rewrite for $GITLAB_HOST and $VAULT_HOST"
corefile="$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')"
if grep -q "$GITLAB_HOST" <<<"$corefile"; then
  ok "CoreDNS already rewritten"
else
  rewrite_block() {
    local host="$1" svc="$2"
    local svc_re="${svc//./\\.}"
    printf '    rewrite stop {\n        name exact %s %s\n        answer name %s %s\n    }\n' \
      "$host" "$svc" "$svc_re" "$host"
  }
  rules="$(rewrite_block "$GITLAB_HOST" gitlab.gitlab.svc.cluster.local)
$(rewrite_block "$VAULT_HOST" vault.vault.svc.cluster.local)"
  new_corefile="$(RULES="$rules" awk '/^[[:space:]]*kubernetes cluster.local/ && !done { print ENVIRON["RULES"]; done=1 } { print }' <<<"$corefile")"
  k -n kube-system create configmap coredns --from-literal=Corefile="$new_corefile" \
    --dry-run=client -o yaml | k apply -f -
  k -n kube-system rollout restart deployment coredns
  k -n kube-system rollout status deployment coredns --timeout=120s
  ok "CoreDNS rewrite applied"
fi
