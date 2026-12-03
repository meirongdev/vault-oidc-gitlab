#!/usr/bin/env bash
# Step 4: two GitLab Runners (Kubernetes executor) for acme/vault-config:
#   gitlab-runner            branch and MR pipelines (tag kind)
#   gitlab-runner-protected  protected branches only (tag kind-protected), the
#                            jobs that hold the write role
# Each runs its job pods in its own namespace, so MR jobs never share a runner,
# pods or caches with the jobs that can change Vault.
source "$(dirname "$0")/lib.sh"
require helm terraform kubectl

helm repo add gitlab https://charts.gitlab.io >/dev/null 2>&1 || true
helm repo update gitlab >/dev/null

install_runner() { # install_runner NAMESPACE TERRAFORM_OUTPUT TOKEN_FILE
  local ns="$1" output="$2" token_file="$SECRETS_DIR/$3"
  log "Storing the runner authentication token in Secret $ns/gitlab-runner-token"
  terraform -chdir="$ROOT_DIR/bootstrap/gitlab" output -raw "$output" >"$token_file"
  k -n "$ns" create secret generic gitlab-runner-token \
    --from-file=runner-token="$token_file" \
    --from-literal=runner-registration-token="" \
    --dry-run=client -o yaml | k apply -f - >/dev/null

  log "Installing GitLab Runner in namespace $ns"
  helm upgrade --install "$ns" gitlab/gitlab-runner \
    --kube-context "$KUBE_CONTEXT" --namespace "$ns" \
    --version 0.95.1 -f "$ROOT_DIR/helm/gitlab-runner-values.yaml" --wait --timeout 5m
  ok "GitLab Runner $ns installed"
}

install_runner gitlab-runner runner_token runner-token
install_runner gitlab-runner-protected runner_token_protected runner-protected-token
