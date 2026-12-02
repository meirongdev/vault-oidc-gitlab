#!/usr/bin/env bash
# Log in to Vault as a GitLab user through the real OIDC flow, without a browser:
#   Vault auth_url -> GitLab sign-in -> /oauth/authorize -> Vault callback.
# Prints the Vault token on stdout. Used by scripts/verify.sh.
#
#   scripts/oidc-login.sh bob
#   VAULT_TOKEN=$(scripts/oidc-login.sh bob) vault token lookup
source "$(dirname "$0")/lib.sh"
require curl jq

user="${1:?usage: oidc-login.sh USERNAME}"
users_file="$SECRETS_DIR/gitlab-users.json"
[ "$(jq -r --arg u "$user" '.[$u] // empty' "$users_file")" ] || die "unknown user $user"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
jar="$work/cookies"
redirect="http://localhost:8250/oidc/callback" # the CLI redirect URI
nonce="$(rand 20)"

# 1. Vault builds the GitLab authorization URL (state + nonce bound to this login).
auth_url="$(jq -nc --arg r "$redirect" --arg n "$nonce" '{role: "gitlab", redirect_uri: $r, client_nonce: $n}' |
  curl -fsS -X POST --data @- "$VAULT_URL/v1/auth/oidc/oidc/auth_url" | jq -r .data.auth_url)"
[ -n "$auth_url" ] && [ "$auth_url" != "null" ] || die "Vault returned no auth_url"

# 2. Sign in to GitLab (password via stdin, never in argv).
csrf="$(curl -fsS -c "$jar" -b "$jar" "$GITLAB_URL/users/sign_in" |
  sed -nE 's/.*name="authenticity_token" value="([^"]+)".*/\1/p' | head -1)"
[ -n "$csrf" ] || die "no CSRF token on the GitLab sign-in page"
jq -r --arg u "$user" '.[$u]' "$users_file" | tr -d '\n' |
  curl -fsS -o /dev/null -c "$jar" -b "$jar" -X POST "$GITLAB_URL/users/sign_in" \
    --data-urlencode "authenticity_token=$csrf" \
    --data-urlencode "user[login]=$user" \
    --data-urlencode "user[password]@-"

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
[ -n "$token" ] || die "Vault rejected the login for $user: $(jq -c '.errors // .' <<<"$resp")"
printf '%s\n' "$token"
