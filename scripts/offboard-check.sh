#!/usr/bin/env bash
# Before someone leaves: what stops working when their GitLab account is
# blocked (design doc, "GitLab 权限分级", 离职：流水线不受影响).
#
#   scripts/offboard-check.sh USER     exit 2 if something blocks the offboarding
#
# BLOCKER  a pipeline breaks as soon as the account is blocked: migrate first
# WARN     breaks later (account deletion) or leaves nobody in charge
#
# A personal PAT counts as used by a pipeline when GitLab saw it from a CI
# range (CI_CIDRS in lib.sh). GitLab keeps only the last few addresses, so a
# clean result is evidence, not proof: pipelines must use bot credentials.
source "$(dirname "$0")/lib.sh"
require curl jq python3

user="${1:-}"
[ -n "$user" ] || die "usage: offboard-check.sh USER"
uid="$(gl_api GET "/users?username=$user" | jq -r '.[0].id // empty')"
[ -n "$uid" ] || die "no GitLab user $user"

blockers=0 warnings=0
row() { printf '  %-8s %-17s %s\n' "$@"; }
blocker() { blockers=$((blockers + 1)); row BLOCKER "$1" "$2"; }
warning() { warnings=$((warnings + 1)); row WARN "$1" "$2"; }
from_ci() { # JSON array of addresses on stdin -> the ones inside CI_CIDRS
  CI_CIDRS="$CI_CIDRS" python3 -I -c '
import ipaddress, json, os, sys
nets = [ipaddress.ip_network(c) for c in os.environ["CI_CIDRS"].split()]
print(" ".join(a for a in json.load(sys.stdin) or [] if any(ipaddress.ip_address(a) in n for n in nets)))'
}

log "Offboarding check for $user (GitLab ID $uid; CI ranges: $CI_CIDRS)"

# --- personal and impersonation tokens: stop working the moment the account is blocked
while IFS= read -r t; do
  name="$(jq -r .name <<<"$t")"; scopes="$(jq -r '.scopes | join(",")' <<<"$t")"
  ci="$(jq -c '.last_used_ips' <<<"$t" | from_ci)"
  if [ -n "$ci" ]; then
    blocker token "$name ($scopes) was used from CI: $ci — replace it with a group or project access token"
  else
    row ok token "$name ($scopes), last used $(jq -r '.last_used_at // "never"' <<<"$t") from $(jq -r '(.last_used_ips // []) | join(",")' <<<"$t")"
  fi
done < <({ gl_api GET "/personal_access_tokens?user_id=$uid&state=active&per_page=100"
  gl_api GET "/users/$uid/impersonation_tokens?state=active&per_page=100"; } | jq -c '.[]')

# --- what this account owns in each project: schedules and trigger tokens run as their owner
while IFS=$'\t' read -r pid ppath; do
  while IFS= read -r sch; do
    desc="$(jq -r '"\(.description) (\(.cron), ref \(.ref))"' <<<"$sch")"
    if [ "$(jq -r .active <<<"$sch")" = true ]; then
      blocker schedule "$ppath: $desc runs as $user — another maintainer takes ownership"
    else
      warning schedule "$ppath: $desc (inactive) is owned by $user"
    fi
  done < <(gl_api GET "/projects/$pid/pipeline_schedules?per_page=100" |
    jq -c --arg u "$user" '.[] | select(.owner.username == $u)')
  while IFS= read -r trig; do
    blocker trigger "$ppath: trigger token \"$(jq -r .description <<<"$trig")\" runs pipelines as $user"
  done < <(gl_api GET "/projects/$pid/triggers?per_page=100" | jq -c --arg u "$user" '.[] | select(.owner.username == $u)')
done < <(gl_api GET "/projects?per_page=100&simple=true" | jq -r '.[] | [.id, .path_with_namespace] | @tsv')

# --- personal projects: kept while the account is blocked, deleted with it
while IFS= read -r ppath; do
  warning project "$ppath is in $user's personal namespace: deleted with the account, move it to a group first"
done < <(gl_api GET "/users/$uid/projects?per_page=100" | jq -r '.[].path_with_namespace')

# --- who is left in charge: Owners/Maintainers, and authorization groups (any role)
others() { # others KIND ID MIN_LEVEL -> active people other than $user with at least MIN_LEVEL
  gl_api GET "/$1/$2/members/all?per_page=100" | jq -r --arg u "$user" --argjson min "$3" \
    '[.[] | select(.username != $u and .state == "active" and .access_level >= $min and (.username | test("_bot_") | not))] | map(.username) | join(" ")'
}
admins="$(gl_api GET "/users?admins=true&per_page=100" | jq -r '.[].username')"
without_admins() { local u; for u in $1; do grep -qx "$u" <<<"$admins" || printf '%s ' "$u"; done; }
while IFS= read -r m; do
  kind="$(jq -r 'if .source_type == "Project" then "projects" else "groups" end' <<<"$m")"
  id="$(jq -r .source_id <<<"$m")"; level="$(jq -r .access_level <<<"$m")"
  if [ "$kind" = projects ]; then path="$(gl_api GET "/projects/$id" | jq -r .path_with_namespace)"
  else path="$(gl_api GET "/groups/$id" | jq -r .full_path)"; fi
  if [[ "$path" == access/* ]]; then
    # Instance admins are not a fallback: they are separate accounts, not team members.
    [ -n "$(without_admins "$(others "$kind" "$id" 1)")" ] ||
      warning access "$user is the last member of $path: nobody keeps this access"
  elif [ "$level" -ge 40 ]; then
    [ -n "$(without_admins "$(others "$kind" "$id" 40)")" ] ||
      warning maintainer "$user is the only Maintainer/Owner of $path: nobody can merge or change settings"
  fi
done < <(gl_api GET "/users/$uid/memberships?per_page=100" | jq -c '.[]')

row manual jenkins "not deployed here: Authorize Project run-as $user, Jenkins API tokens of $user (design doc, Jenkins 接入)"

if [ "$blockers" -gt 0 ]; then
  warn "$blockers blocker(s), $warnings warning(s): migrate the blockers before blocking $user (an incident: make gitlab-lockout first)"
  exit 2
fi
ok "No pipeline depends on $user ($warnings warning(s)); next: remove from groups, then block (do not delete yet)"
