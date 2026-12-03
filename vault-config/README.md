# acme/vault-config

Vault access configuration for the team, as Terraform. **All changes go through
merge requests**; nobody holds a Vault token that can change this configuration.

| File | What it controls |
| --- | --- |
| `teams.tf` | GitLab authorization group (`access/vault/*`) → Vault policies (external groups + aliases) |
| `policies/*.hcl` | One policy per role: `vault-operator`, `dba`, `app-developer`, `demo-app` |
| `auth.tf` | OIDC login role for people, Kubernetes role for demo-app |
| `database.tf` | Dynamic MySQL roles (`app-rw`, `readonly`, `dba-admin`) and their TTLs |
| `redis.tf` | Dynamic Redis ACL users (`cache-rw`, `cache-ro`): key patterns and command categories |
| `couchbase.tf` | Dynamic Couchbase users (`couchbase-app`: `bucket_full_access[demo]`) |
| `clickhouse.tf` | Dynamic ClickHouse users (`clickhouse-app`, `analytics-ro`) that get DBA-defined roles |
| `kafka.tf` | Kafka client certificate roles (CN = principal), topics and ACLs |
| `policy/*.rego` | Plan check run by the pipeline (conftest): blocks plans that widen access, lists access changes for review |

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

1. Branch, change, open an MR. Project members (Developer or above) can
   propose changes. Project membership is granted directly on this project and
   is separate from the Vault authorization groups under `access/vault/`.
2. The MR pipeline runs `fmt`/`validate`, gitleaks, trivy, a **read-only**
   `terraform plan` (Vault role `vault-config-plan`) and the `policy` check
   (conftest on the plan JSON). The plan summary appears in the MR widget; the
   full plan and the policy warnings are in the job logs. `policy` fails on
   `path "*"`, sudo or writes on `sys/` `identity/` `auth/` outside the reviewed
   exceptions in `policy/vault.rego`, Kubernetes roles for the runner, GitLab or
   Vault namespaces, and people mapped from groups outside `access/vault/`. It is
   a review aid, not a boundary: an MR can change `policy/` too, so read those
   changes like policy changes.
3. A Maintainer of this project (the Vault admins) reviews and merges
   (pipeline must pass).
4. On `main`, review the plan once more and press **apply** (manual job, Vault
   role `vault-config-apply`, bound to the protected branch).

MR and branch jobs run on the runner tagged `kind` (namespace `gitlab-runner`);
jobs of the protected `main` run on the protected runner tagged `kind-protected`
(namespace `gitlab-runner-protected`), which GitLab only hands jobs of protected
branches. Both CI roles only accept logins from the cluster's pod range, so a
job's ID token replayed from elsewhere is refused.

## Secrets

Secret **values** (e.g. `kv/demo-app/config`) are managed in Vault directly by
the owning team and never appear in this repository or in Terraform state.
