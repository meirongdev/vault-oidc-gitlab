#!/usr/bin/env bash
# Lock someone out of GitLab and Vault at once, e.g. when their GitLab
# credentials are lost or stolen (design doc, "GitLab 权限分级", 应急), or let
# them back in.
#
#   scripts/gitlab-lockout.sh lock USER     block in GitLab, disable the Vault
#                                           entity, revoke its tokens and leases,
#                                           list the last 7 days of activity
#   scripts/gitlab-lockout.sh unlock USER   unblock and re-enable the entity
#
# GitLab part: the GitLab admin token. Vault part: a vault-admins token in
# VAULT_TOKEN, or an OIDC login as OPERATOR (default alice), revoked on exit.
source "$(dirname "$0")/lib.sh"
require curl jq

action="${1:-}"; user="${2:-}"
case "$action" in lock | unlock) ;; *) die "usage: gitlab-lockout.sh lock|unlock USER" ;; esac
[ -n "$user" ] || die "usage: gitlab-lockout.sh lock|unlock USER"

uid="$(gl_api GET "/users?username=$user" | jq -r '.[0].id // empty')"
[ -n "$uid" ] || die "no GitLab user $user"
[ "$uid" != 1 ] || die "refusing to lock out root (the GitLab admin used by this script)"

operator="${OPERATOR:-alice}"
if [ -n "${VAULT_TOKEN:-}" ]; then
  vault_token="$VAULT_TOKEN"
else
  [ "$operator" != "$user" ] || die "$user cannot lock themselves out: set OPERATOR to another vault admin, or VAULT_TOKEN"
  vault_token="$("$ROOT_DIR/scripts/oidc-login.sh" "$operator")"
  trap 'vault_api POST auth/token/revoke-self >/dev/null 2>&1 || true' EXIT
fi
vault_api() { vault_api_as "$vault_token" "$1" "$2" ${3:+--data "$3"}; } # vault_api METHOD PATH [JSON]
vault_list() { vault_list_as "$vault_token" "$1"; } # {} when there is nothing to list

# The Vault entity of a GitLab user: its OIDC alias is named after the user's
# GitLab ID (user_claim = sub). Someone who never signed in to Vault has none.
oidc_accessor="$(vault_api GET sys/auth | jq -r '.data["oidc/"].accessor')"
entity_id="$(vault_list identity/entity-alias/id | jq -r --arg a "$oidc_accessor" --arg n "$uid" \
  '(.data.key_info // {}) | to_entries[] | select(.value.mount_accessor == $a and .value.name == $n) | .value.canonical_id' | head -1)"

if [ "$action" = unlock ]; then
  log "Letting $user back in"
  gl_api POST "/users/$uid/unblock" >/dev/null 2>&1 || true
  [ "$(gl_api GET "/users/$uid" | jq -r .state)" = active ] || die "GitLab user $user is still not active"
  ok "GitLab: $user unblocked"
  if [ -n "$entity_id" ]; then
    vault_api POST "identity/entity/id/$entity_id" '{"disabled": false}' >/dev/null
    ok "Vault: entity $entity_id enabled"
  fi
  warn "production: reset the password and the second factor before unblocking (make gitlab-creds afterwards)"
  exit 0
fi

log "Locking $user out (GitLab ID $uid)"

# 1. GitLab: sessions, PATs, SSH keys and OIDC sign-in stop working together.
if [ "$(gl_api GET "/users/$uid" | jq -r .state)" != blocked ]; then
  gl_api POST "/users/$uid/block" >/dev/null
fi
[ "$(gl_api GET "/users/$uid" | jq -r .state)" = blocked ] || die "could not block $user"
ok "GitLab: $user blocked (web sessions, tokens, SSH keys and OIDC sign-in refused)"

# 2. Vault: a disabled entity's tokens are refused right away.
if [ -z "$entity_id" ]; then
  ok "Vault: $user has no entity (never signed in), nothing to disable"
else
  vault_api POST "identity/entity/id/$entity_id" '{"disabled": true}' >/dev/null
  [ "$(vault_api GET "identity/entity/id/$entity_id" | jq -r .data.disabled)" = true ] || die "entity $entity_id still enabled"
  ok "Vault: entity $entity_id disabled"

  # 3. Revoke its tokens: their leases (database users, certificates) go with them.
  revoked=0
  for accessor in $(vault_list auth/token/accessors | jq -r '.data.keys // [] | .[]'); do
    owner="$(vault_api POST auth/token/lookup-accessor "{\"accessor\": \"$accessor\"}" 2>/dev/null |
      jq -r '.data.entity_id // empty')" || continue
    [ "$owner" = "$entity_id" ] || continue
    vault_api POST auth/token/revoke-accessor "{\"accessor\": \"$accessor\"}" >/dev/null
    revoked=$((revoked + 1))
  done
  ok "Vault: $revoked token(s) of the entity revoked, with their leases"
fi

# 4. Where to start the clean-up: what this account did in the last 7 days.
since="$(date -v-7d +%F 2>/dev/null || date -d '-7 days' +%F)"
log "GitLab activity of $user since $since (start of the clean-up list)"
gl_api GET "/users/$uid/events?after=$since&per_page=100" | jq -r '.[] |
  "  \(.created_at[:19])  \(.action_name)  \(.target_type // "") \(.target_title // .push_data.ref // "")  project \(.project_id)"'
while IFS=$'\t' read -r pid ppath; do
  gl_api GET "/projects/$pid/pipelines?username=$user&updated_after=${since}T00:00:00Z&per_page=100" |
    jq -r --arg p "$ppath" '.[] | "  \(.created_at[:19])  pipeline \(.id) on \(.ref) (\(.status))  \($p)"'
done < <(gl_api GET "/projects?per_page=100&simple=true" | jq -r '.[] | [.id, .path_with_namespace] | @tsv')
cat <<EOF
  Next: close their MRs, delete branches and tags they pushed, cancel their
  pipelines, rotate what those pipelines could read; make gitlab-creds.
  Let them back in: make gitlab-unlock AS=$user
EOF
