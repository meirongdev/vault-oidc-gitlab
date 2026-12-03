# Vault + GitLab OIDC + dynamic credentials (MySQL, Redis, Couchbase, ClickHouse,
# Kafka mTLS) on kind.
# `make up` builds everything from scratch (~15 min, mostly GitLab's first boot).
SHELL := bash
.DEFAULT_GOAL := help
S := ./scripts
KCTX := kind-vault-oidc
VAULT_ADDR := http://vault.127.0.0.1.nip.io:8200

.PHONY: help up down clean \
        cluster gitlab gitlab-bootstrap runner mysql redis couchbase clickhouse plugins \
        vault vault-bootstrap kafka app preload \
        verify verify-rotation demo-mr mr-sync lint scan \
        unseal break-glass break-glass-end vault-layer0 login otp db-users status info \
        gitlab-creds gitlab-lockout gitlab-unlock offboard-check vault-mfa-enroll vault-otp

help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^[a-z0-9-]+:.*## / {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---- lifecycle
up: cluster gitlab gitlab-bootstrap runner mysql redis couchbase clickhouse vault vault-bootstrap app info ## Build the whole stack
down: ## Delete the kind cluster (keeps .secrets/ for inspection)
	kind delete cluster --name vault-oidc
clean: down ## Delete the cluster AND all generated secrets/state (irreversible)
	rm -rf .secrets .cache reports bootstrap/gitlab/.terraform bootstrap/vault/.terraform vault-config/.terraform

# ---- steps, in `up` order; each one is idempotent
cluster: ## 1. kind cluster, CoreDNS rewrite, namespaces + Pod Security labels
	$(S)/cluster.sh
gitlab: ## 2. GitLab CE + short-lived admin token
	$(S)/gitlab.sh
gitlab-bootstrap: ## 3. Terraform: users, access/ + acme/ groups, instance hardening, OIDC app, vault-config, 2 runners; TOTP 2FA
	$(S)/gitlab-bootstrap.sh
runner: ## 4. GitLab Runners (Kubernetes executor): branch/MR and protected-branch, one namespace each
	$(S)/runner.sh
mysql: ## 5. MySQL 8.4 with a bootstrap account for Vault
	$(S)/mysql.sh
redis: ## 5b. Redis 7.4: ACL file, acl-saver sidecar, bootstrap account for Vault
	$(S)/redis.sh
couchbase: ## 5c. Couchbase CE 8.0: bucket demo, bootstrap account for Vault
	$(S)/couchbase.sh
clickhouse: ## 5d. ClickHouse 26.3: DBA schema + roles, bootstrap account for Vault
	$(S)/clickhouse.sh
plugins: ## Build the ClickHouse Vault plugin, check its sha256, scan, load into kind
	$(S)/plugins.sh
vault: ## 6. Vault (Helm, Raft) with the plugin directory: init + unseal
	$(S)/vault.sh
vault-bootstrap: ## 7. Layer 0, Kafka, first layer 1 apply, push acme/vault-config, revoke root
	$(S)/vault-bootstrap.sh
kafka: ## (part of 7) Kafka 4.4 KRaft, mTLS with Vault PKI; needs layer 0
	$(S)/kafka.sh
app: ## 8. Build, scan and deploy demo-app
	$(S)/app.sh
preload: ## (optional, after `cluster`) Pull images on the host, load into kind
	$(S)/preload-images.sh

# ---- verify and demo
verify: ## End-to-end checks of every security property
	$(S)/verify.sh
verify-rotation: ## verify + wait for credential and Kafka certificate rotation (up to ~11 min)
	VERIFY_ROTATION=1 $(S)/verify.sh
demo-mr: ## bob opens an MR, alice reviews, merges and applies (GitLab API)
	$(S)/demo-mr.sh
mr-sync: ## Propose vault-config/ files as an MR: make mr-sync TITLE="..." FILES="kafka.tf ..."
	@test -n "$(FILES)" -a -n "$(TITLE)" || { echo 'usage: make mr-sync TITLE="..." FILES="a.tf b.tf"' >&2; exit 1; }
	$(S)/mr-sync.sh "$(TITLE)" $(FILES)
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
gitlab-creds: ## Inventory GitLab PATs, SSH keys, bot/deploy/trigger tokens; REVOKE=1 revokes rule breakers
	REVOKE="$(REVOKE)" $(S)/gitlab-creds.sh
gitlab-lockout: ## Lost GitLab credentials: block AS=<user> in GitLab, disable + revoke in Vault, list activity
	@test -n "$(AS)" || { echo "usage: make gitlab-lockout AS=<user>" >&2; exit 1; }
	$(S)/gitlab-lockout.sh lock "$(AS)"
gitlab-unlock: ## Undo gitlab-lockout for AS=<user>
	@test -n "$(AS)" || { echo "usage: make gitlab-unlock AS=<user>" >&2; exit 1; }
	$(S)/gitlab-lockout.sh unlock "$(AS)"
offboard-check: ## Before AS=<user> leaves: pipelines that would break (PATs used from CI, schedules), who is left in charge
	@test -n "$(AS)" || { echo "usage: make offboard-check AS=<user>" >&2; exit 1; }
	$(S)/offboard-check.sh "$(AS)"
login: ## Vault token for a GitLab user via OIDC: eval "$(make -s login AS=bob)"
	@test -n "$(AS)" || { echo "usage: make login AS=alice|bob|carol" >&2; exit 1; }
	@echo "export VAULT_ADDR=$(VAULT_ADDR) VAULT_TOKEN=$$($(S)/oidc-login.sh $(AS))"
otp: ## Current GitLab 2FA code for a browser sign-in: make otp AS=bob (or root)
	@test -n "$(AS)" || { echo "usage: make otp AS=root|alice|bob|carol|eve" >&2; exit 1; }
	@source $(S)/lib.sh && totp_secret "$(AS)" | totp
vault-otp: ## Current Vault Login MFA code: make vault-otp AS=bob
	@test -n "$(AS)" || { echo "usage: make vault-otp AS=alice|bob|carol" >&2; exit 1; }
	@source $(S)/lib.sh && vault_totp_secret "$(AS)" | totp
vault-mfa-enroll: ## Vault Login MFA seed for AS=<user> (vault admin, or VAULT_TOKEN); REENROLL=1 replaces a lost one
	@test -n "$(AS)" || { echo "usage: make vault-mfa-enroll AS=<user> [REENROLL=1]" >&2; exit 1; }
	REENROLL="$(REENROLL)" $(S)/vault-mfa-enroll.sh $(AS)
db-users: ## MySQL accounts right now (Vault-generated ones start with v-)
	@kubectl --context $(KCTX) -n mysql exec mysql-0 -- sh -c \
	  'mysql --protocol=socket -uroot -p"$$MYSQL_ROOT_PASSWORD" -t -e "SELECT user, host, max_user_connections FROM mysql.user WHERE user NOT LIKE \"mysql.%\" ORDER BY user" 2>/dev/null'
status: ## Pods and Vault seal status
	@for ns in gitlab gitlab-runner gitlab-runner-protected vault mysql redis couchbase clickhouse kafka demo-app; do \
	  kubectl --context $(KCTX) -n $$ns get pods --no-headers | sed "s/^/$$ns  /"; done
	@curl -s $(VAULT_ADDR)/v1/sys/seal-status | jq -c '{sealed, version, t, n}'
info: ## URLs and where the demo credentials live
	@echo "GitLab    http://gitlab.127.0.0.1.nip.io:8929   (root password: .secrets/gitlab-root-password)"
	@echo "Vault UI  $(VAULT_ADDR)   (method: OIDC, role: gitlab)"
	@echo "demo-app  http://localhost:8080"
	@echo "Users     access/vault/: alice=admins  bob=app-team  carol=dba;  eve=acme/developers only (denied by Vault)"
	@echo "Stores    MySQL, Redis, Couchbase, ClickHouse (dynamic users), Kafka (mTLS, Vault PKI)"
	@echo "          break-glass only: .secrets/couchbase-admin-password, ClickHouse default@localhost"
	@echo "          passwords: jq . .secrets/gitlab-users.json"
	@echo "          GitLab requires 2FA: make otp AS=<user> prints the current code"
	@echo "          Vault asks for its own code after GitLab (Login MFA): make vault-otp AS=<user>"
