#!/usr/bin/env bash
# Merge-request workflow helpers for acme/vault-config (GitLab API).
# Source after lib.sh. Persona tokens are short-lived PATs (admin API), revoked
# on exit (a demo exception to the "no api PAT for core people" rule): bob
# (Developer on acme/vault-config) proposes, alice (Maintainer) approves, merges
# and plays the manual apply job. Their Vault access (access/vault/app-team,
# access/vault/admins) is unrelated to these project roles.
# shellcheck disable=SC2034  # P/PROJECT are used by the sourcing scripts

PROJECT="$(gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}" | jq -r .id)"
P="/projects/$PROJECT"

declare -A PAT PAT_ID
mr_cleanup() {
  for u in "${!PAT_ID[@]}"; do gl_api DELETE "/personal_access_tokens/${PAT_ID[$u]}" >/dev/null 2>&1 || true; done
}
trap mr_cleanup EXIT
for u in bob alice; do
  uid="$(gl_api GET "/users?username=$u" | jq -r '.[0].id')"
  resp="$(gl_api POST "/users/$uid/personal_access_tokens" \
    --data-urlencode "name=mr-$(date +%s)" --data "scopes[]=api" \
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

job_log() { # job_log JOB_ID: trace without ANSI colours and GitLab's line prefixes
  gl_api GET "$P/jobs/$1/trace" | sed -E 's/\x1b\[[0-9;]*m//g; s/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z [0-9A-Z+]+ ?//'
}
plan_summary() { # plan_summary JOB_ID [EXTRA_REGEX]
  job_log "$1" | grep -E "${2:+$2|}# .* will be |# .* must be |^Plan:|No changes" | sed 's/^/      /'
}
policy_summary() { # policy_summary JOB_ID: conftest findings for the reviewer
  job_log "$1" | grep -E "^(WARN|FAIL) |tests, " | sed 's/^/      /'
}

# mr_open BRANCH TITLE DESCRIPTION ACTIONS_JSON -> prints MR iid (bob commits + opens)
mr_open() {
  local branch="$1" title="$2" desc="$3" actions="$4" mr
  jq -n --arg b "$branch" --arg m "$title" --argjson a "$actions" \
    '{branch: $b, start_branch: "main", commit_message: $m, actions: $a}' |
    as bob POST "$P/repository/commits" -H 'Content-Type: application/json' --data @- >/dev/null
  mr="$(jq -n --arg b "$branch" --arg t "$title" --arg d "$desc" \
    '{source_branch: $b, target_branch: "main", title: $t, remove_source_branch: true, description: $d}' |
    as bob POST "$P/merge_requests" -H 'Content-Type: application/json' --data @-)"
  ok "MR !$(jq -r .iid <<<"$mr") opened by bob: $(jq -r .web_url <<<"$mr")" >&2
  jq -r .iid <<<"$mr"
}

# mr_plan IID -> prints the plan job id of the MR pipeline (read-only role),
# once the policy check on that plan has passed too
mr_plan() {
  local iid="$1" start=$SECONDS pipeline="" plan_job policy_job
  until [ -n "$pipeline" ] && [ "$pipeline" != null ]; do
    pipeline="$(gl_api GET "$P/merge_requests/$iid/pipelines" | jq -r 'max_by(.id).id // empty')"
    [ $((SECONDS - start)) -lt 120 ] || die "no MR pipeline appeared"
    sleep 3
  done
  plan_job="$(wait_job "$pipeline" plan success)"
  policy_job="$(wait_job "$pipeline" policy success)"
  ok "MR pipeline: policy check passed" >&2
  policy_summary "$policy_job" >&2
  echo "$plan_job"
}

# mr_merge_apply IID [EXTRA_REGEX]: alice approves + merges; main pipeline plans
# with the write role; bob is refused the apply job; alice plays it.
mr_merge_apply() {
  local iid="$1" extra="${2:-}" start merged sha pipeline=""
  as alice POST "$P/merge_requests/$iid/approve" >/dev/null && ok "approved by alice" || warn "approval API unavailable"
  start=$SECONDS
  until merged="$(as alice PUT "$P/merge_requests/$iid/merge" --data squash=true 2>/dev/null)"; do
    [ $((SECONDS - start)) -lt 120 ] || die "MR !$iid could not be merged"
    sleep 5 # mergeability is computed asynchronously
  done
  sha="$(jq -r '.merge_commit_sha // .squash_commit_sha // .sha' <<<"$merged")"
  ok "merged as $sha"

  log "main pipeline"
  start=$SECONDS
  until [ -n "$pipeline" ]; do
    pipeline="$(gl_api GET "$P/pipelines?ref=main&sha=$sha" | jq -r 'max_by(.id).id // empty')"
    [ $((SECONDS - start)) -lt 120 ] || die "no main pipeline for $sha"
    sleep 3
  done
  local plan_job apply_job c
  plan_job="$(wait_job "$pipeline" plan success)"
  ok "pipeline $pipeline: plan succeeded"
  plan_summary "$plan_job" "$extra"
  wait_job "$pipeline" policy success >/dev/null
  ok "pipeline $pipeline: policy check passed"
  apply_job="$(wait_job "$pipeline" apply manual)"
  c="$(code_as bob POST "$P/jobs/$apply_job/play")"
  [ "$c" = 403 ] && ok "bob cannot run apply (HTTP $c)" || die "bob could play apply?! (HTTP $c)"
  as alice POST "$P/jobs/$apply_job/play" >/dev/null
  ok "alice started apply (job $apply_job)"
  wait_job "$pipeline" apply success >/dev/null
  ok "apply succeeded: $GITLAB_URL/$VAULT_CONFIG_PROJECT/-/jobs/$apply_job"
}
