# Vault × GitLab OIDC × MySQL 动态凭据 — kind 本地环境设计文档

> 归档自 Claude Docs（https://claude.ai/artifact/9b1s8miHJ1RyfnakwcfNrM），2026-12-03 导出。线上版本可能继续更新，本文件是提交时的快照。
>
> 例外：导出后在本地直接修改了以下内容，尚未合回线上：「统一授权组树」相关内容（目标、DevSecOps 原则表、身份与权限模型、团队协作日常流程、实施中的关键调整第 3 行、威胁模型与安全加固、验证方案末尾）；分支 `feat/gitlab-hardening` 新增的「GitLab 权限分级」「Jenkins 接入（设计）」「身份提供方演进」「业界参考」四节，以及总体架构、部署与引导流程、迁移步骤、关键调整（后 4 行）、加固表、验证方案的更新。下次导出前，先把这些修改合回线上版本。

## 背景与目标

在一台笔记本上用 kind 搭出一个可复现的环境：团队成员用 GitLab 账号登录 Vault，按 GitLab 组获得不同权限；应用不再持有固定的 MySQL 密码，而是由 Vault 按需签发、到期自动吊销。

**目标**

1. **统一身份**：Vault 不再分发 root token 或本地用户名密码，所有人通过 GitLab OIDC 登录；GitLab 专用授权组 `access/vault/*` 的成员关系即 Vault 权限（与 Argo CD 共用同一棵授权组树），入职/离职只改 GitLab。
2. **协作维护**：按职责拆成三类角色（Vault 管理员、DBA、应用开发），Vault 配置以 Terraform 形式放在 GitLab 项目 `acme/vault-config`（本仓库只存种子），该项目的成员都能提 MR，vault-admins（另被授予该项目的 Maintainer）评审合并后由流水线以短期 JWT 身份 apply；人员的 OIDC token 对配置只读，审计日志记录到个人和 pipeline_id。
3. **动态数据库凭据**：示例应用每次拿到的 MySQL 账号都是 Vault 临时创建的，带 TTL；到期 Vault 执行 `DROP USER`，泄露窗口以分钟计。
4. **一键复现**：`make up` 从零拉起全部组件，`make down` 清理。

**非目标**：不做生产级高可用（单副本 Vault、单实例 MySQL）、不启用 TLS、不接入外部 KMS。这些差距在「安全考量与生产化差距」一节列出。

## DevSecOps 原则与落地

核心取舍：人员对 Vault 配置只读，所有写操作经 MR 评审后由流水线以短期 JWT 身份执行；Vault 签发的凭据都有 TTL，引导完成后 Vault 不保留常驻 root token（应急靠法定人数 break-glass）；各存储的应急管理员密码和 GitLab root 密码长期存在，只能从本机登录或只存在 `.secrets/`。

| 实践 | 本 demo 的落地 |
| --- | --- |
| 身份集中 / SSO | 人员一律经 GitLab OIDC 登录 Vault；GitLab 授权组（`access/vault/*`，与代码协作组分开）即权限，移出组或封禁账号即失去访问；GitLab 对所有人（含管理员）强制两步验证、无宽限期，管理操作需在 Admin Mode 下重新认证 |
| 最小权限 / 职责分离 | 3 个人员角色、2 个 CI 角色、2 个工作负载角色（demo-app、Kafka broker），各自独立 policy；人员不能直接改策略和认证配置 |
| 短期凭据 | MySQL 动态账号 TTL 1 分钟（最长 5 分钟）；人员 token 1h；CI token 15 分钟；Pod SA token 10 分钟且绑定 audience `vault` |
| CI 无静态密钥 | GitLab CI `id_tokens` 签发 JWT，Vault JWT 角色绑定 `project_path` + 受保护分支 `main`；MR 流水线只拿只读角色 |
| 配置即代码 + 评审 | Vault 配置是 Terraform，托管在 GitLab 项目 `acme/vault-config`；`main` 受保护只能 MR 合并；state 存 GitLab 托管的 Terraform state（带锁） |
| 秘密不进 Git / State | 引导用的 OIDC client secret、MySQL 初始密码走 Terraform write-only 参数 + ephemeral 变量；KV 秘密值不归 Terraform 管 |
| 安全左移 | 流水线：fmt/validate → gitleaks → trivy config → plan → 计划策略检查（conftest）；本地 `make lint` / `make scan`（kubeconform、gitleaks、trivy 镜像扫描 + SBOM） |
| 根凭据最小化 | Vault root token 引导后立即吊销，应急时用 Shamir 2/3 法定人数 `generate-root`；MySQL `vault` 账号在 `rotate-root` 后无人知道密码；MySQL root 仅限 localhost |
| 运行时加固 | Pod Security Admission（应用与 MySQL 为 `restricted`）、非 root、只读根文件系统、distroless 镜像、数据存储和 demo-app 的 NetworkPolicy 白名单（Vault、GitLab、Runner 命名空间未加限制） |
| 可审计 | Vault audit device 输出到 stdout，日志带 GitLab 用户名或 CI pipeline 元数据；MySQL 动态用户名含角色与调用方前缀 |
| 供应链 | 镜像、Helm chart、provider 全部固定版本，提交 `.terraform.lock.hcl` |

## 总体架构

单节点 kind 集群里跑 10 个命名空间（MySQL 基础部分 6 个：gitlab、gitlab-runner、gitlab-runner-protected、vault、mysql、demo-app；扩展组件另加 redis、couchbase、clickhouse、kafka）；宿主机只通过 3 个绑定在 127.0.0.1 的端口访问，GitLab 与 Vault 在集群内外使用同一个 URL，保证 OIDC issuer 一致。

| 组件 | 命名空间 | 部署方式 | 宿主机地址 | PSA 级别 |
| --- | --- | --- | --- | --- |
| GitLab CE 19.6.2 | `gitlab` | Omnibus 镜像单 Pod StatefulSet（关闭 Prometheus、Registry、KAS 以节省内存） | http://gitlab.127.0.0.1.nip.io:8929 | baseline |
| GitLab Runner 19.6.1 ×2 | `gitlab-runner`（分支与 MR）、`gitlab-runner-protected`（只接受保护分支） | 官方 Helm chart 装两个 release，Kubernetes executor，作业 Pod 在各自的命名空间 | — | baseline |
| Vault 2.2.2 | `vault` | 官方 Helm chart 0.35.0，Raft 集成存储，Agent Injector | http://vault.127.0.0.1.nip.io:8200 | restricted |
| MySQL 8.4.13 | `mysql` | StatefulSet + PVC，root 仅限 localhost | — | restricted |
| demo-app（Go） | `demo-app` | Deployment ×2，Vault Agent sidecar | http://localhost:8080 | restricted |

**为什么 GitLab 用 Omnibus 而不是 GitLab Helm chart**：官方 chart 拆成十多个组件，在笔记本上需要 8 GB 以上内存；Omnibus 单容器约 3–4 GB，足以提供 OIDC、Git、CI 和 Terraform state。生产环境应换回 chart 或独立部署。

**DNS 与端口**：

- 宿主机：`*.127.0.0.1.nip.io` 由公共 DNS 解析到 127.0.0.1，经 kind `extraPortMappings`（8929→30929、8200→30820、8080→30080）进入 NodePort。nip.io 不可用时在 `/etc/hosts` 加三行即可（gitlab、vault、kafka；kafka 供宿主机上的 Terraform 经 port-forward 连 Kafka）。
- 集群内：CoreDNS `rewrite` 把 `gitlab.127.0.0.1.nip.io` 改写到 `gitlab.gitlab.svc`，把 `vault.127.0.0.1.nip.io` 改写到 `vault.vault.svc`，把 `kafka.127.0.0.1.nip.io` 改写到 `kafka.kafka.svc`；Service 端口与宿主机端口相同，所以同一个 URL 两边都通。
- 这样 Vault 拉取 OIDC discovery、Runner 克隆代码、CI 任务访问 Vault 都用对外的规范地址，JWT 的 `iss` 与 `aud` 无需区分内外。

**所有身份都来自 GitLab，所有数据库账号都由 Vault 临时签发**（架构 · MySQL 基础部分，两个 Runner 命名空间画成一个节点，7 条调用关系；扩展组件见后文）

```mermaid
flowchart TB
  host["宿主机（端口只绑 127.0.0.1）<br/>浏览器 · vault CLI · kubectl"]
  subgraph kind["kind 集群 · CoreDNS 把 *.127.0.0.1.nip.io 改写到集群内 Service，内外同一 URL"]
    gitlab["<b>GitLab CE 19.6</b><br/>ns gitlab · :8929<br/>OIDC 提供方 · Git 仓库<br/>CI · Terraform state"]
    vault["<b>Vault 2.2</b><br/>ns vault · :8200<br/>OIDC / JWT / K8s 认证<br/>database 引擎 · 审计日志"]
    app["<b>demo-app ×2</b><br/>ns demo-app · :8080<br/>Go 应用 + Vault Agent<br/>tmpfs 中的 db.json"]
    runner["<b>GitLab Runner ×2</b><br/>ns gitlab-runner · gitlab-runner-protected<br/>作业 Pod 运行 terraform"]
    mysql["<b>MySQL 8.4</b><br/>ns mysql · :3306<br/>root 仅限 localhost"]
  end
  host -->|"① :8929"| gitlab
  host -->|"① :8200"| vault
  host -->|":8080"| app
  vault -->|"②"| gitlab
  runner -->|"③"| gitlab
  runner -->|"④"| vault
  app -->|"⑤"| vault
  vault -->|"⑥"| mysql
  app -->|"⑦"| mysql
```

1. 宿主机 → GitLab / Vault：人员经 GitLab OIDC 登录 Vault（UI 或 vault login）
2. Vault → GitLab：OIDC discovery、换 ID token、userinfo 取 groups；用 JWKS 校验 CI JWT
3. Runner 作业 → GitLab：克隆 acme/vault-config，读写 GitLab 托管的 Terraform state
4. Runner 作业 → Vault：用 id_token 登录 auth/gitlab-ci，MR 只读 plan，main 才能 apply；两个 CI 角色只接受 Pod 网段的来源地址
5. Vault Agent → Vault：K8s auth（audience=vault），读取 database/creds/app-rw
6. Vault → MySQL：签发时 CREATE USER，租约到期或吊销时 DROP USER
7. demo-app → MySQL：用临时账号读写 demo 库，凭据文件变化即换连接池

> 此图为基础架构；Redis、Couchbase、ClickHouse、Kafka 见「扩展组件」一节。

Vault 是唯一的信任中枢：人员和流水线的身份来自 GitLab，应用的身份来自 Kubernetes，数据库账号全部由 Vault 现签现删。

## 身份与权限模型

GitLab 专用授权组树 `access/` 是唯一的授权来源（见下文「统一授权组树」）：Vault 只认 `access/vault/` 下的叶子组，用 external group + group alias 把 OIDC `groups` claim 映射到 policy，人员登录角色本身只带 `default`。

| GitLab 授权组 | 示例成员 | Vault 群组 → policy | 能做什么 | 不能做什么 |
| --- | --- | --- | --- | --- |
| `access/vault/admins` | alice | `vault-admins` → `vault-operator` | 读取全部配置、查看/吊销租约（应急）、拍 Raft 快照；另被单独授予 `acme/vault-config` 的 Maintainer，负责合并 MR | 直接改 policy / auth / 引擎；读 KV 秘密值；签发应用 DB 凭据；往授权组加人 |
| `access/vault/dba` | carol | `dba` → `dba` | 签发 `dba-admin`（30 分钟）与 `readonly` DB 凭据；查看 DB 角色与连接配置；提 MR 改角色 | 签发 `app-rw`；合并 MR |
| `access/vault/app-team` | bob | `app-team` → `app-developer` | 读写 `kv/demo-app/*` 静态配置；签发 `readonly` DB 凭据；提 MR | 签发 `app-rw` / `dba-admin`；合并 MR |

下文的 vault-admins、dba、app-team 指上表的 Vault 群组。授权组成员一律是 Guest；能否提 MR、能否合并由 `acme/vault-config` 的项目角色决定，两者分开授予。

机器身份与人员分开：

| 调用方 | 认证方式 | 绑定条件 | policy | token TTL |
| --- | --- | --- | --- | --- |
| MR / 分支流水线 | JWT `auth/gitlab-ci`，角色 `vault-config-plan` | `project_path=acme/vault-config`，`aud` = Vault URL | `vault-config-plan`（只读配置） | 10 分钟 |
| main 分支流水线 | JWT `auth/gitlab-ci`，角色 `vault-config-apply` | 上述 + `ref=main`、`ref_protected=true` | `vault-config-apply`（只授予 Layer 1 管理的路径，不授予 KV 数据与 DB 凭据；但能写其他策略，见「威胁模型与安全加固」） | 15 分钟 |
| demo-app Pod | Kubernetes auth，角色 `demo-app` | SA `demo-app` + 命名空间 `demo-app` + audience `vault` | `demo-app`（`app-rw` 凭据 + 应用 KV） | 1h |

**人员登录流程**（Vault UI 或 `vault login -method=oidc`）：

1. Vault 生成带 state/nonce 的授权 URL，浏览器跳到 GitLab `/oauth/authorize`（scope `openid profile email`，应用标记为 trusted，不弹同意页）。
2. 用户在 GitLab 用密码 + TOTP 验证码登录后带 code 回调 Vault；Vault 用 client secret 换 ID token，并调 userinfo 拿到 `groups`。
3. Vault 校验 `bound_claims`：`groups` 必须匹配 `access/vault/*`。不在任何 Vault 授权组的人登录即失败，包括只在 `acme` 下协作写代码的人和只有 Argo CD 权限的人。
4. 以 `sub`（不可变的 GitLab 用户 ID）为实体别名，`preferred_username`/`email` 写入元数据供审计；按 `groups` 匹配 external group，叠加 policy。
5. 发放 token：TTL 1h，最长 8h；离开组后旧 token 仍可续期到 8h（续期不重新检查群组），紧急时由 operator 按实体吊销。

**统一授权组树**（与 Argo CD 共用；2026-12-03 定并在本分支实施）

Vault 和 Argo CD（argocd-oidc-gitlab 仓库，ADR-0002）共用一棵 GitLab 授权组树。两者读的是同一份 userinfo `groups`：完整路径，含从上级组继承来的成员资格。区别只在于各自放行哪棵子树、把路径映射成什么权限。

```text
access/                    私有顶级组；Owner 只有被封禁的专用账号 access-owner；只有 Owner 能建、改名、迁移子组
├── vault/                 Vault：bound_claims = access/vault/*
│   ├── admins             → Vault 群组 vault-admins（vault-operator）
│   ├── dba                → dba
│   └── app-team           → app-team（app-developer）
└── argocd/                Argo CD：Dex 白名单只列这里的叶子组
    ├── platform/{admins,sre,devops,auditors}
    └── projects/<项目>/{owners,viewers}
acme/                      代码与 MR 协作（vault-config 等项目），不作为任何工具的授权依据
```

原来的 `acme/<团队>` 模型有三个问题：

1. 授权组兼作合并权限的来源。`acme/vault-admins` 共享给 vault-config 时，有效权限取两者中较低的一个，成员只好设为 Maintainer（见「实施中的关键调整」）。而 Maintainer 能往这个组里加人：有合并权限的人或他们泄漏的 PAT，能把任何人提成 Vault 管理员，只能靠 `bootstrap/gitlab` 的 plan 事后发现。
2. `bound_claims = acme/*` 放行所有 acme 子组。以后为代码协作新建的子组，成员也能登录 Vault（只拿到 `default`）。
3. 上层组的成员会继承到全部子组。2026-12-03 用 API 核对：root 是 `acme` 的 Owner，因此也是 `acme/vault-admins` 的成员，另两个子组按同一规则也是。按继承规则，root 能以三个策略登录 Vault（未实测登录）。

| 规则 | 原因 |
| --- | --- |
| 每个工具只放行自己的子树：Vault 用 `bound_claims = access/vault/*`，Argo CD 用 Dex 白名单 | 有 Argo CD 权限的人登录不了 Vault，反之亦然 |
| 一个组只在一个工具里有含义。一人要多个工具的权限就进多个叶子组，组合写在 Terraform 的人员清单里；不建跨工具共用的岗位组 | 接入新工具时，岗位组会把新工具的权限悄悄发给所有现有成员 |
| 人只加在叶子组，角色 Guest | `groups` claim 不区分成员角色，Guest 也会出现在里面；Guest 是最低的角色，不能管理成员，授权组里没人能给别人加权限 |
| `access`、`access/vault` 没有可登录的直接成员；Owner 只有被封禁的专用账号 | 上层组的成员（包括 Owner）会出现在下面所有叶子组的 `groups` 里 |
| vault-config 的合并权限直接授予项目成员，不再把授权组共享给项目 | 合并权限和 Vault 权限脱钩 |
| 授权组不改名、不迁移、不删除；只有实例管理员能建顶级组（实例设置 `can_create_group = false`） | Vault 的群组别名和 Argo CD 的 RBAC 都按路径字符串匹配；改名后两边映射同时失效，而且不报错。`access` 一旦被删或改名，能建顶级组的人就能重建同名组、自己当 Owner，再把自己加进 `access/vault/admins` |

**专用 Owner**：GitLab 要求顶级组有 Owner，通过 API 建组的 root 会自动成为 Owner。`bootstrap/gitlab` 建一个专用账号 `access-owner`：随机密码（`force_random_password`，没人知道），状态为 blocked（不能网页登录、令牌不可用、走不了 OIDC），作为 `access` 唯一的 Owner；`gitlab-bootstrap.sh` 随后把 root 移出 `access`，并检查 Owner 只有它一个。成员由 `bootstrap/gitlab` 以实例管理员身份（Admin Mode）管理，管理员不需要是组成员。最初设计用 Owner 级的组访问令牌，实测不行：GitLab 计算"最后一个 Owner"时不算机器人用户，移出 root 返回 403；被封禁的普通用户则算 Owner（2026-12-03 在 19.6.2 CE 上实测）。这个账号永远不能解封：谁以它登录，谁就拿到全部授权组；`make verify` 检查它仍是 blocked。生产上 Premium 可以改用 service account；成员变更来自一个单独项目（如 `access-config`）的 MR 流水线，它的 Maintainer 与 vault-config 的不是同一拨人；接入企业 IdP 后改由 IdP 管理（见「身份提供方演进」）。

**间接权限**：一个组只在一个工具里有含义，但权限会经 Kubernetes 和流水线传到 Vault。评审授权组时按下表看有效权限，而不只看直接映射：

| 组或角色 | 直接权限 | 经由其他工具拿到的 Vault 权限 | 约束 |
| --- | --- | --- | --- |
| `access/vault/admins` + vault-config Maintainer | `vault-operator`；合并并 apply | apply 能写策略并绑定身份，间接等同 root | 签名 apply（待设计），见「威胁模型与安全加固」 |
| vault-config Developer（bob、carol） | 提 MR | MR 里的代码能把 plan 作业的 CI JWT 发出去，换到只读的 plan 角色 | 只读；`token_bound_cidrs` 限定 runner 网段 |
| `access/argocd/projects/<p>/owners` | 同步项目 p 的应用 | 能在 p 的命名空间起 Pod，用那里的 SA 做 Kubernetes 登录，拿到对应的 Vault 角色（如 demo-app 的 `app-rw`） | AppProject 的 destinations 只含 p 的命名空间，不能含 `vault`、`gitlab-runner*` 和各数据存储的命名空间 |
| `access/argocd/platform/admins` | 管理所有应用和集群资源 | 任何 SA 的 Vault 角色 | 人数最少，按核心人员保护（见「GitLab 权限分级」） |
| `access/jenkins/admins`（设计） | Jenkins 管理员 | `auth/jenkins` 下全部角色：controller 持有签发 ID token 的私钥 | Jenkins 角色只给应用级只读，见「Jenkins 接入（设计）」 |

**与 Argo CD ADR-0002 的冲突**（Argo CD 侧另行修改）：argocd-oidc-gitlab 的 ADR-0002 仍是独立顶级组 `argocd-access`，Owner 为 1–2 名平台管理员并接受"Owner 继承全部角色"，还允许项目负责人管理自己项目的 viewers。共用 `access/` 后：

1. 人类 Owner 会继承 `access/vault/admins`，等于自动成为 Vault 管理员，与"Owner 只有被封禁的专用账号"冲突。Argo CD 侧要改用同一条规则。
2. 委派 viewers 管理需要 Maintainer，和"一律 Guest"冲突。可以作为例外保留，但只限 `access/argocd/projects/*/viewers` 这类叶子组：`subgroup_creation_level = owner`，Maintainer 只能管这一个组，管不到兄弟组和上层组。例外要写进上面的规则表。

建议 Argo CD 仓库出一份新 ADR 取代 0002。

**迁移步骤**（代码只保留最终状态，没有迁移开关；`make up` 新建的环境直接是最终状态。Argo CD 侧在自己的仓库里把 `argocd-access/` 改成 `access/argocd/`）

生产环境按"先建新、后删旧"分三步，每一步之后人员都能登录：

1. GitLab 只做新增：建 `access/` 树、叶子组的 Guest 成员、`access-owner`、vault-config 的项目成员、代码协作组 `acme/developers`。旧的 `acme/<团队>` 组和两个组共享先保留（一次性变更，不进代码）。
2. vault-config 提 MR：群组别名改为 `access/vault/*` 路径，`bound_claims` 改为 `access/vault/*`，Vault 群组名和策略不变。加 `moved` 块把 `team["acme/<x>"]` 移到 `team["access/vault/<x>"]`，Vault 群组保留、别名原地改名，已签发的人员 token 不受影响（建议做法，未实测）。
3. 删除旧组和组共享，把 root 移出 `access`，再跑 `make gitlab-creds` 和 `make verify`。

演示环境 2026-12-03 一次迁完，实际顺序：

1. `make break-glass` → `make vault-layer0` → `make break-glass-end`：两个 CI 角色加 `token_bound_cidrs`（只改这 2 个资源）。
2. 只应用新的命名空间 `gitlab-runner-protected` 和 Kafka 的 NetworkPolicy。没有整份应用 `kafka.yaml`：运行中的 Kafka StatefulSet 和仓库有一处既有漂移（缺 `agent-inject-perms-broker.pem` 注解），整份应用会重启 Kafka。
3. `make gitlab-bootstrap`：14 增 2 改 9 删。移出 root 时遇到上面"专用 Owner"里的 403，改成封禁账号后重跑。从这一步到第 5 步 apply 完成，人员都登录不了 Vault；演示中约半小时，大部分时间花在排查这个问题上。
4. `make runner`：装上受保护 Runner。
5. `make mr-sync`：bob 提 MR，plan 为 6 增 2 改 6 删，策略检查通过；alice 合并，main 的作业全部跑在受保护 Runner 上，apply 成功。因为 `for_each` 的键变了，三个 Vault 群组是删掉重建的。按 Vault 的规则，迁移前签发的人员 token 在重新登录或续期之前没有团队策略（推断，未实测）。生产上用第 2 步的 `moved` 块避免。
6. `make verify`：全部通过。

## MySQL 动态凭据

Vault database secrets engine 挂在 `database/`，用专用的 `vault` 账号连接 MySQL；每次读 `database/creds/<role>` 都会 `CREATE USER` 一个新账号，租约到期或被吊销时 `DROP USER`。

| 角色 | 授权 | 默认 / 最大 TTL | 谁可以签发 |
| --- | --- | --- | --- |
| `app-rw` | `SELECT, INSERT, UPDATE, DELETE ON demo.*` | 1 分钟 / 5 分钟（演示值，生产建议 1h / 24h） | demo-app Pod |
| `readonly` | `SELECT ON demo.*` | 1h / 4h | app-team、dba |
| `dba-admin` | `ALL PRIVILEGES ON demo.*` | 30 分钟 / 2h | dba |

**管理账号与根凭据轮换**

- MySQL 初始化脚本创建 `vault@'%'`：`CREATE USER ON *.*` + `ALL ON demo.* WITH GRANT OPTION`，只够管理 demo 库的账号，碰不到其他库。
- 初始密码随机生成，经 ephemeral 变量 + `password_wo` 写入 Vault，不落 Terraform state；紧接着 Terraform 执行 `database/rotate-root/mysql`，此后只有 Vault 知道该密码，引导用的 K8s Secret 随即删除。
- MySQL `root` 只允许 `localhost` 登录（`MYSQL_ROOT_HOST=localhost`），只能 `kubectl exec` 进 Pod 使用，属于应急通道。
- 表结构由 DBA 拥有的初始化脚本创建，应用账号没有 DDL 权限。

**吊销语义**

- 用户名模板保留 Vault 默认值 `v-<display_name>-<role>-<random>-<ts>`（截断到 32 字符），在 `processlist` 里能看出是谁、哪个角色。
- 租约到期 → `DROP USER IF EXISTS`（账号被手工删除也不会卡住撤销）。MySQL 不会踢掉已建立的会话，所以应用必须给连接设置最大存活时间（见下一节）。
- 泄露应急：operator 执行 `vault lease revoke -prefix database/creds/app-rw`，一次性删掉该角色全部账号，Agent 会自动重新申请。

## 示例 Web 应用

demo-app 是一个 Go 写的留言板，不认识 Vault：它只读 Vault Agent 渲染在内存卷里的 JSON 文件（MySQL 部分是 `db.json` 和 `config.json`，扩展组件见后文），文件变化就换连接池。两个副本各自拿到不同的 MySQL 账号。

**凭据投递**

- Pod 使用 SA `demo-app`，`automountServiceAccountToken: false`；另挂一个 projected SA token（audience `vault`，10 分钟过期），只给 Vault Agent 用，应用容器拿不到访问 K8s API 的 token。
- Agent Injector 注解为每个数据源声明一个模板（共 6 个，扩展组件见后文），MySQL 部分是两个：`/vault/secrets/db.json`（`database/creds/app-rw`）与 `/vault/secrets/config.json`（`kv/demo-app/config`，30 秒重渲染一次）。文件在 tmpfs 里，不写磁盘、不进 etcd。
- Agent 自动续租；租约到 max TTL 前重新申请并重写文件。

**应用侧处理轮换**

1. 每次请求前 `stat` 凭据文件，mtime 变了就用新账号建新连接池、关闭旧池。
2. `SetConnMaxLifetime(30s)`：旧账号被 `DROP USER` 后，已有连接最多 30 秒后也会被回收。
3. 页面展示 `CURRENT_USER()`、租约 ID、凭据签发时间和 KV 里的 banner，用来观察轮换。

**应用加固**

- 镜像：多阶段构建，`CGO_ENABLED=0 -trimpath`，运行于 `distroless/static:nonroot`，无 shell。
- Pod：`runAsNonRoot`、`readOnlyRootFilesystem`、drop ALL capabilities、`seccompProfile: RuntimeDefault`、资源限制。
- 代码：参数化 SQL、`html/template` 自动转义、POST 校验 Origin、输入长度限制、CSP 等安全响应头、日志不打印密码。
- 网络：NetworkPolicy 只放行 DNS、Vault 8200、MySQL 3306 的出向流量（扩展组件另放行 Redis 6379、Couchbase 8091/11210、ClickHouse 9000、Kafka 9093）；MySQL 只接受 `demo-app` 与 `vault` 命名空间的入向连接。

## 扩展组件：Redis、Couchbase、ClickHouse、Kafka

按[动态凭据方案](https://claude.ai/artifact/Pz6TsCr2x6PT4VH19V9RbF)的推荐，把四个组件接入 demo。每个组件沿用 MySQL 的做法：

- 跑在自己的命名空间，Pod Security `restricted`，NetworkPolicy 默认拒绝入向流量，只放行 Vault 和 demo-app。Kafka 例外：放行 demo-app 和 gitlab-runner 命名空间（CI 里的 Kafka provider），Vault 不连 Kafka。
- Vault 持有唯一的管理账号：引导密码只用一次，Layer 0 里立刻 rotate-root，引导用的 Secret 随后删除。
- 连接和信任锚（连接配置、插件注册、CA、broker 身份）放 Layer 0；角色、策略、Kafka ACL 放 Layer 1，走 MR。
- demo-app 每个 Pod 通过 Vault Agent sidecar 拿到各组件独立的短期凭据，凭据文件一变就重建客户端。

| 组件 | 部署 | Vault 机制 | demo-app 凭据 | 人员凭据 |
| --- | --- | --- | --- | --- |
| Redis 7.4 | 单实例 | 内置 redis 插件，动态 ACL 用户 | `cache-rw`：只能访问 `demo:*`，不含 `@dangerous` | `cache-ro`（app-team、dba） |
| Couchbase CE 8.0 | 单节点，bucket `demo` | 内置 couchbase 插件，动态 RBAC 用户 | `couchbase-app`：`bucket_full_access[demo]`（社区版最细的粒度） | 无（社区版角色太粗） |
| ClickHouse 26.3 LTS | 单节点 | 社区插件（ContentSquare），固定版本、升级依赖后可复现构建、扫描、按 sha256 注册；动态 SQL 用户 + `VALID UNTIL` | `clickhouse-app`：授予 DBA 预建的角色 `app_rw` | `analytics-ro`（app-team、dba） |
| Kafka 4.4 | 单节点 KRaft，只开 mTLS | Vault PKI 签客户端证书；ACL 和 topic 用 Terraform 管 | `pki-kafka/issue/demo-app`：CN=demo-app，10 分钟证书 | 无 |

**Redis**

- `default` 用户关闭。`vault` 用户只有 `ACL SETUSER/DELUSER/GETUSER` 和连接类命令。它能给别人授权，本质上仍是管理员，只是不能直接读写数据。
- 插件不执行 `ACL SAVE`。Redis 重启不仅会丢掉动态用户，还会丢掉 rotate-root 之后的 `vault` 密码，Vault 从此连不上。所以 Pod 里加一个 `acl-saver` sidecar，每 5 秒用一个只有 `ACL SAVE` 权限的账号把 ACL 写回 PVC 上的 aclfile。这是给插件缺口打的补丁，最后几秒内的变更仍可能丢失，记为已知风险。
- 键空间按前缀隔离，应用只能访问 `demo:*`。

**Couchbase**

- 社区版只有 `admin`、`ro_admin`、`bucket_full_access` 三个角色，最多 20 个用户。Vault 用专用的 `vault` 用户（`admin` 角色）连接；内置的 `Administrator` 只用于 break-glass，密码只存在 `.secrets/`。
- 动态用户在全集群生效。删除用户不会断开已有 KV 连接，但之后的操作会被拒。SDK 的 `SetAuthenticator` 不影响已有连接，所以 demo-app 在凭据变化时重建 `Cluster` 对象。
- 生产应使用企业版：角色细化到 scope/collection（`data_reader`、`data_writer`），并启用 TLS（`couchbases://`）。

**ClickHouse**

- 插件供应链：上游依赖有已知 CVE（含 grpc CRITICAL），所以 `plugins/Dockerfile` 用 `go mod download` 取固定版本的源码，升级 go.mod/go.sum 后交叉编译（固定工具链、`-trimpath`、无 cgo，结果可复现）。每个架构的 sha256 写在 `plugins/SHA256SUMS`，`plugins.sh` 校验镜像里的二进制、过 Trivy 并生成 SBOM 后才 `kind load`。Vault Pod 用 init 容器把二进制复制到 `plugin_directory`，Layer 0 用 `vault_plugin` 按同一个 sha256 注册，连接固定 `plugin_version`。Vault 本身仍用官方镜像。
- 审计发现：插件的 `UpdateUser` 不更新过期时间，续租不会延长 `VALID UNTIL`。所以 ClickHouse 角色设 `default_ttl` = `max_ttl`（不续租，到期前 Agent 重新申请）。`VALID UNTIL` 只作为 Vault 撤销失败时的兜底。
- 权限模型：DBA 用 init 脚本建表，并建角色 `app_rw`、`analyst_ro`。`vault` 用户只有 `CREATE/ALTER/DROP USER` 权限和这两个角色的 ADMIN OPTION，动态用户只被授予角色，不直接拿表权限。`default` 用户只允许从 localhost 登录。

**Kafka**

- 信任锚放 Layer 0：`pki-kafka` 挂载点和内部根 CA（私钥不出 Vault；生产应是离线根 CA 下的中间 CA）、broker 的证书角色和 Kubernetes 身份、CI 用的 `kafka-acl-admin` / `kafka-acl-viewer` 证书角色。
- 客户端证书角色和 ACL 放 Layer 1，在同一个 MR 里评审「谁能拿到 CN=X 的证书」和「X 能做什么」。CI 用 Terraform 的 ephemeral `vault_generic_endpoint` 当场签发证书，直接交给 Kafka provider，私钥不落盘、不进 state。MR 流水线用 viewer 证书（只能 Describe），main 上的 apply 用 admin 证书。
- broker：`ssl.client.auth=required`；`ssl.principal.mapping.rules` 把 CN 映射成 principal；StandardAuthorizer，`allow.everyone.if.no.acl.found=false`；super.users 只有 broker 自己和 `kafka-acl-admin`。controller 监听同样走 mTLS，只绑 localhost。
- 地址统一为 `kafka.127.0.0.1.nip.io:9093`：集群内由 CoreDNS 改写到 Service，宿主机上的 Terraform（首次引导、break-glass）经 port-forward 访问。
- 证书轮换：demo-app 证书 10 分钟（生产 24 小时），由 Agent 自动续签。Go 客户端（franz-go）在每次 TLS 握手时读取最新证书，新连接自动用新证书，这正是方案文档里待 PoC 的一项。broker 证书 30 天，只在 Pod 启动时签发，轮换靠重启（生产改为动态更新 keystore）。
- 吊销：Kafka 不支持 CRL，客户端证书设 `no_store`，靠短 TTL；紧急停用就删 ACL。

**demo-app**

- 每个组件一个凭据文件（`redis.json`、`couchbase.json`、`clickhouse.json`、`kafka.json`），沿用 `db.json` 的做法：文件变了就新建客户端，旧客户端延迟关闭。
- 页面上每个组件一张卡片，显示当前账号或证书、lease，以及一次真实读写：Redis 计数器、Couchbase 文档计数、ClickHouse 写入访问事件并聚合、Kafka 生产并消费留言事件。
- 某个组件不可用只影响它自己的卡片，就绪探针仍只看 MySQL。
- Kafka 消费不用 consumer group，直接按分区读最近 5 条，所以 demo-app 只有 `demo.` 前缀 topic 的 Describe/Read/Write ACL。Kafka 客户端不随证书重建：`GetClientCertificate` 在每次 TLS 握手时读取最新证书，空闲连接 1 分钟后关闭，新连接自然换上新证书。

**引导顺序与上线**

- `make up`：… → mysql → redis → couchbase → clickhouse → vault（先构建插件镜像）→ vault-bootstrap（Layer 0 → 部署 Kafka → Layer 1）→ app。内存需求增加约 2.5 GB，建议给 Docker 分配 12 GB。
- 已经在运行的环境：部署 Redis、Couchbase、ClickHouse，`make vault`（加插件 init 容器）→ `make break-glass` 后应用 Layer 0 → `make break-glass-end` → `make kafka`（broker 证书要等 Layer 0）→ bob 提 MR 同步 Layer 1，alice 合并并 apply → 更新 demo-app。

**新增验证项**

- Redis：两个 Pod 各有独立的 ACL 用户；`cache-ro` 能读不能写；撤销后用户消失；`default` 用户已禁用；引导 Secret 已删除。
- Couchbase：两个 Pod 各有独立用户；撤销后用户消失。
- ClickHouse：插件按 sha256 注册；动态用户带 `VALID UNTIL`；`analytics-ro` 能 SELECT、不能 INSERT；撤销后用户被删除。
- Kafka：demo-app 证书 CN=demo-app、有效期 10 分钟；bob 签不了 demo-app 证书；自签证书（不受信任的 CA）被拒；CN=demo-app 不能建 topic、不能列 ACL；ACL 来自 Terraform；过期证书无法建立新连接。

## 部署与引导流程

`make up` 按下面 8 步从零拉起环境（首次约 15–20 分钟，大头是 GitLab 启动）；每步幂等，可单独重跑。所有生成的密码、token、unseal key 只存在本地 `.secrets/`（权限 600，已 gitignore）。

```text
.
├── Makefile                 # 入口：make help 列出全部目标
├── kind/cluster.yaml        # 端口只绑 127.0.0.1
├── k8s/                     # 命名空间(PSA)、GitLab、MySQL、Redis、Couchbase、ClickHouse、Kafka、demo-app、NetworkPolicy
├── helm/                    # vault / gitlab-runner values
├── plugins/                 # ClickHouse 插件的可复现构建 + SHA256SUMS
├── bootstrap/gitlab/        # Terraform：模拟组织已有的 GitLab（用户、组、OIDC 应用、项目、Runner）
├── bootstrap/vault/         # Terraform Layer 0：audit、auth 方法、CI 自身角色与策略、数据存储连接、插件注册、Kafka PKI（仅 root / break-glass）
├── vault-config/            # Terraform Layer 1 种子 + .gitlab-ci.yml，推到 GitLab 后以 GitLab 为准
├── app/                     # Go 示例应用 + Dockerfile
└── scripts/                 # 各步骤、unseal、break-glass、OIDC 登录、verify、demo-mr、mr-sync、lint
```

1. **cluster**：创建 kind 集群，给 CoreDNS 加 rewrite，创建带 PSA 标签的命名空间。
2. **gitlab**：部署 Omnibus，等待 `/-/readiness`；用 `gitlab-rails runner` 给 root 创建一个 2 天过期的 PAT，scope 为 `api` + `admin_mode`（开启 Admin Mode 后，管理 API 只认带 `admin_mode` scope 的 token）。
3. **gitlab-bootstrap**：Terraform 创建用户 alice/bob/carol/eve；授权组树 `access/vault/{admins,dba,app-team}`（成员 Guest）和它的 Owner、被封禁的专用账号 `access-owner`；代码协作组 `acme/developers`（只有 eve，用于反向测试）；OIDC 应用（confidential，scope 仅 `openid profile email`，标为 trusted 免同意页）；带流水线护栏的项目 `acme/vault-config`，直接授予项目成员（alice Maintainer，bob、carol Developer）；两个 instance Runner（普通的和只接受保护分支的）。实例设置：关闭注册，默认私有可见性，禁用 Public，普通用户不能建顶级组，会话 8 小时（从登录起算），关闭 feed token；对所有人（含管理员）强制两步验证、无宽限期，并开启 Admin Mode。随后把 root 移出 `access`。随后经 `gitlab-rails runner` 为 root 和演示用户登记 TOTP（种子经 stdin 传入，存于 `.secrets/gitlab-totp.json`）。
4. **runner**：Helm 安装两个 Runner（Kubernetes executor，非特权）：`gitlab-runner` 跑分支和 MR 作业，`gitlab-runner-protected` 只跑受保护分支的作业。放在 Vault 之前，第 7 步推送代码后流水线就能跑。
5. **mysql / redis / couchbase / clickhouse**：各自生成 Vault 管理账号的一次性引导密码（K8s Secret），部署 StatefulSet；MySQL root 与 ClickHouse `default` 只允许 localhost 登录，Redis `default` 关闭，Couchbase `Administrator` 只用于 break-glass。
6. **vault**：先构建并校验数据库插件镜像（`plugins.sh`），再 Helm 安装，`sys/init`（Shamir 3 份 / 门限 2），unseal。
7. **vault-bootstrap**：用初始 root token 先 apply Layer 0（`bootstrap/vault`：各数据存储连接并 rotate-root、按 sha256 注册 ClickHouse 插件、Kafka CA 与 broker 身份），随即删除各存储的引导密码 Secret 和本地副本；部署 Kafka，写入种子 KV，再 apply Layer 1（`vault-config`，state 写入 GitLab 托管 state，宿主机经 port-forward 连 Kafka）；然后把 `vault-config/` 推到 GitLab、打开 `main` 分支保护，**最后吊销 root token**。第一条 main 流水线的 plan 应为 “No changes”。
8. **app**：构建镜像、Trivy 扫描并生成 SBOM、`kind load`、部署。

其他目标：`make verify` / `make verify-rotation`（端到端验证）、`make demo-mr`（自动走一遍 MR 变更流程）、`make mr-sync TITLE=… FILES=…`（把本地改过的 Layer 1 文件经 MR 同步到 GitLab）、`make lint` / `make scan`（左移检查）、`make unseal`（Vault Pod 重启后）、`make break-glass` → `make vault-layer0` → `make break-glass-end`（修改 Layer 0）、`make login AS=bob`、`make otp AS=bob`（GitLab 两步验证码）、`make gitlab-creds [REVOKE=1]`（GitLab 凭据盘点）、`make gitlab-lockout AS=bob` / `make gitlab-unlock AS=bob`（一键封禁与恢复）、`make offboard-check AS=bob`（离职前依赖检查）、`make db-users`、`make preload`（节点内拉镜像慢时）、`make redis` / `couchbase` / `clickhouse` / `kafka` / `plugins`（单独重新部署某个组件）、`make down` / `make clean`。

## 团队协作日常流程

维护 Vault = 给 `acme/vault-config` 提 MR：该项目的成员都能提，流水线给出扫描结果和 plan，vault-admins 评审合并后手动触发 apply。

**只有受保护的 main 才拿得到 Vault 写权限**（Vault 配置变更流程 · 2 条泳道）

```mermaid
flowchart TB
  subgraph mr["MR 分支 · vault-config 的项目成员都能提 · 流水线只拿只读角色"]
    direction LR
    a["<b>开分支提 MR</b><br/>alice / bob / carol<br/>改 policy、角色、TTL"] --> b["<b>校验与扫描</b><br/>fmt · validate<br/>gitleaks · trivy"]
    b --> c["<b>terraform plan + 策略检查</b><br/>JWT 角色：只读 plan<br/>conftest 检查计划"]
    c --> d["<b>评审并合并</b><br/>仅 vault-admins<br/>流水线须成功"]
  end
  subgraph main["受保护的 main · 只有 vault-admins 能合并 · 只有这里拿得到写角色"]
    direction LR
    e["<b>main 流水线</b><br/>受保护 Runner<br/>扫描 + plan + 策略检查"] --> f["<b>手动触发 apply</b><br/>JWT 角色：apply<br/>仅受保护的 main"]
    f --> g["<b>配置生效</b><br/>state 加锁写回 GitLab<br/>审计含 pipeline_id"]
  end
  d -->|"合并到 main"| e
```

MR 流水线运行的是提交者可以修改的代码，所以只拿只读角色；写角色只绑定受保护的 main，并且由 vault-admins 手动触发 apply。

| 场景 | 谁 | 怎么做 | 生效时间 |
| --- | --- | --- | --- |
| 新人入职 | 授权组树的管理者（demo：改 `bootstrap/gitlab` 的人员清单后 `make gitlab-bootstrap`；生产：MR 或 IdP 同步） | 把人加进 `access/vault/` 下对应的叶子组（Guest）；要提 MR 的人另加 vault-config 的项目成员 | 下次登录 Vault |
| 离职 / 转岗 | 同上 | 移出叶子组和 vault-config 项目，或封禁账号；紧急时 operator 吊销该实体的 token | 新登录立即失败，旧 token 默认 1h 过期，但可续期到 8h（续期不重新检查 GitLab 群组） |
| 改 policy / 新增 DB 角色 | 任何成员提 MR，vault-admins 合并 | MR → 流水线（只读 plan）→ 评审 → 合并 → main 流水线手动 apply | apply 完成 |
| 改应用静态配置 | app-team | 在 Vault UI 改 `kv/demo-app/config`（秘密值不进 Git） | Agent 30 秒内重渲染 |
| 临时查库 | app-team / dba | `vault read database/creds/readonly` | 立即，1h 后自动删除账号 |
| 凭据泄露 | vault-admins | `vault lease revoke -prefix database/creds/<role>` | 立即 |
| Vault 全面故障 | 至少 2 名 keyholder | `make break-glass`：用 2 份 unseal key 生成临时 root，用完即吊销 | 应急 |

**流水线护栏**

- `main` 禁止直接 push，只有 Maintainer（vault-admins）能合并和运行 apply；开启“流水线成功才能合并”和“讨论解决才能合并”。
- MR 流水线跑的是提交者可以修改的代码，因此只拿得到只读角色；写权限只绑定受保护的 `main`。
- apply 使用同一流水线里 plan 产出的计划文件，`resource_group` 串行化，state 锁防并发；plan 摘要显示在 MR 的 Terraform 小部件里。
- `policy` 作业用 conftest 检查计划的 JSON（`vault-config/policy/`）：`path "*"`、评审过的例外以外的 sudo 和对 `sys/` `identity/` `auth/` 的写、Kubernetes 角色绑定 Runner、GitLab 或 Vault 的命名空间、`access/vault/*` 以外的群组别名，都直接失败；所有改动"谁能拿到什么"的资源都列成警告给评审人看。apply 依赖它通过。它在 GitLab 里跑、定义在同一个仓库里，MR 也能改它，所以只是评审辅助，不是边界。
- MR 和分支的作业跑在普通 Runner，受保护 main 的作业跑在受保护 Runner（按分支选 tag，受保护 Runner 不接非保护分支的作业）。
- 项目设置 `ci_pipeline_variables_minimum_override_role = no_one_allowed`（不能临时注入 `TF_VAR_*`），`ci_forward_deployment_enabled = false`（过期的 apply 作业不能运行）。
- 流水线的 token 不能直接修改 Layer 0：audit、auth 方法配置和它自己的 JWT 角色与策略都不在 `vault-config` 里。但 apply 角色能写策略并把策略绑到身份上，间接等同 root，见「威胁模型与安全加固」。
- 审计日志里能看到：人员操作带 GitLab 用户名，流水线操作带 `user_login`、`pipeline_id`、`ref`。

## 实施中的关键调整

落地时有 32 处与初稿不同或需要补充（第 11–22 处来自扩展组件，第 23–26 处来自 GitLab 两步验证与 Admin Mode，第 27–30 处来自 GitLab 加固，后 2 处是 2026-12-03 从零重建时发现的），最重要的是把 Vault 配置拆成两层：Layer 0 只能用 root / break-glass 修改，Layer 1 走 MR 流水线。

| 发现 | 影响 | 处理 |
| --- | --- | --- |
| Vault 的 JWT/OIDC auth 配置是整体覆盖写入；write-only 的 client secret 只在提供时才发送 | 流水线无法安全地托管 auth 方法配置；合并的 MR 理论上可以关闭审计或扩大流水线自身权限 | 拆成两层。Layer 0 `bootstrap/vault`：audit、auth 方法配置、CI 自身的 JWT 角色与策略、数据存储连接、插件注册、Kafka CA 与 broker 身份，只能 `make break-glass` → `make vault-layer0` 修改。Layer 1 `vault-config`：策略、群组映射、OIDC/k8s 角色、数据存储角色、Kafka ACL，走 MR。拆分只挡住直接修改：apply 仍能写策略并绑定身份，间接提权，见「威胁模型与安全加固」 |
| Vault 2.x 默认要求 token 才能调用 `generate-root` | 没有常驻 root、IdP 又故障时，break-glass 无法使用 | 服务器配置 `enable_unauthenticated_access = ["generate-root"]`；每次尝试仍写入审计日志 |
| GitLab 群组共享给项目时，有效权限取共享角色与该成员在组内角色中较低的一个 | alice 实际只有 Developer 权限，合并时返回 401 | 最初：vault-admins 成员在其组内设为 Maintainer，代价是他们能往 vault-admins 加人。2026-12-03 改为：不再把授权组共享给项目，vault-config 的项目成员（alice Maintainer，bob、carol Developer）由 `bootstrap/gitlab` 直接授予，授权组成员一律 Guest，见「统一授权组树」 |
| Agent 持久缓存需要默认 SA token，而 demo-app 不挂载它 | init 容器和 sidecar 各签发一个 MySQL 账号 | 只用 sidecar（`agent-pre-populate: "false"`）；`/readyz` 在 `db.json` 渲染出来之前保持 NotReady；每个 Pod 只有一个账号 |
| CI 的 plan 读取 OIDC mount 的 accessor 时返回 403 | 流水线失败 | Layer 0 的 CI 策略授予 `sys/mounts/auth/oidc` 的 read 权限，不需要 sudo |
| GitLab 19 对受信应用的 `/oauth/authorize` 返回 “Redirecting” 页面（JS 跳转），不是 302 | 无浏览器登录脚本拿不到授权码 | `scripts/oidc-login.sh` 两种响应都能处理 |
| Helm 4 默认使用 server-side apply，而 injector 会在运行时改写 webhook 的 caBundle | `helm upgrade` 冲突 | Vault 用 `--server-side=false` 安装 |
| 在 kind 节点内拉取 `hashicorp/vault` 镜像卡了 13 分钟 | 引导超时 | `make preload`：先在宿主机拉取，再 `kind load` |
| MySQL 镜像以 source 方式执行 init 脚本 | 脚本里的 `set -eu` 触发 `$1: unbound variable`，初始化失败 | init 脚本不使用 `set -u` |
| arm64 主机上 Runner 用了 x86\_64 的 helper 镜像 | 作业无法启动 | `helper_image_autoset_arch_and_os = true` |
| Redis、Couchbase 插件初始化连接时要求非空密码，provider 也没有 write-only 的 `password_wo` | 管理账号密码会进 Layer 0 的 state | `terraform_data` 调 `seed-db-connection.sh`：连接不存在时才经 stdin 写入一次性引导密码；`vault_generic_endpoint` 只管非密钥字段（Vault 合并更新，密码保留），随后 rotate-root，删除引导 Secret 和本地文件 |
| ClickHouse 社区插件的上游依赖有已知 CVE（含 grpc CRITICAL） | Trivy 拦截，不能直接用上游构建 | 固定上游版本取源码，升级 go.mod/go.sum 后可复现地交叉编译；每个架构的 sha256 写入 `plugins/SHA256SUMS`，校验通过才 `kind load`，Layer 0 按同一个 sha256 注册 |
| Couchbase 按进程的 nofile 上限（kind 节点上约 10⁹）分配内部表；ns\_server 启动时改写安装目录 | Pod 启动即 OOM；不能用只读根文件系统 | 启动前 `ulimit -n 262144`；只读根文件系统作为例外写入 `.trivyignore.yaml`（附理由和过期日） |
| ClickHouse 默认开启十几张系统日志表，缓存按大内存机器设定 | 空闲 RSS 超过 768 MiB 上限，查询报 `MEMORY_LIMIT_EXCEEDED` | 只保留 query\_log、session\_log 并设 TTL，缩小缓存，内存上限调到 1.5 GiB |
| `apache/kafka` 镜像的入口脚本要写 `/opt` | 只读根文件系统下无法启动 | 绕过入口脚本，直接运行 `kafka-server-start.sh`，配置全部来自 ConfigMap |
| PKI 角色的 TTL 写成 `"720h"`，Vault 读回的是秒数 | 每次 plan 都显示漂移 | TTL 一律写成秒数 |
| Vault chart 的 StatefulSet 使用 OnDelete 更新策略 | 加了插件 init 容器后 `helm upgrade` 不会生效 | `vault.sh` 比较 updateRevision 和 Pod 的 revision，不一致就删除 Pod 并 unseal |
| `sys/plugins/catalog` 是 root 保护路径 | vault-operator 核对插件 sha256 时返回 403 | 该路径的 read/list 加 `sudo`，通过 MR !5 合入 |
| Kafka provider 在 plan 时也要连 broker 读取 topic 和 ACL | MR 流水线需要一个能连上、但改不了任何东西的身份 | `kafka-acl-viewer` 只有 Describe 类 ACL，由 `kafka.sh` 授予而不放在 Layer 1，流水线不能给自己加权限；Layer 1 的 apply 策略用精确路径把 Layer 0 身份的 PKI 角色设为只读 |
| demo-app 只展示最近几条事件，用不到 consumer group 的位移 | 初版的 Group READ ACL 是多余权限 | 直接按分区读取，MR !4 删除 Group ACL |
| demo-app 的策略没有撤销 lease 的权限 | 验证脚本无法以应用身份撤销 Couchbase 凭据 | 保持最小权限：改为吊销应用自己的 token（子 lease 级联撤销），并新增「demo-app 不能撤销 lease」的检查 |
| Redis 重启后，Vault 连接池里的旧连接失效 | 重启后第一次申请 Redis 凭据返回 EOF | 第二次即恢复，Agent 模板会自动重试；记入 README 排障 |
| GitLab 没有为用户登记两步验证的 API | 强制 2FA 后，root 和演示用户无法由脚本无人值守登录 | `gitlab-rails runner` 设置 `otp_secret` 并开启 `otp_required_for_login`；种子经 stdin 传入（不进 argv），存于 `.secrets/gitlab-totp.json`；已在界面自行登记的人保持不动 |
| GitLab 19 的验证码页是 Vue 组件，HTML 里没有表单 | 无浏览器登录脚本找不到要提交的字段 | `oidc-login.sh` 识别 `#js-2fa`，用页面 meta 里的 CSRF token 向 `/users/sign_in` 提交 `user[otp_attempt]`，要求返回 302 |
| 同一用户在一个 30 秒窗口内只能用一次验证码（`consumed_timestep` 防重放） | 同一用户连续登录两次，第二次返回 401 | 脚本记下每个用户上次用码的时间，同一窗口内就等到下一个窗口（留 1 秒时钟偏差）；也可用 `GITLAB_OTP` 传入自己认证器上的验证码 |
| 开启 Admin Mode 后，管理 API 只认带 `admin_mode` scope 的 PAT | 只有 `api` scope 的引导 token 调管理 API 返回 403，Terraform 和 MR 脚本都会失败 | 引导 token 加上 `admin_mode` scope；`gitlab.sh` 检查 scope，缺少就重新签发 |
| GitLab 计算"最后一个 Owner"时不算机器人用户（组访问令牌） | 用 Owner 级组访问令牌当 `access` 的 Owner 后，移出 root 仍返回 403 | 改用被封禁的专用账号 `access-owner`：被封禁的普通用户算 Owner。撤销组访问令牌后，它的机器人用户仍是 active 的成员，要以管理员身份删除这个用户 |
| 宿主机经 NodePort 访问 Vault 时，来源地址被 SNAT 成节点网桥地址 `10.244.0.1` | `token_bound_cidrs = 10.244.0.0/16` 挡不住从笔记本重放的 CI JWT | CIDR 列表覆盖 Pod 网段 `10.244.0.0/24` 但去掉 `.1`（7 个前缀）；从宿主机登录返回 `permission denied`，同样的请求从 Pod 发出则进入 JWT 校验。生产上要确认负载均衡保留来源地址 |
| `identity/entity/id/*` 的 update 不只能改 `disabled`，还能写实体的 `policies` | vault-operator 能给自己的实体加任意策略（包括 `vault-config-apply`），绕过 MR | 该路径加 `allowed_parameters = { "disabled" = [] }`；计划策略检查拒绝没有这个限制的写权限；`make verify` 检查 alice 给自己加策略返回 403 |
| `vault-config` 里 `for_each` 的键从 `acme/<x>` 改成 `access/vault/<x>` | Terraform 删除并重建 Vault 群组，群组 ID 变化 | 演示环境接受；生产迁移用 `moved` 块保留群组（见「迁移步骤」） |
| provider 创建 `gitlab_application_settings` 时不发送值为 0 的属性，而 GitLab 要求开启强制 2FA 的请求里同时带上 `two_factor_grace_period`；这个资源也不支持 import | 从零 `make up` 在第 3 步失败（HTTP 400）。两步验证是在运行中的环境上迁移上去的，走的是更新路径，所以一直没暴露 | 这两项改由 `gitlab-bootstrap.sh` 经 API 设置，其余实例设置仍由 Terraform 管理；`make verify` 检查这两项 |
| 首次安装时 `helm install` 返回时 StatefulSet 还没建出 `vault-0`，`kubectl wait` 对不存在的 Pod 立即报错 | 从零 `make up` 在第 6 步失败（`pods "vault-0" not found`）；以前的全新构建能过，推测是那时 Pod 建得够快（与时序有关） | `vault.sh` 先等 `vault-0` 出现，再等它 Running |

## 威胁模型与安全加固

GitLab 在 Vault 的可信计算基里：谁能让 GitLab 替他签发 ID token 或 CI JWT，谁就拿到对应的 Vault 权限；能合并并 apply `vault-config` 的人实际等同 root。2FA 和 Admin Mode 只堵住了偷到密码这一种情况，下面按凭据列出还剩什么，再按层给出加固措施。

**为什么 Layer 1 的 apply 等同 root**

- `vault-config-apply` 策略能写除 `vault-config-*`、`default`、`kafka-broker` 以外的任意策略，也能创建 identity 群组和群组别名、OIDC 角色、Kubernetes 角色。
- 一条合并后被 apply 的 MR 可以新建一条 `path "*"` 带 `sudo` 的策略，绑到攻击者能登录的身份上，再用这个身份改 Layer 0：关审计、改 CI 自己的角色。
- Vault 社区版不能按内容限制策略（Sentinel、Control Groups 是企业版功能）。两层拆分防的是误操作和单个 MR 直接越权，防不住恶意合并。

**各类凭据泄漏后能走多远**（2026-12-03 在本环境核对，「现状」列已按 `feat/gitlab-hardening` 实施后的状态更新）

| 攻击者拿到 | 能做到 | 2FA 能否拦截 | 现状 |
| --- | --- | --- | --- |
| 密码 | 登录不了网页；开启 2FA 后，密码也不能用于 Git over HTTPS 和 API | 能 | 已对所有人强制 2FA，无宽限期 |
| 会话 cookie | 等同本人已登录：能完成 Vault OIDC 登录，拿到本人的 Vault 权限；vault-admins 的 cookie 还能合并并 apply | 不能 | 会话 8 小时，从登录时算起，活跃也不续期（原来 7 天） |
| PAT（`api` scope） | 全程用 API 提交、开 MR、合并、启动 apply（`make demo-mr` 就是这样跑的）；授权组成员一律 Guest，PAT 不能再往授权组加人，但 Maintainer 的 PAT 仍能给 vault-config 加 Maintainer，即扩大合并权限；不能登录 Vault | 不能 | PAT 必须设过期时间；CE 不能限制最长有效期，由 `make gitlab-creds` 按 7 天上限盘点和吊销；不能给 PAT 绑定来源 IP |
| SSH key | 推分支；按 GitLab 文档，Maintainer 还能用 push options 建 MR 并设为流水线通过后自动合并（CE 不强制审批；未实测）；启动不了手动的 apply | 不能 | 本环境没有暴露 SSH，也没有人登记 SSH key |
| plan 作业的 CI JWT | MR 里的代码能在 plan 作业里把 JWT 发出去；它只能换只读的 plan 角色，短时有效 | 不适用 | 角色绑定 Pod 网段（`token_bound_cidrs`），在集群外重放被拒；在集群内仍能换到只读的 plan 角色 |
| GitLab 管理员或实例本身 | 管理员能替任何人签发 PAT、改群组成员；拿到服务器或数据库，还能用 CI JWT 的签名私钥伪造任意 ref 的 JWT，直接以 apply 角色登录 Vault | 不能（Admin Mode 只让管理员 PAT 多要一个 `admin_mode` scope） | 无缓解 |

**加固措施**（状态随实施更新；「OWASP」列是 [OWASP Top 10 CI/CD Security Risks](https://owasp.org/www-project-top-10-ci-cd-security-risks/) 的编号：1 流程控制，2 身份与访问管理，4 流水线投毒，5 流水线权限，6 凭据卫生，7 系统配置，9 制品完整性，10 日志与可见性）

| 层 | 措施 | 防住什么 | OWASP | 状态 |
| --- | --- | --- | --- | --- |
| 身份 | 对所有人（含管理员）强制 2FA，无宽限期 | 只偷到密码 | 2 | 已实施 |
| 身份 | Admin Mode：管理操作要重新验证，管理员 PAT 要带 `admin_mode` scope | 管理员的普通会话或普通 PAT 被盗 | 2 | 已实施 |
| 身份 | PAT 必须设过期时间 | 永不过期的 token | 6 | 已实施 |
| 身份 | 统一授权组树：授权组与协作组分开，成员一律 Guest，上层组没有可登录的成员（Owner 是被封禁的专用账号），`bound_claims` 收窄到 `access/vault/*`（见「统一授权组树」） | 有合并权限的人往授权组加人；`acme/*` 协作子组的成员，以及继承了全部子组的 root，都能登录 Vault | 2 | 已实施 |
| 身份 | 只有实例管理员能建顶级组（`can_create_group = false`）；授权组不删除、不改名 | `access` 被删或改名后，有人抢注同名路径给自己授权 | 2 | 已实施 |
| 身份 | 会话 8 小时，从登录时算起，活跃也不续期（`session_expire_delay` = 480，`session_expire_from_init`） | 偷来的 cookie 长期可用 | 2 | 已实施 |
| 身份 | 凭据盘点：`make gitlab-creds` 列出并按规则吊销（PAT 超过 7 天、核心人员的 `api` PAT、没有过期时间的 SSH key 等），`make verify` 检查没有违规项；关闭 feed token（见「GitLab 权限分级」） | 偷到会话后留下的 PAT、SSH key 后门；CE 没有最长有效期设置（Ultimate 功能） | 6 | 已实施 |
| 身份 | Vault Login MFA：`auth/oidc` 强制 TOTP，种子存在 Vault，配置放 Layer 0（见下文） | GitLab 被攻破、会话被盗或有人被加进 GitLab 群组后，以人员身份登录 Vault | 2 | 已实施 |
| 身份 | WebAuthn 硬件密钥代替 TOTP | 钓鱼页面实时转发验证码；TOTP 种子和密码放在一起 | 2 | 上生产时 |
| 身份 | 人员身份由企业 IdP 签发，GitLab 和 Vault 的群组都从 IdP 同步（见「身份提供方演进」） | 在 GitLab 里改群组成员即可提权；GitLab 失守时所有工具的人员登录一起失守 | 2 | 上生产时 |
| 网络 | GitLab 的 HTTPS 和 SSH 只对 VPN、零信任代理和 runner 开放 | 泄漏的 PAT、SSH key、cookie 在公司网络外使用（CE 不能按单个凭据限 IP；群组 IP 限制要 Premium，也只按网段） | 7 | 上生产时 |
| 网络 | 零信任代理：每个请求都要 SSO 和受管设备证书 | 凭据离开受管设备后使用 | 7 | 上生产时 |
| 网络 | Layer 0 的 `vault-config-plan`、`vault-config-apply` 设 `token_bound_cidrs` = Pod 网段 `10.244.0.0/24` 去掉 `.1`（宿主机经 NodePort 进来的流量被 SNAT 成 `.1`） | 被偷的 CI JWT 在集群外登录 Vault | 5 | 已实施 |
| 流水线 | Runner 拆成受保护和普通两个，分属两个命名空间：受保护分支的作业只在受保护 Runner 上跑 | MR 作业碰到持有 apply 角色的作业的 Pod、缓存和 JWT | 4、5 | 已实施 |
| 变更控制 | 非核心人员只能做可撤销的操作：所有项目的 main / release 受保护，发布 tag、容器 tag 受保护（vault-config 已有分支保护；其他项目上生产时） | 非核心人员的凭据丢失后被合并、发布或部署 | 1、9 | 部分实施 |
| 变更控制 | apply 需要 GitLab 之外的因素：合并后由 vault-admin 用硬件密钥签 tag，集群内控制器（如 Flux + tofu-controller）验签后才 apply，并删除 `vault-config-apply` JWT 角色 | PAT、cookie、恶意合并、GitLab 实例被攻破；唯一能让 GitLab 失守也改不了 Vault 的措施 | 1 | 待设计 |
| 变更控制 | 强制审批：approval rules + CODEOWNERS（至少 2 人，提交者不能自批），protected environment 限定能 apply 的人 | 单人自提自合 | 1 | 需付费版 |
| 变更控制 | plan 后用 conftest 检查计划 JSON：拒绝 `path "*"`、未登记的 `sudo` 和 `sys/`、`identity/` 写权限、Kubernetes 角色绑定 runner 和 Vault 命名空间；新的群组别名和角色绑定单独提示 | 明显的提权 MR、评审疏忽；检查跑在 GitLab 里、定义在 MR 能改的 `.gitlab-ci.yml` 里，挡不住恶意合并和 GitLab 失守 | 1 | 已实施 |
| 身份 | vault-operator 对实体的写权限只限 `disabled`（`allowed_parameters`），conftest 拒绝没有这个限制的实体写权限 | 运维人员给自己的实体加策略（包括 `vault-config-apply`），绕过 MR | 2 | 已实施 |
| 检测 | Vault 审计日志（现在只在 stdout）送 SIEM 并告警：策略变更、新的群组和别名、新的 OIDC 和 Kubernetes 角色、找不到对应合并记录的 apply 登录、`sys/generate-root/*` | 恶意 apply、break-glass 被滥用无人察觉 | 10 | 上生产时 |
| 检测 | PAT 的 `last_used_ips` 和 GitLab `api_json.log` 的 `remote_ip` 送 SIEM，vault-admins 的 token 在公司网段外使用就告警 | 泄漏的 PAT | 10 | 上生产时 |
| 检测 | `make verify` 列出 Vault 里全部策略、各挂载点的角色、identity 群组和 auth 挂载点，与代码对比 | 攻击者留下的后门：Terraform 只看得到自己管理的资源，新建的不会出现在 plan 里 | 10 | 待实施 |
| 响应 | 一键封禁 `make gitlab-lockout AS=<user>`：封禁 GitLab 用户（PAT、SSH key、会话一起失效），禁用其 Vault 实体并吊销它名下的 token（租约随之撤销），列出最近的操作；`make gitlab-unlock` 恢复 | 已知泄漏后的处置时间 | 6 | 已实施 |
| 响应 | 离职前依赖检查 `make offboard-check AS=<user>`：从 CI 网段用过的个人 PAT、此人拥有的计划流水线和触发令牌、个人项目、只剩此人的管理组和授权组（见「GitLab 权限分级」） | 封禁后流水线中断，或者为了保住流水线迟迟不封禁 | 6 | 已实施（GitLab 侧；Jenkins 侧只有设计） |
| 响应 | `make gitlab-disconnect` / `make gitlab-reconnect`：删除信任 GitLab 的角色、吊销 token；接回前轮换签名密钥（见下文） | GitLab 被攻破后 Vault 继续信任它 | 2 | 待实施 |
| 响应 | break-glass 解码时一次性密码不再进命令行参数（原来是 `-otp=…`） | 本机其他用户从 `ps` 看到一次性密码，配合 encoded token 解出 root | 6 | 已实施 |
| 下游 | Argo CD 的非核心角色只给 `get`、`sync`，不给 `override`、`exec`、`delete`（Argo CD 仓库） | 偷到 GitLab 会话的人经 Argo CD 绕过 Git 部署或进容器 | 2 | 待实施 |

**实施顺序**

1. 只改本仓库、成本低（分支 `feat/gitlab-hardening`，2026-12-03 已完成）：统一授权组树、禁止建顶级组、会话 8 小时、凭据盘点、Runner 拆分、CI 角色的 `token_bound_cidrs`、conftest 检查、一键封禁、break-glass 的一次性密码不进命令行参数。
2. 让 GitLab 失守时人员登录不进 Vault，并能随时断开：Vault Login MFA（已实施；实体由 Vault 在首次登录时建好，为更换 IdP 铺路）、`gitlab-disconnect` / `gitlab-reconnect`、Vault 清单比对，加上下面的本地实测。
3. 上生产前：收紧网络入口并加零信任代理，审计送 SIEM，接入企业 IdP 和 WebAuthn，所有项目推广操作分级。
4. 签名 apply：唯一能把 GitLab 移出 Vault 写路径的措施，改动最大，先单独写设计再实施。

**Vault Login MFA**（第 2 批，已实施）

目标：即使 GitLab 被攻破、某人的 GitLab 会话被盗，或有人被加进 GitLab 群组，也登录不了 Vault 的人员角色。Vault 社区版自带 Login MFA（本机 Vault 2.2.2：`identity/mfa/method/totp`、`identity/mfa/login-enforcement`）。

| 部分 | 设计 | 原因 |
| --- | --- | --- |
| 方法与强制规则 | Layer 0（`bootstrap/vault/mfa.tf`）：一个 TOTP 方法（30 秒、6 位、SHA1，常见认证器都支持；`skew = 1` 容忍前后一个周期的码；`max_validation_attempts = 5`，是限速不是锁定，见实测 5）；一条 login enforcement `people-oidc`，按 mount accessor 只作用于 `auth/oidc` | apply 策略没有 `identity/mfa/*`，也不能启用或禁用 auth 挂载点，流水线改不了、删不掉，也不能另起一个不受强制的 OIDC 挂载点；按挂载点生效，apply 新建的 OIDC 角色同样要过 MFA；流水线和 Pod 走 `auth/gitlab-ci`、`auth/kubernetes`，不受影响 |
| 实体 | 由 Vault 自己建：某人第一次尝试登录时，Vault 在要求 MFA 之前就按 GitLab 签名的 `sub` 建好实体和别名（实测 1）。只有引导和 break-glass 时由 root 预建 | 登记用不到实体和别名的写权限，所以 vault-operator 不给 `identity/entity`、`identity/entity-alias` 的写权限。别名是「GitLab 用户 → Vault 实体」的绑定，写权限能改绑定：更新别名的 `canonical_id`，就能把一个人从被一键封禁禁用的实体搬到一个新建、启用的实体上，撤掉封禁在 Vault 这一半的效果，按实体追踪的审计历史也断了（实测 7）。把新人的 GitLab ID 挂到自己的实体上则做不到：一个实体在同一挂载点只能有一个别名（实测 6） |
| 登记 | `make vault-mfa-enroll AS=<user>`，由 vault-admins 执行，用 `admin-generate` 生成种子交给本人。没有实体的人：先让本人登录一次（停在 MFA 这一步），再登记 | 种子只在 Vault 和本人手里，GitLab 不知道；新人加进授权组后还要 Vault 管理员登记才能登录，等于多一道审批 |
| 重置（换手机、丢手机、种子可能泄露） | `make vault-mfa-enroll AS=<user> REENROLL=1`：先 `admin-destroy` 再生成 | 对已有种子的实体，`admin-generate` 不覆盖，只返回警告（实测 3），所以重置必须显式 destroy，审计里能看到 |
| 权限 | vault-operator 增加 `identity/mfa/method/totp/admin-generate`、`admin-destroy` 的 update，列为 conftest 的复核例外；实体写权限仍只允许 `disabled` | 能登记、能重置，但不能改身份绑定，也不能给任何实体加策略 |
| 引导 | 新环境：`vault-bootstrap.sh` 在吊销初始 root token 之前，给 `access/vault/*` 的成员建实体并登记。运行中的环境：在同一次 break-glass 里 apply Layer 0 并登记，因为 vault-operator 自己登录也要 MFA | 先有鸡还是先有蛋：第一个管理员只能由 root 登记 |
| 登录 | OIDC 回调后 Vault 先返回 `mfa_requirement`，客户端把验证码提交到 `sys/mfa/validate` 才拿到 token。Vault UI 和 `vault login -method=oidc` 会提示输入；`oidc-login.sh` 从 `.secrets/vault-totp.json` 计算，或用 `VAULT_OTP` 传入（经 stdin 提交，不进命令行参数） | |

**实测结果**（2026-12-03，全新环境，break-glass 下）

1. 实体在 MFA 之前就建好了：删掉 carol 的实体后让她登录，停在 MFA 这一步时实体和别名已经重新出现。所以没登记的人第一次尝试也会留下实体，这正好用来登记新人。
2. 实体没有种子时登录失败：`MFA secret ... not present in entity`。没登记的人进不来。
3. 对已有种子的实体再 `admin-generate`：不覆盖，返回 `warnings: ["Entity already has a secret for MFA method"]`，没有新种子。
4. 同一个验证码只能用一次：第二次使用被拒，报错只是 `failed to validate TOTP passcode`，没说明是重用。对照组：上一个周期的码第一次使用时被接受（`skew = 1` 生效），所以第二次被拒确实是因为重用。
5. `max_validation_attempts` 是限速，不是锁定。对同一个 MFA 请求几秒内连错 5 次，第 6 次起连正确的码也被拒（`maximum TOTP validation attempts 6 exceeded the allowed attempts 5. Please try again in 30s`），100 秒后正确的码照样通过；成功一次计数清零。每次都重新登录时，尝试之间隔着 GitLab 的 30 秒窗口，计数攒不起来：连错 5 次后正确的码直接通过。同一个 `mfa_request_id` 可以反复提交，失败不会作废它。所以输错不会把人锁住，也不需要 `REENROLL` 解锁。
6. 一个实体在同一个挂载点上只能有一个别名：给已有 OIDC 别名的实体再加一个 OIDC 别名，返回 `alias already exists for requested entity and mount accessor`。
7. 别名可以搬家：把挂在已禁用实体上的别名的 `canonical_id` 改成另一个新建的实体，返回 200，别名随即挂到新实体上；Vault 登录时按别名（挂载点 + `sub`）找实体，这个人之后的登录就会落在新实体上（测试用的是两个假实体和一个假 ID，没有走真实登录，测完删除）。

**局限**

- 核心人员能绕过：vault-operator 能重置任何人的种子再自己登记，加上偷到的 GitLab 会话，就能以这个人的身份登录。这在本设计的前提之内（核心人员没被攻破），靠审计对 `admin-generate`、`admin-destroy` 告警发现；本人发现自己的验证码失效也会报告。社区版没有自助登记，种子总要经操作者转交，生产上应当面或经可信渠道交付，操作者不保存。
- 限速挡不住长时间猜码。每 30 秒约 5 次，`skew = 1` 时同时有 3 个有效码，每次猜中的概率约 3/10⁶：偷到的 GitLab 会话 8 小时内约 4800 次，命中概率约 1.4%；拿到某人全部 GitLab 凭据（密码和 2FA 种子）的人可以一直猜，平均约三周命中一次。所以审计必须对 MFA 失败告警（同一实体短时间内大量 `failed to validate TOTP passcode`），告警后立即 `make gitlab-lockout`。改 `skew = 0` 能把概率降到三分之一，代价是手机时钟稍有偏差就登录失败。
- 只保护人员登录，不保护写路径：apply 能写 Kubernetes 角色，Runner 又在同一个集群，恶意作业可以走 Kubernetes 登录。写路径只能靠签名 apply。
- 演示里 Vault 的种子和 GitLab 的 TOTP 种子都放在 `.secrets/`，两个因素在同一台机器上，演示能证明机制，证明不了两个因素真正分开。生产上本人用自己的认证器扫码，操作者不保存种子。
- 代价：人员登录要输两次验证码（GitLab 一次，Vault 一次）。生产上可以改用推送类的 MFA，或者人员改走企业 IdP 后由 IdP 统一做 MFA。

**验证**（`make verify`「Vault Login MFA」一节）：强制规则只列 OIDC 的 accessor；bob 只过了 GitLab 时 Vault 返回 MFA 要求、拿不到 token；Vault 验证码错误被拒，随后正确登录（成功一次清零限速计数）；alice 对 `admin-generate` 有 update，对 `identity/entity`、`identity/entity-alias` 和强制规则只有 read/list；`vault-config-apply` 策略里没有 `identity/mfa`、`identity/*`、`sys/auth`。流水线和 demo-app 的登录由已有检查覆盖。

**Vault 对 GitLab 的依赖：可以断开**

Vault 的存储、unseal、审计和签发凭据都不依赖 GitLab。GitLab 只是两个挂载点的身份来源（`auth/oidc` 人员、`auth/gitlab-ci` 流水线），也存着 Layer 1 的 Terraform state。

| 功能 | GitLab 断开后 |
| --- | --- |
| demo-app 取凭据、轮换 | 照常：走 Kubernetes 登录 |
| 数据库动态账号到期删除 | 照常 |
| unseal、break-glass、审计 | 照常 |
| 已登录人员的 Vault token | 继续有效：默认 1 小时，续期最长 8 小时 |
| 人员新登录 | 不行：Vault 要到 GitLab 兑换授权码、读取 userinfo |
| 流水线 plan / apply | 停止 |
| Layer 1 配置变更 | 停止：state 在 GitLab 里；只能 break-glass 后用 vault CLI 直接改，事后让代码对齐 |

断开期间，人员只剩 break-glass 一条路，拿到的是 root。生产上应准备一条不依赖 GitLab 的人员登录：对接企业 IdP 的第二个 OIDC 挂载点，或存在硬件密钥里的客户端证书（`auth/cert`）。

**GitLab 被攻破时的应急手册**（规划做成 `make gitlab-disconnect` / `make gitlab-reconnect`）

GitLab 只是宕机时什么都不用做。被攻破时，Vault 仍信任它的签名密钥，必须主动断开：

1. `make break-glass` 拿临时 root。
2. 删除 GitLab 能换到 token 的角色：`auth/gitlab-ci/role/vault-config-plan`、`auth/gitlab-ci/role/vault-config-apply`、`auth/oidc/role/gitlab`。之后 GitLab 签的任何 token 都登录不了。
    - 不能只靠断网：Vault 缓存了 GitLab 的公钥，用偷来的私钥伪造的 CI JWT 照样通过验证（待实测）。断网只挡住人员的 OIDC 登录。
    - `vault auth disable` 也能断，但会连挂载点配置一起删掉；删角色更轻，也更容易恢复。
3. 吊销已签发的人员 token：`vault lease revoke -prefix auth/oidc/`，它们签出的数据库账号一起删除。流水线用 batch token，不能提前吊销，最长 30 分钟后失效。
4. 查清改动：Terraform 只看得到自己管理的资源。用 API 列出全部策略、各挂载点的角色、identity 群组和 auth 挂载点，与代码对比；再从审计日志找出这段时间读过的路径。
5. 轮换：被读过的静态 KV；连接配置被改过的数据库重新 rotate-root；吊销期间签发的 PKI 证书。拿不准时，从确认安全的提交重建 Vault 配置。
6. 最重的手段是 seal：所有人包括应用都会停下，seal 期间到期的数据库账号也不会被删除。只在怀疑 Vault 本身被改过、又来不及查清时用。

GitLab 清理干净后接回：

1. 轮换 GitLab 的两把签名私钥（CI JWT 和 OIDC），否则攻击者手里的旧私钥接回后仍能伪造 token。
2. 在 GitLab 里重新生成 Vault 应用的 client secret，递增 `gitlab_oidc_client_secret_version` 后重新 apply Layer 0。重写 auth 配置也让 Vault 重新拉取公钥，丢掉缓存里的旧公钥。
3. 从确认安全的提交重新 apply Layer 1，恢复角色。
4. `make break-glass-end`，再跑 `make verify`。

**break-glass 原理**

- Vault 初始化时把根密钥拆成 3 份（Shamir，门限 2）。这几份平时用来 unseal，也是 break-glass 唯一需要的东西。
- `make break-glass` 先发起一次 generate-root：Vault 返回 nonce 和只给发起人的一次性密码。keyholder 各自提交份额和 nonce，凑够 2 份后，Vault 还原根密钥、校验后签发新的 root token，返回的是它与一次性密码异或后的结果，只有发起人能解开。
- 全程不经过任何身份系统，所以 GitLab 宕机或被攻破时都能用。接口是免认证的（`enable_unauthenticated_access = ["generate-root"]`）：任何人都能发起或取消尝试，没有份额拿不到 root，但 keyholder 提交前必须通过另一个渠道核对 nonce。审计应对所有 `sys/generate-root/*` 请求告警。
- root token 永不过期，用完必须 `make break-glass-end`。demo 里 3 份都在 `.secrets/vault-init.json`，脚本一个人扮演所有 keyholder；生产上初始化时用 `-pgp-keys` 把每份分别加密给不同的人。

**本地实测计划**（验证上面两条还没实测的结论）

- SSH push options：GitLab Pod 里的 sshd 一直在 22 端口运行，只是 Service 没暴露。用 `kubectl port-forward pod/gitlab-0 2222:22` 连上，不必重建 kind 集群（宿主机端口映射只能在建集群时设）。给 alice 加一把临时 SSH key，推分支时带上建 MR 和自动合并的 push options；目标是一个与 main 保护规则相同的临时分支（禁止推送，Maintainer 合并），不动 main。检查 MR 是否建好、流水线通过后是否自动合并，测完删除 key 和分支。
- 断网挡不住伪造的 CI JWT：从 GitLab 取出 CI JWT 的签名私钥，在宿主机签一个 `ref=main`、`ref_protected=true` 的 JWT。先用 NetworkPolicy 切断 Vault 到 GitLab 的出站，再用这个 JWT 登录只读的 `vault-config-plan` 角色，预期仍能登录（前提是 Vault 已缓存过公钥）。然后删除角色，预期被拒；最后重新 apply Layer 0 恢复。

## GitLab 权限分级

目标：只要核心人员没被攻破，其他人的 GitLab 凭据丢失都有挽救的余地。非核心身份只能做可以撤销的操作；合并、发布、部署、改权限、读生产秘密这类撤销不了的操作只有核心人员能做；每一种可撤销的操作都查得到、回滚得了。被读走的代码收不回来，所以仓库里不放秘密（gitleaks 把关），每个人只能读自己参与的项目。

**核心人员**（演示中是 root 和 alice；生产 3–5 人）

- 范围：GitLab 实例管理员；能触发授权组成员变更的人；高价值项目的 Maintainer（`acme/vault-config`、GitOps 仓库、CI 模板项目、授权组清单项目）。
- 保护，也就是"核心人员没被攻破"这个前提的来源：管理员账号和日常账号分开，日常账号只是 Developer；WebAuthn 硬件密钥（CE 支持）；不长期持有 `api` scope 的 PAT（凭据盘点会标出）；只从受管设备或 VPN 登录；核心账号的登录、新 token、成员变更都告警（上生产时）。

**操作分级**

| 操作 | 能否撤销 | 非核心能否做 | 怎么保证（CE） |
| --- | --- | --- | --- |
| 推特性分支、开 MR、评论 | 能 | 能 | 默认 |
| 合并到 main / release | 不能（等于上线） | 不能 | 受保护分支：禁止推送，只有 Maintainer 能合并，禁止强推 |
| 在 main 上跑流水线、点手动作业 | 不能 | 不能 | GitLab 只允许能推送或合并受保护分支的人在该分支上跑流水线 |
| 打发布 tag | 不能 | 不能 | 受保护 tag（如 `v*`）只允许 Maintainer 创建 |
| 推镜像或包 | 可能被部署出去 | 能推，部署不出去 | 受保护容器 tag（Free，需新版 registry 元数据库）；部署端只接受受保护流水线签名的 digest（上生产时） |
| 改 CI 变量、Runner、成员、分支保护、Webhook | 不能 | 不能 | 需要 Maintainer 或 Owner |
| 把项目设为 Public、建顶级组 | 不能 | 不能 | 实例设置 `restricted_visibility_levels = [public]`、`can_create_group = false` |
| 读私有代码 | 不能 | 只能读自己参与的项目 | 按项目授予成员；`acme` 顶级组不放人类直接成员 |

**流水线隔离**：偷到凭据的人最常走的路是借流水线越权（OWASP CICD-SEC-4、CICD-SEC-5）。

- 秘密不放 CI 变量；需要时从 Vault 取，写权限角色绑定 `ref_protected=true`。分支和 MR 流水线只拿只读角色。
- Runner 拆成两个：受保护 Runner（命名空间 `gitlab-runner-protected`，`access_level = ref_protected`，tag `kind-protected`）只跑受保护分支的作业；普通 Runner（命名空间 `gitlab-runner`，tag `kind`）跑分支和 MR 作业。vault-config 的流水线按分支选 tag：受保护的 main 用 `kind-protected`，其余用 `kind`。MR 作者即使把作业标成 `kind-protected`，受保护 Runner 也不接。这样 MR 作业和持有 apply 角色的作业不在同一个 Runner、同一个命名空间里运行，前者碰不到后者的 Pod、缓存和 JWT。
- 受保护分支使用单独的缓存（项目设置，默认开启）；`ci_pipeline_variables_minimum_override_role = no_one_allowed`；CI job token 只能访问白名单里的项目。
- 受保护流水线的产物里不放秘密。`artifacts:access` 能限制下载，但社区报告 `developer` 级别限制不住 Guest 和 Reporter，不作依赖。

**凭据盘点（防后门）**：偷到会话的人第一件事通常是给自己加 PAT 或 SSH key，会话过期、密码被改后照样能进来。CE 不能限制 PAT 的最长有效期，也不能强制 SSH key 过期（Ultimate 功能），所以用 `make gitlab-creds` 盘点，`make gitlab-creds REVOKE=1` 吊销违规项，`make verify` 检查没有违规项。生产上做成定时任务并告警。

| 规则 | 演示中的判定 | 原因 |
| --- | --- | --- |
| PAT 有效期不超过 7 天 | 创建时间到过期日超过 7 天即违规 | 限制后门的存活时间 |
| 核心人员不持有 `api` scope 的 PAT | 例外：root 的 `bootstrap` 令牌（2 天，`api` + `admin_mode`，引导和验证脚本用） | 核心人员的 `api` PAT 能合并并启动 apply，丢了就是核心权限丢了 |
| SSH key 必须有过期时间 | 没有过期时间即违规 | 同上 |
| 组和项目访问令牌、deploy token、deploy key 必须有过期时间；授权组树上不允许任何访问令牌 | 没有过期时间即违规；`access/` 及其子组上有令牌即违规 | 机器人凭据同样能当后门；`access` 上的 Owner 级令牌等于全部授权组 |
| 不用流水线触发令牌 | 有即违规 | 触发令牌以其所有者的身份跑流水线，包括受保护的 main，不需要 `api` scope |
| 关闭 feed token | 实例设置 `disable_feed_token = true` | RSS 和日历订阅用的 token 不过期，能读私有项目的动态 |

会话有效期 8 小时，从登录时算起，活跃也不续期（`session_expire_delay = 480`，`session_expire_from_init = true`）：偷来的 cookie 最多用到当天结束。`make demo-mr` 和 `make mr-sync` 会给 bob、alice 签发 1 天的 `api` PAT 走 MR 流程，脚本退出时吊销，属于演示例外。

**应急：一键封禁与恢复**

`make gitlab-lockout AS=<user>`（用 GitLab 管理员令牌和一名 vault-admins 的 Vault 登录）：

1. 封禁 GitLab 用户：会话、PAT、SSH key 一起失效，OIDC 登录也会失败。
2. 按 GitLab 用户 ID（`sub`）找到对应的 Vault 实体，设 `disabled=true`：这个实体名下的 token 立即不能用。
3. 吊销这个实体名下所有 Vault token，它们签出的数据库账号、证书等租约随之撤销（租约挂在 token 下面）。
4. 列出最近 7 天这个人在 GitLab 的操作（push、MR、评论）和他触发的流水线，作为排查的起点。

之后按清单回滚：关闭 MR，删除推上去的分支、tag、镜像，取消流水线，轮换这些流水线能读到的凭据。按上面的分级，这个清单有边界。`make gitlab-unlock AS=<user>` 解封并重新启用实体；生产上解封前还要重置密码、重新登记 2FA。

第 3 步需要 vault-operator 能列出 token accessor、按 accessor 查询和吊销（`auth/token/accessors` 要 sudo）。这是事故响应权限：能让别人的 token 失效，但拿不到 token 本身，也得不到新的权限。改动走 vault-config 的 MR。

**离职：流水线不受影响**

有人离职或被封禁时，GitLab CI 和 Jenkins 的流水线要照常运行。前提是流水线只用机器身份：

| 环节 | 用的身份 | 离职时 |
| --- | --- | --- |
| GitLab CI → Vault | CI JWT；角色绑定 `project_path`、`ref`、`ref_protected`，不绑定人 | 不受影响；换一个 Maintainer 合并、触发 apply |
| Jenkins → GitLab | 组访问令牌（机器人用户） | 不受影响 |
| Jenkins → Vault | 文件夹的 Kubernetes SA，或 Jenkins 给每次构建签的 ID token（`sub` 是作业 URL） | 不受影响 |
| 作业定义 | JCasC / Job DSL，在仓库里 | 不受影响 |

会让流水线跟着人一起失效的依赖：

| 依赖 | 离职时会怎样 | 规则 | `make offboard-check` 的判定 |
| --- | --- | --- | --- |
| 流水线或 Jenkins 用了个人 PAT | 账号一封禁就失效 | 只用组或项目访问令牌、deploy token、deploy key | 从 CI 网段用过的个人 PAT（`last_used_ips`）：阻断 |
| 此人拥有的计划流水线 | 计划流水线以所有者身份运行，所有者被封禁后跑不起来 | 交给留下的维护者，或改由服务账号拥有 | 活动的：阻断；停用的：警告 |
| 此人拥有的触发令牌 | 同上 | 凭据盘点已禁止 | 阻断 |
| 个人命名空间里的项目（代码、共享库、CI 模板） | 封禁时还在；删除账号时一并删除 | 只从组项目构建和引用 | 警告 |
| 某个项目或组只剩此人一个 Owner / Maintainer，或某个授权组只剩此人 | 流水线照跑，但没人能合并、apply 或改配置 | 每个管理组、每个授权组至少两人 | 警告 |
| Jenkins：Authorize Project 以此人身份运行；此人的 Jenkins API token 被 webhook 或脚本使用 | 构建失败。GitLab 封禁后这个 API token 是否还能用，取决于 `oic-auth` 插件的配置，待实测 | 每个文件夹一个服务身份；webhook 用 secret token；离职时删除此人的 Jenkins API token | 本仓库没有部署 Jenkins，只列为人工检查项 |
| 有人把自己的 Vault token 放进了流水线 | 封禁时被吊销 | 禁止；Vault 审计日志能查到来自 CI 网段的人员 token | — |

离职流程：

1. 计划内离职：`make offboard-check AS=<user>`；有阻断项就先迁移（换成机器人凭据、转交计划流水线），直到没有阻断项 → 移出授权组和项目成员 → 封禁账号（不删除：个人项目和审计记录保留）→ 观察一个完整的构建周期 → 迁走个人项目后再删除账号。
2. 凭据泄漏：先 `make gitlab-lockout AS=<user>` 止损，不等检查；再跑 `offboard-check` 找出要修的流水线。

`last_used_ips` 只是证据，不是全集：GitLab 只保留最近的几个地址，很久才跑一次的作业（比如每月发布）可能已经查不到。所以先靠规则（流水线只用机器人凭据），检查只是兜底。CI 网段在演示中是 Pod 网段去掉 `10.244.0.1`（宿主机的请求在 GitLab 看来也来自这个地址，2026-12-03 实测：宿主机调用记为 `10.244.0.1`，Runner 命名空间的 Pod 记为自己的 Pod 地址）；生产上是 Runner、Jenkins controller 和 agent 的网段。

**下游工具**：GitLab 是 Vault、Argo CD、Jenkins 的登录入口，丢一个 GitLab 会话等于丢了这个人在三个工具里的权限。"非核心只做可撤销的事"要延伸到下游：

- Vault：Login MFA（种子不在 GitLab，见「威胁模型与安全加固」）是让 GitLab 凭据丢失不扩散到 Vault 的关键。app-team 写 KV 可以撤销（KV v2 有版本），读走的秘密撤销不了。
- Argo CD：非核心人员只给 `get`、`sync`（从 Git 同步可以撤销），不给 `override`（能绕过 Git 换镜像）、`exec`、`delete`。
- Jenkins：不给 Replay 和 Configure，见「Jenkins 接入（设计）」。

**CE 做不到、靠补偿的**

| 功能 | 需要的版本 | 本 demo 的补偿 |
| --- | --- | --- |
| 强制 MR 审批人数、CODEOWNERS 审批 | Premium | 只有核心人员能合并；签名 apply（待设计） |
| 查看群组、项目审计事件；实时推送 | 查看要 Premium，推送要 Ultimate | 收集 `audit_json.log`、`api_json.log`、`production_json.log`，并定时用 API 盘点 |
| PAT 最长有效期、SSH key 强制过期 | Ultimate | `make gitlab-creds` 盘点和吊销 |
| 不可变容器 tag | Ultimate（Beta） | 受保护容器 tag + 部署端验签 |
| 按单个凭据或群组限制来源 IP | 群组 IP 限制要 Premium，也只按网段 | 网络入口只对 VPN 和 runner 开放（上生产时） |

## Jenkins 接入（设计，未部署）

最重要的一条：Jenkins 不进入 Vault 的写路径，vault-config 仍然只由 GitLab CI apply。Jenkins controller 保存所有 Jenkins 凭据和签发 ID token 的私钥，脚本控制台能执行任意代码，插件也常出 CVE；Jenkins 管理员和任何攻破 controller 的人，都等于拿到了 Vault 授予 Jenkins 的所有角色的并集。接入后，Vault 信任的签发方从 GitLab 一个变成 GitLab 加 Jenkins 两个。

| 信任关系 | 做法 | 不用的做法 |
| --- | --- | --- |
| 人员登录 Jenkins | `oic-auth` 插件对接 GitLab OIDC，从 userinfo 读 `groups`，按 `access/jenkins/*` 授权 | Jenkins 本地账号 |
| Jenkins 拉代码、回写构建状态 | 组访问令牌：Developer，`api` scope，到期并轮换，只覆盖 Jenkins 要构建的仓库（不含 `acme/vault-config`、`access/*`）；webhook 带 secret token | root 或个人 PAT |
| Jenkins 作业读 Vault 秘密 | 按用途选，见下表 | AppRole：`secret_id` 是静态秘密 |

**Vault 认证**：HashiCorp Well-Architected Framework 认为 Jenkins 没有唯一首选，集群内 agent 的 Kubernetes 认证评级最高，JWT/OIDC 高，AppRole 中等。

| 用途 | 认证方式 | 原因 |
| --- | --- | --- |
| 文件夹级的只读秘密（测试库只读账号、推镜像的凭据） | Kubernetes 认证：每个文件夹一个 agent 命名空间和 SA，Jenkins 的 Kubernetes cloud 只开放给对应文件夹 | 平台身份，没有要分发的秘密 |
| 只允许 main 构建拿的角色 | JWT：`oidc-provider` 插件给每次构建签 ID token，Vault 新挂载点 `auth/jenkins`，角色用 `bound_subject` 精确绑定作业 URL（含分支）；流水线里 `vault write auth/jenkins/login jwt=…` | 同一个 multibranch 项目里 main 和 MR 构建共用文件夹和 cloud，Jenkinsfile 还能在 `podTemplate` 里指定 SA，Kubernetes 身份分不清是 main 还是 MR |

两种角色都只给应用级只读，设 `token_bound_cidrs` 为 agent 网段，用 15 分钟的 batch token；从 agent 认证，不由 controller 替所有作业认证。

**GitLab 的 `ref_protected` 替我们挡住、Jenkins 里要自己挡的**

- Replay：有 Run/Replay 权限的人能在 main 作业的上下文里运行改过的流水线脚本，拿到 main 的 ID token。Job/Configure 默认带着这个权限，非核心人员两者都不给。
- 改作业配置：能配置 multibranch 项目的人能换掉源仓库，作业 URL 和 `sub` 都不变。作业用 Job DSL 或 JCasC 写成代码。
- MR 和 fork 构建：`MR-*` 作业不给 Vault 角色，最多给测试用的角色；fork 的 MR 只用目标分支的 Jenkinsfile。
- controller：内置节点 0 个执行器；agent 是临时 Pod，放在单独的命名空间，PSA `restricted`。
- 应急：`gitlab-disconnect` 改成通用的"断开某个签发方"，Jenkins 被攻破时删除 `auth/jenkins` 下的角色。

**组树**

```text
access/jenkins/
├── admins                               → Overall/Administer（≈ 全部 Jenkins 凭据 + 签名私钥，人数最少，按核心人员保护）
└── folders/<文件夹>/{maintainers,users}  → 该文件夹的 Read/Build，没有 Replay、Configure
```

**离职**：要求和检查见「GitLab 权限分级」的"离职：流水线不受影响"。Jenkins 侧补三条：凭据只用机器人令牌；Authorize Project 每个文件夹一个服务身份，不以人的身份运行；离职时删除此人的 Jenkins API token。

供应链：Jenkins 只做 CI（构建、测试、推镜像并签名），部署交给 Argo CD，部署端验签。这样 Jenkins 不持有集群凭据，被攻破也不能直接上线。

待确认：`oidc-provider` 插件的默认 claim（README 只说 `sub` 默认是作业 URL、默认带构建号）；Vault 能否访问 Jenkins 的 discovery 地址（`<Jenkins>/oidc/.well-known/openid-configuration`）。

## 身份提供方演进

现在用 GitLab 当人员的 IdP，以后换成独立的 IdP（自建 Keycloak，或公司已有的 Entra、Okta、Google Workspace）。要换的只有人员登录：GitLab CI、Jenkins 的 JWT 和 Kubernetes 身份都是工作负载身份，Vault 的策略也不动。目标是让切换只改配置，不做迁移。

**换 IdP 时会断的地方，现在就做准备**

| 会断什么 | 准备 | 状态 |
| --- | --- | --- |
| 组名字符串：Vault 群组别名、Argo CD 的 `policy.csv`、Jenkins 授权表都按字符串匹配；新 IdP 的写法可能不同，例如 Keycloak 开启完整路径时发 `/access/vault/admins` | `access/<工具>/<角色>` 是命名约定；切换时让新 IdP 发出相同的字符串，做不到就在映射层统一改一次 | 约定已定 |
| 用户 ID：Vault 按 GitLab 的 `sub` 建实体，新 IdP 的 `sub` 不同，每个人会变成新实体，实体上的 Login MFA 登记、禁用状态、审计历史都会断 | 实体由 Vault 在每人首次登录时按 GitLab `sub` 建好（引导时由 root 预建），MFA 种子挂在实体上；切换时给同一实体再挂新 IdP 的别名（每个挂载点一个）。挂别名是改身份绑定，vault-operator 没有这个权限，只能在 break-glass 下做或写进 Layer 0 | 实体与 MFA 已实施；挂新别名在切换时做 |
| 人员清单 | 清单是数据（`bootstrap/gitlab` 的 `users` 变量），GitLab 只是读它的一方，以后换成 IdP 的 Terraform provider 读同一份 | 已具备 |
| claim | 只用标准 claim：`sub`、`groups`、`preferred_username`、`email`、`name`，不用 `groups_direct`、`https://gitlab.org/claims/groups/*` | 已具备 |
| 登录入口 | Argo CD 经 Dex，换 connector 即可；Jenkins 同一时间只能有一个安全域，切换时保留本地应急管理员 | 设计 |

**切换步骤**（并行运行，不停机）

1. 新 IdP 按同一份清单建组、加人。
2. Vault 在 Layer 0 新开一个挂载点（如 `auth/idp`），Layer 1 给它建一套外部群组，绑定相同的策略；两条登录路径并存一段时间。
3. Dex 同时配两个 connector；Jenkins 在约定的窗口切换。
4. GitLab 自己的登录也改走新 IdP，按邮箱关联已有账号，项目成员关系不变。
5. 审计日志里没人再走旧路径后，删除 GitLab 的人员 OIDC 角色和 GitLab 里的 `access/` 组树。

**过渡期的已接受风险**：GitLab 失守时，Vault、Argo CD、Jenkins 的人员登录一起失守。补偿：Vault Login MFA（不依赖 GitLab，过渡期最有价值，优先实施）；会话 8 小时、凭据盘点、Admin Mode；三个工具各留一个平时禁用、不依赖 GitLab 的应急账号；Jenkins 和 Argo CD 的管理员组保持最小。

**触发条件**（满足任意一条就切换）：进入生产或开始处理真实数据；要给没有 GitLab 账号的人开权限（外包、审计）；需要 WebAuthn、跟随 HR 系统自动入离职、访问评审或限时授权；公司已有可接入的 IdP（这种情况成本很低，尽早切）。

## 业界参考

没有哪份公开资料正好讲 GitLab、Vault、Argo CD、Jenkins 合在一起的权限模型，但每个环节都有权威做法（2026-12-03 查阅）：

| 环节 | 业界做法 | 和本设计比 |
| --- | --- | --- |
| 授权组 | AD 的 AGDLP：人进角色组，角色组嵌进资源组，权限只授给资源组 | `access/<工具>/*` 相当于资源组。GitLab 嵌套不了（社区反馈：组共享得到的成员资格不进 `groups` claim），所以人直接进叶子组，角色层放在 Terraform 人员清单 |
| CI 访问 Vault | GitLab `id_tokens` + Vault JWT，按 `project_path`、`ref`、`ref_type` 等绑定（GitLab 文档、HashiCorp WAF）；GitLab 自己的基础设施也这样用 | 一致。WAF 示例还绑定 `pipeline_source=push`，收益有限：偷到 PAT 的人仍能在 push 流水线里点 apply |
| Jenkins 访问 Vault | HashiCorp WAF：没有唯一首选；Kubernetes 认证对集群内 agent 评级最高，JWT/OIDC 高，AppRole 中等；从 agent 认证 | 见「Jenkins 接入（设计）」 |
| 应用访问 Vault | HashiCorp Validated Design：平台身份优先，trusted orchestrator 其次，AppRole 最后 | 一致，demo-app 用 Kubernetes 认证 |
| Argo CD 与秘密 | Argo CD 文档不推荐 secret 注入插件（生成的清单连同秘密缓存在 Redis，经 repo-server 也能取到），推荐在目标集群里取秘密 | 一致，Argo CD 不拿 Vault token；要防的是「统一授权组树」里的间接权限 |
| Argo CD 授权 | `g, <group>, <role>`，AppProject 角色，收紧 `policy.default` | ADR-0002 已按此设计 |
| 威胁清单 | OWASP Top 10 CI/CD Security Risks；CISA/NSA《Defending CI/CD Environments》（2023） | 加固表的「OWASP」列 |
| 供应链 | SLSA、CNCF Secure Software Factory、NIST SP 800-204D：构建隔离、签名与出处证明、部署前验证 | 现在只有 SBOM 和扫描；Jenkins 接入后做签名与验签 |

资料：

- [OWASP Top 10 CI/CD Security Risks](https://owasp.org/www-project-top-10-ci-cd-security-risks/)
- [CISA/NSA: Defending CI/CD Environments](https://media.defense.gov/2023/Jun/28/2003249466/-1/-1/0/CSI_DEFENDING_CI_CD_ENVIRONMENTS.PDF)
- [HashiCorp WAF: CI/CD secrets — Jenkins](https://developer.hashicorp.com/well-architected-framework/secure-systems/secure-applications/ci-cd-secrets/jenkins)、[— GitLab](https://developer.hashicorp.com/well-architected-framework/secure-systems/secure-applications/ci-cd-secrets/gitlab)
- [HashiCorp Validated Design: Authentication for applications](https://developer.hashicorp.com/validated-designs/vault-operating-guides-adoption/authentication-for-applications)
- [GitLab: Use HashiCorp Vault secrets in GitLab CI/CD](https://docs.gitlab.com/ci/secrets/hashicorp_vault)、[GitLab Handbook: external secret storage](https://handbook.gitlab.com/handbook/security/external-secret-storage)
- [GitLab as OpenID Connect identity provider](https://docs.gitlab.com/integration/openid_connect_provider)、[MR 27264：groups claim 不区分角色](https://gitlab.com/gitlab-org/gitlab/-/merge_requests/27264)、[论坛：组共享不进 groups claim](https://forum.gitlab.com/t/groups-claim-does-not-include-access-to-shared-groups/94823)
- [GitLab: Protected container tags](https://docs.gitlab.com/user/packages/container_registry/protected_container_tags/)、[Security telemetry](https://docs.gitlab.com/security/security_telemetry/)、[Job artifacts](https://docs.gitlab.com/ci/jobs/job_artifacts)
- [Argo CD: RBAC](https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/)、[Secret Management](https://argo-cd.readthedocs.io/en/latest/operator-manual/secret-management/)
- [Jenkins oidc-provider](https://github.com/jenkinsci/oidc-provider-plugin)、[oic-auth](https://plugins.jenkins.io/oic-auth)
- [AGDLP](https://en.wikipedia.org/wiki/AGDLP)、[CNCF Secure Software Factory](https://tag-security.cncf.io/community/working-groups/supply-chain-security/secure-software-factory/secure-software-factory/)、[NIST SP 800-204D](https://csrc.nist.gov/pubs/sp/800/204/d/final)

## 安全考量与生产化差距

本 demo 为了在笔记本上一键跑通做了以下简化；上生产前逐项补齐。

| 简化项 | 风险 | 生产做法 |
| --- | --- | --- |
| 全链路 HTTP | token、client secret、DB 密码明文传输 | Vault/GitLab/MySQL 全部 TLS（cert-manager + 内部 CA），Vault 配置 `oidc_discovery_ca_pem`，MySQL `require_secure_transport` |
| Shamir key 与引导产物存在同一台机器 `.secrets/` | 单点泄露即全部失守 | 云 KMS / HSM auto-unseal；recovery key 用各自 PGP 公钥加密分发给不同 keyholder |
| Vault 单副本 | 不可用即所有应用拿不到新凭据 | Raft 3/5 节点 + 反亲和 + PDB，定时 Raft 快照到对象存储 |
| GitLab bootstrap state 含用户初始密码；TOTP 种子也存在 .secrets/ | 本地文件泄露；密码和 TOTP 种子放在一起，两个因素退化成一个 | 真实环境 GitLab 已存在，用户来自企业 IdP；每人用自己的认证器或 WebAuthn 硬件密钥，种子不出设备 |
| 2FA 只拦截交互式登录 | PAT、会话 cookie、CI job token 不再经过 2FA；GitLab 实例被攻破时（可拿到 CI JWT 签名私钥），2FA 不起作用，而 Vault 写权限只取决于 GitLab | 定期清理 PAT（CE 不能设最长有效期）；人员身份改由企业 IdP 签发；apply 需要 GitLab 之外的签名或审批 |
| GitLab CE 无法强制 MR 审批人数 | 单人可自提自合 | Premium 的 approval rules + CODEOWNERS，或引入外部策略检查；protected environment 限制 apply 人 |
| Runner 与业务同集群、流水线镜像按 tag 拉取 | 恶意镜像或越权流水线影响集群 | 专用 Runner 集群、镜像 digest 固定并签名验证（cosign）、限制 Runner 只服务受保护分支 |
| 审计日志只在 stdout | Pod 重建后丢失，可被有集群权限的人忽略 | 至少两个 audit device，推到 SIEM 并设告警（root 登录、policy 变更、大量 lease 失败） |
| 依赖公网 nip.io | DNS 劫持或不可用 | 内部 DNS 域名 |
| Redis / Couchbase 中 Vault 的账号能给别人授权 | 等同管理员；Vault 或其 Layer 1 被滥用即可签出任意数据权限的用户 | Couchbase 企业版用 security\_admin + collection 级角色；MR 评审清单把 Redis rules / Couchbase roles 当作真正的边界，可再加 CI 策略检查（conftest 检查 plan） |
| Redis、Couchbase、ClickHouse 连接不走 TLS | 动态密码在集群网络中明文传输 | Redis TLS、`couchbases://`、ClickHouse 9440 secure 端口；Kafka 已全程 mTLS |
| Kafka 根 CA 在 Vault 内生成；broker 证书只在 Pod 启动时签发 | CA 只受 Vault 保护；broker 证书轮换需要重启 | 离线根 CA + Vault 中间 CA；broker 证书由 Agent 续签后动态重载 keystore |
| ClickHouse 插件是社区维护，依赖由本仓库自行升级 | 上游不修 CVE 时要自己跟进 | 定期升级依赖（Renovate）并重算 SHA256SUMS；或改用有官方插件的数据库 |

## 验证方案

2026-12-02 在本机（OrbStack，arm64）上全部通过。只有 MySQL 时：`make verify` 36/36（连续 3 次），`make verify-rotation` 另加 3 项轮换检查。接入 Redis、Couchbase、ClickHouse、Kafka 后：`make verify` 78/78；`make verify-rotation` 共 83 项全部通过，新增的 2 项验证 Kafka 证书在旧证书过期前已续签，且旧证书过期后消息仍能写入。2026-12-03 开启 GitLab 两步验证与 Admin Mode 后，make verify 增至 84 项并全部通过。首次运行有 4 项失败，都与本改动无关：数据存储检查只采样 6 次请求，碰巧全落在同一个 Pod；Vault 容器日志已轮转，最近又没有流水线登录，审计中找不到 pipeline_id。触发一次 main 流水线后重跑，全部通过。`make demo-mr` 跑完了整个 MR 流程，扩展组件的 Layer 1 变更也经 MR !3–!5 合入。`make lint` 和 `make scan` 均无告警。2026-12-03 在分支 `feat/gitlab-hardening` 上把运行中的环境迁移到统一授权组树（见「迁移步骤」）后，`make verify` 增至 108 项并全部通过，新增 24 项覆盖授权组树、实例设置、凭据盘点、Runner 隔离、CI 角色的来源地址和一键封禁；加上离职检查后为 113 项，全部通过；`make demo-mr` 跑通（MR !8），这次迁移本身经 MR !6、!7 合入；`make lint` 新增 conftest 单元测试（18 项），全部通过。随后从零重建（`make clean && make up`）发现 2 处只在全新环境出现的问题（见「实施中的关键调整」最后两行），修复后 113 项全部通过；`verify` 也改成能在全新环境上跑：没有 MR 时跳过 MR 流水线检查，demo-app 一直采样到两个 Pod 都应答过，上面提到的“6 次采样碰巧全落在同一个 Pod”不会再出现。开启 Vault Login MFA 后增至 120 项：运行中的环境在一次 break-glass 里 apply Layer 0 并登记，vault-operator 策略经 MR 合入，再以 vault-admin 身份走通新人入职（先被拒并提示本人登录一次 → 本人登录停在 MFA → 登记 → 登录成功 → 重复登记跳过 → `REENROLL=1` 重置）；再从零重建一次，引导时由 root 预建 3 个实体并登记，之后的 OIDC 登录落在预建实体上，`make demo-mr` 跑通，`make verify` 120 项全部通过。conftest 单元测试 20 项。OIDC 登录由脚本模拟浏览器完成（登录 GitLab：密码 + TOTP 验证码 → 授权 → 回调 Vault）。

| 领域 | 自动检查的内容 |
| --- | --- |
| DNS / 网络 | 集群内 `gitlab.127.0.0.1.nip.io` 解析到 Service，Vault Pod 拿到的 issuer 与外部一致 |
| GitLab 登录 | 对所有人（含管理员）强制 2FA、无宽限期，Admin Mode 已开启；root 和演示用户都已登记 2FA；不带 `admin_mode` scope 的 root PAT 调管理 API 返回 403、调普通 API 返回 200；密码正确但验证码错误时 GitLab 拒绝登录 |
| 身份 | alice → `vault-operator`，bob → `app-developer`，carol → `dba`（分别来自 `access/vault/admins`、`app-team`、`dba`）；eve（只在代码协作组 `acme/developers`）和 root 通过 GitLab 两步验证后仍被 Vault 拒绝：`claim "groups" does not match`；OIDC 角色的 `bound_claims` 是 `["access/vault/*"]` |
| GitLab 授权与实例设置 | 普通用户不能建顶级组；Public 受限；会话 8 小时且从登录起算；feed token 关闭；`access` 的 Owner 只有被封禁的 `access-owner`，`access/vault` 没有直接成员；叶子组成员都是 Guest，alice 的 `api` PAT 往 `access/vault/admins` 加人返回 403；vault-config 的项目成员是 alice Maintainer、bob 和 carol Developer；`gitlab-creds.sh` 盘点没有违规项 |
| 流水线隔离 | `kind-protected` Runner 是 `ref_protected` 且不接无 tag 的作业；最近一条 main 流水线的作业全部跑在它上面，最近一条 MR 流水线的作业一个都没有；main 的 `policy` 作业成功；从宿主机用 CI 角色登录返回 `permission denied`，同样的请求从 Pod 发出则进入 JWT 校验（对照） |
| 离职检查 | eve 没有依赖（退出码 0）；eve 的 PAT 从 Runner 命名空间的 Pod 调用一次 API 后，成为阻断项（退出码 2）；alice 拥有一个活动的计划流水线时是阻断项，并被标出是 `acme/vault-config` 唯一的 Maintainer |
| 应急封禁 | `gitlab-lockout.sh lock bob` 后：GitLab 状态为 blocked，bob 已有的 Vault token 立即返回 403，按实体吊销了他的 token，经 GitLab 拿不到新的 Vault token；`unlock` 后 bob 重新登录，仍是 `app-developer` |
| 最小权限 | alice 写 policy、读 KV、删 audit、给自己的实体加策略均返回 403；bob 取 `app-rw` / `dba-admin` 返回 403；carol 读 KV、取 `app-rw` 返回 403 |
| 人员 DB 凭据 | bob 的 `readonly` 账号能 SELECT，INSERT 被拒；吊销 lease 后账号立即从 `mysql.user` 消失；carol 的 `dba-admin` lease 为 1800s |
| 应用 DB 凭据 | 两个副本各用一个 `v-kubernetes-app-rw-*` 账号；到达 max\_ttl（300s）后换用新账号，旧账号被 DROP，应用不中断 |
| 应用加固 | 跨站 POST 返回 403（CSRF 保护） |
| 凭据卫生 | 初始 root token 返回 403；未残留 break-glass token；MySQL、Redis 的引导密码 Secret 已删除，`.secrets/` 里没有任何存储的引导密码副本；Layer 0 / Layer 1 的 state 不含私钥和存储密码；root 无法经网络登录 |
| NetworkPolicy | 从 default 命名空间探测：Vault 8200 可达（对照），MySQL、Redis、Couchbase、ClickHouse、Kafka 均被拦截 |
| 审计 | 日志含 bob 的用户名和 CI 的 `pipeline_id`，不含明文 DB 密码 |
| 数据存储 | 每个 Pod 在 Redis、Couchbase、ClickHouse 各有独立用户；bob 的 `cache-ro` / `analytics-ro` 能读不能写、越过前缀或读 system 表被拒；bob 拿不到 Couchbase 凭据；撤销后用户立即消失；ClickHouse 插件 sha256 与 `SHA256SUMS` 一致，动态用户带 `VALID UNTIL` |
| Kafka | demo-app 证书 CN=demo-app、10 分钟；bob 签不了；CN=demo-app 只能用 `demo.` 前缀的 topic，不能建 topic、不能列 ACL；自签和过期证书被拒；ACL 与 Terraform 一致 |
| GitOps | MR !2 的只读 plan 显示 `default_ttl 3600 -> 1800`；bob 直推 main 返回 403，合并返回 401，运行 apply 返回 403；alice 审批、合并并手动 apply 成功；新签发的 readonly lease 为 1800s |
| 左移 | terraform fmt/validate、kubeconform、shellcheck、gitleaks、trivy config 全部通过，5 条例外记录在 `.trivyignore.yaml`；镜像扫描未发现可修复的 HIGH/CRITICAL 漏洞，并生成 CycloneDX SBOM |

- [ ] 用真实浏览器登录一次 Vault UI（OIDC → Sign in with GitLab），确认同意页被跳过、拿到的 policy 正确
