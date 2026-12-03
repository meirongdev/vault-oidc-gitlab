#!/usr/bin/env bash
# Step 3: people, the authorization group tree access/ and its blocked Owner, the
# code group acme/, the Vault OIDC application, acme/vault-config, two runners,
# and TOTP two-factor enrollment for root and the demo users.
source "$(dirname "$0")/lib.sh"
require terraform jq curl kubectl

TF_DIR="$ROOT_DIR/bootstrap/gitlab"
mkdir -p "$SECRETS_DIR/tfstate"

# Initial passwords for the demo users (only ever stored in .secrets/).
users_file="$SECRETS_DIR/gitlab-users.json"
if [ ! -s "$users_file" ]; then
  rand_json 20 "" alice bob carol eve >"$users_file"
fi

# main is protected only after the initial commit exists (see vault-bootstrap.sh).
protect_main=false
if gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}/repository/branches/main" >/dev/null 2>&1; then
  protect_main=true
fi

log "Applying bootstrap/gitlab (protect_main=$protect_main)"
terraform -chdir="$TF_DIR" init -input=false -upgrade=false >/dev/null
TF_VAR_gitlab_token="$(gitlab_token)" \
TF_VAR_user_passwords="$(cat "$users_file")" \
TF_VAR_protect_main="$protect_main" \
  terraform -chdir="$TF_DIR" apply -input=false -auto-approve

client_id="$(terraform -chdir="$TF_DIR" output -raw oidc_client_id)"

# Two-factor authentication for everyone, with no grace period. Set here, not in
# Terraform: on create the provider leaves out two_factor_grace_period = 0, and
# GitLab refuses to require 2FA without it (bootstrap/gitlab/main.tf).
if ! gl_api GET /application/settings |
  jq -e '.require_two_factor_authentication and .two_factor_grace_period == 0' >/dev/null; then
  gl_api PUT /application/settings --data require_two_factor_authentication=true \
    --data two_factor_grace_period=0 >/dev/null
fi
ok "Two-factor authentication required for everyone, no grace period"

# root became an Owner of access/ by creating it, and would inherit every
# authorization group (Vault admin included) through the OIDC groups claim.
# Terraform made the blocked account access-owner its Owner; root now leaves.
access_id="$(terraform -chdir="$TF_DIR" output -raw access_group_id)"
root_id="$(gl_api GET "/users?username=root" | jq -r '.[0].id')"
if gl_api GET "/groups/$access_id/members/$root_id" >/dev/null 2>&1; then
  log "Removing root from access/"
  gl_api DELETE "/groups/$access_id/members/$root_id" >/dev/null
fi
owners="$(gl_api GET "/groups/$access_id/members?per_page=100" | jq -r '[.[] | select(.access_level == 50) | "\(.username):\(.state)"] | join(" ")')"
[ "$owners" = "access-owner:blocked" ] || die "access/ Owners should be only the blocked access-owner, found: $owners"
ok "access/ has no human members; Owner: access-owner (blocked)"

# GitLab has no API flag for "trusted" applications (skip the consent screen for
# a first-party app) and admin-created users may be forced to change their
# password at first sign-in. Fix both once via the Rails console.
marker="$SECRETS_DIR/.gitlab-app-trusted-$client_id"
if [ ! -f "$marker" ]; then
  log "Marking the Vault OIDC application as trusted (gitlab-rails runner)"
  k -n gitlab exec gitlab-0 -c gitlab -- gitlab-rails runner "
    app = Doorkeeper::Application.find_by!(uid: '$client_id')
    app.update!(trusted: true)
    User.where(username: %w[alice bob carol eve]).update_all(password_expires_at: nil)
    puts 'OK'
  " 2>/dev/null | grep -q OK || die "failed to mark application as trusted"
  touch "$marker"
fi

# Two-factor authentication is enforced (bootstrap/gitlab). GitLab has no API to
# enroll someone, so root and the demo users get a TOTP secret through the Rails
# console. The secrets stay in .secrets/ so scripts can sign in without a phone;
# `make otp AS=<user>` prints the current code for a browser sign-in. Secrets go
# in over stdin, never in argv. Someone who enrolled in the UI is left alone.
totp_file="$SECRETS_DIR/gitlab-totp.json"
if [ ! -s "$totp_file" ]; then
  rand_json 32 A-Z2-7 root alice bob carol eve >"$totp_file"
fi
tfa_pending() { # users from gitlab-totp.json without two-factor authentication
  local u
  for u in $(jq -r 'keys[]' "$totp_file"); do
    [ "$(gl_api GET "/users?username=$u" | jq -r '.[0].two_factor_enabled')" = true ] || echo "$u"
  done
}
pending="$(tfa_pending)"
if [ -n "$pending" ]; then
  log "Enrolling TOTP two-factor authentication: $(tr '\n' ' ' <<<"$pending")"
  out="$(k -n gitlab exec -i gitlab-0 -c gitlab -- gitlab-rails runner '
    JSON.parse(STDIN.read).each do |name, secret|
      u = User.find_by_username!(name)
      next if u.two_factor_enabled?
      u.otp_secret = secret
      u.otp_secret_expires_at = nil
      u.otp_required_for_login = true
      u.save!
    end
    puts "ENROLLED"
  ' <"$totp_file" 2>/dev/null)"
  grep -qx ENROLLED <<<"$out" || die "failed to enroll TOTP"
  [ -z "$(tfa_pending)" ] || die "two-factor authentication still off for: $(tfa_pending | tr '\n' ' ')"
fi
ok "Two-factor authentication enrolled for: $(jq -r 'keys | join(", ")' "$totp_file")"

ok "GitLab bootstrap complete (OIDC client_id=$client_id)"
