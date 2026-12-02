# Vault × GitLab OIDC × 动态 MySQL 凭证（kind 本地演示）

在一台笔记本的 kind 集群里搭一套可复现的 DevSecOps 演示，覆盖以下能力：

- **团队成员用 GitLab 账号登录 Vault**（OIDC）。GitLab 群组决定 Vault 权限，Vault 里没有本地账号。
- **Vault 配置即代码**：策略、群组映射、DB 角色都放在 GitLab 项目 `acme/vault-config` 里，只能经 MR → 评审 → 流水线 apply 修改。流水线用 GitLab `id_tokens` (JWT) 换取短期 Vault token，GitLab 里不存放任何静态 Vault token。
- **MySQL 动态凭证**：每个 Pod、每个人每次申请都会拿到一个独立的 MySQL 账号。账号到期或被撤销时自动 `DROP USER`。
- **示例应用** `demo-app`（Go）：Vault Agent sidecar 把凭证写入 tmpfs，应用感知文件变化后热切换连接池，凭证轮换期间零停机。

设计文档（架构、威胁模型、取舍、生产化差距）：<https://claude.ai/artifact/9b1s8miHJ1RyfnakwcfNrM>

```
 浏览器 / vault CLI ──OIDC──▶ Vault ◀──JWT (id_token)── GitLab CI (acme/vault-config)
        │                     │  ▲                                │
        └──── GitLab 登录 ─────┘  │ k8s auth (aud=vault 投射 token)   └── MR → 评审 → manual apply
                              │  │
               CREATE/DROP USER │  └── demo-app Pod: vault-agent sidecar → /vault/secrets/db.json
                              ▼
                           MySQL 8.4 (NetworkPolicy 只放行 Vault 与 demo-app)
```

## 前置条件

| 工具 | 说明 |
| --- | --- |
| Docker（Docker Desktop / OrbStack） | 至少给 VM 分配 **8 GB 内存**（GitLab 约占 3–4 GB） |
| kind, kubectl, helm (v3/v4) | 集群与 Vault/Runner 安装 |
| terraform ≥ 1.11 | 需要 write-only 参数与 ephemeral 变量 |
| curl, jq, openssl | 脚本依赖 |
| 可选：vault CLI、kubeconform、gitleaks、pre-commit | 本机没装 shellcheck/trivy 时，`make lint` 会改用镜像运行 |

## 快速开始

```bash
make up        # 约 15 分钟，大部分时间花在 GitLab 首次启动
make verify    # 端到端安全检查（36 项）
make demo-mr   # 完整演示变更流程：bob 提 MR → alice 合并并 apply
make info      # 地址与账号
```

| 服务 | 地址 |
| --- | --- |
| GitLab | http://gitlab.127.0.0.1.nip.io:8929（root 密码在 `.secrets/gitlab-root-password`） |
| Vault UI | http://vault.127.0.0.1.nip.io:8200（Method 选 **OIDC**，Role 为 `gitlab`） |
| demo-app | http://localhost:8080 |

所有端口只绑定在 `127.0.0.1`。`*.127.0.0.1.nip.io` 在集群内部由 CoreDNS 改写到对应 Service，因此集群内外看到的 OIDC issuer 与 JWT audience 完全一致。

### 演示用户

| 用户 | GitLab 群组 | Vault 策略 | 能做什么 |
| --- | --- | --- | --- |
| alice | `acme/vault-admins`（Maintainer） | `vault-operator` | 只读查看配置、处置事故（撤销 lease、禁用 entity）、评审并 apply MR；**不能**读密钥值，也不能直接改配置 |
| bob | `acme/app-team` | `app-developer` | 管理 `kv/demo-app/*`，申请 `readonly` DB 账号；可提 MR，不能合并 |
| carol | `acme/dba` | `dba` | 申请 `readonly` 和 `dba-admin`（30 分钟 JIT）DB 账号 |
| eve | （无） | — | 被 Vault 拒绝（`bound_claims` 要求 `acme/*` 群组） |

密码在 `jq . .secrets/gitlab-users.json`。

## 常用操作

```bash
# 以 bob 身份登录 Vault（无浏览器的 OIDC 流程，见 scripts/oidc-login.sh）
eval "$(make -s login AS=bob)"
vault read database/creds/readonly          # 拿到一个临时 MySQL 账号
make db-users                               # 查看当前存在的 MySQL 账号

# 浏览器里登录：Vault UI → OIDC → Sign in with GitLab
# CLI：vault login -method=oidc role=gitlab （回调 http://localhost:8250/oidc/callback）
```

### 修改 Vault 配置（GitOps）

`acme/vault-config` 是唯一的变更入口，流程如下（`make demo-mr` 会自动跑完一遍）：

1. 任何团队成员建分支、改 Terraform、提 MR。
2. MR 流水线依次运行 `fmt`/`validate` → gitleaks → trivy → **只读** `terraform plan`（Vault 角色 `vault-config-plan`）。
3. `acme/vault-admins` 成员评审后合并。`main` 受保护：任何人都不能直接推送，只有 Maintainer 能合并。
4. `main` 流水线用写权限角色 `vault-config-apply` 再 plan 一次。这个角色绑定 `ref=main` 且要求 `ref_protected=true`。之后由 Maintainer 手动触发 **apply**。

> 仓库里的 `vault-config/` 只是**初始种子**，在 `make vault-bootstrap` 时推送到 GitLab。此后的唯一真源是 GitLab 上的 `acme/vault-config`。

### 两层配置

| 层 | 内容 | 谁能改 |
| --- | --- | --- |
| Layer 0 `bootstrap/vault` | audit 设备、各 auth 方法配置（GitLab IdP）、CI 自身的 JWT 角色和策略、MySQL 连接与 root 轮换 | 只能用 break-glass root token：`make break-glass && make vault-layer0 && make break-glass-end` |
| Layer 1 `vault-config` | 策略、群组映射、OIDC/k8s 角色、DB 角色 | MR + 流水线 |

这样即使某个 MR 被合并，也无法关闭审计，也无法扩大流水线自身的权限。

### 运维

```bash
make status            # Pod 状态 + Vault 封印状态
make unseal            # Vault Pod 重启后解封（Shamir 3 份，门限 2）
make break-glass       # 用解封密钥法定人数生成临时 root token（会被审计）
make break-glass-end   # 用完立即撤销
make verify-rotation   # 额外观察一次 demo-app 凭证轮换（约 6 分钟）
make lint              # terraform fmt/validate、kubeconform、shellcheck、gitleaks、trivy config
make scan              # demo-app 镜像漏洞扫描 + CycloneDX SBOM（reports/）
make down              # 删除集群（保留 .secrets/）
make clean             # 删除集群和全部生成的密钥/状态
```

## `make verify` 检查了什么

- **身份**：alice/bob/carol 的 OIDC 登录分别映射到正确的策略；eve 被拒绝。
- **最小权限**：alice 不能写策略、不能读密钥、不能关闭审计；bob 拿不到 `app-rw`/`dba-admin`；carol 读不了 KV。
- **动态凭证**：bob 的 readonly 账号能 `SELECT`、不能 `INSERT`；撤销 lease 后账号立即从 MySQL 消失；carol 的 `dba-admin` 有效期为 30 分钟。
- **应用**：两个 Pod 使用各自独立的 MySQL 账号；跨站 POST 被拒（CSRF）。
- **凭证卫生**：初始 root token 已撤销；MySQL 引导密码 Secret 已删除；MySQL root 不能经网络登录。
- **网络**：其他命名空间访问 MySQL 被拦截（同时用 Vault 做对照，证明探测 Pod 本身是正常的）。
- **审计**：审计日志记录了 GitLab 用户名和 CI `pipeline_id`，且不含明文 DB 密码（HMAC）。
- **GitOps**：`main` 禁止直接推送，并且有成功的 plan。

## DevSecOps 实践对照

| 实践 | 本仓库的做法 |
| --- | --- |
| 集中身份、无共享账号 | GitLab OIDC + 外部群组，Vault 中无 userpass；root token 用完即撤销 |
| 最小权限 / JIT | 按群组划分策略；DB 账号短期有效、限制连接数；`dba-admin` 30 分钟 |
| 职责分离 | 提 MR 的人不能合并；只有受保护的 `main` 能拿到写权限 Vault 角色；apply 需要 Maintainer 手动触发 |
| 无静态凭证 | CI 用 `id_tokens`；应用用 aud 绑定的 10 分钟投射 SA token；MySQL `vault` 账号的密码已被 Vault 轮换，没有人知道 |
| 秘密不落地 | Terraform write-only 参数 + ephemeral 变量（state 中不含 client secret 和 DB 密码）；Agent 写 tmpfs；脚本通过 stdin/fd 传递凭证，不放进 argv |
| 左移扫描 | pre-commit（gitleaks、terraform fmt、kubeconform、shellcheck）；CI 中 gitleaks + trivy config；镜像 Trivy 扫描 + SBOM |
| 加固运行时 | Pod Security `restricted`（GitLab 为 `baseline`）、只读根文件系统、distroless nonroot、NetworkPolicy 默认拒绝 |
| 可审计 | Vault 审计日志输出到 stdout，带 GitLab 用户名和流水线元数据；所有变更都对应一个 MR |
| 应急 | 法定人数 break-glass，有对应的清理步骤 |

已接受的例外记录在 `.trivyignore.yaml`（每条都有原因和到期日）。

## 仓库结构

```
kind/            kind 集群配置（端口仅绑 127.0.0.1）
k8s/             命名空间（PSA）、GitLab、MySQL、demo-app 清单
helm/            Vault、GitLab Runner 的 values
bootstrap/gitlab Terraform：GitLab 实例设置、群组/用户、OIDC 应用、vault-config 项目、Runner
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

## 故障排查

- **在 kind 节点里拉镜像卡住**：`make cluster && make preload`，先在宿主机拉取再 `kind load`。
- **Vault Pod 重启后处于 sealed 状态**：`make unseal`。
- **OrbStack 的 docker socket 不存在**：`orb start`。
- **CI 的 plan 报 403**：通常是 Layer 0 的 CI 策略需要更新：`make break-glass && make vault-layer0 && make break-glass-end`。
