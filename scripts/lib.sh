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

GITLAB_GROUP="acme"
VAULT_CONFIG_PROJECT="${GITLAB_GROUP}/vault-config"

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
umask 077

k() { kubectl --context "$KUBE_CONTEXT" "$@"; }

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  ✗\033[0m %s\n' "$*" >&2; exit 1; }

# Random alphanumeric string (default 32 chars).
rand() {
  local n="${1:-32}" out=""
  while [ "${#out}" -lt "$n" ]; do
    out+="$(openssl rand -base64 64 | tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${out:0:$n}"
}

# Read a value from .secrets, or generate + persist it on first use.
secret_get_or_create() {
  local len="${2:-32}" f="$SECRETS_DIR/$1"
  if [ ! -s "$f" ]; then rand "$len" >"$f"; fi
  cat "$f"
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
