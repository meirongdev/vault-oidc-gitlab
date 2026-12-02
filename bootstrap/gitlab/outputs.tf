output "oidc_client_id" {
  value = gitlab_application.vault.application_id
}

output "oidc_client_secret" {
  value     = gitlab_application.vault.secret
  sensitive = true
}

output "vault_config_project_id" {
  value = gitlab_project.vault_config.id
}

output "runner_token" {
  value     = gitlab_user_runner.kind.token
  sensitive = true
}
