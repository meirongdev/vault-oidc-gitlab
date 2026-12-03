# Review aid for acme/vault-config, run on `terraform show -json` of every plan
# (MR pipelines and main, before apply). deny fails the pipeline; warn lists
# every change to who can obtain what, for the reviewer.
#
# Not a security boundary: it runs inside GitLab and lives in this repository,
# so a merged MR can change or delete it. Reviewers read changes to this file
# and to .gitlab-ci.yml like changes to the policies themselves.
package main

import rego.v1

# ---------------------------------------------------------------- inputs
# Resources this plan creates or updates (deletions narrow access).
changes contains rc if {
	some rc in input.resource_changes
	rc.mode == "managed"
	some action in rc.change.actions
	action in {"create", "update"}
}

touched contains rc if {
	some rc in input.resource_changes
	rc.mode == "managed"
	some action in rc.change.actions
	action in {"create", "update", "delete"}
}

# ---------------------------------------------------------------- Vault policies
write_caps := {"create", "update", "patch", "delete"}

# Paths that change Vault itself rather than reading data.
vault_itself := {"sys/", "identity/", "auth/"}

# Reviewed exceptions: policy -> path -> capabilities allowed despite the rules
# below. Anything under sys/leases/ (lease lookup and revocation) is allowed for
# every policy: it can end access, not grant it.
exceptions := {"vault-operator": {
	"sys/auth": {"sudo"},
	"sys/auth/*": {"sudo"},
	"sys/audit": {"sudo"},
	"sys/plugins/catalog": {"sudo"},
	"sys/plugins/catalog/*": {"sudo"},
	"identity/entity/id/*": {"update"},
	"auth/token/accessors": {"sudo"},
	"auth/token/lookup-accessor": {"update"},
	"auth/token/revoke-accessor": {"update"},
	"identity/mfa/method/totp/admin-generate": {"update"},
	"identity/mfa/method/totp/admin-destroy": {"update"},
}}

without_comments(doc) := regex.replace(doc, `(?m)^\s*#.*$`, "")

# One entry per path block: [path, block text]. Splitting on `path "` copes with
# nested braces (allowed_parameters); each block must hold one capabilities list.
blocks(doc) := [[regex.find_n(`^[^"]*`, chunk, 1)[0], chunk] |
	some i, chunk in regex.split(`path\s+"`, without_comments(doc))
	i > 0
]

capabilities_of(block) := regex.find_all_string_submatch_n(`capabilities\s*=\s*\[([^\]]*)\]`, block, -1)

grants(doc) := {[b[0], c[1]] |
	some b in blocks(doc)
	some list in capabilities_of(b[1])
	some c in regex.find_all_string_submatch_n(`"([a-z]+)"`, list[1], -1)
}

# The only parameter an update of an entity may carry: anything else (policies,
# metadata, name) could give an entity, the caller's own included, new access.
only_disabled := `allowed_parameters\s*=\s*\{\s*"disabled"\s*=\s*\[\s*\]\s*\}`

policies contains [rc.change.after.name, rc.change.after.policy] if {
	some rc in changes
	rc.type == "vault_policy"
}

# A path can reach prefix P if it starts with P, or if its glob does: the
# literal part before the first * or + is itself a prefix of P ("s*", "+/x").
reaches(path, prefix) if startswith(path, prefix)

reaches(path, prefix) if {
	regex.match(`[*+]`, path)
	startswith(prefix, regex.split(`[*+]`, path)[0])
}

allowed(name, path, cap) if cap in exceptions[name][path]

allowed(_, path, _) if startswith(path, "sys/leases/")

deny contains msg if {
	some [name, doc] in policies
	some b in blocks(doc)
	count(capabilities_of(b[1])) != 1
	msg := sprintf("policy %s: path %q needs exactly one capabilities list", [name, b[0]])
}

deny contains msg if {
	some [name, doc] in policies
	some b in blocks(doc)
	reaches(b[0], "identity/entity")
	some list in capabilities_of(b[1])
	regex.match(`"(create|update|patch)"`, list[1])
	not regex.match(only_disabled, b[1])
	msg := sprintf("policy %s: writes on %q must be limited to allowed_parameters = { \"disabled\" = [] }", [name, b[0]])
}

deny contains msg if {
	some [name, doc] in policies
	some [path, _] in grants(doc)
	path in {"*", "+/*", "+*"}
	msg := sprintf("policy %s grants path %q, i.e. everything", [name, path])
}

deny contains msg if {
	some [name, doc] in policies
	some [path, cap] in grants(doc)
	cap == "sudo"
	not allowed(name, path, cap)
	msg := sprintf("policy %s: sudo on %q is not a reviewed exception (policy/vault.rego)", [name, path])
}

deny contains msg if {
	some [name, doc] in policies
	some [path, cap] in grants(doc)
	cap in write_caps
	some prefix in vault_itself
	reaches(path, prefix)
	not allowed(name, path, cap)
	msg := sprintf("policy %s: %s on %q changes Vault itself and is not a reviewed exception (policy/vault.rego)", [name, cap, path])
}

# ---------------------------------------------------------------- who may log in
# Namespaces whose pods must never get a Vault role: CI jobs (an MR author's
# code), GitLab, Vault itself, the control plane.
protected_namespaces := {"gitlab", "gitlab-runner", "gitlab-runner-protected", "vault", "kube-system"}

deny contains msg if {
	some rc in changes
	rc.type == "vault_kubernetes_auth_backend_role"
	some ns in rc.change.after.bound_service_account_namespaces
	any_or_protected(ns)
	msg := sprintf("Kubernetes role %s may be used from namespace %q (CI jobs, GitLab, Vault or wildcard)", [rc.change.after.role_name, ns])
}

deny contains msg if {
	some rc in changes
	rc.type == "vault_kubernetes_auth_backend_role"
	some sa in rc.change.after.bound_service_account_names
	contains(sa, "*")
	msg := sprintf("Kubernetes role %s binds service account %q: name one service account", [rc.change.after.role_name, sa])
}

any_or_protected(ns) if contains(ns, "*")

any_or_protected(ns) if ns in protected_namespaces

oidc_roles contains rc.change.after if {
	some rc in changes
	rc.type == "vault_jwt_auth_backend_role"
	rc.change.after.backend == "oidc"
}

deny contains msg if {
	some role in oidc_roles
	not only_vault_groups(role)
	msg := sprintf("OIDC role %s must admit only GitLab groups under access/vault/ (bound_claims.groups)", [role.role_name])
}

only_vault_groups(role) if {
	every value in split(role.bound_claims.groups, ",") {
		startswith(trim_space(value), "access/vault/")
	}
}

deny contains msg if {
	some role in oidc_roles
	some p in role.token_policies
	p != "default"
	msg := sprintf("OIDC role %s gives policy %s to everyone who signs in; people get policies through group aliases", [role.role_name, p])
}

deny contains msg if {
	some rc in changes
	rc.type == "vault_identity_group_alias"
	not startswith(rc.change.after.name, "access/vault/")
	msg := sprintf("group alias %q: only GitLab groups under access/vault/ map to Vault groups", [rc.change.after.name])
}

# ---------------------------------------------------------------- for the reviewer
review_types := {
	"vault_policy", "vault_identity_group", "vault_identity_group_alias",
	"vault_jwt_auth_backend_role", "vault_kubernetes_auth_backend_role",
	"vault_pki_secret_backend_role", "kafka_acl",
}

warn contains msg if {
	some rc in touched
	rc.type in review_types
	msg := sprintf("review: %s %s changes who can obtain what", [concat("+", rc.change.actions), rc.address])
}
