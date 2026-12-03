#!/usr/bin/env bash
# Static checks for everything in this repo (no cluster needed):
#   terraform fmt/validate, conftest (unit tests of the plan policy),
#   kubeconform, shellcheck, gitleaks, trivy config (IaC misconfig).
# conftest, kubeconform, shellcheck and gitleaks run from pinned container images when
# missing on the host; trivy always runs in a container; terraform must be installed.
source "$(dirname "$0")/lib.sh"
require docker
cd "$ROOT_DIR" || exit 1

TRIVY_IMAGE="aquasec/trivy:0.77.0"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.11.0"
GITLEAKS_IMAGE="zricethezav/gitleaks:v8.30.1"
KUBECONFORM_IMAGE="ghcr.io/yannh/kubeconform:v0.8.0"
CONFTEST_IMAGE="openpolicyagent/conftest:v0.71.1" # same as vault-config/.gitlab-ci.yml
failed=0
step() { local d="$1"; shift; if "$@"; then ok "$d"; else warn "FAIL: $d"; failed=1; fi; }
run() { # run TOOL IMAGE ARGS...  -> host binary if present, else container
  local tool="$1" image="$2"; shift 2
  if command -v "$tool" >/dev/null 2>&1; then "$tool" "$@"
  else docker run --rm -v "$ROOT_DIR":/src:ro -w /src "$image" "$@"; fi
}

log "terraform"
step "terraform fmt" terraform fmt -check -recursive -diff
export TF_VAR_vault_url="$VAULT_URL" # same value the CI pipeline sets
# Separate data dirs: never touch the backend state of a real working directory.
export TF_PLUGIN_CACHE_DIR="$ROOT_DIR/.cache/terraform/plugins"
mkdir -p "$TF_PLUGIN_CACHE_DIR"
for d in bootstrap/gitlab bootstrap/vault vault-config; do
  step "terraform validate $d" env TF_DATA_DIR="$ROOT_DIR/.cache/terraform/${d//\//-}" bash -c \
    "terraform -chdir='$d' init -backend=false -input=false >/dev/null && terraform -chdir='$d' validate -no-color >/dev/null"
done

log "plan policy (vault-config/policy)"
step "conftest verify" docker run --rm -v "$ROOT_DIR/vault-config":/src:ro -w /src "$CONFTEST_IMAGE" verify --no-color --policy policy

log "kubernetes manifests"
step "kubeconform (strict)" run kubeconform "$KUBECONFORM_IMAGE" -strict -summary -output text k8s/

log "shell scripts"
step "shellcheck" run shellcheck "$SHELLCHECK_IMAGE" -x -S warning scripts/*.sh

log "secrets"
step "gitleaks (working tree)" run gitleaks "$GITLEAKS_IMAGE" dir --no-banner --redact --config .gitleaks.toml .
if git rev-parse --verify -q HEAD >/dev/null; then
  step "gitleaks (git history)" run gitleaks "$GITLEAKS_IMAGE" git --no-banner --redact --config .gitleaks.toml .
fi

log "IaC misconfiguration"
step "trivy config (HIGH/CRITICAL)" docker run --rm -v "$ROOT_DIR":/src:ro -v trivy-cache:/root/.cache/ "$TRIVY_IMAGE" \
  config --quiet --severity HIGH,CRITICAL --exit-code 1 --ignorefile /src/.trivyignore.yaml \
  --skip-dirs '**/.terraform' --skip-dirs .cache /src

[ "$failed" -eq 0 ] && ok "lint clean" || die "lint failed"
