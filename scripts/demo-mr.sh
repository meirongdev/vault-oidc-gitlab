#!/usr/bin/env bash
# The team workflow, end to end, through the GitLab API:
#
#   1. bob (acme/app-team, Developer) changes the TTL of the "readonly" DB role on a
#      branch and opens an MR. The MR pipeline runs a read-only `terraform plan`.
#   2. bob can neither push to main, nor merge, nor run the apply job.
#   3. alice (acme/vault-admins, Maintainer) approves and merges.
#   4. The main pipeline plans with the write role; alice plays the manual apply job.
#   5. The change is live: bob's next readonly credentials have the new TTL.
#
# Each run toggles readonly.default_ttl between 3600 and 1800.
source "$(dirname "$0")/lib.sh"
require curl jq

PROJECT="$(gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}" | jq -r .id)"
P="/projects/$PROJECT"

# --- short-lived PATs for bob and alice (admin API), revoked on exit -----------
declare -A PAT PAT_ID
cleanup() {
  for u in "${!PAT_ID[@]}"; do gl_api DELETE "/personal_access_tokens/${PAT_ID[$u]}" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT
for u in bob alice; do
  uid="$(gl_api GET "/users?username=$u" | jq -r '.[0].id')"
  resp="$(gl_api POST "/users/$uid/personal_access_tokens" \
    --data-urlencode "name=demo-mr-$(date +%s)" --data "scopes[]=api" \
    --data "expires_at=$(date -v+1d +%F 2>/dev/null || date -d tomorrow +%F)")"
  PAT[$u]="$(jq -r .token <<<"$resp")" PAT_ID[$u]="$(jq -r .id <<<"$resp")"
done
as() { local u="$1"; shift; gl_api_as "${PAT[$u]}" "$@"; }
code_as() { # code_as USER METHOD PATH [curl args] -> HTTP status only
  local u="$1" m="$2" p="$3"; shift 3
  curl -s -o /dev/null -w '%{http_code}' -X "$m" -H @<(printf 'PRIVATE-TOKEN: %s\n' "${PAT[$u]}") "$GITLAB_URL/api/v4$p" "$@"
}

wait_job() { # wait_job PIPELINE_ID JOB_NAME WANTED_STATUS... -> prints job id
  local pid="$1" name="$2"; shift 2
  local start=$SECONDS job st
  while :; do
    job="$(gl_api GET "$P/pipelines/$pid/jobs?per_page=50" | jq -c --arg n "$name" '[.[] | select(.name==$n)] | max_by(.id)')"
    st="$(jq -r .status <<<"$job")"
    for want in "$@"; do [ "$st" = "$want" ] && { jq -r .id <<<"$job"; return 0; }; done
    case "$st" in failed | canceled | skipped) die "job $name in pipeline $pid: $st ($GITLAB_URL/$VAULT_CONFIG_PROJECT/-/jobs/$(jq -r .id <<<"$job"))" ;; esac
    [ $((SECONDS - start)) -lt 900 ] || die "timed out waiting for job $name ($st)"
    sleep 5
  done
}
plan_summary() { # plan_summary JOB_ID
  # strip ANSI colours and GitLab's per-line timestamp prefix
  gl_api GET "$P/jobs/$1/trace" | sed -E 's/\x1b\[[0-9;]*m//g; s/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z [0-9A-Z+]+ ?//' |
    grep -E '^\s+[~+-] (default_ttl|max_ttl)|will be updated|^Plan:|No changes' | sed 's/^/      /'
}

# --- 1. bob proposes a change ----------------------------------------------------
current="$(gl_api GET "$P/repository/files/database.tf/raw?ref=main")"
old_ttl="$(awk '/"readonly" = \{/{f=1} f && /default_ttl/{print $3; exit}' <<<"$current")"
new_ttl=$([ "$old_ttl" = 3600 ] && echo 1800 || echo 3600)
updated="$(awk -v n="$new_ttl" '/"readonly" = \{/{f=1} f && /default_ttl/ && !d {sub(/= [0-9]+/, "= " n); d=1} {print}' <<<"$current")"$'\n'
branch="bob/readonly-ttl-$new_ttl-$(date +%s)"

log "bob: readonly.default_ttl $old_ttl -> $new_ttl on branch $branch"
jq -n --arg b "$branch" --arg c "$updated" --arg m "database: readonly creds default_ttl ${old_ttl}s -> ${new_ttl}s" \
  '{branch: $b, start_branch: "main", commit_message: $m,
    actions: [{action: "update", file_path: "database.tf", content: $c}]}' |
  as bob POST "$P/repository/commits" -H 'Content-Type: application/json' --data @- >/dev/null
mr="$(jq -n --arg b "$branch" --arg t "Shorter readonly DB credentials (${old_ttl}s -> ${new_ttl}s)" \
  '{source_branch: $b, target_branch: "main", title: $t, remove_source_branch: true,
    description: "Least privilege: people get short-lived readonly MySQL accounts."}' |
  as bob POST "$P/merge_requests" -H 'Content-Type: application/json' --data @-)"
iid="$(jq -r .iid <<<"$mr")"
ok "MR !$iid opened: $(jq -r .web_url <<<"$mr")"

log "MR pipeline: plan with the read-only vault-config-plan role"
start=$SECONDS mr_pipeline=""
until [ -n "$mr_pipeline" ] && [ "$mr_pipeline" != null ]; do
  mr_pipeline="$(gl_api GET "$P/merge_requests/$iid/pipelines" | jq -r 'max_by(.id).id // empty')"
  [ $((SECONDS - start)) -lt 120 ] || die "no MR pipeline appeared"
  sleep 3
done
plan_job="$(wait_job "$mr_pipeline" plan success)"
ok "MR pipeline $mr_pipeline: plan succeeded"
plan_summary "$plan_job"

# --- 2. guardrails: bob cannot bypass review ----------------------------------------
log "Separation of duties"
c="$(jq -n '{branch: "main", commit_message: "sneaky", actions: [{action: "update", file_path: "README.md", content: "x"}]}' |
  code_as bob POST "$P/repository/commits" -H 'Content-Type: application/json' --data @-)"
[ "$c" = 403 ] && ok "bob cannot push to main (HTTP $c)" || die "bob pushed to main?! (HTTP $c)"
c="$(code_as bob PUT "$P/merge_requests/$iid/merge")"
[[ "$c" =~ ^(401|403)$ ]] && ok "bob cannot merge his own MR (HTTP $c)" || die "bob merged?! (HTTP $c)"

# --- 3. alice reviews and merges ----------------------------------------------------
log "alice: approve and merge"
as alice POST "$P/merge_requests/$iid/approve" >/dev/null && ok "approved by alice" || warn "approval API unavailable"
start=$SECONDS
until merged="$(as alice PUT "$P/merge_requests/$iid/merge" --data squash=true 2>/dev/null)"; do
  [ $((SECONDS - start)) -lt 120 ] || die "MR !$iid could not be merged"
  sleep 5 # mergeability is computed asynchronously
done
sha="$(jq -r '.merge_commit_sha // .squash_commit_sha // .sha' <<<"$merged")"
ok "merged as $sha"

# --- 4. main pipeline: plan (write role), manual apply by a maintainer --------------
log "main pipeline"
start=$SECONDS main_pipeline=""
until [ -n "$main_pipeline" ]; do
  main_pipeline="$(gl_api GET "$P/pipelines?ref=main&sha=$sha" | jq -r 'max_by(.id).id // empty')"
  [ $((SECONDS - start)) -lt 120 ] || die "no main pipeline for $sha"
  sleep 3
done
plan_job="$(wait_job "$main_pipeline" plan success)"
ok "pipeline $main_pipeline: plan succeeded"
plan_summary "$plan_job"
apply_job="$(wait_job "$main_pipeline" apply manual)"
c="$(code_as bob POST "$P/jobs/$apply_job/play")"
[ "$c" = 403 ] && ok "bob cannot run apply (HTTP $c)" || die "bob could play apply?! (HTTP $c)"
as alice POST "$P/jobs/$apply_job/play" >/dev/null
ok "alice started apply (job $apply_job)"
wait_job "$main_pipeline" apply success >/dev/null
ok "apply succeeded: $GITLAB_URL/$VAULT_CONFIG_PROJECT/-/jobs/$apply_job"

# --- 5. the change is live ------------------------------------------------------------
log "Effect in Vault"
alice_token="$("$ROOT_DIR/scripts/oidc-login.sh" alice)"
live="$(curl -fsS -H "X-Vault-Token: $alice_token" "$VAULT_URL/v1/database/roles/readonly" | jq -r .data.default_ttl)"
[ "$live" = "$new_ttl" ] && ok "alice (operator) reads database/roles/readonly: default_ttl=$live" || die "default_ttl is $live, expected $new_ttl"
bob_token="$("$ROOT_DIR/scripts/oidc-login.sh" bob)"
creds="$(curl -fsS -H "X-Vault-Token: $bob_token" "$VAULT_URL/v1/database/creds/readonly")"
ok "bob's new readonly account $(jq -r .data.username <<<"$creds") has lease_duration=$(jq -r .lease_duration <<<"$creds")s"
curl -fsS -o /dev/null -X PUT -H "X-Vault-Token: $bob_token" "$VAULT_URL/v1/sys/leases/revoke/$(jq -r .lease_id <<<"$creds")"
for t in "$alice_token" "$bob_token"; do curl -s -o /dev/null -X POST -H "X-Vault-Token: $t" "$VAULT_URL/v1/auth/token/revoke-self"; done
ok "done: MR $GITLAB_URL/$VAULT_CONFIG_PROJECT/-/merge_requests/$iid"
