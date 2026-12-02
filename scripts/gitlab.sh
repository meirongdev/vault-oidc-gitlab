#!/usr/bin/env bash
# Step 2: GitLab CE (Omnibus) + a short-lived admin PAT for the bootstrap Terraform.
source "$(dirname "$0")/lib.sh"
require kubectl curl jq

log "Deploying GitLab CE"
if ! k -n gitlab get secret gitlab-root >/dev/null 2>&1; then
  k -n gitlab create secret generic gitlab-root \
    --from-literal=password="$(secret_get_or_create gitlab-root-password 24)"
fi
k apply -f "$ROOT_DIR/k8s/gitlab/gitlab.yaml"

log "Waiting for GitLab to become ready (first boot takes 5-10 minutes)"
k -n gitlab rollout status statefulset/gitlab --timeout=20m
wait_for "GitLab reachable at $GITLAB_URL" 300 curl -fsS -o /dev/null "$GITLAB_URL/users/sign_in"

# The bootstrap token is an admin PAT that expires in 2 days. It is only used by
# bootstrap/gitlab (Terraform) and the one-off bootstrap of acme/vault-config.
token_valid() {
  [ -s "$SECRETS_DIR/gitlab-root-token" ] &&
    curl -fsS -o /dev/null -H "PRIVATE-TOKEN: $(cat "$SECRETS_DIR/gitlab-root-token")" "$GITLAB_URL/api/v4/user"
}
if token_valid; then
  ok "Bootstrap admin token still valid"
else
  log "Creating a 2-day bootstrap admin token via gitlab-rails runner"
  out="$(k -n gitlab exec gitlab-0 -c gitlab -- gitlab-rails runner "
    u = User.find_by_username('root')
    u.personal_access_tokens.where(name: 'bootstrap').where(revoked: false).each(&:revoke!)
    t = u.personal_access_tokens.create!(name: 'bootstrap', scopes: [:api], expires_at: 2.days.from_now)
    puts \"TOKEN=#{t.token}\"
  ")"
  token="$(sed -n 's/^TOKEN=//p' <<<"$out" | tail -1)"
  [ -n "$token" ] || die "failed to create token: $out"
  printf '%s' "$token" >"$SECRETS_DIR/gitlab-root-token"
  token_valid || die "new token does not work"
  ok "Bootstrap admin token stored in .secrets/gitlab-root-token"
fi
