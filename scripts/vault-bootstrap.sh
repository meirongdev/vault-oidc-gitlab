#!/usr/bin/env bash
# Step 7: one-time Vault bootstrap with the initial root token.
#   1. layer 0 (bootstrap/vault): audit, auth methods, CI roles, DB connection + rotate-root
#   2. seed kv/demo-app/config
#   3. layer 1 (vault-config) first apply, state stored in GitLab
#   4. push vault-config to GitLab acme/vault-config, protect main
#   5. revoke the root token — from now on: MRs, or `make break-glass`
source "$(dirname "$0")/lib.sh"
require terraform jq curl git vault rsync kubectl

marker="$SECRETS_DIR/.vault-bootstrapped"
if [ -f "$marker" ]; then
  ok "Vault already bootstrapped and the root token is revoked."
  echo "    Change access via merge requests on $GITLAB_URL/$VAULT_CONFIG_PROJECT"
  echo "    Layer 0 changes: make break-glass, then VAULT_TOKEN=... make vault-layer0"
  exit 0
fi

export VAULT_ADDR="$VAULT_URL"
export VAULT_TOKEN
VAULT_TOKEN="$(jq -r .root_token "$SECRETS_DIR/vault-init.json")"
vault token lookup >/dev/null 2>&1 || die "initial root token is not valid (already revoked?)"

# ------------------------------------------------------------------ layer 0
"$ROOT_DIR/scripts/vault-layer0.sh"

if [ -f "$SECRETS_DIR/mysql-vault-bootstrap-password" ]; then
  log "MySQL 'vault' password rotated by Vault; deleting the bootstrap copy"
  k -n mysql delete secret mysql-vault-bootstrap --ignore-not-found >/dev/null
  rm -f "$SECRETS_DIR/mysql-vault-bootstrap-password"
  touch "$SECRETS_DIR/.mysql-root-rotated"
fi

# ------------------------------------------------------------------ seed KV
if ! vault kv get -mount=kv demo-app/config >/dev/null 2>&1; then
  log "Seeding kv/demo-app/config (owned by acme/app-team from now on)"
  vault kv put -mount=kv demo-app/config banner="Hello from Vault KV - edit me as bob" >/dev/null
fi

# ------------------------------------------------------------------ layer 1
project_id="$(terraform -chdir="$ROOT_DIR/bootstrap/gitlab" output -raw vault_config_project_id)"
state_url="$GITLAB_URL/api/v4/projects/$project_id/terraform/state/vault-config"
export TF_HTTP_ADDRESS="$state_url" TF_HTTP_LOCK_ADDRESS="$state_url/lock" TF_HTTP_UNLOCK_ADDRESS="$state_url/lock"
export TF_HTTP_LOCK_METHOD=POST TF_HTTP_UNLOCK_METHOD=DELETE TF_HTTP_USERNAME=root
export TF_HTTP_PASSWORD
TF_HTTP_PASSWORD="$(gitlab_token)"

log "Applying vault-config (layer 1) — initial apply, state in GitLab"
terraform -chdir="$ROOT_DIR/vault-config" init -input=false -reconfigure >/dev/null
terraform -chdir="$ROOT_DIR/vault-config" apply -input=false -auto-approve

# ------------------------------------------------------------------ push to GitLab
if gl_api GET "/projects/$project_id/repository/branches/main" >/dev/null 2>&1; then
  ok "acme/vault-config already has a main branch"
else
  log "Pushing vault-config/ to $GITLAB_URL/$VAULT_CONFIG_PROJECT"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  rsync -a --exclude .terraform --exclude '*.tfstate*' --exclude 'plan.*' "$ROOT_DIR/vault-config/" "$tmp/"
  basic="$(printf 'root:%s' "$(gitlab_token)" | base64 | tr -d '\n')"
  (
    cd "$tmp" || exit 1
    git init -q -b main
    git add -A
    git -c user.name="Vault Bootstrap" -c user.email="bootstrap@acme.example" \
      commit -q -m "Initial Vault access configuration"
    # Credentials via env-provided config: not visible in the process list.
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader \
      GIT_CONFIG_VALUE_0="Authorization: Basic $basic" \
      git push -q "$GITLAB_URL/$VAULT_CONFIG_PROJECT.git" main
  )
  # GitLab auto-protects the default branch on first push (maintainers may push).
  # Replace that with the Terraform-managed rule: nobody pushes, maintainers merge.
  gl_api DELETE "/projects/$project_id/protected_branches/main" >/dev/null 2>&1 || true
fi
"$ROOT_DIR/scripts/gitlab-bootstrap.sh" >/dev/null
ok "main of acme/vault-config is protected (no direct pushes, maintainers merge)"

# ------------------------------------------------------------------ revoke root
log "Revoking the initial root token"
vault token revoke -self >/dev/null
touch "$marker"
ok "Root token revoked. Emergency access: make break-glass (2 of 3 unseal keys)."
