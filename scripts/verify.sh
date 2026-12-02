#!/usr/bin/env bash
# End-to-end verification of the design's guarantees. Exit code != 0 on failure.
#   VERIFY_ROTATION=1 scripts/verify.sh   # also wait for an app credential rotation (~5 min)
source "$(dirname "$0")/lib.sh"
require curl jq kubectl

PASS=0 FAIL=0
check() { # check "description" cmd...
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; PASS=$((PASS + 1)); else warn "FAIL: $desc"; FAIL=$((FAIL + 1)); fi
}
status() { # status TOKEN METHOD PATH -> HTTP code
  curl -s -o /dev/null -w '%{http_code}' -X "$2" -H "X-Vault-Token: $1" "$VAULT_URL/v1/$3" ${4:+--data "$4"}
}
is() { [ "$1" = "$2" ]; }
fails() { ! "$@"; }
mysql_as() { # mysql_as USER PASSWORD SQL   (password via stdin)
  printf '%s' "$2" | k -n mysql exec -i mysql-0 -- sh -c \
    "read -r MYSQL_PWD; export MYSQL_PWD; mysql -h127.0.0.1 -u'$1' -N -e \"$3\" demo"
}
mysql_root() {
  k -n mysql exec mysql-0 -- sh -c "mysql --protocol=socket -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -e '$1' 2>/dev/null"
}

log "Network and DNS"
issuer="$(k -n vault exec vault-0 -- wget -qO- "$GITLAB_URL/.well-known/openid-configuration" | jq -r .issuer)"
check "in-cluster $GITLAB_HOST reaches GitLab, issuer matches" is "$issuer" "$GITLAB_URL"
check "host reaches Vault at $VAULT_URL" curl -fsS "$VAULT_URL/v1/sys/health"

log "OIDC login and group -> policy mapping"
declare -A TOKEN
for u in alice bob carol; do TOKEN[$u]="$("$ROOT_DIR/scripts/oidc-login.sh" "$u")"; done
policies() { curl -fsS -H "X-Vault-Token: $1" "$VAULT_URL/v1/auth/token/lookup-self" | jq -r '.data.identity_policies | join(",")'; }
check "alice (acme/vault-admins) -> vault-operator" is "$(policies "${TOKEN[alice]}")" "vault-operator"
check "bob (acme/app-team) -> app-developer" is "$(policies "${TOKEN[bob]}")" "app-developer"
check "carol (acme/dba) -> dba" is "$(policies "${TOKEN[carol]}")" "dba"
check "eve (no acme/* group) is rejected" fails "$ROOT_DIR/scripts/oidc-login.sh" eve

log "Least privilege"
check "alice can read policies" is "$(status "${TOKEN[alice]}" GET sys/policies/acl/demo-app)" 200
check "alice cannot write policies (changes go through MRs)" is "$(status "${TOKEN[alice]}" PUT sys/policies/acl/pwn '{"policy":"path \"*\" {capabilities=[\"sudo\"]}"}')" 403
check "alice cannot read secret values" is "$(status "${TOKEN[alice]}" GET kv/data/demo-app/config)" 403
check "alice cannot disable audit" is "$(status "${TOKEN[alice]}" DELETE sys/audit/stdout)" 403
check "bob can read kv/demo-app/config" is "$(status "${TOKEN[bob]}" GET kv/data/demo-app/config)" 200
check "bob cannot get app-rw credentials" is "$(status "${TOKEN[bob]}" GET database/creds/app-rw)" 403
check "bob cannot get dba-admin credentials" is "$(status "${TOKEN[bob]}" GET database/creds/dba-admin)" 403
check "carol cannot read kv secrets" is "$(status "${TOKEN[carol]}" GET kv/data/demo-app/config)" 403
check "carol cannot get app-rw credentials" is "$(status "${TOKEN[carol]}" GET database/creds/app-rw)" 403

log "Dynamic database credentials for people"
creds="$(curl -fsS -H "X-Vault-Token: ${TOKEN[bob]}" "$VAULT_URL/v1/database/creds/readonly")"
db_user="$(jq -r .data.username <<<"$creds")" db_pw="$(jq -r .data.password <<<"$creds")" lease="$(jq -r .lease_id <<<"$creds")"
check "bob's readonly account ($db_user) can SELECT" mysql_as "$db_user" "$db_pw" "SELECT COUNT(*) FROM messages"
check "bob's readonly account cannot INSERT" fails mysql_as "$db_user" "$db_pw" "INSERT INTO messages (author, body) VALUES ('bob','x')"
check "bob can revoke his own lease" is "$(status "${TOKEN[bob]}" PUT "sys/leases/revoke/$lease")" 204
check "revoked account no longer exists in MySQL" is "$(mysql_root "SELECT COUNT(*) FROM mysql.user WHERE user=\"$db_user\"")" 0
dba="$(curl -fsS -H "X-Vault-Token: ${TOKEN[carol]}" "$VAULT_URL/v1/database/creds/dba-admin")"
check "carol gets a 30-minute dba-admin account" is "$(jq -r .lease_duration <<<"$dba")" 1800
status "${TOKEN[carol]}" PUT "sys/leases/revoke/$(jq -r .lease_id <<<"$dba")" >/dev/null

log "demo-app"
declare -A APP_USERS
for _ in 1 2 3 4 5 6; do
  w="$(curl -fsS "$APP_URL/api/whoami")" && APP_USERS[$(jq -r .pod <<<"$w")]="$(jq -r .db_user <<<"$w")"
done
check "two pods answer" is "${#APP_USERS[@]}" 2
check "each pod has its own MySQL account" is "$(printf '%s\n' "${APP_USERS[@]}" | sort -u | wc -l | tr -d ' ')" 2
check "app accounts come from database/creds/app-rw" fails grep -qv '^v-kubernetes-app-rw-' <<<"$(printf '%s\n' "${APP_USERS[@]}")"
check "posting a message works" curl -fsS -o /dev/null -X POST "$APP_URL/messages" --data-urlencode "author=verify" --data-urlencode "body=hello from verify.sh"
check "cross-site POST is rejected (CSRF)" is "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Sec-Fetch-Site: cross-site' "$APP_URL/messages" -d 'author=x&body=y')" 403

log "Root credentials and secret hygiene"
root="$(jq -r .root_token "$SECRETS_DIR/vault-init.json")"
check "initial root token is revoked" is "$(status "$root" GET auth/token/lookup-self)" 403
check "no break-glass token lying around" test ! -e "$SECRETS_DIR/break-glass-token"
check "MySQL bootstrap password Secret is deleted" fails k -n mysql get secret mysql-vault-bootstrap
check "MySQL root cannot log in over the network" fails k -n mysql exec mysql-0 -- \
  sh -c 'mysql -h127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT 1"'

log "NetworkPolicy"
# Prints OPEN/BLOCKED explicitly so a pod that fails to start is not mistaken for "blocked".
# (run -> wait -> logs instead of `run -i --rm`, which can miss a short-lived pod's output)
probe() { # probe HOST PORT (from a throwaway pod in the default namespace)
  local pod="np-probe-$RANDOM"
  k -n default run "$pod" --restart=Never --image=busybox:1.37 --command -- \
    sh -c "nc -z -w 3 $1 $2 && echo OPEN || echo BLOCKED" >/dev/null
  k -n default wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=90s >/dev/null 2>&1 || true
  k -n default logs "$pod" 2>/dev/null
  k -n default delete pod "$pod" --wait=false >/dev/null 2>&1 || true
}
check "control: Vault is reachable from the default namespace" is "$(probe vault.vault.svc.cluster.local 8200)" OPEN
check "MySQL is unreachable from other namespaces" is "$(probe mysql.mysql.svc.cluster.local 3306)" BLOCKED

log "Audit trail"
audit="$(k -n vault logs vault-0)"
check "audit log records bob by GitLab username" grep -q '"username":"bob"' <<<"$audit"
check "audit log records pipeline logins (pipeline_id)" grep -q '"pipeline_id"' <<<"$audit"
check "audit log HMACs secrets (no plaintext DB password of bob)" fails grep -qF "$db_pw" <<<"$audit"

log "GitOps"
project_id="$(gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}" | jq -r .id)"
plan_status="$(gl_api GET "/projects/$project_id/jobs?scope[]=success&per_page=50" | jq -r '[.[] | select(.name=="plan" and .ref=="main")] | length')"
check "a plan job on main has succeeded" test "$plan_status" -ge 1
protect="$(gl_api GET "/projects/$project_id/protected_branches/main" | jq -r '.push_access_levels[0].access_level')"
check "main of acme/vault-config: nobody can push directly" is "$protect" 0

if [ "${VERIFY_ROTATION:-0}" = "1" ]; then
  log "Credential rotation (waiting up to 7 minutes)"
  pod="$(printf '%s\n' "${!APP_USERS[@]}" | head -1)" before="${APP_USERS[$pod]}"
  rotated() {
    local now
    now="$(k -n demo-app exec "$pod" -c vault-agent -- cat /vault/secrets/db.json | jq -r .username)"
    [ -n "$now" ] && [ "$now@%" != "$before" ]
  }
  start=$SECONDS
  until rotated || [ $((SECONDS - start)) -gt 420 ]; do sleep 15; done
  check "pod $pod got a new MySQL account after max_ttl" rotated
  # The agent renews ahead of expiry; the old lease is revoked by Vault when it hits max_ttl.
  old="${before%@%}"
  gone() { is "$(mysql_root "SELECT COUNT(*) FROM mysql.user WHERE user=\"$old\"")" 0; }
  start=$SECONDS
  until gone || [ $((SECONDS - start)) -gt 120 ]; do sleep 10; done
  check "the old account $old was dropped when its lease expired" gone
  check "the app still serves requests" curl -fsS -o /dev/null "$APP_URL/api/whoami"
fi

for u in alice bob carol; do curl -s -o /dev/null -X POST -H "X-Vault-Token: ${TOKEN[$u]}" "$VAULT_URL/v1/auth/token/revoke-self"; done
echo
if [ "$FAIL" -eq 0 ]; then ok "All $PASS checks passed"; else die "$FAIL of $((PASS + FAIL)) checks failed"; fi
