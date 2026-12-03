# conftest verify --policy policy
package main

import rego.v1

plan(rcs) := {"resource_changes": rcs}

policy_rc(name, doc) := {
	"address": sprintf("vault_policy.this[%q]", [name]),
	"mode": "managed",
	"type": "vault_policy",
	"change": {"actions": ["update"], "after": {"name": name, "policy": doc}},
}

k8s_rc(ns, sa) := {
	"address": "vault_kubernetes_auth_backend_role.x",
	"mode": "managed",
	"type": "vault_kubernetes_auth_backend_role",
	"change": {"actions": ["create"], "after": {
		"role_name": "x",
		"bound_service_account_namespaces": [ns],
		"bound_service_account_names": [sa],
	}},
}

oidc_rc(groups, policies) := {
	"address": "vault_jwt_auth_backend_role.gitlab",
	"mode": "managed",
	"type": "vault_jwt_auth_backend_role",
	"change": {"actions": ["update"], "after": {
		"backend": "oidc",
		"role_name": "gitlab",
		"bound_claims": {"groups": groups},
		"token_policies": policies,
	}},
}

alias_rc(name) := {
	"address": "vault_identity_group_alias.team",
	"mode": "managed",
	"type": "vault_identity_group_alias",
	"change": {"actions": ["create"], "after": {"name": name}},
}

denied(input_plan) := {m | some m in deny with input as input_plan}

test_data_policy_passes if {
	count(denied(plan([policy_rc("app-developer", `path "kv/data/demo-app/*" {
  capabilities = ["create", "read", "update", "delete"]
}
path "sys/leases/revoke/database/creds/readonly/*" {
  capabilities = ["update"]
}`)]))) == 0
}

test_everything_is_denied if {
	count(denied(plan([policy_rc("app-developer", `path "*" { capabilities = ["read"] }`)]))) > 0
}

test_sudo_outside_exceptions_is_denied if {
	count(denied(plan([policy_rc("dba", `path "sys/policies/acl/*" { capabilities = ["read", "sudo"] }`)]))) > 0
}

test_write_on_sys_is_denied if {
	count(denied(plan([policy_rc("app-developer", `path "sys/policies/acl/pwn" { capabilities = ["create"] }`)]))) > 0
}

test_glob_reaching_sys_is_denied if {
	count(denied(plan([policy_rc("app-developer", `path "s*" { capabilities = ["update"] }`)]))) > 0
}

test_write_on_identity_is_denied if {
	count(denied(plan([policy_rc("dba", `path "identity/group-alias" { capabilities = ["create", "update"] }`)]))) > 0
}

test_exception_applies_to_its_policy_only if {
	doc := `path "auth/token/accessors" { capabilities = ["list", "sudo"] }`
	count(denied(plan([policy_rc("vault-operator", doc)]))) == 0
	count(denied(plan([policy_rc("app-developer", doc)]))) > 0
}

test_comments_are_ignored if {
	count(denied(plan([policy_rc("dba", `# path "*" { capabilities = ["sudo"] }
path "database/creds/readonly" { capabilities = ["read"] }`)]))) == 0
}

test_block_with_parameters_is_read if {
	count(denied(plan([policy_rc("dba", `path "kv/data/x" {
  capabilities = ["update"]
  allowed_parameters = { "a" = [] }
}
path "sys/policies/acl/x" { capabilities = ["update"] }`)]))) == 1
}

test_block_without_capabilities_is_denied if {
	count(denied(plan([policy_rc("dba", `path "kv/data/x" { denied_parameters = {} }`)]))) > 0
}

test_entity_update_only_for_disabled if {
	limited := `path "identity/entity/id/*" {
  capabilities = ["read", "update"]
  allowed_parameters = {
    "disabled" = []
  }
}`
	count(denied(plan([policy_rc("vault-operator", limited)]))) == 0
	open := `path "identity/entity/id/*" { capabilities = ["read", "update"] }`
	count(denied(plan([policy_rc("vault-operator", open)]))) > 0
}

test_kubernetes_role_for_runner_namespace_is_denied if {
	count(denied(plan([k8s_rc("gitlab-runner", "default")]))) > 0
	count(denied(plan([k8s_rc("gitlab-runner-protected", "default")]))) > 0
	count(denied(plan([k8s_rc("*", "demo-app")]))) > 0
}

test_kubernetes_role_with_wildcard_sa_is_denied if {
	count(denied(plan([k8s_rc("demo-app", "*")]))) > 0
}

test_kubernetes_role_for_app_namespace_passes if {
	count(denied(plan([k8s_rc("demo-app", "demo-app")]))) == 0
}

test_oidc_role_must_stay_on_access_vault if {
	count(denied(plan([oidc_rc("access/vault/*", ["default"])]))) == 0
	count(denied(plan([oidc_rc("acme/*", ["default"])]))) > 0
	count(denied(plan([oidc_rc("access/vault/admins,acme/*", ["default"])]))) > 0
}

test_oidc_role_gives_no_policy_directly if {
	count(denied(plan([oidc_rc("access/vault/*", ["default", "vault-operator"])]))) > 0
}

test_alias_outside_access_vault_is_denied if {
	count(denied(plan([alias_rc("access/vault/dba")]))) == 0
	count(denied(plan([alias_rc("acme/dba")]))) > 0
	count(denied(plan([alias_rc("access/argocd/platform/admins")]))) > 0
}

test_reviewer_is_told_about_access_changes if {
	count({m | some m in warn with input as plan([alias_rc("access/vault/dba")])}) == 1
}

test_mfa_reset_is_an_operator_exception_only if {
	doc := `path "identity/mfa/method/totp/admin-destroy" { capabilities = ["update"] }
path "identity/mfa/method/totp/admin-generate" { capabilities = ["update"] }`
	count(denied(plan([policy_rc("vault-operator", doc)]))) == 0
	count(denied(plan([policy_rc("dba", doc)]))) == 2
	count(denied(plan([policy_rc("vault-operator", `path "identity/mfa/login-enforcement/*" { capabilities = ["delete"] }`)]))) > 0
}

test_operator_cannot_create_entities_or_aliases if {
	entity := `path "identity/entity" {
  capabilities = ["create", "update"]
  allowed_parameters = { "name" = [], "metadata" = [] }
}`
	count(denied(plan([policy_rc("vault-operator", entity)]))) > 0
	alias := `path "identity/entity-alias" {
  capabilities = ["create", "update"]
  allowed_parameters = { "name" = [], "canonical_id" = [], "mount_accessor" = ["auth_oidc_1234"] }
}`
	count(denied(plan([policy_rc("vault-operator", alias)]))) > 0
}
