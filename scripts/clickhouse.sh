#!/usr/bin/env bash
# ClickHouse 26.3 LTS: localhost-only `default`, DBA schema + roles, bootstrap "vault" user.
source "$(dirname "$0")/lib.sh"
require kubectl openssl

log "Deploying ClickHouse"
k apply -f "$ROOT_DIR/k8s/namespaces.yaml" >/dev/null
pw="$(secret_get_or_create clickhouse-default-password 32)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/default-user.xml" <<XML
<clickhouse>
  <users>
    <default>
      <password remove="remove"/>
      <password_sha256_hex>$(printf '%s' "$pw" | openssl dgst -sha256 -r | cut -d' ' -f1)</password_sha256_hex>
      <networks replace="replace"><ip>127.0.0.1</ip><ip>::1</ip></networks>
      <access_management>1</access_management>
    </default>
  </users>
</clickhouse>
XML
printf '<config><user>default</user><password>%s</password></config>\n' "$pw" >"$tmp/client.xml"
k -n clickhouse create secret generic clickhouse-default \
  --from-file="$tmp/default-user.xml" --from-file="$tmp/client.xml" --dry-run=client -o yaml | k apply -f - >/dev/null

apply_with_config clickhouse clickhouse statefulset/clickhouse "$ROOT_DIR/k8s/clickhouse/clickhouse.yaml"
k -n clickhouse rollout status statefulset/clickhouse --timeout=3m
ch() { k -n clickhouse exec -i clickhouse-0 -- clickhouse client --multiquery "$@"; }
wait_for "ClickHouse accepts queries" 120 ch --query "SELECT 1"

log "DBA schema and roles"
ch --queries-file /config/bootstrap.sql
if [ ! -f "$SECRETS_DIR/.clickhouse-root-rotated" ]; then
  vault_pw="$(secret_get_or_create clickhouse-vault-bootstrap-password 32)"
  # Over stdin, not argv. ClickHouse masks the password in query_log.
  ch <<SQL
CREATE USER IF NOT EXISTS vault IDENTIFIED WITH sha256_password BY '$vault_pw';
GRANT CREATE USER, ALTER USER, DROP USER ON *.* TO vault;
GRANT app_rw, analyst_ro TO vault WITH ADMIN OPTION;
SQL
fi
ok "ClickHouse ready"
