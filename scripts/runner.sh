#!/usr/bin/env bash
# Step 4: GitLab Runner (Kubernetes executor) for acme/vault-config pipelines.
source "$(dirname "$0")/lib.sh"
require helm terraform kubectl

log "Storing the runner authentication token in Secret gitlab-runner/gitlab-runner-token"
token_file="$SECRETS_DIR/runner-token"
terraform -chdir="$ROOT_DIR/bootstrap/gitlab" output -raw runner_token >"$token_file"
k -n gitlab-runner create secret generic gitlab-runner-token \
  --from-file=runner-token="$token_file" \
  --from-literal=runner-registration-token="" \
  --dry-run=client -o yaml | k apply -f - >/dev/null

log "Installing GitLab Runner"
helm repo add gitlab https://charts.gitlab.io >/dev/null 2>&1 || true
helm repo update gitlab >/dev/null
helm upgrade --install gitlab-runner gitlab/gitlab-runner \
  --kube-context "$KUBE_CONTEXT" --namespace gitlab-runner \
  --version 0.95.1 -f "$ROOT_DIR/helm/gitlab-runner-values.yaml" --wait --timeout 5m
ok "GitLab Runner installed"
