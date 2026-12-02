#!/usr/bin/env bash
# Propose files from this repo's vault-config/ as a merge request on
# acme/vault-config, then run the normal change path: bob opens the MR (plan
# with the read-only role), alice approves, merges and plays the apply job.
# Only the listed files are proposed; everything else on main stays as it is.
#
#   scripts/mr-sync.sh "MR title" FILE...      (paths relative to vault-config/)
source "$(dirname "$0")/lib.sh"
require curl jq

[ $# -ge 2 ] || die "usage: $0 \"MR title\" FILE..."
title="$1"; shift

# shellcheck source=scripts/lib-mr.sh
source "$(dirname "$0")/lib-mr.sh"

actions='[]'
for f in "$@"; do
  src="$ROOT_DIR/vault-config/$f"
  [ -f "$src" ] || die "no such file: vault-config/$f"
  if remote="$(gl_api GET "$P/repository/files/${f//\//%2F}/raw?ref=main" 2>/dev/null)"; then
    if [ "$remote" = "$(cat "$src")" ]; then ok "$f unchanged"; continue; fi
    action=update
    stat="$(diff <(printf '%s\n' "$remote") "$src" | grep -c '^[<>]' || true)"
    log "$f: update ($stat lines changed)"
  else
    action=create
    log "$f: create ($(wc -l <"$src" | tr -d ' ') lines)"
  fi
  actions="$(jq --arg a "$action" --arg p "$f" --rawfile c "$src" \
    '. + [{action: $a, file_path: $p, content: $c}]' <<<"$actions")"
done
[ "$(jq length <<<"$actions")" -gt 0 ] || { ok "main already has these files"; exit 0; }

branch="bob/sync-$(date +%s)"
iid="$(mr_open "$branch" "$title" "Proposed from the platform repo: $(jq -r '[.[].file_path] | join(", ")' <<<"$actions")" "$actions")"

log "MR pipeline: plan with the read-only vault-config-plan role"
plan_job="$(mr_plan "$iid")"
ok "MR pipeline: plan succeeded"
plan_summary "$plan_job"

log "alice: review, approve, merge, apply"
mr_merge_apply "$iid"
ok "done: $GITLAB_URL/$VAULT_CONFIG_PROJECT/-/merge_requests/$iid"
