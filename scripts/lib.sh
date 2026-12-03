#!/usr/bin/env bash
# Shared helpers for all bootstrap scripts. Source, don't execute.
# shellcheck disable=SC2034  # variables below are used by the sourcing scripts
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$ROOT_DIR/.secrets"

CLUSTER_NAME="${CLUSTER_NAME:-vault-oidc}"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"
BASE_DOMAIN="${BASE_DOMAIN:-127.0.0.1.nip.io}"

GITLAB_HOST="gitlab.${BASE_DOMAIN}"
GITLAB_URL="http://${GITLAB_HOST}:8929"
VAULT_HOST="vault.${BASE_DOMAIN}"
VAULT_URL="http://${VAULT_HOST}:8200"
APP_URL="http://localhost:8080"
KAFKA_HOST="kafka.${BASE_DOMAIN}"
KAFKA_PORT=9093
PLUGINS_IMAGE="vault-plugins:0.1.0"

GITLAB_GROUP="acme"
VAULT_CONFIG_PROJECT="${GITLAB_GROUP}/vault-config"

# Where pipelines run, as GitLab and Vault see it: the kind node's pod range
# minus 10.244.0.1, the address host traffic through NodePorts is SNATed to.
# Same list as bootstrap/vault var.ci_runner_cidrs. Production: the runners'
# and the Jenkins controller's and agents' ranges.
CI_CIDRS="${CI_CIDRS:-10.244.0.2/31 10.244.0.4/30 10.244.0.8/29 10.244.0.16/28 10.244.0.32/27 10.244.0.64/26 10.244.0.128/25}"

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
umask 077

k() { kubectl --context "$KUBE_CONTEXT" "$@"; }

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  ✗\033[0m %s\n' "$*" >&2; exit 1; }

# Random string (default 32 alphanumeric chars). Usage: rand [LENGTH [CHARSET]]
# CHARSET must be a subset of the base64 alphabet, e.g. A-Z2-7 for base32.
rand() {
  local n="${1:-32}" set="${2:-A-Za-z0-9}" out=""
  while [ "${#out}" -lt "$n" ]; do
    out+="$(openssl rand -base64 64 | tr -dc "$set")"
  done
  printf '%s' "${out:0:$n}"
}

# rand_json LENGTH CHARSET NAME... -> {"NAME": "<random>", ...} on stdout.
# The values pass only through shell builtins and stdin, never through the argv
# of a process (which `jq --arg` would expose in the process list).
rand_json() {
  local len="$1" set="$2" name
  shift 2
  for name in "$@"; do printf '%s\t%s\n' "$name" "$(rand "$len" "$set")"; done |
    jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add'
}

# Current TOTP code (RFC 6238: SHA-1, 6 digits, 30 s) for the base32 secret on
# stdin, so the secret never shows up in argv. Usage: totp <secret_file
totp() {
  python3 -I -c '
import base64, hmac, struct, sys, time
s = sys.stdin.read().strip().upper()
d = hmac.digest(base64.b32decode(s + "=" * (-len(s) % 8)), struct.pack(">Q", int(time.time()) // 30), "sha1")
o = d[-1] & 15
print("%06d" % ((struct.unpack(">I", d[o:o + 4])[0] & 0x7FFFFFFF) % 1000000))
'
}

# TOTP secret of a GitLab user (two-factor authentication is enforced).
totp_secret() {
  local f="$SECRETS_DIR/gitlab-totp.json"
  [ -s "$f" ] || die "no .secrets/gitlab-totp.json; run: make gitlab-bootstrap"
  jq -er --arg u "$1" '.[$u] // empty' "$f" || die "no TOTP secret for $1"
}

# Vault Login MFA seed of a person (scripts/vault-mfa-enroll.sh). Demo only:
# in real life it lives in the person's authenticator and nowhere else.
vault_totp_secret() {
  local f="$SECRETS_DIR/vault-totp.json"
  [ -s "$f" ] || die "no .secrets/vault-totp.json; run: make vault-mfa-enroll AS=$1"
  jq -er --arg u "$1" '.[$u] // empty' "$f" || die "$1 is not enrolled in Vault Login MFA (make vault-mfa-enroll AS=$1)"
}

# People who may sign in to Vault: active direct members of the access/vault/*
# leaf groups (bound_claims admits nobody else), one username per line.
vault_people() {
  local gid
  for gid in $(gl_api GET "/groups/access%2Fvault/descendant_groups?per_page=100" | jq -r '.[].id'); do
    gl_api GET "/groups/$gid/members?per_page=100" | jq -r '.[] | select(.state == "active" and (.bot // false | not)) | .username'
  done | sort -u
}

# Read a value from .secrets, or generate + persist it on first use.
secret_get_or_create() {
  local len="${2:-32}" f="$SECRETS_DIR/$1"
  if [ ! -s "$f" ]; then rand "$len" >"$f"; fi
  cat "$f"
}

# One-time password for the account Vault manages in a data store. Only needed
# until scripts/vault-layer0.sh has handed it to Vault and Vault has rotated it
# (database/rotate-root); then the Secret and the local copy are deleted and the
# marker .<name>-root-rotated prevents them from ever being recreated.
# Usage: bootstrap_secret NAME SECRET_NAME NAMESPACE
bootstrap_secret() {
  local name="$1" secret="$2" ns="$3"
  [ -f "$SECRETS_DIR/.$name-root-rotated" ] && return 0
  k -n "$ns" get secret "$secret" >/dev/null 2>&1 && return 0
  secret_get_or_create "$name-vault-bootstrap-password" 32 >/dev/null
  k -n "$ns" create secret generic "$secret" --from-file=password="$SECRETS_DIR/$name-vault-bootstrap-password"
}

# CPU architecture of the kind node (arm64 on Apple silicon).
node_arch() {
  case "$(docker info -f '{{.Architecture}}')" in
    aarch64 | arm64) echo arm64 ;;
    x86_64 | amd64) echo amd64 ;;
    *) die "unsupported architecture: $(docker info -f '{{.Architecture}}')" ;;
  esac
}

# Reviewed sha256 of a plugin binary for the node's architecture.
plugin_sha256() {
  local name="$1" sum
  sum="$(awk -v f="${name}_linux_$(node_arch)" '$2 == f { print $1 }' "$ROOT_DIR/plugins/SHA256SUMS")"
  [ -n "$sum" ] || die "no sha256 for ${name}_linux_$(node_arch) in plugins/SHA256SUMS"
  printf '%s' "$sum"
}

# kubectl apply a manifest; if it changed the given ConfigMap of an existing
# workload, restart that workload (config is only read at start).
# Usage: apply_with_config NAMESPACE CONFIGMAP WORKLOAD MANIFEST
apply_with_config() {
  local ns="$1" cm="$2" workload="$3" manifest="$4" before after
  before="$(k -n "$ns" get configmap "$cm" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true)"
  k apply -f "$manifest"
  after="$(k -n "$ns" get configmap "$cm" -o jsonpath='{.metadata.resourceVersion}')"
  if [ -n "$before" ] && [ "$before" != "$after" ]; then
    log "ConfigMap $ns/$cm changed: restarting $workload"
    k -n "$ns" rollout restart "$workload" >/dev/null
  fi
}

# Kafka is only reachable from the host through a port-forward (Terraform's
# Kafka provider during bootstrap or break-glass). The hostname stays the same:
# kafka.127.0.0.1.nip.io resolves to 127.0.0.1 on the host. Stop with kill.
kafka_port_forward() {
  k -n kafka port-forward svc/kafka "$KAFKA_PORT:$KAFKA_PORT" >/dev/null 2>&1 &
  KAFKA_PF_PID=$!
  wait_for "port-forward to Kafka on 127.0.0.1:$KAFKA_PORT" 30 nc -z 127.0.0.1 "$KAFKA_PORT"
}

require() {
  local missing=0
  for bin in "$@"; do
    command -v "$bin" >/dev/null 2>&1 || { warn "missing dependency: $bin"; missing=1; }
  done
  [ "$missing" -eq 0 ] || die "install the missing tools and retry"
}

gitlab_token() {
  [ -s "$SECRETS_DIR/gitlab-root-token" ] || die "no GitLab admin token; run: make gitlab"
  cat "$SECRETS_DIR/gitlab-root-token"
}

# GitLab API call as a given token. The token is passed to curl through a
# file descriptor, so it never shows up in argv (ps, audit logs).
# Usage: gl_api_as TOKEN METHOD PATH [curl args...]
gl_api_as() {
  local token="$1" method="$2" path="$3"; shift 3
  curl -fsS -X "$method" -H @<(printf 'PRIVATE-TOKEN: %s\n' "$token") "$GITLAB_URL/api/v4$path" "$@"
}

# GitLab API call with the bootstrap admin token. Usage: gl_api METHOD PATH [curl args...]
gl_api() {
  local method="$1" path="$2"; shift 2
  gl_api_as "$(gitlab_token)" "$method" "$path" "$@"
}

# Vault API call; the token goes to curl through a file descriptor, never argv.
# Usage: vault_api_as TOKEN METHOD PATH [curl args...]
vault_api_as() {
  local token="$1" method="$2" path="$3"; shift 3
  curl -fsS -X "$method" -H @<(printf 'X-Vault-Token: %s\n' "$token") "$@" "$VAULT_URL/v1/$path"
}

# Vault LIST where "nothing there" (Vault answers 404) is an empty result, {}.
# Any other error stops the caller: a lockout must not read a 403 as "nobody".
# Usage: vault_list_as TOKEN PATH
vault_list_as() {
  local out code
  out="$(curl -sS -w '\n%{http_code}' -X LIST -H @<(printf 'X-Vault-Token: %s\n' "$1") "$VAULT_URL/v1/$2")" ||
    die "Vault LIST $2: request failed"
  code="${out##*$'\n'}"
  case "$code" in
    200) printf '%s\n' "${out%$'\n'*}" ;;
    404) echo '{}' ;;
    *) die "Vault LIST $2: HTTP $code" ;;
  esac
}

# Wait until a command succeeds. Usage: wait_for "description" timeout_seconds cmd...
wait_for() {
  local desc="$1" timeout="$2"; shift 2
  local start=$SECONDS
  until "$@" >/dev/null 2>&1; do
    if [ $((SECONDS - start)) -ge "$timeout" ]; then die "timed out waiting for: $desc"; fi
    sleep 5
  done
  ok "$desc"
}
