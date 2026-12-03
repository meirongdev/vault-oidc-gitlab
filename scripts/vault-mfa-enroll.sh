#!/usr/bin/env bash
# Enroll people in Vault Login MFA (design doc, "Vault Login MFA"): Vault
# generates each person's TOTP seed for their entity. GitLab never sees it.
#
#   scripts/vault-mfa-enroll.sh USER...             enroll; skips someone already enrolled
#   REENROLL=1 scripts/vault-mfa-enroll.sh USER     destroy the old seed first (new or lost
#                                                   phone, seed possibly exposed)
#
# The entity: Vault creates it at the person's first sign-in attempt, which
# stops at the MFA step (alias = GitLab user ID, the OIDC sub GitLab signed).
# Someone who never tried has none: with a root token (bootstrap, break-glass)
# this script creates it, with the same alias; a vault admin cannot (see
# vault-config/policies/vault-operator.hcl) and asks the person to try once.
#
# Vault token: VAULT_TOKEN, else an OIDC login as OPERATOR (default alice),
# revoked on exit. The GitLab user ID comes from the GitLab admin API.
# Demo: seeds are kept in .secrets/vault-totp.json so scripts can compute codes
# (`make vault-otp AS=<user>`). Production: the otpauth URL goes to the person
# over a trusted channel, they scan it, and nobody keeps the seed.
source "$(dirname "$0")/lib.sh"
require curl jq

[ $# -ge 1 ] || die "usage: vault-mfa-enroll.sh USER..."
REENROLL="${REENROLL:-0}"
seeds="$SECRETS_DIR/vault-totp.json"

if [ -n "${VAULT_TOKEN:-}" ]; then
  vault_token="$VAULT_TOKEN"
else
  vault_token="$("$ROOT_DIR/scripts/oidc-login.sh" "${OPERATOR:-alice}")"
  trap 'vault_api POST auth/token/revoke-self >/dev/null 2>&1 || true' EXIT
fi
vault_api() { vault_api_as "$vault_token" "$@"; }        # vault_api METHOD PATH [curl args]
vault_post() { vault_api POST "$1" --data @-; }          # JSON body on stdin
vault_list() { vault_list_as "$vault_token" "$1"; }      # {} when there is nothing to list

oidc_accessor="$(vault_api GET sys/auth | jq -r '.data["oidc/"].accessor')"
methods="$(vault_list identity/mfa/method/totp | jq -r '.data.keys // [] | .[]')"
[ -n "$methods" ] && [ "$(wc -l <<<"$methods" | tr -d ' ')" = 1 ] ||
  die "expected exactly one TOTP MFA method (bootstrap/vault/mfa.tf), found: ${methods:-none}"
method_id="$methods"

has_seed() { [ -s "$seeds" ] && jq -e --arg u "$1" 'has($u)' "$seeds" >/dev/null; }
# Keep the seed out of argv: it only passes through shell builtins and stdin.
store_seed() { # store_seed USER SEED
  local tmp="$seeds.tmp"
  { [ -s "$seeds" ] && jq -r 'to_entries[] | "\(.key)\t\(.value)"' "$seeds"; printf '%s\t%s\n' "$1" "$2"; } |
    jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add' >"$tmp"
  mv "$tmp" "$seeds"
}

for user in "$@"; do
  log "Vault Login MFA: $user"
  uid="$(gl_api GET "/users?username=$user" | jq -r '.[0].id // empty')"
  [ -n "$uid" ] || die "no GitLab user $user"

  # 1. The entity, found through its OIDC alias (name = GitLab user ID).
  entity_id="$(vault_list identity/entity-alias/id | jq -r --arg a "$oidc_accessor" --arg n "$uid" \
    '(.data.key_info // {}) | to_entries[] | select(.value.mount_accessor == $a and .value.name == $n) | .value.canonical_id' | head -1)"
  if [ -z "$entity_id" ]; then
    entity_id="$(jq -n --arg u "$user" --arg id "$uid" '{name: $u, metadata: {gitlab_username: $u, gitlab_id: $id}}' |
      vault_post identity/entity 2>/dev/null | jq -r '.data.id // empty')" || true
    [ -n "$entity_id" ] || die "$user has no Vault entity yet and this token may not create one: ask $user to sign in to Vault once (it stops at the MFA step and Vault creates the entity), then rerun"
    jq -n --arg n "$uid" --arg a "$oidc_accessor" --arg e "$entity_id" '{name: $n, mount_accessor: $a, canonical_id: $e}' |
      vault_post identity/entity-alias >/dev/null
    ok "entity $entity_id created with OIDC alias $uid (GitLab ID)"
  fi

  # 2. The seed. Replacing one is a separate switch, and audited.
  if [ "$REENROLL" = 1 ]; then
    jq -n --arg m "$method_id" --arg e "$entity_id" '{method_id: $m, entity_id: $e}' |
      vault_post identity/mfa/method/totp/admin-destroy >/dev/null
    warn "old seed of $user destroyed (REENROLL=1)"
  fi
  resp="$(jq -n --arg m "$method_id" --arg e "$entity_id" '{method_id: $m, entity_id: $e}' |
    vault_post identity/mfa/method/totp/admin-generate)"
  url="$(jq -r '.data.url // empty' <<<"$resp")"
  if [ -z "$url" ]; then
    # Vault answers with a warning, not an error, when the entity has a seed.
    jq -e '.warnings // [] | any(test("already has a secret"))' <<<"$resp" >/dev/null ||
      die "Vault generated no seed for $user: $(jq -c . <<<"$resp")"
    has_seed "$user" || die "$user is enrolled, but the demo seed is not in .secrets/vault-totp.json: replace it with REENROLL=1"
    ok "$user is already enrolled (REENROLL=1 replaces the seed)"
    continue
  fi
  secret="${url##*secret=}"; secret="${secret%%&*}"
  store_seed "$user" "$secret"
  ok "$user enrolled; demo seed in .secrets/vault-totp.json (code: make vault-otp AS=$user)"
done
