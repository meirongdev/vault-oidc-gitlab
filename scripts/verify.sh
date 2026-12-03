#!/usr/bin/env bash
# End-to-end verification of the design's guarantees. Exit code != 0 on failure.
#   VERIFY_ROTATION=1 scripts/verify.sh   # also wait for credential and Kafka certificate rotation (up to ~11 min)
source "$(dirname "$0")/lib.sh"
require curl jq kubectl python3

PASS=0 FAIL=0 SKIP=0
check() { # check "description" cmd...
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; PASS=$((PASS + 1)); else warn "FAIL: $desc"; FAIL=$((FAIL + 1)); fi
}
skip() { warn "SKIP: $1"; SKIP=$((SKIP + 1)); } # skip "description (why)": nothing to check yet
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
# Throwaway credentials always travel on stdin, never in argv.
redis_as() { # redis_as USER PASSWORD CMD...
  printf '%s\n' "$2" | k -n redis exec -i redis-0 -c redis -- \
    sh -c 'read -r REDISCLI_AUTH; export REDISCLI_AUTH; exec redis-cli --no-auth-warning --user "$0" "$@"' "$1" "${@:3}" 2>&1
}
ch_as() { # ch_as USER PASSWORD SQL
  printf '<config><user>%s</user><password>%s</password></config>' "$1" "$2" |
    k -n clickhouse exec -i clickhouse-0 -- clickhouse client --config-file /dev/stdin --query "$3"
}
ch_admin() { k -n clickhouse exec clickhouse-0 -- clickhouse client --query "$1"; } # localhost-only default
cb_admin() { # cb_admin PATH -> HTTP status of the Couchbase REST API (Administrator)
  printf 'user = "Administrator:%s"\n' "$(cat "$SECRETS_DIR/couchbase-admin-password")" |
    k -n couchbase exec -i couchbase-0 -- curl -s -o /dev/null -w '%{http_code}' -K - "http://127.0.0.1:8091$1"
}
# A Vault token for demo-app's own identity (what its Vault Agent gets), to test
# what the workload can and cannot obtain.
app_token() {
  k -n demo-app create token demo-app --audience vault --duration 10m |
    jq -Rn '{role: "demo-app", jwt: input}' |
    curl -fsS -X POST --data @- "$VAULT_URL/v1/auth/kubernetes/login" | jq -r .auth.client_token
}
vault_post() { # vault_post TOKEN PATH JSON -> response body
  curl -sS -X POST -H "X-Vault-Token: $1" --data "$3" "$VAULT_URL/v1/$2"
}
# kafka_as KEYSTORE_PEM TOOL ARGS...: run a Kafka CLI tool in the broker pod
# with the given client key + certificate (written to the pod's tmpfs, removed after).
kafka_as() {
  local f="/tmp/verify-$RANDOM" rc=0
  k -n kafka exec -i kafka-0 -c kafka -- sh -c "umask 077; cat >$f.pem; printf '%s\n' \
    security.protocol=SSL ssl.keystore.type=PEM ssl.keystore.location=$f.pem \
    ssl.truststore.type=PEM ssl.truststore.location=/vault/secrets/ca.pem \
    request.timeout.ms=5000 default.api.timeout.ms=10000 >$f.properties" <<<"$1"
  k -n kafka exec kafka-0 -c kafka -- env KAFKA_HEAP_OPTS=-Xmx96m \
    KAFKA_LOG4J_OPTS=-Dlog4j2.configurationFile=/opt/kafka/config/tools-log4j2.yaml \
    "/opt/kafka/bin/$2" --bootstrap-server localhost:9093 --command-config "$f.properties" "${@:3}" 2>&1 || rc=$?
  k -n kafka exec kafka-0 -c kafka -- rm -f "$f.pem" "$f.properties"
  return "$rc"
}

log "Network and DNS"
issuer="$(k -n vault exec vault-0 -c vault -- wget -qO- "$GITLAB_URL/.well-known/openid-configuration" | jq -r .issuer)"
check "in-cluster $GITLAB_HOST reaches GitLab, issuer matches" is "$issuer" "$GITLAB_URL"
check "host reaches Vault at $VAULT_URL" curl -fsS "$VAULT_URL/v1/sys/health"

log "GitLab sign-in: two-factor authentication and Admin Mode"
settings="$(gl_api GET /application/settings)"
check "2FA is required for everyone, admins included, with no grace period" \
  jq -e '.require_two_factor_authentication and .require_admin_two_factor_authentication and .two_factor_grace_period == 0' <<<"$settings"
check "Admin Mode is on" jq -e .admin_mode <<<"$settings"
tfa_off="$(for u in root alice bob carol eve; do gl_api GET "/users?username=$u" | jq -r '.[0] | select(.two_factor_enabled != true) | .username'; done)"
check "root and every demo user have 2FA enabled" is "$tfa_off" ""
# An admin PAT without the admin_mode scope is an ordinary user's token.
root_id="$(gl_api GET "/users?username=root" | jq -r '.[0].id')"
pat="$(gl_api POST "/users/$root_id/personal_access_tokens" --data-urlencode "name=verify-no-admin-mode" --data "scopes[]=api" \
  --data "expires_at=$(date -v+1d +%F 2>/dev/null || date -d tomorrow +%F)")"
pat_status() { # pat_status PATH [curl args]: HTTP status with the PAT in $pat
  local path="$1"; shift
  curl -s -o /dev/null -w '%{http_code}' -H @<(printf 'PRIVATE-TOKEN: %s\n' "$(jq -r .token <<<"$pat")") "$@" "$GITLAB_URL/api/v4$path"
}
check "root PAT without admin_mode scope: admin API refused" is "$(pat_status /application/settings)" 403
check "root PAT without admin_mode scope: regular API allowed" is "$(pat_status /user)" 200
gl_api DELETE "/personal_access_tokens/$(jq -r .id <<<"$pat")" >/dev/null
login_error() { { "$ROOT_DIR/scripts/oidc-login.sh" "$@" >/dev/null; } 2>&1; } # stderr only
check "right password + wrong one-time code: GitLab refuses the sign-in" \
  grep -q "GitLab rejected the one-time code" <<<"$(GITLAB_OTP=000000 login_error eve)"

log "GitLab: authorization groups, instance settings, credentials"
check "nobody can create top-level groups (no squatting on access/*)" jq -e '.can_create_group == false' <<<"$settings"
check "Public visibility is restricted to admins" jq -e '.restricted_visibility_levels | index("public")' <<<"$settings"
check "sessions end 8 h after sign-in, activity does not extend them" \
  jq -e '.session_expire_delay == 480 and .session_expire_from_init' <<<"$settings"
check "feed tokens are disabled" jq -e .disable_feed_token <<<"$settings"
members() { gl_api GET "/groups/${1//\//%2F}/members?per_page=100"; } # direct members
check "access/ Owner is only the blocked account access-owner" \
  is "$(members access | jq -c '[.[] | [.username, .state, .access_level]]')" '[["access-owner","blocked",50]]'
check "access/vault has no direct members" is "$(members access/vault | jq length)" 0
leaf_roles="$(for g in admins dba app-team; do members "access/vault/$g" | jq -r '.[].access_level'; done | sort -u)"
check "people in access/vault/* leaf groups are Guests (cannot manage members)" is "$leaf_roles" 10
check "vault-config roles are granted on the project: alice Maintainer, bob and carol Developer" \
  is "$(gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}/members?per_page=100" | jq -c '[.[] | select(.username != "root") | [.username, .access_level]] | sort')" \
  '[["alice",40],["bob",30],["carol",30]]'
# alice merges vault-config, but is only a Guest in her authorization group:
# her (stolen) PAT cannot put anyone into access/vault/admins.
alice_id="$(gl_api GET "/users?username=alice" | jq -r '.[0].id')" eve_id="$(gl_api GET "/users?username=eve" | jq -r '.[0].id')"
pat="$(gl_api POST "/users/$alice_id/personal_access_tokens" --data-urlencode "name=verify-add-member" --data "scopes[]=api" \
  --data "expires_at=$(date -v+1d +%F 2>/dev/null || date -d tomorrow +%F)")"
check "alice's api PAT cannot add eve to access/vault/admins" \
  is "$(pat_status /groups/access%2Fvault%2Fadmins/members -X POST --data "user_id=$eve_id" --data access_level=10)" 403
gl_api DELETE "/personal_access_tokens/$(jq -r .id <<<"$pat")" >/dev/null
check "credential inventory is clean (make gitlab-creds)" "$ROOT_DIR/scripts/gitlab-creds.sh"

log "OIDC login and group -> policy mapping"
declare -A TOKEN
for u in alice bob carol; do TOKEN[$u]="$("$ROOT_DIR/scripts/oidc-login.sh" "$u")"; done
policies() { curl -fsS -H "X-Vault-Token: $1" "$VAULT_URL/v1/auth/token/lookup-self" | jq -r '.data.identity_policies | join(",")'; }
check "alice (access/vault/admins) -> vault-operator" is "$(policies "${TOKEN[alice]}")" "vault-operator"
check "bob (access/vault/app-team) -> app-developer" is "$(policies "${TOKEN[bob]}")" "app-developer"
check "carol (access/vault/dba) -> dba" is "$(policies "${TOKEN[carol]}")" "dba"
check "eve (code group acme/developers only) passes GitLab sign-in but Vault rejects the login" grep -q "Vault rejected the login" <<<"$(login_error eve)"
check "root (instance admin, no authorization group) is rejected by Vault too" grep -q "Vault rejected the login" <<<"$(login_error root)"
oidc_role="$(curl -fsS -H "X-Vault-Token: ${TOKEN[alice]}" "$VAULT_URL/v1/auth/oidc/role/gitlab")"
check "the OIDC role admits only groups under access/vault/" is "$(jq -c .data.bound_claims.groups <<<"$oidc_role")" '["access/vault/*"]'

log "Vault Login MFA: a second factor GitLab never sees"
vget() { curl -fsS -H @<(printf 'X-Vault-Token: %s\n' "${TOKEN[alice]}") "$VAULT_URL/v1/$1"; }
oidc_accessor="$(vget sys/auth | jq -r '.data["oidc/"].accessor')"
check "every login on auth/oidc needs a Vault TOTP code, and only those (machine logins do not)" \
  is "$(vget identity/mfa/login-enforcement/people-oidc | jq -c '[.data.auth_method_accessors, .data.auth_method_types, .data.identity_group_ids, .data.identity_entity_ids]')" \
  "[[\"$oidc_accessor\"],[],[],[]]"
check "GitLab sign-in alone (right password and GitLab code) gets no Vault token" \
  grep -q "Vault requires its own second factor" <<<"$(VAULT_OTP=- login_error bob)"
check "a wrong Vault code is refused" grep -q "Vault rejected the MFA code" <<<"$(VAULT_OTP=000000 login_error bob)"
check "bob signs in again with the right code (resets the wrong-code count)" "$ROOT_DIR/scripts/oidc-login.sh" bob
mfa_caps="$(jq -n '{paths: ["identity/mfa/method/totp/admin-generate", "identity/entity", "identity/entity-alias", "identity/mfa/login-enforcement/people-oidc"]}' |
  curl -fsS -H @<(printf 'X-Vault-Token: %s\n' "${TOKEN[alice]}") --data @- "$VAULT_URL/v1/sys/capabilities-self")"
check "a vault admin may replace a person's seed, but not create entities or aliases" \
  is "$(jq -c '[.["identity/mfa/method/totp/admin-generate"], .["identity/entity"], .["identity/entity-alias"]] | map(sort)' <<<"$mfa_caps")" \
  '[["update"],["list","read"],["list","read"]]'
check "nobody below root can change the enforcement: not a vault admin" \
  is "$(jq -c '.["identity/mfa/login-enforcement/people-oidc"] | sort' <<<"$mfa_caps")" '["list","read"]'
check "... and not the vault-config pipeline (its apply policy has no identity/mfa or auth mount access)" \
  fails grep -Eq '"(identity/(mfa|\*)|sys/auth|\*")' <<<"$(vget sys/policies/acl/vault-config-apply | jq -r .data.policy | grep -v '^\s*#')"

log "Least privilege"
check "alice can read policies" is "$(status "${TOKEN[alice]}" GET sys/policies/acl/demo-app)" 200
check "alice cannot write policies (changes go through MRs)" is "$(status "${TOKEN[alice]}" PUT sys/policies/acl/pwn '{"policy":"path \"*\" {capabilities=[\"sudo\"]}"}')" 403
check "alice cannot read secret values" is "$(status "${TOKEN[alice]}" GET kv/data/demo-app/config)" 403
check "alice cannot disable audit" is "$(status "${TOKEN[alice]}" DELETE sys/audit/stdout)" 403
alice_entity="$(curl -fsS -H "X-Vault-Token: ${TOKEN[alice]}" "$VAULT_URL/v1/auth/token/lookup-self" | jq -r .data.entity_id)"
check "alice cannot give her own entity a policy (entity updates: disabled flag only)" \
  is "$(status "${TOKEN[alice]}" POST "identity/entity/id/$alice_entity" '{"policies":["vault-config-apply"]}')" 403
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
# The Service picks a pod at random per connection: ask until both have answered.
declare -A APP_USERS
for _ in $(seq 1 40); do
  w="$(curl -fsS "$APP_URL/api/whoami")" && APP_USERS[$(jq -r .pod <<<"$w")]="$(jq -r .db_user <<<"$w")"
  [ "${#APP_USERS[@]}" -lt 2 ] || break
done
check "two pods answer" is "${#APP_USERS[@]}" 2
check "each pod has its own MySQL account" is "$(printf '%s\n' "${APP_USERS[@]}" | sort -u | wc -l | tr -d ' ')" 2
check "app accounts come from database/creds/app-rw" fails grep -qv '^v-kubernetes-app-rw-' <<<"$(printf '%s\n' "${APP_USERS[@]}")"
check "posting a message works" curl -fsS -o /dev/null -X POST "$APP_URL/messages" --data-urlencode "author=verify" --data-urlencode "body=hello from verify.sh"
check "cross-site POST is rejected (CSRF)" is "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Sec-Fetch-Site: cross-site' "$APP_URL/messages" -d 'author=x&body=y')" 403

log "Data stores: one identity per pod and store"
declare -A SEEN
for _ in $(seq 1 40); do
  w="$(curl -fsS "$APP_URL/api/whoami")" || continue
  SEEN[$(jq -r .pod <<<"$w")]="$w"
  [ "${#SEEN[@]}" -lt 2 ] || break
done
for store in redis couchbase clickhouse; do
  users="$(for w in "${SEEN[@]}"; do jq -r ".stores.$store.user" <<<"$w"; done | sort -u | grep -vc null || true)"
  check "$store: each pod has its own Vault-issued user" is "$users" 2
done
errors="$(for w in "${SEEN[@]}"; do jq -r '.stores[] | .error // empty' <<<"$w"; done)"
check "every store answers both pods (no card errors)" is "$errors" ""
check "Redis users come from database/creds/cache-rw" fails grep -qv '_CACHE-RW_' <<<"$(for w in "${SEEN[@]}"; do jq -r .stores.redis.user <<<"$w"; done)"
check "ClickHouse users come from database/creds/clickhouse-app" fails grep -qv '^v-kubernetes-clickhouse' <<<"$(for w in "${SEEN[@]}"; do jq -r .stores.clickhouse.user <<<"$w"; done)"

log "Redis"
check "the default user is disabled" grep -q NOAUTH <<<"$(k -n redis exec redis-0 -c redis -- redis-cli PING 2>&1)"
rc="$(curl -fsS -H "X-Vault-Token: ${TOKEN[bob]}" "$VAULT_URL/v1/database/creds/cache-ro")"
ru="$(jq -r .data.username <<<"$rc")" rp="$(jq -r .data.password <<<"$rc")"
check "bob's cache-ro user ($ru) can read demo:*" grep -Eq '^[0-9]+$' <<<"$(redis_as "$ru" "$rp" GET demo:views)"
check "bob's cache-ro user cannot write" grep -q NOPERM <<<"$(redis_as "$ru" "$rp" SET demo:views 0)"
check "bob's cache-ro user cannot read keys outside demo:*" grep -q NOPERM <<<"$(redis_as "$ru" "$rp" GET other:key)"
check "dynamic users survive a restart (acl-saver persisted them)" grep -q '_CACHE-RW_' <<<"$(k -n redis exec redis-0 -c redis -- cat /data/users.acl)"
status "${TOKEN[bob]}" PUT "sys/leases/revoke/$(jq -r .lease_id <<<"$rc")" >/dev/null
check "revoked Redis user can no longer authenticate" grep -Eq 'WRONGPASS|AUTH' <<<"$(redis_as "$ru" "$rp" PING)"

log "Couchbase"
# demo-app may not revoke leases; revoking its token revokes every lease it holds
# (what happens when a pod's Vault token is revoked).
t="$(app_token)"
cc="$(curl -fsS -H "X-Vault-Token: $t" "$VAULT_URL/v1/database/creds/couchbase-app")"
cu="$(jq -r .data.username <<<"$cc")"
check "couchbase-app user ($cu) exists in Couchbase" is "$(cb_admin "/settings/rbac/users/local/$cu")" 200
check "demo-app cannot revoke leases itself" is "$(status "$t" PUT "sys/leases/revoke/$(jq -r .lease_id <<<"$cc")")" 403
curl -s -o /dev/null -X POST -H "X-Vault-Token: $t" "$VAULT_URL/v1/auth/token/revoke-self"
check "revoking the token deletes its Couchbase user" is "$(cb_admin "/settings/rbac/users/local/$cu")" 404
APP_TOKEN="$(app_token)"
check "bob cannot get Couchbase credentials (no human role in CE)" is "$(status "${TOKEN[bob]}" GET database/creds/couchbase-app)" 403

log "ClickHouse (community plugin)"
cat_sha="$(curl -fsS -H "X-Vault-Token: ${TOKEN[alice]}" "$VAULT_URL/v1/sys/plugins/catalog/database/clickhouse-database-plugin?version=$(jq -r .data.plugin_version <<<"$(curl -fsS -H "X-Vault-Token: ${TOKEN[carol]}" "$VAULT_URL/v1/database/config/clickhouse")")" | jq -r .data.sha256)"
check "plugin registered with the reviewed sha256 (plugins/SHA256SUMS)" is "$cat_sha" "$(plugin_sha256 vault-plugin-database-clickhouse)"
ac="$(curl -fsS -H "X-Vault-Token: ${TOKEN[bob]}" "$VAULT_URL/v1/database/creds/analytics-ro")"
au="$(jq -r .data.username <<<"$ac")" ap="$(jq -r .data.password <<<"$ac")"
check "bob's analytics-ro user ($au) can SELECT demo.page_views" ch_as "$au" "$ap" "SELECT count() FROM demo.page_views"
check "bob's analytics-ro user cannot INSERT" fails ch_as "$au" "$ap" "INSERT INTO demo.page_views (pod, path, db_user) VALUES ('bob', '/', 'bob')"
check "bob's analytics-ro user cannot read system.users" fails ch_as "$au" "$ap" "SELECT count() FROM system.users"
check "dynamic user carries VALID UNTIL (expires even if revocation fails)" grep -q 'VALID UNTIL' <<<"$(ch_admin "SHOW CREATE USER \`$au\`")"
status "${TOKEN[bob]}" PUT "sys/leases/revoke/$(jq -r .lease_id <<<"$ac")" >/dev/null
check "revoked ClickHouse user is dropped" is "$(ch_admin "SELECT count() FROM system.users WHERE name = '$au'")" 0
ch_admin "SYSTEM FLUSH LOGS" >/dev/null 2>&1 || true
check "session_log records logins of Vault-issued users" test "$(ch_admin "SELECT count() FROM system.session_log WHERE user LIKE 'v-kubernetes-clickhouse%' AND type = 'LoginSuccess'")" -ge 1

log "Kafka (Vault PKI + mTLS + ACLs)"
for w in "${SEEN[@]}"; do kexp="$(jq -r .stores.kafka.expires <<<"$w")"; break; done
left=$(($(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$kexp" +%s 2>/dev/null || date -u -d "$kexp" +%s) - $(date +%s)))
check "demo-app's client certificate lives at most 10 minutes ($left s left)" test "$left" -le 600
check "bob cannot issue a demo-app certificate" is "$(status "${TOKEN[bob]}" POST pki-kafka/issue/demo-app '{"common_name":"demo-app"}')" 403
check "demo-app cannot get CN=kafka-broker from its role" is "$(status "$APP_TOKEN" POST pki-kafka/issue/demo-app '{"common_name":"kafka-broker"}')" 400
check "demo-app cannot use the broker's role" is "$(status "$APP_TOKEN" POST pki-kafka/issue/kafka-broker '{"common_name":"kafka-broker"}')" 403
pem() { jq -r '.data.private_key + "\n" + .data.certificate'; }
app_pem="$(vault_post "$APP_TOKEN" pki-kafka/issue/demo-app '{"common_name":"demo-app","ttl":"2m","private_key_format":"pkcs8"}' | pem)"
check "CN=demo-app can see its topic demo.messages" grep -qx demo.messages <<<"$(kafka_as "$app_pem" kafka-topics.sh --list)"
check "CN=demo-app cannot create topics" fails kafka_as "$app_pem" kafka-topics.sh --create --topic other.verify --partitions 1 --replication-factor 1
check "CN=demo-app cannot list ACLs" fails kafka_as "$app_pem" kafka-acls.sh --list
fake="$(k -n kafka exec kafka-0 -c kafka -- sh -c 'cd /tmp && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=kafka-acl-admin -days 1 -keyout f.key -out f.crt 2>/dev/null && cat f.key f.crt && rm -f f.key f.crt')"
check "self-signed CN=kafka-acl-admin is rejected (untrusted CA)" fails kafka_as "$fake" kafka-topics.sh --list
short="$(vault_post "$APP_TOKEN" pki-kafka/issue/demo-app '{"common_name":"demo-app","ttl":"3s","private_key_format":"pkcs8"}' | pem)"
sleep 5
check "an expired CN=demo-app certificate is rejected" fails kafka_as "$short" kafka-topics.sh --list
broker_acls="$(kafka_as "$(k -n kafka exec kafka-0 -c kafka -- cat /vault/secrets/broker.pem)" kafka-acls.sh --list --principal User:demo-app)"
check "demo-app's ACLs come from Terraform: prefixed demo. topics" grep -q 'name=demo., patternType=PREFIXED' <<<"$broker_acls"
check "demo-app has no ACL outside its topic prefix" fails grep -qv -e 'name=demo., patternType=PREFIXED' -e 'User:demo-app' -e '^Current ACLs' -e '^$' <<<"$broker_acls"
curl -s -o /dev/null -X POST -H "X-Vault-Token: $APP_TOKEN" "$VAULT_URL/v1/auth/token/revoke-self"

log "Root credentials and secret hygiene"
root="$(jq -r .root_token "$SECRETS_DIR/vault-init.json")"
check "initial root token is revoked" is "$(status "$root" GET auth/token/lookup-self)" 403
check "no break-glass token lying around" test ! -e "$SECRETS_DIR/break-glass-token"
check "MySQL bootstrap password Secret is deleted" fails k -n mysql get secret mysql-vault-bootstrap
check "Redis bootstrap password Secret is deleted" fails k -n redis get secret redis-vault-bootstrap
check "no bootstrap password copy left in .secrets/" fails compgen -G "$SECRETS_DIR/*-vault-bootstrap-password"
check "layer-0 state holds no private key or store password" fails grep -qE 'PRIVATE KEY|"password": "[^"]' "$SECRETS_DIR/tfstate/vault-bootstrap.tfstate"
l1_state="$(gl_api GET "/projects/$(gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}" | jq -r .id)/terraform/state/vault-config")"
check "layer-1 state holds no Kafka private key (ephemeral certificate)" fails grep -q 'PRIVATE KEY' <<<"$l1_state"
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
check "Redis is unreachable from other namespaces" is "$(probe redis.redis.svc.cluster.local 6379)" BLOCKED
check "Couchbase is unreachable from other namespaces" is "$(probe couchbase-0.couchbase.couchbase.svc.cluster.local 11210)" BLOCKED
check "ClickHouse is unreachable from other namespaces" is "$(probe clickhouse.clickhouse.svc.cluster.local 9000)" BLOCKED
check "Kafka is unreachable from other namespaces" is "$(probe kafka.kafka.svc.cluster.local 9093)" BLOCKED

log "Audit trail"
audit="$(k -n vault logs vault-0 -c vault)"
check "audit log records bob by GitLab username" grep -q '"username":"bob"' <<<"$audit"
check "audit log records pipeline logins (pipeline_id)" grep -q '"pipeline_id"' <<<"$audit"
check "audit log HMACs secrets (no plaintext DB password of bob)" fails grep -qF "$db_pw" <<<"$audit"

log "GitOps"
project_id="$(gl_api GET "/projects/${VAULT_CONFIG_PROJECT//\//%2F}" | jq -r .id)"
plan_status="$(gl_api GET "/projects/$project_id/jobs?scope[]=success&per_page=50" | jq -r '[.[] | select(.name=="plan" and .ref=="main")] | length')"
check "a plan job on main has succeeded" test "$plan_status" -ge 1
protect="$(gl_api GET "/projects/$project_id/protected_branches/main" | jq -r '.push_access_levels[0].access_level')"
check "main of acme/vault-config: nobody can push directly" is "$protect" 0
runners="$(for r in $(gl_api GET "/runners/all?per_page=50" | jq -r '.[].id'); do gl_api GET "/runners/$r"; done | jq -s .)"
protected_runner="$(jq -r '.[] | select(.tag_list == ["kind-protected"]) | .id' <<<"$runners")"
check "the kind-protected runner takes jobs of protected branches only, tagged jobs only" \
  is "$(jq -c '[.[] | select(.id == '"${protected_runner:-0}"') | .access_level, .run_untagged]' <<<"$runners")" '["ref_protected",false]'
# Latest pipeline of a kind, whatever its status: right after `make up` the
# first main pipeline waits on its manual apply job and there is no MR yet.
latest() { gl_api GET "/projects/$project_id/pipelines?$1&per_page=1" | jq -r '.[0].id // empty'; }
jobs_of() { gl_api GET "/projects/$project_id/pipelines/$1/jobs?per_page=50"; }
runners_of() { jobs_of "$1" | jq -r '[.[] | .runner.id // empty] | unique | map(tostring) | join(",")'; } # jobs that ran
main_pipeline="$(latest ref=main)"
policy_done() { jobs_of "$main_pipeline" | jq -e '.[] | select(.name == "policy") | .status | IN("success", "failed", "canceled", "skipped")'; }
start=$SECONDS
until policy_done >/dev/null 2>&1 || [ $((SECONDS - start)) -gt 180 ]; do sleep 5; done
check "main pipeline jobs ran on the protected runner only" is "$(runners_of "$main_pipeline")" "$protected_runner"
check "the plan of main passed the policy check before apply" \
  is "$(jobs_of "$main_pipeline" | jq -r '.[] | select(.name == "policy") | .status')" success
mr_pipeline="$(latest source=merge_request_event)"
if [ -n "$mr_pipeline" ]; then
  check "MR pipeline jobs never ran on the protected runner" fails grep -qw "$protected_runner" <<<"$(runners_of "$mr_pipeline")"
else
  skip "MR pipeline jobs never ran on the protected runner (no MR pipeline yet; make demo-mr creates one)"
fi
# CI roles accept only the runners' pod range: a job's ID token replayed from
# outside the cluster is refused before it is even looked at.
ci_login='{"role":"vault-config-plan","jwt":"x.y.z"}'
check "CI role login from outside the cluster: refused by source address" \
  grep -q "permission denied" <<<"$(curl -s -X POST --data "$ci_login" "$VAULT_URL/v1/auth/gitlab-ci/login")"
in_cluster() { # POST from a throwaway pod (same pattern as probe() below)
  local pod="ci-probe-$RANDOM"
  k -n default run "$pod" --restart=Never --image=curlimages/curl:8.17.0 --command -- \
    curl -s -X POST --data "$ci_login" http://vault.vault.svc:8200/v1/auth/gitlab-ci/login >/dev/null
  k -n default wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=90s >/dev/null 2>&1 || true
  k -n default logs "$pod" 2>/dev/null
  k -n default delete pod "$pod" --wait=false >/dev/null 2>&1 || true
}
check "control: the same login from a pod reaches token validation" grep -q "error validating token" <<<"$(in_cluster)"

if [ "${VERIFY_ROTATION:-0}" = "1" ]; then
  log "Credential rotation (waiting up to ~11 minutes)"
  for pod in "${!APP_USERS[@]}"; do break; done
  before="${APP_USERS[$pod]}"
  kafka_before="$(k -n demo-app exec "$pod" -c vault-agent -- cat /vault/secrets/kafka.json)"
  serial_before="$(jq -r .serial_number <<<"$kafka_before")" expiry_before="$(jq -r .expiration <<<"$kafka_before")"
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
  # Kafka: the Agent re-issues the 10-minute certificate before it expires.
  cert_rotated() {
    local now
    now="$(k -n demo-app exec "$pod" -c vault-agent -- cat /vault/secrets/kafka.json | jq -r .serial_number)"
    [ -n "$now" ] && [ "$now" != "$serial_before" ]
  }
  start=$SECONDS
  until cert_rotated || [ $((SECONDS - start)) -gt 600 ]; do sleep 15; done
  check "pod $pod got a new Kafka client certificate before the old one expired" cert_rotated
  # Same pods, no restart: once the old certificate has expired, new connections
  # must present the new one (the app reads it on every TLS handshake).
  until [ "$(date +%s)" -gt $((expiry_before + 30)) ]; do sleep 10; done
  body="after certificate rotation $RANDOM"
  published() {
    curl -fsS -o /dev/null -X POST "$APP_URL/messages" --data-urlencode "author=verify" --data-urlencode "body=$body"
    for _ in 1 2 3 4 5 6 7 8 9 10; do curl -fsS "$APP_URL/" | grep -qF "$body" && return 0; sleep 2; done
    return 1
  }
  check "after the old certificate expired, messages still reach Kafka" published
fi

log "Lost GitLab credentials: lock bob out, then let him back in"
lockout_out="$("$ROOT_DIR/scripts/gitlab-lockout.sh" lock bob 2>&1)"
check "lockout: bob is blocked in GitLab" is "$(gl_api GET "/users?username=bob" | jq -r '.[0].state')" blocked
check "lockout: bob's Vault token stops working at once" is "$(status "${TOKEN[bob]}" GET auth/token/lookup-self)" 403
check "lockout: his tokens were revoked by entity" grep -Eq "[1-9][0-9]* token\(s\) of the entity revoked" <<<"$lockout_out"
check "lockout: bob gets no new Vault token through GitLab" fails "$ROOT_DIR/scripts/oidc-login.sh" bob
"$ROOT_DIR/scripts/gitlab-lockout.sh" unlock bob >/dev/null 2>&1
bob_again="$("$ROOT_DIR/scripts/oidc-login.sh" bob 2>/dev/null || true)"
check "unlock: bob signs in again with app-developer" is "$(policies "$bob_again" 2>/dev/null)" app-developer
curl -s -o /dev/null -X POST -H "X-Vault-Token: $bob_again" "$VAULT_URL/v1/auth/token/revoke-self"

log "Offboarding: no pipeline may depend on a person"
check "offboard-check: nothing depends on eve" "$ROOT_DIR/scripts/offboard-check.sh" eve
tomorrow="$(date -v+1d +%F 2>/dev/null || date -d tomorrow +%F)"
offboard() { "$ROOT_DIR/scripts/offboard-check.sh" "$1" 2>&1 || echo "exit $?"; }
# eve's PAT used from a runner pod, the way a pipeline would use it (token on stdin).
eve_pat="$(gl_api POST "/users/$eve_id/personal_access_tokens" --data-urlencode "name=verify-ci-use" \
  --data "scopes[]=read_user" --data "expires_at=$tomorrow")"
jq -r .token <<<"$eve_pat" | k -n gitlab-runner run "pat-use-$RANDOM" -i --rm --restart=Never --quiet \
  --image=curlimages/curl:8.17.0 --command -- \
  sh -c "read -r t; curl -s -o /dev/null -H \"PRIVATE-TOKEN: \$t\" $GITLAB_URL/api/v4/user" >/dev/null 2>&1 || true
out="$(offboard eve)"
check "offboard-check: eve's PAT used from a runner pod blocks her offboarding" \
  grep -q "BLOCKER  token .*verify-ci-use .*was used from CI" <<<"$out"
check "offboard-check: exits 2 on a blocker" grep -qx "exit 2" <<<"$out"
gl_api DELETE "/personal_access_tokens/$(jq -r .id <<<"$eve_pat")" >/dev/null
# An active pipeline schedule owned by alice (yearly, never due during the test).
alice_pat="$(gl_api POST "/users/$alice_id/personal_access_tokens" --data-urlencode "name=verify-schedule" \
  --data "scopes[]=api" --data "expires_at=$tomorrow")"
schedule="$(gl_api_as "$(jq -r .token <<<"$alice_pat")" POST "/projects/$project_id/pipeline_schedules" \
  --data-urlencode "description=verify-offboard" --data ref=main --data-urlencode "cron=0 4 1 1 *" --data active=true)"
out="$(offboard alice)"
check "offboard-check: an active schedule owned by alice blocks her offboarding" \
  grep -q "BLOCKER  schedule .*verify-offboard" <<<"$out"
check "offboard-check: alice is flagged as the only Maintainer of acme/vault-config" \
  grep -q "only Maintainer/Owner of acme/vault-config" <<<"$out"
gl_api DELETE "/projects/$project_id/pipeline_schedules/$(jq -r .id <<<"$schedule")" >/dev/null
gl_api DELETE "/personal_access_tokens/$(jq -r .id <<<"$alice_pat")" >/dev/null

for u in alice bob carol; do curl -s -o /dev/null -X POST -H "X-Vault-Token: ${TOKEN[$u]}" "$VAULT_URL/v1/auth/token/revoke-self"; done
echo
skipped="$([ "$SKIP" -eq 0 ] || echo " ($SKIP skipped)")"
if [ "$FAIL" -eq 0 ]; then ok "All $PASS checks passed$skipped"; else die "$FAIL of $((PASS + FAIL)) checks failed$skipped"; fi
