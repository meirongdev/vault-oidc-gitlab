# acme/vault-config

Vault access configuration for the team, as Terraform. **All changes go through
merge requests**; nobody holds a Vault token that can change this configuration.

| File | What it controls |
| --- | --- |
| `teams.tf` | GitLab group → Vault policies (external groups + aliases) |
| `policies/*.hcl` | One policy per role: `vault-operator`, `dba`, `app-developer`, `demo-app` |
| `auth.tf` | OIDC login role for people, Kubernetes role for demo-app |
| `database.tf` | Dynamic MySQL roles (`app-rw`, `readonly`, `dba-admin`) and their TTLs |
| `redis.tf` | Dynamic Redis ACL users (`cache-rw`, `cache-ro`): key patterns and command categories |
| `couchbase.tf` | Dynamic Couchbase users (`couchbase-app`: `bucket_full_access[demo]`) |
| `clickhouse.tf` | Dynamic ClickHouse users (`clickhouse-app`, `analytics-ro`) that get DBA-defined roles |
| `kafka.tf` | Kafka client certificate roles (CN = principal), topics and ACLs |

Not in here (layer 0, changed only via break-glass): audit devices, auth method
configuration (GitLab as IdP), the pipeline's own JWT roles and policies, the data
store connections and their root credentials, plugin registration (sha256), the
Kafka CA, the broker identity and the CI Kafka identities. The pipeline's token
therefore cannot disable auditing or change its own roles and policies directly.
It can still write other policies and bind them to identities, so a malicious
merged MR can escalate indirectly: review policy and role changes as if they
were root changes (see the design doc, "威胁模型与安全加固").

## Review checklist for data store roles

- Redis `rules` and Couchbase `roles` are the real boundary: the account Vault
  uses can grant anything there. ClickHouse users can only receive the DBA's roles.
- A Kafka PKI role that may issue `CN=X` lets its holder act as `User:X`: review
  the role and the ACLs of `X` together. Names of layer-0 identities
  (`kafka-broker`, `kafka-acl-admin`, `kafka-acl-viewer`) are refused by policy.
- The Kafka provider authenticates with a 10-minute certificate issued during the
  run: `kafka-acl-viewer` (describe only) in MR pipelines, `kafka-acl-admin` on
  protected `main`. Nothing is stored.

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
