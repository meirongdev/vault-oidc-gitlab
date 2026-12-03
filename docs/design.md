# Vault × GitLab OIDC × MySQL 动态凭据 — kind 本地环境设计文档

> 归档自 Claude Docs（https://claude.ai/artifact/9b1s8miHJ1RyfnakwcfNrM），2026-12-03 导出。线上版本可能继续更新，本文件是提交时的快照。

## 背景与目标

在一台笔记本上用 kind 搭出一个可复现的环境：团队成员用 GitLab 账号登录 Vault，按 GitLab 组获得不同权限；应用不再持有固定的 MySQL 密码，而是由 Vault 按需签发、到期自动吊销。

**目标**

1. **统一身份**：Vault 不再分发 root token 或本地用户名密码，所有人通过 GitLab OIDC 登录；GitLab 组成员关系即 Vault 权限，入职/离职只改 GitLab。
2. **协作维护**：按职责拆成三类角色（Vault 管理员、DBA、应用开发），Vault 配置以 Terraform 形式放在 GitLab 项目 `acme/vault-config`（本仓库只存种子），任何组成员都能提 MR，vault-admins 评审合并后由流水线以短期 JWT 身份 apply；人员的 OIDC token 对配置只读，审计日志记录到个人和 pipeline_id。
3. **动态数据库凭据**：示例应用每次拿到的 MySQL 账号都是 Vault 临时创建的，带 TTL；到期 Vault 执行 `DROP USER`，泄露窗口以分钟计。
4. **一键复现**：`make up` 从零拉起全部组件，`make down` 清理。

**非目标**：不做生产级高可用（单副本 Vault、单实例 MySQL）、不启用 TLS、不接入外部 KMS。这些差距在「安全考量与生产化差距」一节列出。

## DevSecOps 原则与落地

核心取舍：人员对 Vault 配置只读，所有写操作经 MR 评审后由流水线以短期 JWT 身份执行；Vault 签发的凭据都有 TTL，引导完成后 Vault 不保留常驻 root token（应急靠法定人数 break-glass）；各存储的应急管理员密码和 GitLab root 密码长期存在，只能从本机登录或只存在 `.secrets/`。

| 实践 | 本 demo 的落地 |
| --- | --- |
| 身份集中 / SSO | 人员一律经 GitLab OIDC 登录 Vault；GitLab 组即权限，移出组或封禁账号即失去访问；GitLab 对所有人（含管理员）强制两步验证、无宽限期，管理操作需在 Admin Mode 下重新认证 |
| 最小权限 / 职责分离 | 3 个人员角色、2 个 CI 角色、2 个工作负载角色（demo-app、Kafka broker），各自独立 policy；人员不能直接改策略和认证配置 |
| 短期凭据 | MySQL 动态账号 TTL 1 分钟（最长 5 分钟）；人员 token 1h；CI token 15 分钟；Pod SA token 10 分钟且绑定 audience `vault` |
| CI 无静态密钥 | GitLab CI `id_tokens` 签发 JWT，Vault JWT 角色绑定 `project_path` + 受保护分支 `main`；MR 流水线只拿只读角色 |
| 配置即代码 + 评审 | Vault 配置是 Terraform，托管在 GitLab 项目 `acme/vault-config`；`main` 受保护只能 MR 合并；state 存 GitLab 托管的 Terraform state（带锁） |
| 秘密不进 Git / State | 引导用的 OIDC client secret、MySQL 初始密码走 Terraform write-only 参数 + ephemeral 变量；KV 秘密值不归 Terraform 管 |
| 安全左移 | 流水线：fmt/validate → gitleaks → trivy config → plan；本地 `make lint` / `make scan`（kubeconform、gitleaks、trivy 镜像扫描 + SBOM） |
| 根凭据最小化 | Vault root token 引导后立即吊销，应急时用 Shamir 2/3 法定人数 `generate-root`；MySQL `vault` 账号在 `rotate-root` 后无人知道密码；MySQL root 仅限 localhost |
| 运行时加固 | Pod Security Admission（应用与 MySQL 为 `restricted`）、非 root、只读根文件系统、distroless 镜像、数据存储和 demo-app 的 NetworkPolicy 白名单（Vault、GitLab、Runner 命名空间未加限制） |
| 可审计 | Vault audit device 输出到 stdout，日志带 GitLab 用户名或 CI pipeline 元数据；MySQL 动态用户名含角色与调用方前缀 |
| 供应链 | 镜像、Helm chart、provider 全部固定版本，提交 `.terraform.lock.hcl` |

## 总体架构

单节点 kind 集群里跑 9 个命名空间（MySQL 基础部分 5 个：gitlab、gitlab-runner、vault、mysql、demo-app；扩展组件另加 redis、couchbase、clickhouse、kafka）；宿主机只通过 3 个绑定在 127.0.0.1 的端口访问，GitLab 与 Vault 在集群内外使用同一个 URL，保证 OIDC issuer 一致。

| 组件 | 命名空间 | 部署方式 | 宿主机地址 | PSA 级别 |
| --- | --- | --- | --- | --- |
| GitLab CE 19.6.2 | `gitlab` | Omnibus 镜像单 Pod StatefulSet（关闭 Prometheus、Registry、KAS 以节省内存） | http://gitlab.127.0.0.1.nip.io:8929 | baseline |
| GitLab Runner 19.6.1 | `gitlab-runner` | 官方 Helm chart，Kubernetes executor | — | baseline |
| Vault 2.2.2 | `vault` | 官方 Helm chart 0.35.0，Raft 集成存储，Agent Injector | http://vault.127.0.0.1.nip.io:8200 | restricted |
| MySQL 8.4.13 | `mysql` | StatefulSet + PVC，root 仅限 localhost | — | restricted |
| demo-app（Go） | `demo-app` | Deployment ×2，Vault Agent sidecar | http://localhost:8080 | restricted |

**为什么 GitLab 用 Omnibus 而不是 GitLab Helm chart**：官方 chart 拆成十多个组件，在笔记本上需要 8 GB 以上内存；Omnibus 单容器约 3–4 GB，足以提供 OIDC、Git、CI 和 Terraform state。生产环境应换回 chart 或独立部署。

**DNS 与端口**：

- 宿主机：`*.127.0.0.1.nip.io` 由公共 DNS 解析到 127.0.0.1，经 kind `extraPortMappings`（8929→30929、8200→30820、8080→30080）进入 NodePort。nip.io 不可用时在 `/etc/hosts` 加三行即可（gitlab、vault、kafka；kafka 供宿主机上的 Terraform 经 port-forward 连 Kafka）。
- 集群内：CoreDNS `rewrite` 把 `gitlab.127.0.0.1.nip.io` 改写到 `gitlab.gitlab.svc`，把 `vault.127.0.0.1.nip.io` 改写到 `vault.vault.svc`，把 `kafka.127.0.0.1.nip.io` 改写到 `kafka.kafka.svc`；Service 端口与宿主机端口相同，所以同一个 URL 两边都通。
- 这样 Vault 拉取 OIDC discovery、Runner 克隆代码、CI 任务访问 Vault 都用对外的规范地址，JWT 的 `iss` 与 `aud` 无需区分内外。

**所有身份都来自 GitLab，所有数据库账号都由 Vault 临时签发**（架构 · MySQL 基础部分的 5 个命名空间，7 条调用关系；扩展组件见后文）

```mermaid
flowchart TB
  host["宿主机（端口只绑 127.0.0.1）<br/>浏览器 · vault CLI · kubectl"]
  subgraph kind["kind 集群 · CoreDNS 把 *.127.0.0.1.nip.io 改写到集群内 Service，内外同一 URL"]
    gitlab["<b>GitLab CE 19.6</b><br/>ns gitlab · :8929<br/>OIDC 提供方 · Git 仓库<br/>CI · Terraform state"]
    vault["<b>Vault 2.2</b><br/>ns vault · :8200<br/>OIDC / JWT / K8s 认证<br/>database 引擎 · 审计日志"]
    app["<b>demo-app ×2</b><br/>ns demo-app · :8080<br/>Go 应用 + Vault Agent<br/>tmpfs 中的 db.json"]
    runner["<b>GitLab Runner</b><br/>ns gitlab-runner<br/>作业 Pod 运行 terraform"]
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
4. Runner 作业 → Vault：用 id_token 登录 auth/gitlab-ci，MR 只读 plan，main 才能 apply
5. Vault Agent → Vault：K8s auth（audience=vault），读取 database/creds/app-rw
6. Vault → MySQL：签发时 CREATE USER，租约到期或吊销时 DROP USER
7. demo-app → MySQL：用临时账号读写 demo 库，凭据文件变化即换连接池

> 此图为基础架构；Redis、Couchbase、ClickHouse、Kafka 见「扩展组件」一节。

Vault 是唯一的信任中枢：人员和流水线的身份来自 GitLab，应用的身份来自 Kubernetes，数据库账号全部由 Vault 现签现删。

## 身份与权限模型

GitLab 组成员关系是唯一的授权来源：Vault 用 external group + group alias 把 OIDC `groups` claim 映射到 policy，人员登录角色本身只带 `default`。

| GitLab 组 | 示例成员 | Vault policy | 能做什么 | 不能做什么 |
| --- | --- | --- | --- | --- |
| `acme/vault-admins` | alice | `vault-operator` | 读取全部配置、查看/吊销租约（应急）、拍 Raft 快照；在 GitLab 上是 vault-config 的 Maintainer，负责合并 MR | 直接改 policy / auth / 引擎；读 KV 秘密值；签发应用 DB 凭据 |
| `acme/dba` | carol | `dba` | 签发 `dba-admin`（30 分钟）与 `readonly` DB 凭据；查看 DB 角色与连接配置；提 MR 改角色 | 签发 `app-rw`；合并 MR |
| `acme/app-team` | bob | `app-developer` | 读写 `kv/demo-app/*` 静态配置；签发 `readonly` DB 凭据；提 MR | 签发 `app-rw` / `dba-admin`；合并 MR |

机器身份与人员分开：

| 调用方 | 认证方式 | 绑定条件 | policy | token TTL |
| --- | --- | --- | --- | --- |
| MR / 分支流水线 | JWT `auth/gitlab-ci`，角色 `vault-config-plan` | `project_path=acme/vault-config`，`aud` = Vault URL | `vault-config-plan`（只读配置） | 10 分钟 |
| main 分支流水线 | JWT `auth/gitlab-ci`，角色 `vault-config-apply` | 上述 + `ref=main`、`ref_protected=true` | `vault-config-apply`（只授予 Layer 1 管理的路径，不授予 KV 数据与 DB 凭据；但能写其他策略，见「威胁模型与安全加固」） | 15 分钟 |
| demo-app Pod | Kubernetes auth，角色 `demo-app` | SA `demo-app` + 命名空间 `demo-app` + audience `vault` | `demo-app`（`app-rw` 凭据 + 应用 KV） | 1h |

**人员登录流程**（Vault UI 或 `vault login -method=oidc`）：

1. Vault 生成带 state/nonce 的授权 URL，浏览器跳到 GitLab `/oauth/authorize`（scope `openid profile email`，应用标记为 trusted，不弹同意页）。
2. 用户在 GitLab 用密码 + TOTP 验证码登录后带 code 回调 Vault；Vault 用 client secret 换 ID token，并调 userinfo 拿到 `groups`。
3. Vault 校验 `bound_claims`：`groups` 必须匹配 `acme/*`，不在任何子组的人登录即失败。
4. 以 `sub`（不可变的 GitLab 用户 ID）为实体别名，`preferred_username`/`email` 写入元数据供审计；按 `groups` 匹配 external group，叠加 policy。
5. 发放 token：TTL 1h，最长 8h；离开组后旧 token 仍可续期到 8h（续期不重新检查群组），紧急时由 operator 按实体吊销。

**注意**：GitLab 的 `groups` 会向下继承——父组 `acme` 的成员自动出现在所有子组里。因此只把人放进叶子组，`acme` 本身只保留管理员。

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
3. **gitlab-bootstrap**：Terraform 创建组 `acme` 及三个子组、用户 alice/bob/carol/eve（eve 不在任何子组，用于反向测试）、OIDC 应用（confidential，scope 仅 `openid profile email`，标为 trusted 免同意页）、带流水线护栏的项目 `acme/vault-config`、instance Runner；关闭注册，默认私有可见性；对所有人（含管理员）强制两步验证、无宽限期，并开启 Admin Mode。随后经 `gitlab-rails runner` 为 root 和演示用户登记 TOTP（种子经 stdin 传入，存于 `.secrets/gitlab-totp.json`）。
4. **runner**：Helm 安装 Runner（Kubernetes executor，非特权）。放在 Vault 之前，第 7 步推送代码后流水线就能跑。
5. **mysql / redis / couchbase / clickhouse**：各自生成 Vault 管理账号的一次性引导密码（K8s Secret），部署 StatefulSet；MySQL root 与 ClickHouse `default` 只允许 localhost 登录，Redis `default` 关闭，Couchbase `Administrator` 只用于 break-glass。
6. **vault**：先构建并校验数据库插件镜像（`plugins.sh`），再 Helm 安装，`sys/init`（Shamir 3 份 / 门限 2），unseal。
7. **vault-bootstrap**：用初始 root token 先 apply Layer 0（`bootstrap/vault`：各数据存储连接并 rotate-root、按 sha256 注册 ClickHouse 插件、Kafka CA 与 broker 身份），随即删除各存储的引导密码 Secret 和本地副本；部署 Kafka，写入种子 KV，再 apply Layer 1（`vault-config`，state 写入 GitLab 托管 state，宿主机经 port-forward 连 Kafka）；然后把 `vault-config/` 推到 GitLab、打开 `main` 分支保护，**最后吊销 root token**。第一条 main 流水线的 plan 应为 “No changes”。
8. **app**：构建镜像、Trivy 扫描并生成 SBOM、`kind load`、部署。

其他目标：`make verify` / `make verify-rotation`（端到端验证）、`make demo-mr`（自动走一遍 MR 变更流程）、`make mr-sync TITLE=… FILES=…`（把本地改过的 Layer 1 文件经 MR 同步到 GitLab）、`make lint` / `make scan`（左移检查）、`make unseal`（Vault Pod 重启后）、`make break-glass` → `make vault-layer0` → `make break-glass-end`（修改 Layer 0）、`make login AS=bob`、`make otp AS=bob`（GitLab 两步验证码）、`make db-users`、`make preload`（节点内拉镜像慢时）、`make redis` / `couchbase` / `clickhouse` / `kafka` / `plugins`（单独重新部署某个组件）、`make down` / `make clean`。

## 团队协作日常流程

维护 Vault = 给 `acme/vault-config` 提 MR：任何组成员都能提，流水线给出扫描结果和 plan，vault-admins 评审合并后手动触发 apply。

**只有受保护的 main 才拿得到 Vault 写权限**（Vault 配置变更流程 · 2 条泳道）

```mermaid
flowchart TB
  subgraph mr["MR 分支 · 任何组成员都能提 · 流水线只拿只读角色"]
    direction LR
    a["<b>开分支提 MR</b><br/>alice / bob / carol<br/>改 policy、角色、TTL"] --> b["<b>校验与扫描</b><br/>fmt · validate<br/>gitleaks · trivy"]
    b --> c["<b>terraform plan</b><br/>JWT 角色：只读 plan<br/>结果显示在 MR 小部件"]
    c --> d["<b>评审并合并</b><br/>仅 vault-admins<br/>流水线须成功"]
  end
  subgraph main["受保护的 main · 只有 vault-admins 能合并 · 只有这里拿得到写角色"]
    direction LR
    e["<b>main 流水线</b><br/>扫描 + plan<br/>生成计划文件"] --> f["<b>手动触发 apply</b><br/>JWT 角色：apply<br/>仅受保护的 main"]
    f --> g["<b>配置生效</b><br/>state 加锁写回 GitLab<br/>审计含 pipeline_id"]
  end
  d -->|"合并到 main"| e
```

MR 流水线运行的是提交者可以修改的代码，所以只拿只读角色；写角色只绑定受保护的 main，并且由 vault-admins 手动触发 apply。

| 场景 | 谁 | 怎么做 | 生效时间 |
| --- | --- | --- | --- |
| 新人入职 | GitLab 组 Owner | 把人加进对应子组 | 下次登录 Vault |
| 离职 / 转岗 | GitLab 组 Owner | 移出子组或封禁账号；紧急时 operator 吊销该实体的 token | 新登录立即失败，旧 token 默认 1h 过期，但可续期到 8h（续期不重新检查 GitLab 群组） |
| 改 policy / 新增 DB 角色 | 任何成员提 MR，vault-admins 合并 | MR → 流水线（只读 plan）→ 评审 → 合并 → main 流水线手动 apply | apply 完成 |
| 改应用静态配置 | app-team | 在 Vault UI 改 `kv/demo-app/config`（秘密值不进 Git） | Agent 30 秒内重渲染 |
| 临时查库 | app-team / dba | `vault read database/creds/readonly` | 立即，1h 后自动删除账号 |
| 凭据泄露 | vault-admins | `vault lease revoke -prefix database/creds/<role>` | 立即 |
| Vault 全面故障 | 至少 2 名 keyholder | `make break-glass`：用 2 份 unseal key 生成临时 root，用完即吊销 | 应急 |

**流水线护栏**

- `main` 禁止直接 push，只有 Maintainer（vault-admins）能合并和运行 apply；开启“流水线成功才能合并”和“讨论解决才能合并”。
- MR 流水线跑的是提交者可以修改的代码，因此只拿得到只读角色；写权限只绑定受保护的 `main`。
- apply 使用同一流水线里 plan 产出的计划文件，`resource_group` 串行化，state 锁防并发；plan 摘要显示在 MR 的 Terraform 小部件里。
- 项目设置 `ci_pipeline_variables_minimum_override_role = no_one_allowed`（不能临时注入 `TF_VAR_*`），`ci_forward_deployment_enabled = false`（过期的 apply 作业不能运行）。
- 流水线的 token 不能直接修改 Layer 0：audit、auth 方法配置和它自己的 JWT 角色与策略都不在 `vault-config` 里。但 apply 角色能写策略并把策略绑到身份上，间接等同 root，见「威胁模型与安全加固」。
- 审计日志里能看到：人员操作带 GitLab 用户名，流水线操作带 `user_login`、`pipeline_id`、`ref`。

## 实施中的关键调整

落地时有 26 处与初稿不同或需要补充（第 11–22 处来自扩展组件，后 4 处来自 GitLab 两步验证与 Admin Mode），最重要的是把 Vault 配置拆成两层：Layer 0 只能用 root / break-glass 修改，Layer 1 走 MR 流水线。

| 发现 | 影响 | 处理 |
| --- | --- | --- |
| Vault 的 JWT/OIDC auth 配置是整体覆盖写入；write-only 的 client secret 只在提供时才发送 | 流水线无法安全地托管 auth 方法配置；合并的 MR 理论上可以关闭审计或扩大流水线自身权限 | 拆成两层。Layer 0 `bootstrap/vault`：audit、auth 方法配置、CI 自身的 JWT 角色与策略、数据存储连接、插件注册、Kafka CA 与 broker 身份，只能 `make break-glass` → `make vault-layer0` 修改。Layer 1 `vault-config`：策略、群组映射、OIDC/k8s 角色、数据存储角色、Kafka ACL，走 MR。拆分只挡住直接修改：apply 仍能写策略并绑定身份，间接提权，见「威胁模型与安全加固」 |
| Vault 2.x 默认要求 token 才能调用 `generate-root` | 没有常驻 root、IdP 又故障时，break-glass 无法使用 | 服务器配置 `enable_unauthenticated_access = ["generate-root"]`；每次尝试仍写入审计日志 |
| GitLab 群组共享给项目时，有效权限取共享角色与该成员在组内角色中较低的一个 | alice 实际只有 Developer 权限，合并时返回 401 | vault-admins 成员在其组内设为 Maintainer。代价是他们能往 vault-admins 加人；成员由 `bootstrap/gitlab` 管理，漂移会在 plan 中暴露，生产环境改用 IdP 群组同步 |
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

## 威胁模型与安全加固

GitLab 在 Vault 的可信计算基里：谁能让 GitLab 替他签发 ID token 或 CI JWT，谁就拿到对应的 Vault 权限；能合并并 apply `vault-config` 的人实际等同 root。2FA 和 Admin Mode 只堵住了偷到密码这一种情况，下面按凭据列出还剩什么，再按层给出加固措施。

**为什么 Layer 1 的 apply 等同 root**

- `vault-config-apply` 策略能写除 `vault-config-*`、`default`、`kafka-broker` 以外的任意策略，也能创建 identity 群组和群组别名、OIDC 角色、Kubernetes 角色。
- 一条合并后被 apply 的 MR 可以新建一条 `path "*"` 带 `sudo` 的策略，绑到攻击者能登录的身份上，再用这个身份改 Layer 0：关审计、改 CI 自己的角色。
- Vault 社区版不能按内容限制策略（Sentinel、Control Groups 是企业版功能）。两层拆分防的是误操作和单个 MR 直接越权，防不住恶意合并。

**各类凭据泄漏后能走多远**（2026-12-03 在本环境核对）

| 攻击者拿到 | 能做到 | 2FA 能否拦截 | 现状 |
| --- | --- | --- | --- |
| 密码 | 登录不了网页；开启 2FA 后，密码也不能用于 Git over HTTPS 和 API | 能 | 已对所有人强制 2FA，无宽限期 |
| 会话 cookie | 等同本人已登录：能完成 Vault OIDC 登录，拿到本人的 Vault 权限；vault-admins 的 cookie 还能合并并 apply | 不能 | 会话有效期 7 天（`session_expire_delay` = 10080 分钟） |
| PAT（`api` scope） | 全程用 API 提交、开 MR、合并、启动 apply（`make demo-mr` 就是这样跑的）；vault-admins 的 PAT 还能往 `acme/vault-admins` 加人；不能登录 Vault | 不能 | PAT 必须设过期时间；CE 不能限制最长有效期，也不能给 PAT 绑定来源 IP |
| SSH key | 推分支；按 GitLab 文档，Maintainer 还能用 push options 建 MR 并设为流水线通过后自动合并（CE 不强制审批；未实测）；启动不了手动的 apply | 不能 | 本环境没有暴露 SSH，也没有人登记 SSH key |
| plan 作业的 CI JWT | MR 里的代码能在 plan 作业里把 JWT 发出去；它只能换只读的 plan 角色，短时有效 | 不适用 | 角色未绑定来源网段 |
| GitLab 管理员或实例本身 | 管理员能替任何人签发 PAT、改群组成员；拿到服务器或数据库，还能用 CI JWT 的签名私钥伪造任意 ref 的 JWT，直接以 apply 角色登录 Vault | 不能（Admin Mode 只让管理员 PAT 多要一个 `admin_mode` scope） | 无缓解 |

**加固措施**（状态随实施更新）

| 层 | 措施 | 防住什么 | 状态 |
| --- | --- | --- | --- |
| 身份 | 对所有人（含管理员）强制 2FA，无宽限期 | 只偷到密码 | 已实施 |
| 身份 | Admin Mode：管理操作要重新验证，管理员 PAT 要带 `admin_mode` scope | 管理员的普通会话或普通 PAT 被盗 | 已实施 |
| 身份 | PAT 必须设过期时间 | 永不过期的 token | 已实施 |
| 身份 | 会话有效期从 7 天缩到 8 小时（`session_expire_delay` = 480） | 偷来的 cookie 长期可用 | 待实施 |
| 身份 | 凭据清理：定时用管理 API 吊销超过 7 天的 PAT、vault-admins 持有的 `api` PAT、没设过期时间的 SSH key；`make verify` 做同样的检查 | 遗留的长期凭据；CE 没有最长有效期设置（Ultimate 功能） | 待实施 |
| 身份 | Vault Login MFA：`auth/oidc` 强制 TOTP，种子存在 Vault，配置放 Layer 0（见下文） | GitLab 被攻破、会话被盗或有人被加进 GitLab 群组后，以人员身份登录 Vault | 待实施 |
| 身份 | WebAuthn 硬件密钥代替 TOTP | 钓鱼页面实时转发验证码；TOTP 种子和密码放在一起 | 上生产时 |
| 身份 | 人员身份由企业 IdP 签发，GitLab 和 Vault 的群组都从 IdP 同步 | 在 GitLab 里改群组成员即可提权 | 上生产时 |
| 网络 | GitLab 的 HTTPS 和 SSH 只对 VPN、零信任代理和 runner 开放 | 泄漏的 PAT、SSH key、cookie 在公司网络外使用（CE 不能按单个凭据限 IP；群组 IP 限制要 Premium，也只按网段） | 上生产时 |
| 网络 | 零信任代理：每个请求都要 SSO 和受管设备证书 | 凭据离开受管设备后使用 | 上生产时 |
| 网络 | Layer 0 的 `vault-config-plan`、`vault-config-apply` 设 `token_bound_cidrs` = runner 的 Pod 网段（kind 默认 `10.244.0.0/16`） | 被偷的 CI JWT 在集群外登录 Vault | 待实施 |
| 变更控制 | apply 需要 GitLab 之外的因素：合并后由 vault-admin 用硬件密钥签 tag，集群内控制器（如 Flux + tofu-controller）验签后才 apply，并删除 `vault-config-apply` JWT 角色 | PAT、cookie、恶意合并、GitLab 实例被攻破；唯一能让 GitLab 失守也改不了 Vault 的措施 | 待设计 |
| 变更控制 | 强制审批：approval rules + CODEOWNERS（至少 2 人，提交者不能自批），protected environment 限定能 apply 的人 | 单人自提自合 | 需付费版 |
| 变更控制 | plan 阶段用 conftest 检查计划 JSON：拒绝 `path "*"`、`sudo`、`sys/*`，新的群组别名和角色绑定单独标注 | 明显的提权 MR、评审疏忽；检查跑在 GitLab 里，挡不住 GitLab 失守 | 待实施 |
| 检测 | Vault 审计日志（现在只在 stdout）送 SIEM 并告警：策略变更、新的群组和别名、新的 OIDC 和 Kubernetes 角色、找不到对应合并记录的 apply 登录、`sys/generate-root/*` | 恶意 apply、break-glass 被滥用无人察觉 | 上生产时 |
| 检测 | PAT 的 `last_used_ips` 和 GitLab `api_json.log` 的 `remote_ip` 送 SIEM，vault-admins 的 token 在公司网段外使用就告警 | 泄漏的 PAT | 上生产时 |
| 检测 | `make verify` 列出 Vault 里全部策略、各挂载点的角色、identity 群组和 auth 挂载点，与代码对比 | 攻击者留下的后门：Terraform 只看得到自己管理的资源，新建的不会出现在 plan 里 | 待实施 |
| 响应 | 一键封禁 `make gitlab-lockout AS=<user>`：封禁 GitLab 用户（PAT、SSH key、会话一起失效），并禁用其 Vault 实体（`disabled=true`，该实体的 token 立即不能用） | 已知泄漏后的处置时间 | 待实施 |
| 响应 | `make gitlab-disconnect` / `make gitlab-reconnect`：删除信任 GitLab 的角色、吊销 token；接回前轮换签名密钥（见下文） | GitLab 被攻破后 Vault 继续信任它 | 待实施 |
| 响应 | break-glass 解码时一次性密码不再进命令行参数（现在是 `-otp=…`） | 本机其他用户从 `ps` 看到一次性密码，配合 encoded token 解出 root | 待实施 |

**实施顺序**

1. 只改本仓库、成本低：会话 8 小时、凭据清理、CI 角色的 `token_bound_cidrs`、conftest 检查、一键封禁、break-glass 的一次性密码不进命令行参数。
2. 让 GitLab 失守时人员登录不进 Vault，并能随时断开：Vault Login MFA、`gitlab-disconnect` / `gitlab-reconnect`、Vault 清单比对，加上下面的本地实测。
3. 上生产前：收紧网络入口并加零信任代理，审计送 SIEM，接入企业 IdP 和 WebAuthn。
4. 签名 apply：唯一能把 GitLab 移出 Vault 写路径的措施，改动最大，先单独写设计再实施。

**Vault Login MFA**（设计，待实施）

目标：即使 GitLab 被攻破、某人的 GitLab 会话被盗，或有人被加进 GitLab 群组，也登录不了 Vault 的人员角色。

- 方法：Vault 社区版自带 Login MFA，本机 Vault 2.2.2 已确认有 `identity/mfa/method/totp` 和 `identity/mfa/login-enforcement`。建一个 TOTP 方法和一条 enforcement，按 mount accessor 作用于 `auth/oidc`，这个挂载点下的所有角色都要第二因素。
- 配置放 Layer 0：apply 策略没有 `identity/mfa/*` 权限，流水线删不掉它。
- 登记：TOTP 种子由 Vault 生成并保存（`identity/mfa/method/totp/admin-generate`），由 vault-operator 发给本人，GitLab 不知道这个种子。新成员加进 GitLab 群组后，还要 Vault 管理员登记才能登录，等于多了一道审批。登记和销毁种子的权限只给 vault-operator，并在审计里告警。
- 待确认：`admin-generate` 需要实体 ID，而实体在首次登录时创建。开启 enforcement 后首次登录会停在 MFA 这一步，实现时要确认这时实体是否已经建好；没有的话，就用 Terraform 按 GitLab 用户 ID（`sub`）预建实体和别名。
- 登录流程：OIDC 回调后 Vault 先返回 `mfa_requirement`，客户端把验证码提交到 `sys/mfa/validate` 才拿到 token。Vault UI 和 `vault login -method=oidc` 会提示输入，`scripts/oidc-login.sh` 要补上这一步。demo 用户的种子和 GitLab 的一样放在 `.secrets/`（演示简化）。
- 代价：人员登录要输两次验证码（GitLab 一次，Vault 一次）。生产上可用 Duo、Okta 推送，或人员改走企业 IdP 后由 IdP 统一做 MFA。
- 局限：只保护人员登录，不保护写路径。apply 能写 Kubernetes 角色，runner 又在同一集群，恶意作业可以走 Kubernetes 登录；写路径只能靠签名 apply。
- 验证：bob 只过了 GitLab 验证码时，Vault 返回 MFA 要求，拿不到 token；Vault 验证码错误时被拒；正确时拿到的策略不变；apply 策略写 `identity/mfa/*` 返回 403。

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

2026-12-02 在本机（OrbStack，arm64）上全部通过。只有 MySQL 时：`make verify` 36/36（连续 3 次），`make verify-rotation` 另加 3 项轮换检查。接入 Redis、Couchbase、ClickHouse、Kafka 后：`make verify` 78/78；`make verify-rotation` 共 83 项全部通过，新增的 2 项验证 Kafka 证书在旧证书过期前已续签，且旧证书过期后消息仍能写入。2026-12-03 开启 GitLab 两步验证与 Admin Mode 后，make verify 增至 84 项并全部通过。首次运行有 4 项失败，都与本改动无关：数据存储检查只采样 6 次请求，碰巧全落在同一个 Pod；Vault 容器日志已轮转，最近又没有流水线登录，审计中找不到 pipeline_id。触发一次 main 流水线后重跑，全部通过。`make demo-mr` 跑完了整个 MR 流程，扩展组件的 Layer 1 变更也经 MR !3–!5 合入。`make lint` 和 `make scan` 均无告警。OIDC 登录由脚本模拟浏览器完成（登录 GitLab：密码 + TOTP 验证码 → 授权 → 回调 Vault）。

| 领域 | 自动检查的内容 |
| --- | --- |
| DNS / 网络 | 集群内 `gitlab.127.0.0.1.nip.io` 解析到 Service，Vault Pod 拿到的 issuer 与外部一致 |
| GitLab 登录 | 对所有人（含管理员）强制 2FA、无宽限期，Admin Mode 已开启；root 和演示用户都已登记 2FA；不带 `admin_mode` scope 的 root PAT 调管理 API 返回 403、调普通 API 返回 200；密码正确但验证码错误时 GitLab 拒绝登录 |
| 身份 | alice → `vault-operator`，bob → `app-developer`，carol → `dba`；eve（不在任何 `acme/*` 子组）通过 GitLab 两步验证后仍被 Vault 拒绝：`claim "groups" does not match` |
| 最小权限 | alice 写 policy、读 KV、删 audit 均返回 403；bob 取 `app-rw` / `dba-admin` 返回 403；carol 读 KV、取 `app-rw` 返回 403 |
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
