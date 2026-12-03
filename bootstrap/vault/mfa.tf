# Vault Login MFA for people (design doc, "Vault Login MFA"): every login on
# auth/oidc also needs a TOTP code from a seed that Vault generated and GitLab
# never sees, so a stolen GitLab session (or a compromised GitLab) is not
# enough to sign in to Vault as a person.
#
# Layer 0: the pipeline's apply policy has no identity/mfa/* access, so a
# merged MR can neither change nor remove this. The enforcement follows the
# mount accessor, so OIDC roles that layer 1 adds later are covered too.
# Machine logins (auth/gitlab-ci, auth/kubernetes) are not affected.
# People are enrolled by scripts/vault-mfa-enroll.sh (make vault-mfa-enroll).
resource "vault_identity_mfa_totp" "people" {
  issuer    = "Vault (vault-oidc-gitlab)"
  period    = 30
  digits    = 6
  algorithm = "SHA1" # what every authenticator app supports
  key_size  = 20
  # Accept the codes of the neighbouring 30-second periods: clock drift between
  # phone and Vault.
  skew = 1
  # A rate limit, not a lockout (design doc, measured): after 5 wrong codes in
  # quick succession Vault refuses every code for about one period; a success
  # resets the count. Wrong codes still need alerting in the audit log.
  max_validation_attempts = 5
}

resource "vault_identity_mfa_login_enforcement" "people" {
  name                  = "people-oidc"
  mfa_method_ids        = [vault_identity_mfa_totp.people.method_id]
  auth_method_accessors = [vault_jwt_auth_backend.oidc.accessor]
}
