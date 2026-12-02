# Vault + GitLab OIDC + dynamic MySQL credentials on kind.
# `make up` builds everything from scratch (~15 min, mostly GitLab's first boot).
SHELL := bash
.DEFAULT_GOAL := help
S := ./scripts
KCTX := kind-vault-oidc
VAULT_ADDR := http://vault.127.0.0.1.nip.io:8200

.PHONY: help up down clean \
        cluster gitlab gitlab-bootstrap runner mysql vault vault-bootstrap app preload \
        verify verify-rotation demo-mr lint scan \
        unseal break-glass break-glass-end vault-layer0 login db-users status info

help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^[a-z0-9-]+:.*## / {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---- lifecycle
up: cluster gitlab gitlab-bootstrap runner mysql vault vault-bootstrap app info ## Build the whole stack
down: ## Delete the kind cluster (keeps .secrets/ for inspection)
	kind delete cluster --name vault-oidc
clean: down ## Delete the cluster AND all generated secrets/state (irreversible)
	rm -rf .secrets .cache reports bootstrap/gitlab/.terraform bootstrap/vault/.terraform vault-config/.terraform

# ---- steps, in `up` order; each one is idempotent
cluster: ## 1. kind cluster, CoreDNS rewrite, namespaces + Pod Security labels
	$(S)/cluster.sh
gitlab: ## 2. GitLab CE + short-lived admin token
	$(S)/gitlab.sh
gitlab-bootstrap: ## 3. Terraform: groups, users, OIDC app, acme/vault-config, runner
	$(S)/gitlab-bootstrap.sh
runner: ## 4. GitLab Runner (Kubernetes executor)
	$(S)/runner.sh
mysql: ## 5. MySQL 8.4 with a bootstrap account for Vault
	$(S)/mysql.sh
vault: ## 6. Vault (Helm, Raft): init + unseal
	$(S)/vault.sh
vault-bootstrap: ## 7. Layer 0 + first layer 1 apply, push acme/vault-config, revoke root
	$(S)/vault-bootstrap.sh
app: ## 8. Build, scan and deploy demo-app
	$(S)/app.sh
preload: ## (optional, after `cluster`) Pull images on the host, load into kind
	$(S)/preload-images.sh

# ---- verify and demo
verify: ## End-to-end checks of every security property
	$(S)/verify.sh
verify-rotation: ## verify + wait for an app credential rotation (~6 min)
	VERIFY_ROTATION=1 $(S)/verify.sh
demo-mr: ## bob opens an MR, alice reviews, merges and applies (GitLab API)
	$(S)/demo-mr.sh
lint: ## terraform fmt/validate, kubeconform, shellcheck, gitleaks, trivy config
	$(S)/lint.sh
scan: ## Trivy image scan + CycloneDX SBOM for demo-app
	docker build -q -t demo-app:0.1.0 app >/dev/null
	$(S)/scan-image.sh demo-app:0.1.0

# ---- operations
unseal: ## Unseal Vault after a pod restart
	$(S)/unseal.sh
break-glass: ## Quorum-generated temporary root token -> .secrets/break-glass-token
	$(S)/break-glass.sh start
break-glass-end: ## Revoke the break-glass token
	$(S)/break-glass.sh end
vault-layer0: ## Re-apply layer 0 (between break-glass and break-glass-end)
	@test -s .secrets/break-glass-token || { echo "run: make break-glass" >&2; exit 1; }
	VAULT_TOKEN="$$(cat .secrets/break-glass-token)" $(S)/vault-layer0.sh
login: ## Vault token for a GitLab user via OIDC: eval "$(make -s login AS=bob)"
	@test -n "$(AS)" || { echo "usage: make login AS=alice|bob|carol" >&2; exit 1; }
	@echo "export VAULT_ADDR=$(VAULT_ADDR) VAULT_TOKEN=$$($(S)/oidc-login.sh $(AS))"
db-users: ## MySQL accounts right now (Vault-generated ones start with v-)
	@kubectl --context $(KCTX) -n mysql exec mysql-0 -- sh -c \
	  'mysql --protocol=socket -uroot -p"$$MYSQL_ROOT_PASSWORD" -t -e "SELECT user, host, max_user_connections FROM mysql.user WHERE user NOT LIKE \"mysql.%\" ORDER BY user" 2>/dev/null'
status: ## Pods and Vault seal status
	@for ns in gitlab gitlab-runner vault mysql demo-app; do \
	  kubectl --context $(KCTX) -n $$ns get pods --no-headers | sed "s/^/$$ns  /"; done
	@curl -s $(VAULT_ADDR)/v1/sys/seal-status | jq -c '{sealed, version, t, n}'
info: ## URLs and where the demo credentials live
	@echo "GitLab    http://gitlab.127.0.0.1.nip.io:8929   (root password: .secrets/gitlab-root-password)"
	@echo "Vault UI  $(VAULT_ADDR)   (method: OIDC, role: gitlab)"
	@echo "demo-app  http://localhost:8080"
	@echo "Users     alice=vault-admins  bob=app-team  carol=dba  eve=no team (denied by Vault)"
	@echo "          passwords: jq . .secrets/gitlab-users.json"
