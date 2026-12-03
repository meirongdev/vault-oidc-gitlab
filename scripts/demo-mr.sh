#!/usr/bin/env bash
# The team workflow, end to end, through the GitLab API:
#
#   1. bob (Developer on acme/vault-config) changes the TTL of the "readonly" DB role on a
#      branch and opens an MR. The MR pipeline runs a read-only `terraform plan`.
#   2. bob can neither push to main, nor merge, nor run the apply job.
#   3. alice (Maintainer on acme/vault-config) approves and merges.
#   4. The main pipeline plans with the write role; alice plays the manual apply job.
#   5. The change is live: bob's next readonly credentials have the new TTL.
#
# Each run toggles readonly.default_ttl between 3600 and 1800.
source "$(dirname "$0")/lib.sh"
require curl jq

# shellcheck source=scripts/lib-mr.sh
source "$(dirname "$0")/lib-mr.sh"

# --- 1. bob proposes a change ----------------------------------------------------
current="$(gl_api GET "$P/repository/files/database.tf/raw?ref=main")"
old_ttl="$(awk '/"readonly" = \{/{f=1} f && /default_ttl/{print $3; exit}' <<<"$current")"
new_ttl=$([ "$old_ttl" = 3600 ] && echo 1800 || echo 3600)
updated="$(awk -v n="$new_ttl" '/"readonly" = \{/{f=1} f && /default_ttl/ && !d {sub(/= [0-9]+/, "= " n); d=1} {print}' <<<"$current")"$'\n'
branch="bob/readonly-ttl-$new_ttl-$(date +%s)"

log "bob: readonly.default_ttl $old_ttl -> $new_ttl on branch $branch"
actions="$(jq -n --arg c "$updated" '[{action: "update", file_path: "database.tf", content: $c}]')"
iid="$(mr_open "$branch" "Shorter readonly DB credentials (${old_ttl}s -> ${new_ttl}s)" \
  "Least privilege: people get short-lived readonly MySQL accounts." "$actions")"

log "MR pipeline: plan with the read-only vault-config-plan role"
plan_job="$(mr_plan "$iid")"
ok "MR pipeline: plan succeeded"
plan_summary "$plan_job" '^\s+[~+-] (default_ttl|max_ttl)'

# --- 2. guardrails: bob cannot bypass review ----------------------------------------
log "Separation of duties"
c="$(jq -n '{branch: "main", commit_message: "sneaky", actions: [{action: "update", file_path: "README.md", content: "x"}]}' |
  code_as bob POST "$P/repository/commits" -H 'Content-Type: application/json' --data @-)"
[ "$c" = 403 ] && ok "bob cannot push to main (HTTP $c)" || die "bob pushed to main?! (HTTP $c)"
c="$(code_as bob PUT "$P/merge_requests/$iid/merge")"
[[ "$c" =~ ^(401|403)$ ]] && ok "bob cannot merge his own MR (HTTP $c)" || die "bob merged?! (HTTP $c)"

# --- 3./4. alice reviews and merges, main pipeline plans, alice applies -----------
log "alice: approve and merge"
mr_merge_apply "$iid" '^\s+[~+-] (default_ttl|max_ttl)'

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
