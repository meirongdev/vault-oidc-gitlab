# Vault × GitLab OIDC × 动态凭证（kind 本地演示）

在一台笔记本的 kind 集群里搭一套可复现的 DevSecOps 演示，覆盖以下能力：

- **团队成员用 GitLab 账号登录 Vault**（OIDC）。GitLab 专用授权组 `access/vault/*` 决定 Vault 权限（与 Argo CD 共用同一棵授权组树，和代码协作组分开），Vault 里没有本地账号。
- **Vault 配置即代码**：策略、群组映射、DB 角色都放在 GitLab 项目 `acme/vault-config` 里，只能经 MR → 评审 → 流水线 apply 修改。流水线用 GitLab `id_tokens` (JWT) 换取短期 Vault token，GitLab 里不存放任何静态 Vault token。
- **MySQL 动态凭证**：每个 Pod、每个人每次申请都会拿到一个独立的 MySQL 账号。账号到期或被撤销时自动 `DROP USER`。
- **更多数据存储**：Redis、Couchbase、ClickHouse 也是每个 Pod 一个动态账号；Kafka 只开 mTLS，客户端证书由 Vault PKI 签发、10 分钟过期，ACL 和 topic 由 Terraform 管理。
- **示例应用** `demo-app`（Go）：Vault Agent sidecar 把凭证写入 tmpfs，应用感知文件变化后热切换连接池，凭证轮换期间零停机。

设计文档（架构、威胁模型与安全加固、取舍、生产化差距）：[docs/design.md](docs/design.md)；Redis / Kafka / ClickHouse / Couchbase 动态凭据方案：[docs/proposal-dynamic-creds.md](docs/proposal-dynamic-creds.md)。两者均为 Claude Docs 在线文档的快照（[设计](https://claude.ai/artifact/9b1s8miHJ1RyfnakwcfNrM)、[方案](https://claude.ai/artifact/Pz6TsCr2x6PT4VH19V9RbF)）。

```
 浏览器 / vault CLI ──OIDC──▶ Vault ◀──JWT (id_token)── GitLab CI (acme/vault-config)
        │                     │  ▲                                │
        └──── GitLab 登录 ─────┘  │ k8s auth (aud=vault 投射 token)   └── MR → 评审 → manual apply
                              │  │
               CREATE/DROP USER │  └── demo-app Pod: vault-agent sidecar → /vault/secrets/*.json
                              ▼
     MySQL 8.4 · Redis 7.4 · Couchbase CE 8.0 · ClickHouse 26.3   (NetworkPolicy 只放行 Vault 与 demo-app)
     Kafka 4.4 (KRaft, 只开 mTLS)  ◀── demo-app 用 pki-kafka 签发的 CN=demo-app 证书
```

## 前置条件

| 工具 | 说明 |
| --- | --- |
| Docker（Docker Desktop / OrbStack） | 至少给 VM 分配 **12 GB 内存**（GitLab 约 3 GB，数据存储合计约 2.5 GB） |
| kind, kubectl, helm (v3/v4) | 集群与 Vault/Runner 安装 |
| terraform ≥ 1.11 | 需要 write-only 参数与 ephemeral 变量 |
| vault CLI, git, rsync, curl, jq, openssl, nc, python3 | 脚本依赖（python3 用于计算两步验证码和 break-glass 解码） |
| 可选：kubeconform、gitleaks、pre-commit | 本机没装 shellcheck/trivy 时，`make lint` 会改用镜像运行 |

## 快速开始

```bash
make up        # 约 15 分钟，大部分时间花在 GitLab 首次启动
make verify    # 端到端安全检查（84 项）
make demo-mr   # 完整演示变更流程：bob 提 MR → alice 合并并 apply
make info      # 地址与账号
```

| 服务 | 地址 |
| --- | --- |
| GitLab | http://gitlab.127.0.0.1.nip.io:8929（root 密码在 `.secrets/gitlab-root-password`，两步验证码用 `make otp AS=root`） |
| Vault UI | http://vault.127.0.0.1.nip.io:8200（Method 选 **OIDC**，Role 为 `gitlab`） |
| demo-app | http://localhost:8080 |

所有端口只绑定在 `127.0.0.1`。`*.127.0.0.1.nip.io` 在集群内部由 CoreDNS 改写到对应 Service，因此集群内外看到的 OIDC issuer 与 JWT audience 完全一致。

### 演示用户

| 用户 | GitLab 授权组（Guest） + vault-config 项目角色 | Vault 策略 | 能做什么 |
| --- | --- | --- | --- |
| alice | `access/vault/admins` + Maintainer | `vault-operator` | 只读查看配置、处置事故（撤销 lease、禁用 entity）、评审并 apply MR；**不能**读密钥值，也不能直接改配置 |
| bob | `access/vault/app-team` + Developer | `app-developer` | 管理 `kv/demo-app/*`，申请只读账号（MySQL `readonly`、Redis `cache-ro`、ClickHouse `analytics-ro`）；可提 MR，不能合并 |
| carol | `access/vault/dba` + Developer | `dba` | 同 bob 的只读账号，外加 `dba-admin`（30 分钟 JIT）MySQL 账号；可查看所有连接配置（不含密码） |
| eve | 只在代码协作组 `acme/developers`（Reporter） | — | 被 Vault 拒绝（`bound_claims` 要求 `access/vault/*` 群组）；root 同样被拒 |

授权和代码协作是两套成员关系：`access/vault/*` 决定 Vault 权限，成员一律 Guest，不能往组里加人；`access/` 的 Owner 是被封禁的专用账号 `access-owner`，root 不在其中；`acme/vault-config` 的项目角色决定能否提 MR、能否合并。设计见 [docs/design.md](docs/design.md)「统一授权组树」。

密码在 `jq . .secrets/gitlab-users.json`。GitLab 对所有人（含管理员）强制两步验证，引导时已为 root 和演示用户登记 TOTP，种子在 `.secrets/gitlab-totp.json`：浏览器登录时用 `make otp AS=bob` 取当前验证码，`make login` 和 `verify.sh` 会自动计算。同一用户 30 秒内只能用一次验证码，所以脚本连续登录同一用户时会等到下一个窗口。管理员进入 Admin Area 前要重新认证（Admin Mode），管理 API 只认带 `admin_mode` scope 的 PAT。

登录 Vault 还要第二个验证码（Vault Login MFA）：过了 GitLab 之后，Vault 再要一个由 Vault 自己生成种子的 TOTP 码，GitLab 不知道这个种子。引导时已为 `access/vault/*` 的成员登记，演示种子在 `.secrets/vault-totp.json`：浏览器登录时用 `make vault-otp AS=bob` 取码，脚本会自动计算。新人加进授权组后，先自己登录一次（停在 MFA 这一步，Vault 由此建好他的实体），再由 Vault 管理员 `make vault-mfa-enroll AS=<user>` 登记；换手机或种子可能泄露时加 `REENROLL=1` 重置（输错只会被限速约 30 秒，不会锁定）。设计见 [docs/design.md](docs/design.md)「Vault Login MFA」。

## 常用操作

```bash
# 以 bob 身份登录 Vault（无浏览器的 OIDC 流程，见 scripts/oidc-login.sh）
eval "$(make -s login AS=bob)"
vault read database/creds/readonly          # 拿到一个临时 MySQL 账号
make db-users                               # 查看当前存在的 MySQL 账号

# 浏览器里登录：Vault UI → OIDC → Sign in with GitLab（GitLab 验证码：make otp AS=bob，之后 Vault 的验证码：make vault-otp AS=bob）
# CLI：vault login -method=oidc role=gitlab （回调 http://localhost:8250/oidc/callback）
```

### 修改 Vault 配置（GitOps）

`acme/vault-config` 是唯一的变更入口，流程如下（`make demo-mr` 会自动跑完一遍）：

1. 任何团队成员建分支、改 Terraform、提 MR。
2. MR 流水线依次运行 `fmt`/`validate` → gitleaks → trivy → **只读** `terraform plan`（Vault 角色 `vault-config-plan`）→ `policy`（conftest 检查计划，拦截明显的提权，并把权限变更列给评审人）。作业跑在普通 Runner（命名空间 `gitlab-runner`）。
3. vault-admins（`acme/vault-config` 的 Maintainer）评审后合并。`main` 受保护：任何人都不能直接推送，只有 Maintainer 能合并。
4. `main` 流水线在受保护 Runner（命名空间 `gitlab-runner-protected`，只接受保护分支的作业）上用写权限角色 `vault-config-apply` 再 plan 一次。这个角色绑定 `ref=main` 且要求 `ref_protected=true`，两个 CI 角色都只接受集群 Pod 网段的来源地址。之后由 Maintainer 手动触发 **apply**。

> 仓库里的 `vault-config/` 只是**初始种子**，在 `make vault-bootstrap` 时推送到 GitLab。此后的唯一真源是 GitLab 上的 `acme/vault-config`。要把仓库里的改动提给它，用 `make mr-sync TITLE="..." FILES="kafka.tf ..."`：只提交列出的文件，并照常走 bob 提 MR → alice 评审、合并、apply 的流程。

Kafka 的 Terraform provider 用流水线运行时向 Vault 现签的 10 分钟证书（ephemeral 资源）连接 Kafka，私钥不落盘、不进 state。MR 流水线拿到的是 `kafka-acl-viewer`（只能 DESCRIBE），受保护的 `main` 才能拿到 `kafka-acl-admin`。

### 数据存储与凭证

| 组件 | Vault 机制 | demo-app 的身份 | 人员 | 要点 |
| --- | --- | --- | --- | --- |
| MySQL 8.4 | 内置插件 | `app-rw`，60s/300s | `readonly`、`dba-admin` | 见上 |
| Redis 7.4 | 内置插件，ACL 用户 | `cache-rw`：只能访问 `demo:*`，无 `@dangerous` | `cache-ro` | `default` 用户禁用；插件不执行 `ACL SAVE`，由 `acl-saver` sidecar 每 5 秒持久化 |
| Couchbase CE 8.0 | 内置插件，RBAC 用户 | `couchbase-app`：`bucket_full_access[demo]` | 无 | 社区版只有 3 个角色、最多 20 个用户；`Administrator` 仅用于 break-glass |
| ClickHouse 26.3 | 社区插件（ContentSquare），按 sha256 注册 | `clickhouse-app`：被授予 DBA 角色 `app_rw` | `analytics-ro` | 动态用户带 `VALID UNTIL`；`default` 只能从 localhost 登录；`session_log` 记录每次登录 |
| Kafka 4.4 | PKI（`pki-kafka`），证书 CN 即 principal | `pki-kafka/issue/demo-app`：10 分钟证书 | 无 | 只开 mTLS（TLS 1.3），ACL 默认拒绝；topic/ACL 由 `vault-config/kafka.tf` 管理 |

每个存储里，Vault 用的管理账号都只用一次性引导密码创建，Layer 0 立即 `rotate-root`，然后删除引导 Secret 和本地副本，之后只有 Vault 知道这个密码。

ClickHouse 插件的供应链：`plugins/Dockerfile` 从 Go module proxy（经 checksum database 校验）取固定 commit 的源码，使用仓库里升级过、已评审的依赖集（上游依赖有 CVE），可复现构建。`plugins/SHA256SUMS` 记录评审过的每个架构的哈希；`make plugins` 构建后会核对这个哈希，Vault 也只运行哈希匹配的二进制。Vault 本身仍使用官方镜像，插件由 init 容器复制进 `plugin_directory`。

### 两层配置

| 层 | 内容 | 谁能改 |
| --- | --- | --- |
| Layer 0 `bootstrap/vault` | audit 设备、各 auth 方法配置（GitLab IdP）、CI 自身的 JWT 角色和策略、所有数据存储连接与 root 轮换、插件注册（sha256）、Kafka CA、broker 身份、CI 的 Kafka 身份 | 只能用 break-glass root token：`make break-glass && make vault-layer0 && make break-glass-end` |
| Layer 1 `vault-config` | 策略、群组映射、OIDC/k8s 角色、DB 角色、Kafka 客户端证书角色、topic 与 ACL | MR + 流水线 |

这样流水线的 token 不能直接关闭审计，也不能修改它自己的 JWT 角色和策略。但 apply 角色能写其他策略并绑定到身份上，一条恶意合并的 MR 仍可间接拿到 root 权限，所以策略和角色的改动要按 root 变更来评审（见设计文档「威胁模型与安全加固」）。

### 运维

```bash
make status            # Pod 状态 + Vault 封印状态
make unseal            # Vault Pod 重启后解封（Shamir 3 份，门限 2）
make break-glass       # 用解封密钥法定人数生成临时 root token（会被审计）
make break-glass-end   # 用完立即撤销
make verify-rotation   # 额外观察一次 demo-app 凭证轮换（最长约 11 分钟，要等 Kafka 旧证书过期）
make mr-sync TITLE=... FILES=...   # 把仓库里的 vault-config 文件作为 MR 提给 acme/vault-config
make gitlab-creds      # 盘点 GitLab 的 PAT、SSH key、机器人/部署/触发令牌；REVOKE=1 吊销违规项
make gitlab-lockout AS=bob   # GitLab 凭据丢失：封禁账号、禁用 Vault 实体并吊销其 token、列出近 7 天操作
make gitlab-unlock AS=bob    # 解除封禁
make offboard-check AS=bob   # 离职前检查：封禁后会断的流水线（CI 网段用过的个人 PAT、计划流水线、触发令牌）和没人管的项目
make plugins           # 构建 ClickHouse 插件镜像，核对 sha256，扫描并加载进 kind
make lint              # terraform fmt/validate、conftest 单元测试、kubeconform、shellcheck、gitleaks、trivy config
make scan              # demo-app 镜像漏洞扫描 + CycloneDX SBOM（reports/）
make down              # 删除集群（保留 .secrets/）
make clean             # 删除集群和全部生成的密钥/状态
```

## `make verify` 检查了什么

- **GitLab 登录**：对所有人（含管理员）强制两步验证、无宽限期，Admin Mode 已开启；root 和演示用户都已登记 2FA；不带 `admin_mode` scope 的 root PAT 调不了管理 API；密码正确但验证码错误时 GitLab 拒绝登录。
- **GitLab 授权与实例设置**：普通用户不能建顶级组，Public 受限，会话 8 小时，feed token 关闭；`access` 的 Owner 只有被封禁的 `access-owner`，`access/vault` 没有直接成员，叶子组成员都是 Guest，alice 的 PAT 也不能往授权组加人；vault-config 的项目成员正确；凭据盘点没有违规项。
- **身份**：alice/bob/carol 的 OIDC 登录分别映射到正确的策略；eve（只在代码协作组）和 root 能通过 GitLab 登录，但被 Vault 拒绝。
- **Vault Login MFA**：强制规则只作用于 `auth/oidc`（流水线和 Pod 的登录不受影响）；只过了 GitLab 拿不到 Vault token；Vault 验证码错误被拒；Vault 管理员能重置别人的种子，但不能建实体或别名，也改不了强制规则；流水线的 apply 策略碰不到 `identity/mfa` 和 auth 挂载点。
- **最小权限**：alice 不能写策略、不能读密钥、不能关闭审计、不能给自己的实体加策略；bob 拿不到 `app-rw`/`dba-admin`；carol 读不了 KV。
- **动态凭证**：bob 的 readonly 账号能 `SELECT`、不能 `INSERT`；撤销 lease 后账号立即从 MySQL 消失；carol 的 `dba-admin` 有效期为 30 分钟。
- **应用**：两个 Pod 使用各自独立的 MySQL 账号；跨站 POST 被拒（CSRF）。
- **Redis**：两个 Pod 各有独立 ACL 用户；`default` 已禁用；`cache-ro` 能读 `demo:*`、不能写、读不到其他前缀；撤销后无法认证；动态用户已持久化到 aclfile。
- **Couchbase**：两个 Pod 各有独立用户；撤销后用户被删除；bob 拿不到 Couchbase 凭证。
- **ClickHouse**：插件 sha256 与 `plugins/SHA256SUMS` 一致；`analytics-ro` 能 `SELECT`、不能 `INSERT`、读不了 `system.users`；动态用户带 `VALID UNTIL`；撤销后被删除；`session_log` 记录了登录。
- **Kafka**：demo-app 证书有效期不超过 10 分钟；bob 签不了 demo-app 证书；demo-app 签不了 `CN=kafka-broker`，也用不了 broker 角色；`CN=demo-app` 能看到自己的 topic，但不能建 topic、不能列 ACL；自签的 `CN=kafka-acl-admin` 和过期证书都被拒；demo-app 的 ACL 只有 Terraform 管理的 `demo.` 前缀。
- **凭证卫生**：初始 root token 已撤销；MySQL、Redis 引导密码 Secret 已删除，`.secrets/` 里没有引导密码副本；MySQL root 不能经网络登录；Layer 0 state 不含私钥和存储密码；Layer 1 state 不含 Kafka 私钥。
- **网络**：从 default 命名空间访问 MySQL、Redis、Couchbase、ClickHouse、Kafka 都被拦截（同时用 Vault 做对照，证明探测 Pod 本身是正常的）。Kafka 另外放行两个 Runner 命名空间（CI 里的 Kafka provider）。
- **审计**：审计日志记录了 GitLab 用户名和 CI `pipeline_id`，且不含明文 DB 密码（HMAC）。
- **GitOps**：`main` 禁止直接推送，并且有成功的 plan 和策略检查；main 的作业只跑在受保护 Runner，MR 的作业从不在它上面跑；从宿主机用 CI 角色登录 Vault 被来源地址拒绝。
- **应急封禁**：封禁 bob 后他已有的 Vault token 立即失效、拿不到新 token；解封后恢复。
- **离职检查**：eve 没有依赖；她的 PAT 从 Runner Pod 用过一次后成为阻断项；alice 拥有的活动计划流水线是阻断项，她是 vault-config 唯一的 Maintainer 也会被标出。

## DevSecOps 实践对照

| 实践 | 本仓库的做法 |
| --- | --- |
| 集中身份、无共享账号 | GitLab OIDC + 外部群组（专用授权组树 `access/vault/*`，成员 Guest，与代码协作组分开），Vault 中无 userpass；GitLab 强制两步验证并开启 Admin Mode；root token 用完即撤销 |
| 最小权限 / JIT | 按群组划分策略；DB 账号短期有效、限制连接数；`dba-admin` 30 分钟 |
| 职责分离 | 只有 vault-admins（Maintainer）能合并，Developer 提的 MR 自己合不了（CE 无法阻止 Maintainer 合并自己的 MR，见「与生产环境的差距」）；只有受保护的 `main` 能拿到写权限 Vault 角色；apply 需要 Maintainer 手动触发 |
| 无静态凭证 | CI 用 `id_tokens`；应用用 aud 绑定的 10 分钟投射 SA token；各存储 `vault` 账号的密码已被 Vault 轮换，没有人知道；Kafka 用 10 分钟客户端证书 |
| 秘密不落地 | Terraform write-only 参数 + ephemeral 变量（Vault 的 Layer 0 / Layer 1 state 中不含 client secret 和 DB 密码；`bootstrap/gitlab` 的本地 state 含 OIDC client secret 和用户初始密码，存于 `.secrets/`）；Agent 写 tmpfs；脚本通过 stdin/fd/文件传递凭证，不放进 argv（例外：break-glass 解码时的一次性密码，待修） |
| 左移扫描 | pre-commit（gitleaks、terraform fmt、kubeconform、shellcheck）；CI 中 gitleaks + trivy config；镜像 Trivy 扫描 + SBOM |
| 供应链 | 第三方 Vault 插件：固定 commit、checksum database 校验、升级依赖消除 CVE、可复现构建、评审过的 sha256 写在仓库里，Vault 按哈希注册 |
| 加固运行时 | Pod Security `restricted`（GitLab 为 `baseline`）、只读根文件系统、distroless nonroot、数据存储和 demo-app 的 NetworkPolicy 白名单（Vault、GitLab、Runner 命名空间未加限制） |
| 可审计 | Vault 审计日志输出到 stdout，带 GitLab 用户名和流水线元数据；所有变更都对应一个 MR |
| 应急 | 法定人数 break-glass，有对应的清理步骤 |

已接受的例外记录在 `.trivyignore.yaml`（每条都有原因和到期日）。

## 仓库结构

```
docs/            设计文档与方案文档（Claude Docs 快照）
kind/            kind 集群配置（端口仅绑 127.0.0.1）
k8s/             命名空间（PSA）、GitLab、MySQL、Redis、Couchbase、ClickHouse、Kafka、demo-app 清单
plugins/         第三方 Vault 插件构建（ClickHouse）：Dockerfile、依赖集、SHA256SUMS
helm/            Vault、GitLab Runner 的 values
bootstrap/gitlab Terraform：GitLab 实例设置、授权组树与用户、OIDC 应用、vault-config 项目及其成员、Runner
bootstrap/vault  Terraform Layer 0（见上）
vault-config/    Terraform Layer 1 种子 + .gitlab-ci.yml（推送到 acme/vault-config）
app/             demo-app（Go，distroless）
scripts/         每一步的脚本；lib.sh 为公共函数
.secrets/        运行时生成的密码、token、解封密钥、本地 state（gitignore，权限 700）
```

## 与生产环境的差距（刻意简化）

- 没有 TLS（`tls_disable`）。生产必须启用 TLS，并改用 HTTPS 的 issuer。
- Vault 单副本，Shamir 密钥放在同一台机器上。生产应使用 3/5 副本 Raft，并通过云 KMS/HSM 自动解封，或把密钥分发给不同的保管人。
- GitLab CE 不能强制“作者不能审批自己的 MR”或强制要求审批数，这些属于 Premium 的功能。本演示通过“只有 Maintainer 能合并”加审计来弥补。群组成员由 `bootstrap/gitlab` 管理，生产建议改为 IdP 群组同步。
- 审计日志只输出到 stdout。生产应发送到 SIEM，并配置告警。
- Redis、Couchbase、ClickHouse 的连接没有 TLS；Kafka 用的是内部根 CA，生产应使用离线根 CA 下的中间 CA。
- Redis 的 `vault` 账号能 `ACL SETUSER`，本质上仍是管理员；Couchbase 社区版只能给 Vault `admin` 角色。这两处角色定义就是真正的权限边界，必须评审。生产建议用 Couchbase 企业版（细到 collection 的角色，支持 TLS）。
- Redis 的 ACL 持久化依赖 `acl-saver` sidecar，重启前最后几秒的变更可能丢失。
- Kafka broker 证书 30 天，只在 Pod 启动时签发，轮换靠重启。生产应改为 Agent sidecar + Kafka 动态重载 keystore。

## 故障排查

- **在 kind 节点里拉镜像卡住**：`make cluster && make preload`，先在宿主机拉取再 `kind load`。
- **Vault Pod 重启后处于 sealed 状态**：`make unseal`。
- **OrbStack 的 docker socket 不存在**：`orb start`。
- **CI 的 plan 报 403**：通常是 Layer 0 的 CI 策略需要更新：`make break-glass && make vault-layer0 && make break-glass-end`。
- **Redis 重启后第一次申请凭证返回 `EOF`**：插件连接池里还是旧连接，下一次请求会重连。Vault Agent 会自动重试。
- **ClickHouse 报 `MEMORY_LIMIT_EXCEEDED`**：空闲时 RSS 约 0.5 GB（包括二进制本身映射的内存），容器上限是 1.5 GiB；指标类系统日志表已关闭。
- **宿主机上跑 Layer 1 Terraform（break-glass）**：Kafka 只能经 port-forward 访问，`scripts/lib.sh` 里的 `kafka_port_forward` 就是做这个的（`scripts/vault-bootstrap.sh` 调用它）。
