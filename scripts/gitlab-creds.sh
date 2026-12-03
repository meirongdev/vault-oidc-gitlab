#!/usr/bin/env bash
# Inventory of every long-lived GitLab credential, checked against the rules in
# the design doc ("GitLab 权限分级", 凭据盘点). Someone who steals a session
# first adds a PAT or an SSH key, which outlives the session and a password
# reset; GitLab CE cannot cap PAT lifetime or force SSH keys to expire
# (Ultimate), so this script does.
#
#   scripts/gitlab-creds.sh            report; exit 2 if anything breaks a rule
#   REVOKE=1 scripts/gitlab-creds.sh   also revoke what breaks a rule
#
# Production: run it on a schedule and alert on exit 2. Uses the GitLab admin
# token; lists at most 100 items per call (enough for the demo).
source "$(dirname "$0")/lib.sh"
require curl jq

MAX_PAT_DAYS=7
REVOKE="${REVOKE:-0}"
violations=0

row() { printf '  %-9s %-14s %-26s %s\n' "$@"; }
flag() { # flag KIND OWNER NAME REASON REVOKE_METHOD REVOKE_PATH
  violations=$((violations + 1))
  row "VIOLATION" "$1" "$2" "$3 — $4"
  if [ "$REVOKE" = 1 ]; then
    gl_api "$5" "$6" >/dev/null && ok "revoked: $1 $3 of $2"
  fi
}
days_between() { # days_between ISO_DATE_A ISO_DATE_B
  python3 -I -c 'import sys, datetime as d; f = lambda s: d.date.fromisoformat(s[:10]); print((f(sys.argv[2]) - f(sys.argv[1])).days)' "$1" "$2"
}

users="$(gl_api GET "/users?per_page=100&without_project_bots=false")"
username() { jq -r --argjson id "$1" '[.[] | select(.id == $id)][0].username // "user \($id)"' <<<"$users"; }
is_bot() { [ "$(jq -r --argjson id "$1" '[.[] | select(.id == $id)][0].bot // false' <<<"$users")" = true ]; }

# Core people: instance admins, Maintainers of acme/vault-config, Vault admins.
# Their api-scoped PATs can merge and run apply: losing one loses core access.
project="${VAULT_CONFIG_PROJECT//\//%2F}"
core="$(
  {
    jq -r '.[] | select(.is_admin) | .username' <<<"$users"
    gl_api GET "/projects/$project/members/all?per_page=100" | jq -r '.[] | select(.access_level >= 40) | .username'
    { gl_api GET "/groups/access%2Fvault%2Fadmins/members/all?per_page=100" 2>/dev/null || echo '[]'; } | jq -r '.[] | select(.state == "active") | .username'
  } | sort -u
)"
is_core() { grep -qx "$1" <<<"$core"; }

log "GitLab credentials (rules: design doc, 凭据盘点; core people: $(tr '\n' ' ' <<<"$core"))"

# --- personal, impersonation and bot (group/project access) tokens
while IFS= read -r t; do
  id="$(jq -r .id <<<"$t")"; uid="$(jq -r .user_id <<<"$t")"; name="$(jq -r .name <<<"$t")"
  created="$(jq -r .created_at <<<"$t")"; expires="$(jq -r '.expires_at // empty' <<<"$t")"
  scopes="$(jq -r '.scopes | join(",")' <<<"$t")"; owner="$(username "$uid")"
  if [ -z "$expires" ]; then
    flag token "$owner" "$name" "no expiry" DELETE "/personal_access_tokens/$id"
  elif is_bot "$uid"; then
    row ok token "$owner" "$name ($scopes, expires $expires)"
  elif [ "$(days_between "$created" "$expires")" -gt "$MAX_PAT_DAYS" ]; then
    flag token "$owner" "$name" "lifetime over $MAX_PAT_DAYS days (expires $expires)" DELETE "/personal_access_tokens/$id"
  elif is_core "$owner" && grep -qw api <<<"$scopes" && ! { [ "$owner" = root ] && [ "$name" = bootstrap ]; }; then
    flag token "$owner" "$name" "api scope held by a core person" DELETE "/personal_access_tokens/$id"
  else
    row ok token "$owner" "$name ($scopes, expires $expires)"
  fi
done < <(gl_api GET "/personal_access_tokens?state=active&per_page=100" | jq -c '.[]')

# --- SSH keys (per user; there is no instance-wide list)
for uid in $(jq -r '.[] | select(.bot | not) | .id' <<<"$users"); do
  owner="$(username "$uid")"
  while IFS= read -r key; do
    kid="$(jq -r .id <<<"$key")"; title="$(jq -r .title <<<"$key")"; expires="$(jq -r '.expires_at // empty' <<<"$key")"
    if [ -z "$expires" ]; then
      flag ssh-key "$owner" "$title" "no expiry" DELETE "/users/$uid/keys/$kid"
    else
      row ok ssh-key "$owner" "$title (expires ${expires:0:10})"
    fi
  done < <(gl_api GET "/users/$uid/keys?per_page=100" | jq -c '.[]')
done

# --- group access tokens on the authorization tree: none (an Owner of access/
#     could mint one at Owner level and hold every authorization group)
access_tree="$(
  gl_api GET /groups/access 2>/dev/null | jq -r .id
  gl_api GET "/groups/access/descendant_groups?per_page=100" 2>/dev/null | jq -r '.[].id'
)" || true
[ -n "$access_tree" ] || { violations=$((violations + 1)); row VIOLATION group access "the authorization tree access/ does not exist"; }
for gid in $access_tree; do
  gpath="$(gl_api GET "/groups/$gid" | jq -r .full_path)"
  while IFS= read -r t; do
    tid="$(jq -r .id <<<"$t")"; name="$(jq -r .name <<<"$t")"
    flag group-token "$gpath" "$name" "no access tokens on the authorization tree" \
      DELETE "/groups/$gid/access_tokens/$tid"
  done < <(gl_api GET "/groups/$gid/access_tokens?per_page=100" | jq -c '.[] | select(.active)')
done

# --- per project: deploy tokens, deploy keys, pipeline trigger tokens
while IFS= read -r p; do
  pid="$(jq -r .id <<<"$p")"; ppath="$(jq -r .path_with_namespace <<<"$p")"
  while IFS= read -r t; do
    tid="$(jq -r .id <<<"$t")"; name="$(jq -r .name <<<"$t")"
    if [ -z "$(jq -r '.expires_at // empty' <<<"$t")" ]; then
      flag deploy-token "$ppath" "$name" "no expiry" DELETE "/projects/$pid/deploy_tokens/$tid"
    else
      row ok deploy-token "$ppath" "$name (expires $(jq -r '.expires_at[:10]' <<<"$t"))"
    fi
  done < <(gl_api GET "/projects/$pid/deploy_tokens?active=true&per_page=100" | jq -c '.[]')
  while IFS= read -r key; do
    kid="$(jq -r .id <<<"$key")"; title="$(jq -r .title <<<"$key")"
    if [ -z "$(jq -r '.expires_at // empty' <<<"$key")" ]; then
      flag deploy-key "$ppath" "$title" "no expiry" DELETE "/projects/$pid/deploy_keys/$kid"
    else
      row ok deploy-key "$ppath" "$title (expires $(jq -r '.expires_at[:10]' <<<"$key"))"
    fi
  done < <(gl_api GET "/projects/$pid/deploy_keys?per_page=100" | jq -c '.[]')
  # A trigger token runs pipelines as its owner, on any branch the owner may
  # use, protected main included: an api-free backdoor into the apply pipeline.
  while IFS= read -r t; do
    tid="$(jq -r .id <<<"$t")"; owner="$(jq -r '.owner.username // "?"' <<<"$t")"
    flag trigger "$ppath" "$(jq -r .description <<<"$t") ($owner)" "pipeline trigger tokens are not used here" \
      DELETE "/projects/$pid/triggers/$tid"
  done < <(gl_api GET "/projects/$pid/triggers?per_page=100" | jq -c '.[]')
done < <(gl_api GET "/projects?per_page=100&simple=true" | jq -c '.[]')

# --- instance settings that remove whole classes of credentials
[ "$(gl_api GET /application/settings | jq -r .disable_feed_token)" = true ] ||
  { violations=$((violations + 1)); row VIOLATION setting instance "disable_feed_token is off (feed tokens never expire)"; }

if [ "$violations" -gt 0 ] && [ "$REVOKE" != 1 ]; then
  warn "$violations credential(s) break a rule; revoke with: make gitlab-creds REVOKE=1"
  exit 2
fi
ok "GitLab credentials: $violations violation(s)$([ "$REVOKE" = 1 ] && echo ', revoked')"
