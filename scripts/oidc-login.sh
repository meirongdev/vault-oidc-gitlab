#!/usr/bin/env bash
# Log in to Vault as a GitLab user through the real OIDC flow, without a browser:
#   Vault auth_url -> GitLab sign-in -> /oauth/authorize -> Vault callback.
# Prints the Vault token on stdout. Used by scripts/verify.sh, scripts/demo-mr.sh
# and `make login`.
# GitLab enforces two-factor authentication: the one-time code is computed from
# the user's TOTP secret in .secrets/gitlab-totp.json, or taken from GITLAB_OTP.
# Vault then asks for its own second factor (Login MFA on auth/oidc): computed
# from .secrets/vault-totp.json, or taken from VAULT_OTP ("-" answers nothing).
#
#   scripts/oidc-login.sh bob
#   VAULT_TOKEN=$(scripts/oidc-login.sh bob) vault token lookup
#   GITLAB_OTP=123456 VAULT_OTP=654321 scripts/oidc-login.sh bob   # codes from your own authenticators
source "$(dirname "$0")/lib.sh"
require curl jq python3

user="${1:?usage: oidc-login.sh USERNAME}"
users_file="$SECRETS_DIR/gitlab-users.json"
# The user's GitLab password on stdout (root's is kept apart from the others).
password() {
  if [ "$user" = root ]; then cat "$SECRETS_DIR/gitlab-root-password"; else jq -r --arg u "$user" '.[$u]' "$users_file"; fi
}
[ "$user" = root ] || [ "$(jq -r --arg u "$user" '.[$u] // empty' "$users_file")" ] || die "unknown user $user"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
jar="$work/cookies"
redirect="http://localhost:8250/oidc/callback" # the CLI redirect URI
nonce="$(rand 20)"

# GitLab accepts one code per user per 30 s window (replay protection). If this
# user already signed in during the current window, wait for the next one
# (1 s margin for clock skew between this machine and GitLab).
last_use="$SECRETS_DIR/.totp-last-use-$user"
same_window() { [ $((($(date +%s) - 1) / 30)) -le $((($(cat "$last_use") + 1) / 30)) ]; }
if [ -z "${GITLAB_OTP:-}" ] && [ -s "$last_use" ] && same_window; then
  printf 'Waiting for the next one-time code window...\n' >&2
  while same_window; do sleep 1; done
fi

# 1. Vault builds the GitLab authorization URL (state + nonce bound to this login).
auth_url="$(jq -nc --arg r "$redirect" --arg n "$nonce" '{role: "gitlab", redirect_uri: $r, client_nonce: $n}' |
  curl -fsS -X POST --data @- "$VAULT_URL/v1/auth/oidc/oidc/auth_url" | jq -r .data.auth_url)"
[ -n "$auth_url" ] && [ "$auth_url" != "null" ] || die "Vault returned no auth_url"

# 2. Sign in to GitLab (password via stdin, never in argv).
csrf="$(curl -fsS -c "$jar" -b "$jar" "$GITLAB_URL/users/sign_in" |
  sed -nE 's/.*name="authenticity_token" value="([^"]+)".*/\1/p' | head -1)"
[ -n "$csrf" ] || die "no CSRF token on the GitLab sign-in page"
password | tr -d '\n' |
  curl -fsS -o "$work/signin.html" -c "$jar" -b "$jar" -X POST "$GITLAB_URL/users/sign_in" \
    --data-urlencode "authenticity_token=$csrf" \
    --data-urlencode "user[login]=$user" \
    --data-urlencode "user[password]@-"

# 2b. Second factor: the password was right, GitLab now asks for the TOTP code
#     (a Vue form that posts back to /users/sign_in with the page's CSRF token).
if grep -q 'id="js-2fa"' "$work/signin.html"; then
  csrf="$(sed -nE 's/.*name="csrf-token" content="([^"]+)".*/\1/p' "$work/signin.html" | head -1)"
  [ -n "$csrf" ] || die "no CSRF token on the GitLab two-factor page"
  if [ -n "${GITLAB_OTP:-}" ]; then code="$GITLAB_OTP"; else code="$(totp_secret "$user" | totp)"; fi
  status="$(printf '%s' "$code" |
    curl -sS -o /dev/null -w '%{http_code}' -c "$jar" -b "$jar" -X POST "$GITLAB_URL/users/sign_in" \
      --data-urlencode "authenticity_token=$csrf" \
      --data-urlencode "user[otp_attempt]@-" \
      --data-urlencode "user[remember_me]=0")"
  [ "$status" = 302 ] || die "GitLab rejected the one-time code for $user (HTTP $status; each code works once per 30 s)"
  [ -n "${GITLAB_OTP:-}" ] || date +%s >"$last_use"
fi

# 3. Authorize (the Vault app is "trusted": no consent screen) -> redirect with code.
#    GitLab answers either with a 302 or with a "Redirecting" page + JS redirect.
location="$(curl -sS -o "$work/authorize.html" -w '%{redirect_url}' -c "$jar" -b "$jar" "$auth_url")"
if [ -z "$location" ]; then
  location="$(sed -nE 's/.*let redirectUri = "([^"]+)".*/\1/p' "$work/authorize.html" | head -1)"
fi
case "$location" in
  "$redirect"*) ;;
  *) die "GitLab did not redirect back to Vault (sign-in failed?): ${location:-none}" ;;
esac
query="${location#*\?}"

# 4. Hand code + state to Vault, as the CLI's local listener would.
resp="$(curl -sS "$VAULT_URL/v1/auth/oidc/oidc/callback?${query}&client_nonce=${nonce}")"
token="$(jq -r '.auth.client_token // empty' <<<"$resp")"

# 5. Vault Login MFA: Vault holds the token back until its own TOTP code (a seed
#    GitLab never saw) is submitted to sys/mfa/validate. The code goes in on stdin.
mfa_request="$(jq -r '.auth.mfa_requirement.mfa_request_id // empty' <<<"$resp")"
if [ -z "$token" ] && [ -n "$mfa_request" ]; then
  method="$(jq -r '[.auth.mfa_requirement.mfa_constraints[].any[] | select(.type == "totp") | .id][0] // empty' <<<"$resp")"
  [ -n "$method" ] || die "Vault asks for an MFA method this script cannot answer: $(jq -c .auth.mfa_requirement <<<"$resp")"
  case "${VAULT_OTP:-}" in
    -) die "Vault requires its own second factor (Login MFA) for $user; none given" ;;
    "") vcode="$(vault_totp_secret "$user" | totp)" ;;
    *) vcode="$VAULT_OTP" ;;
  esac
  resp="$(printf '%s\n' "$vcode" | jq -Rn --arg r "$mfa_request" --arg m "$method" \
    '{mfa_request_id: $r, mfa_payload: {($m): [input]}}' |
    curl -sS -X POST --data @- "$VAULT_URL/v1/sys/mfa/validate")"
  token="$(jq -r '.auth.client_token // empty' <<<"$resp")"
  [ -n "$token" ] || die "Vault rejected the MFA code for $user: $(jq -c '.errors // .' <<<"$resp")"
fi
[ -n "$token" ] || die "Vault rejected the login for $user: $(jq -c '.errors // .' <<<"$resp")"
printf '%s\n' "$token"
