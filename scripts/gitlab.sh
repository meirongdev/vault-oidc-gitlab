#!/usr/bin/env bash
# Step 2: GitLab CE (Omnibus) + a short-lived admin PAT for the bootstrap Terraform.
source "$(dirname "$0")/lib.sh"
require kubectl curl jq

log "Deploying GitLab CE"
if ! k -n gitlab get secret gitlab-root >/dev/null 2>&1; then
  secret_get_or_create gitlab-root-password 24 >/dev/null # from the file, not argv
  k -n gitlab create secret generic gitlab-root --from-file=password="$SECRETS_DIR/gitlab-root-password"
fi
k apply -f "$ROOT_DIR/k8s/gitlab/gitlab.yaml"

log "Waiting for GitLab to become ready (first boot takes 5-10 minutes)"
k -n gitlab rollout status statefulset/gitlab --timeout=20m
wait_for "GitLab reachable at $GITLAB_URL" 300 curl -fsS -o /dev/null "$GITLAB_URL/users/sign_in"

# The bootstrap token is an admin PAT (api + admin_mode) that expires in 2 days
# and is re-minted here whenever it is invalid. It is used by bootstrap/gitlab
# (Terraform), the bootstrap of acme/vault-config, and afterwards by verify.sh,
# demo-mr and mr-sync (admin API): in practice a standing admin credential in
# .secrets/.
# Admin Mode is on (bootstrap/gitlab), so admin API calls need the admin_mode
# scope; an older token without it is replaced.
token_valid() {
  [ -s "$SECRETS_DIR/gitlab-root-token" ] &&
    gl_api GET /personal_access_tokens/self 2>/dev/null |
    jq -e '.active and (.scopes | index("admin_mode") != null)' >/dev/null
}
if token_valid; then
  ok "Bootstrap admin token still valid"
else
  log "Creating a 2-day bootstrap admin token via gitlab-rails runner"
  out="$(k -n gitlab exec gitlab-0 -c gitlab -- gitlab-rails runner "
    u = User.find_by_username('root')
    u.personal_access_tokens.where(name: 'bootstrap').where(revoked: false).each(&:revoke!)
    t = u.personal_access_tokens.create!(name: 'bootstrap', scopes: [:api, :admin_mode], expires_at: 2.days.from_now)
    puts \"TOKEN=#{t.token}\"
  ")"
  token="$(sed -n 's/^TOKEN=//p' <<<"$out" | tail -1)"
  [ -n "$token" ] || die "failed to create token: $out"
  printf '%s' "$token" >"$SECRETS_DIR/gitlab-root-token"
  token_valid || die "new token does not work"
  ok "Bootstrap admin token stored in .secrets/gitlab-root-token"
fi
