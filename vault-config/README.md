# acme/vault-config

Vault access configuration for the team, as Terraform. **All changes go through
merge requests**; nobody holds a Vault token that can change this configuration.

| File | What it controls |
| --- | --- |
| `teams.tf` | GitLab group → Vault policies (external groups + aliases) |
| `policies/*.hcl` | One policy per role: `vault-operator`, `dba`, `app-developer`, `demo-app` |
| `auth.tf` | OIDC login role for people, Kubernetes role for demo-app |
| `database.tf` | Dynamic MySQL roles (`app-rw`, `readonly`, `dba-admin`) and their TTLs |

Not in here (layer 0, changed only via break-glass): audit devices, auth method
configuration (GitLab as IdP), the pipeline's own JWT roles and policies, and the
MySQL root connection. That keeps a merged MR from disabling auditing or widening
the pipeline's own permissions.

## Workflow

1. Branch, change, open an MR. Anyone in `acme/vault-admins`, `acme/dba` or
   `acme/app-team` can propose changes.
2. The MR pipeline runs `fmt`/`validate`, gitleaks, trivy and a **read-only**
   `terraform plan` (Vault role `vault-config-plan`). The plan summary appears in
   the MR widget; the full plan is in the job log.
3. A member of `acme/vault-admins` reviews and merges (pipeline must pass).
4. On `main`, review the plan once more and press **apply** (manual job, Vault
   role `vault-config-apply`, bound to the protected branch).

## Secrets

Secret **values** (e.g. `kv/demo-app/config`) are managed in Vault directly by
the owning team and never appear in this repository or in Terraform state.
