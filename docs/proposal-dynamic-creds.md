# Redis / Kafka / ClickHouse 动态凭据方案

> 归档自 Claude Docs（https://claude.ai/artifact/Pz6TsCr2x6PT4VH19V9RbF），2026-12-02 导出。线上版本可能继续更新，本文件是提交时的快照。

只有 Redis 单实例和 Couchbase 企业版能直接用 Vault 内置插件，做到和 demo 里 MySQL 一样的“每个 Pod 一个账号”。Redis 多节点部署和 Kafka 需要换一种凭据形态，ClickHouse 需要补一个插件。以下结论来自 2026-12-02 的本机实测（Vault 2.2.2、redis:7.4、couchbase:community-7.6.2）以及官方文档和源码。

## 结论一览

| 系统 / 部署形态 | Vault 支持 | 推荐方案 | 删除账号对已有连接的影响 | 主要风险 |
| --- | --- | --- | --- | --- |
| MySQL（已实现，作为对照） | 内置插件 | 每个 Pod 一个动态用户 | 不断开，会话继续可用 | 连接最长寿命要短于 TTL 的余量 |
| Redis 单实例 | 内置 `redis-database-plugin` | 每个 Pod 一个动态 ACL 用户 | 立即断开（`ACL DELUSER`） | 插件不执行 `ACL SAVE`，重启后动态用户全部丢失 |
| Redis 主从 / Sentinel / Cluster（自建开源） | 内置插件只连一个节点，不可用 | 方案 D：静态用户 + Vault 渲染 aclfile + 双密码轮换 | 移除密码后新认证失败，已有连接不受影响 | 粒度只到每个应用；轮换需要协调所有节点 |
| Redis 云托管（ElastiCache、MemoryDB、Memorystore、Azure） | 通过云 secrets 引擎 | IAM 短期令牌（AWS 15 分钟，GCP 1 小时） | 视云厂商而定；GCP 令牌过期后已有连接继续可用 | 应用必须定期重新 AUTH |
| Redis Software（企业版） | Redis 官方外部插件 | 动态或静态用户，ACL 在集群层面管理 | — | 商业授权；与 Enterprise Operator 存在冲突模式 |
| Couchbase 企业版 | 内置 `couchbase-database-plugin` | 每个 Pod 一个动态用户，角色细化到 scope / collection | 不断开，但后续操作全部被拒 | Operator 开启 `rbac.managed: true` 时会删掉 Vault 创建的用户 |
| Couchbase 社区版 | 内置插件 | 静态角色，定期轮换密码 | 同企业版 | 最多 20 个用户，只有 3 个粗粒度角色 |
| ClickHouse | 无内置插件，需要社区或自研插件 | 每个 Pod 一个动态用户，用 `VALID UNTIL` 兜底；集群用经 Keeper 复制的用户目录 | 下一次权限检查时报错 | 插件需要自己维护；Keeper 故障时无法签发或撤销 |
| Kafka | 无内置引擎 | Vault PKI 签发短期客户端证书（mTLS），ACL 用 Terraform 管理 | 证书过期后已有连接继续可用（社区反馈，文档未明说）；删除 ACL 后后续请求立即被拒 | Kafka 不支持 CRL；Java、librdkafka 客户端不能热加载证书，到期前必须重启 |

## Redis 单实例与主从 / Sentinel

官方插件只适合**单实例**。它只接受一个 host/port，README 写明面向 “a stand alone redis server”。而 Redis 的 ACL 用户不会随复制同步，一旦故障切换，所有动态账号都会失效。

**官方 `redis-database-plugin` 能做什么**（Vault 2.2.2 内置）

- 动态角色：`creation_statements` 是 ACL 规则的 JSON 数组（默认 `["~*", "+@read"]`）。签发时 Vault 执行 `ACL SETUSER`，到期执行 `ACL DELUSER`。
- 静态角色（轮换已有用户的密码）和根凭据轮换。Vault 使用的管理账号需要 `+@admin`。
- 连接参数只有 `host`、`port`、`username`、`password`、`tls`、`insecure_tls`，没有多地址、Sentinel 或 Cluster 选项；用户名也不支持自定义模板。

**本机实测**（redis:7.4，Docker，2026-12-02）

| 场景 | 结果 | 含义 |
| --- | --- | --- |
| 主从：在主节点执行 `ACL SETUSER` | 数据同步到了副本，ACL 用户没有 | 读副本的客户端用不了动态账号 |
| 模拟故障切换（副本执行 `REPLICAOF NO ONE`） | 在新主节点 AUTH 返回 `WRONGPASS` | Sentinel 切换后所有动态账号失效，而 Vault 仍认为 lease 有效 |
| 单实例重启（未配置 aclfile） | 动态用户消失 | 一次重启就让所有应用掉线，直到重新签发 |
| 有活动连接时执行 `ACL DELUSER` | 服务端立即关闭该连接 | 撤销立即生效，比 MySQL 彻底；应用必须在旧 lease 到期前切换 |

**结论**

- **单实例**：可以直接用官方插件，模式与 demo 里的 MySQL 相同。要配合持久化（见下文“重启与故障切换”），并且应用在认证失败时要能主动重新申请凭据。
- **主从 / Sentinel**：官方插件的动态角色、静态角色和根轮换都只作用于一个节点，不能直接用。做法与 Cluster 相同，见下一节。

## Redis 多节点：主从、Sentinel、Cluster

开源 Redis 的 ACL 只保存在单个节点上，官方插件也只连接一个节点，所以多节点部署没有开箱即用的动态凭据。按部署形态选方案：云托管用 IAM 短期令牌；Redis Software 用 Redis 官方插件；自建开源集群推荐“静态用户 + 由 Vault 渲染的 aclfile + 双密码轮换”。

**证据**

- 实测 Cluster（3 主 3 从）：只在一个节点上 `ACL SETUSER` 后，集群客户端写入 10 个分布在不同 slot 的 key，有 5 个返回 `WRONGPASS`；对 6 个节点逐一下发后，10/10 成功。
- Redis 维护者明确表示 “`ACL` command configuration is local”（discussion #10262）；集群间同步 ACL 的需求（issue #7988）至今仍未关闭。
- 插件源码（v0.9.1）使用 radix 的单节点连接池，不会执行 `ACL SAVE` 或 `CONFIG REWRITE`。支持集群的 issue #46 自 2023 年起仍未关闭，PR #68 自 2024-05 起未合并。

**方案对比**

| 方案 | 适用 | 凭据形态 | 优点 | 代价与风险 |
| --- | --- | --- | --- | --- |
| A. 云托管 IAM 令牌：ElastiCache / MemoryDB IAM、Memorystore IAM、Azure Managed Redis Entra ID | 已在云上 | AWS 令牌 15 分钟，连接最长 12 小时；GCP 令牌默认 1 小时 | 原生支持集群模式，无需管理 ACL；Vault 用 AWS / GCP / Azure 引擎签发云凭据，应用再用它换 Redis 令牌 | 应用必须在令牌过期前重新 AUTH；GCP 上令牌过期后已有连接不会断开；与云厂商绑定 |
| B. Redis Software + 官方插件 `redisenterprise-database-plugin`（Redis Inc. 维护） | 已在用 Redis Software | Vault TTL 的动态 / 静态用户，支持根轮换 | 用户与 ACL 在集群层面集中管理，不存在节点间不同步 | 商业版；`acl_only` 模式与 Redis Enterprise Operator 冲突 |
| C. 扇出插件：社区 fork（PR #68），用 cluster / sentinel 客户端向每个节点下发 ACL，可选择持久化 | 自建开源集群，并且必须做到每 Pod 一个账号 | Vault TTL 的动态用户 | 保持与 MySQL 相同的模式 | 未合并上游，2024-09 后无提交；节点离线期间创建的用户在它恢复后缺失（维护者原话）；需要自己构建、审查并注册插件 |
| D. 静态用户 + Vault 渲染 aclfile + 双密码轮换 | 自建开源集群（推荐） | 每个应用一个用户，密码按周期轮换（例如 24 小时） | 节点重启、故障切换都不会丢用户；aclfile 只存 SHA-256 哈希；不需要自定义插件 | 粒度是每个应用而不是每个 Pod；轮换要等所有节点完成重载 |

**方案 D 的做法**

1. 每个应用的密码存放在 Vault KV（`kv/redis/<app>`），由 Vault 密码策略生成，保留当前与上一个版本。
2. 每个 Redis Pod 带一个 Vault Agent sidecar，把 aclfile 渲染为 `user <app> on #<当前密码哈希> #<上一个密码哈希> ~<app>:* +@read +@write -@dangerous`，渲染后执行 `ACL LOAD`。每个节点渲染同一份文件，天然一致。
3. 轮换分两步：先写入新密码（新旧密码同时有效），等应用侧 Agent 拿到新密码并重建连接后，再移除旧密码。实测：同一用户可以同时持有两个密码，移除一个后只有它失效。
4. 轮换任务由 `vault-config` 仓库的定时流水线触发，变更全部经过审计。

**重启与故障切换**（单实例使用官方插件时）

- 插件不执行 `ACL SAVE`，所以 Redis 重启后动态用户会全部丢失，而 Vault 仍认为 lease 有效。应用会持续收到 `WRONGPASS`，直到下次重新签发。
- 缓解办法：把 `max_ttl` 设短（例如 1 小时），限制最坏情况的停机时长；应用在 `WRONGPASS` 时直接调用 Vault 重新申请凭据，而不是被动等待 Agent。

**客户端**

- go-redis（v9.9 起）、Lettuce（6.6 起）、redis-py 的 streaming credentials provider 可以在连接池内重新 AUTH，无需断开连接。
- 实测：一个连接 re-AUTH 为新用户后，再删除旧用户，这个连接不受影响。所以“先切换、再删除”的顺序可以做到零中断。

## Kafka

Vault 没有 Kafka 的 database 插件（2.2.2 内置清单里没有），社区插件也都不成熟。所以要从 Kafka 的认证方式入手：mTLS、SASL/OAUTHBEARER、SASL/SCRAM 三种都能和 Vault 对接，托管服务另有各自的 IAM。不管选哪种，授权（ACL）都和凭据分开管：凭据短期轮换，principal 保持稳定，ACL 按 principal 写进 Git。

版本基线：Apache Kafka 4.4.0、Strimzi 1.3.1、librdkafka 2.16.0（2026-12-02 查证）。

| 方案 | Vault 侧 | 凭据寿命 | 撤销 / 失效 | 客户端轮换 | 成熟度 |
| --- | --- | --- | --- | --- | --- |
| A. mTLS + Vault PKI | 内置 `pki` 引擎 | 小时到天 | Kafka 不支持 CRL，靠短 TTL；紧急时删 ACL | Java、librdkafka 要重启；Go（franz-go）新连接可用新证书 | HashiCorp 有 validated pattern，Zendesk 生产在用 |
| B. OAUTHBEARER + Vault identity token | 内置 `identity/oidc` | 分钟到小时 | 短 TTL + broker 强制重认证 | 读 token 文件 | Kafka 侧成熟（KIP-768）；与 Vault 的组合没有公开案例，需 PoC |
| C. SCRAM 用户 | 无内置，社区插件或自写 | 任意 | 删用户 + broker 强制重认证 | 改密后需重新建连 | 社区插件维护不足 |
| D. 托管服务 IAM | `aws`、`azure` 引擎，Confluent Cloud 插件 | 1 小时（STS）到 1–2 周（Confluent API key） | 看云厂商 | SDK 内置刷新 | 成熟 |

### 方案 A：mTLS + Vault PKI（自建推荐）

这是 HashiCorp validated pattern「Securing Kafka with Vault」的做法：服务端和客户端各用一个 PKI role，示例 TTL 3 分钟，生产建议调到一天左右。Zendesk 也是用 Vault PKI 签很短 TTL 的客户端证书。

- **证书轮换，principal 不变。** broker 配置 `ssl.principal.mapping.rules=RULE:^CN=([^,]+).*$/$1/,DEFAULT`，把 DN 映射成 `User:orders-api`；不配规则时 principal 是整串 DN。规则按顺序取第一条匹配的。这个配置不能动态改（要滚动重启），设置了自定义 `principal.builder.class` 时会被忽略。证书怎么换 CN 都不变，ACL 也就不用跟着改。
- **broker 证书**可以动态更新：按 broker 修改 `listener.name.<listener>.ssl.keystore.*`，无需重启，但新证书必须由同一个 CA 签发。HashiCorp 的样例是 Vault Agent 续签后重启 broker，Zendesk 用的是动态 reload。
- **已建立的连接**：TLS 只在握手时校验证书，KIP-368 的重认证也不适用于纯 SSL 连接。社区反馈证书过期后已有连接继续可用，官方文档没有明说（未验证）。所以短 TTL 只约束新连接。
- **撤销**：Kafka 没有 CRL 配置（KAFKA-3700 自 2016 年起未解决），也没找到 OCSP 支持。唯一办法是打开 JVM 全局的 `-Dcom.sun.security.enableCRLDP=true -Dcom.sun.net.ssl.checkRevocation=true`，Zendesk 认为全局开启风险太大，没有做撤销。实际做法是短 TTL，紧急情况下删掉该 principal 的 ACL：授权按请求检查，已有连接的后续请求也会被拒。
- **客户端热加载**：
  - Java 客户端启动时加载一次 keystore，之后不再刷新。KIP-1288（`ssl.hotreload.enable`）和更早的 KIP-1119 都还在讨论，4.3、4.4 都没有。目前只能在证书过期前重启，或者自定义 `ssl.engine.factory.class`（能否按连接 reload 未验证）。
  - librdkafka 也不支持（issue #2868 仍是 planned）。
  - Go 的 franz-go 每次拨号都会复制一份 `DialTLSConfig`，配合 `tls.Config.GetClientCertificate`，新连接就能用续签后的证书，不必重建客户端。这是从源码推断的，需要 PoC。
- **落地方式**：和本 demo 的 MySQL 凭据一样，用 Vault Agent sidecar 的 `pkiCert` 模板签证书，写到共享卷。TTL 设 24–72 小时，Java 应用在 TTL 的 2/3 处滚动重启（Agent `exec` 或 Reloader 一类控制器）。
- **Strimzi**：KafkaUser 的认证类型有 `tls`、`tls-external`、`scram-sha-512`。`tls-external` 不生成凭据，Strimzi 下发的 ACL principal 是 `User:CN=<KafkaUser 名>`，和 Vault 签的证书正好对上，前提是 listener 信任 Vault 的签发 CA（Strimzi 允许自带 clients CA）。Strimzi 的 cert-manager 集成还是 Early Access，文档没有提 Vault，唯一相关的是 2018 年一篇用 Vault PKI 做 Cluster CA 的博客。

### 方案 B：SASL/OAUTHBEARER + Vault identity token

- **Kafka 侧**（KIP-768，3.1 起）：
  - broker 从 `sasl.oauthbearer.jwks.endpoint.url` 拉公钥验证 JWT，每小时刷新一次，遇到未知 `kid` 也会刷新。
  - 配了 JWKS URL 就必须同时设 `sasl.oauthbearer.expected.audience` 和 `expected.issuer`，否则 broker 启动失败。
  - 4.0 起还要用 JVM 属性 `org.apache.kafka.sasl.oauthbearer.allowed.urls` 把这些 URL 加进白名单，默认为空。
  - principal 默认取 `sub`，可用 `sasl.oauthbearer.sub.claim.name` 改成别的 claim。
- **Vault 侧**：
  - `identity/oidc/role/<name>` 签发 token，role 的 `client_id` 写进 `aud`，`sub` 是 entity ID。
  - JWKS 在 `/v1/identity/oidc/.well-known/keys`，签名 key 默认 24 小时轮换，验证 TTL 24 小时。issuer 必须能被 broker 访问。
  - entity ID 不可读。可以在 role 模板里加一个 claim（如 `{"kafka_principal": {{identity.entity.name}}}`），再让 broker 用它做 principal（需 PoC）。
- **客户端怎么拿 token**：
  - Vault 的 OIDC provider 只支持 authorization code flow，没有 client\_credentials 端点。Kafka 内置的 HTTP 取 token 方式（client\_credentials，以及 4.1 起的 jwt-bearer，KIP-1139）都没法直接对接 Vault。
  - 可行的组合：Vault Agent 用 Kubernetes auth 调 `identity/oidc/token/<role>`，把 token 写进文件；客户端设 `sasl.oauthbearer.token.endpoint.url=file:///vault/secrets/kafka.jwt`，由 `FileJwtRetriever` 读取。trunk 源码里文件变化后会重读，从哪个版本开始未验证。
  - 没找到 Vault + Kafka OAUTHBEARER 的公开实践，需要 PoC。
- **过期**：broker 设了 `connections.max.reauth.ms`（KIP-368，默认 0 即关闭，只读配置，改了要滚动重启）后，连接必须在 token 有效期内重认证，否则被断开。空闲连接不会被主动关闭，下次使用时才断。重认证不能更换 principal。
- **按组授权**：内置的 StandardAuthorizer 只认 `User` 类型的 principal。按组授权要自定义 principal builder 和 authorizer（KRaft 下还要实现 `KafkaPrincipalSerde`）。现成的有 strimzi-kafka-oauth（用 `oauth.groups.claim` 提取组，配合 KeycloakAuthorizer）和 Confluent Platform 商业版。
- **适用场景**：要分钟级凭据，或者不想重启 Java 客户端。代价是 broker 依赖 Vault 的 JWKS（有缓存），整条链路要自己验证。

### 方案 C：SCRAM 用户

- Kafka 的 SCRAM 凭据存在集群元数据里（KRaft），全集群一致，没有 Redis 那种按节点的问题。Admin API `alterUserScramCredentials`（需要 CLUSTER 上的 ALTER 权限）可以创建、改密、删除；`describeUserScramCredentials` 不返回密码。改动只对新连接生效。
- 要让删除或改密尽快生效，broker 得开 `connections.max.reauth.ms`：连接到期必须用当前密码重认证，否则断开。
- Vault 没有内置支持。palkx/vault-plugin-secrets-kafka 能按 role 建 SCRAM 用户和 ACL、租约到期删除，但只有 1 个 star，最后一个版本是 0.0.9（2024-11）。Mongey/vault-plugin-secrets-kafka 还是 WIP。两者都不建议用于生产。真要做一租约一用户，可以照 ClickHouse 的思路自写 dbplugin v5 插件，NewUser、DeleteUser 对应 `alterUserScramCredentials`。
- Strimzi 下更简单：KafkaUser 选 `scram-sha-512`，用 `password.valueFrom.secretKeyRef` 指向自己的 Secret，Secret 由 Vault Secrets Operator 从 Vault 同步，User Operator 负责写进 Kafka。这是静态凭据定期轮换，不是一租约一用户。轮换时可以用两个用户交替（`orders-a`、`orders-b`），思路和 Redis 方案 D 的双密码相同。

### 方案 D：托管 Kafka

- **AWS MSK IAM**：
  - Vault AWS 引擎从 `aws/sts/<role>` 发 STS 凭据，默认 TTL 3600 秒，上限由 `max_sts_ttl` 控制。
  - `role_session_name` 默认随机生成，要设成固定值。否则重认证时 principal 变了会被拒（"Cannot change principals during re-authentication"）。
  - IAM 身份不受 Kafka ACL 约束，授权写在 IAM policy 里（cluster、topic、group 的 ARN）。
  - STS 凭据能否提前撤销未验证，按短 TTL 处理。
- **Confluent Cloud**：Confluent 维护的 `confluent-cloud-secrets-engine` 插件（MPL-2.0），挂载为 `ccloud-secrets-engine`，从 `ccloud/creds/<role>` 取 API key，租约到期删 key。文档建议 TTL 1–2 周。最新版本 v0.7.0（2024-05），仓库到 2026-11 仍有提交。HashiCorp 的插件列表收录了它，支持级别未确认。
- **Azure Event Hubs**（Standard 及以上）：OAUTHBEARER 对接 Entra ID，授权用 Azure RBAC，Java 需要自定义 callback handler；Vault 的 Azure 引擎可以按需签发 service principal。如果用 SAS，重新生成 key 不会断开已有连接。

### ACL 即代码

凭据怎么发都行，ACL 要按稳定的 principal 写进 Git，走和本 demo `vault-config` 一样的 MR → plan → 人工 apply 流程：

- **Terraform `Mongey/kafka` provider**（v0.13.2，2026-11）：`kafka_acl` 的 `acl_principal` 写 `User:orders-api`（SCRAM，或做了 CN 映射的 mTLS），或 `User:CN=orders-api`（没做映射的 mTLS）。它也有 `kafka_user_scram_credential` 资源，但用它密码会进 Terraform state，不建议。
- **Strimzi**：KafkaUser 用 `authorization.type: simple` 列出 `acls`，User Operator 通过 Admin API 下发。
- **没有组 ACL 时**：topic 和 consumer group 按团队前缀命名，ACL 用 `PREFIXED` 模式按前缀授权。

### 推荐

1. **自建 Kafka（含 Strimzi）用方案 A。** Vault PKI 是内置的，principal 稳定，不需要插件。证书 TTL 24–72 小时；Java、librdkafka 客户端在 TTL 2/3 处滚动重启，Go 客户端用 `GetClientCertificate` 热加载。紧急撤销靠删 ACL，ACL 用 Terraform 管。
2. **要分钟级凭据或不能重启客户端时，PoC 方案 B。** 重点验证 `FileJwtRetriever` 的文件重读，以及 broker 重认证时的断连行为。
3. **只能用用户名密码的老客户端，用方案 C 的 Strimzi + VSO 静态轮换。** 不用社区插件。
4. **托管服务走云厂商 IAM（方案 D）**，由 Vault 的云引擎签发凭据。

## ClickHouse

Vault 没有内置 ClickHouse 插件，但 ClickHouse 的 SQL 用户管理和 MySQL 几乎一样，补一个 database 插件就能沿用 demo 里的整套流程。集群部署必须改用经 Keeper 复制的用户目录。

**数据库侧能力**

- Vault 使用的管理账号需要开启 `access_management=1`。用户通过 `CREATE USER … IDENTIFIED WITH sha256_password` 创建，用 settings profile 和 quota 限制资源（相当于 MySQL 的 `MAX_USER_CONNECTIONS`）。
- `VALID UNTIL` 可以做数据库侧的过期兜底：即使 Vault 撤销失败，账号到期也会自己失效。它从 23.9 开始支持，但要用 2024-07 之后的补丁版本，之前有重启后过期时间被重置的 bug（#66409）。服务端在每次查询前都会检查，所以已打开的会话同样会失效。注意它只在接收查询的那个节点上检查。
- `DROP USER` 之后，已有会话在下一次权限检查时会报 `UNKNOWN_USER`。正在执行的查询是否会被中止，文档没有说明。稳妥起见，撤销语句里追加 `KILL QUERY WHERE user = '{{name}}'`。

**集群**

- SQL 创建的用户默认只存在于本地节点。`ON CLUSTER` 可以把 DDL 发到各节点，但后来新加入的副本或分片不会补执行历史 DDL。
- 推荐配置 `user_directories` → `replicated`，让用户经 Keeper 复制到所有节点。这个能力从 21.9 开始提供，官方 operator 默认开启，Altinity 也推荐这样做。不要和 `ON CLUSTER` 叠加使用。
- 代价：Keeper 不可用时，所有 RBAC DDL 都会失败，也就是无法签发或撤销凭据；Keeper 不可用时服务启动也可能失败。

**三条路径**

| 路径 | 粒度 | 优点 | 代价 |
| --- | --- | --- | --- |
| 1. Vault database 插件：社区实现或自研，约 0.5–0.8k 行 Go 加约 1k 行测试 | 每个 Pod / 每个人 | 与 MySQL demo 流程一致；可以在创建语句里写 `VALID UNTIL '{{expiration}}'` 兜底 | 插件需要自己维护：审查源码、固定 sha256、部署到每个 Vault 节点（Raft 快照不包含插件）。现有社区插件在 lease 续期时不会更新 `VALID UNTIL` |
| 2. Vault PKI 短期证书 + `IDENTIFIED WITH ssl_certificate CN '…'` | 每个应用：用户预先创建，证书动态签发 | 不需要插件；证书 TTL 可以很短；支持 SPIFFE 风格的 SAN 通配 | 只有自建版支持，并要求 `verificationMode strict`；文档没有提到 CRL，只能依赖短 TTL；撤销某个应用需要删除或修改它的用户 |
| 3. Vault LDAP 引擎的动态账号 + ClickHouse 的 LDAP 远程用户目录 | 每个 Pod / 每个人 | ClickHouse 侧不需要插件；角色映射在 ClickHouse 里配置 | 需要运维 LDAP；`verification_cooldown` 会缓存验证结果，撤销有延迟 |

**现有社区插件**（都基于 dbplugin v5）

- ContentSquare/vault-plugin-database-clickhouse：16 star，最后一次发版是 v0.1.3（2024-04）。支持动态用户和改密码。
- emiliano-go/clickvault：MIT 许可，v0.3.0（2026-10）。支持动态、静态用户，并会自动加上 `ON CLUSTER`；目前只有 1 star。

**建议**：自建集群走路径 1。以社区实现为起点 fork 进内部仓库，审查后自行构建，注册时固定 sha256，并按 Layer 0 管理。服务之间已经全面使用 mTLS 的团队，可以对应用账号改走路径 2，人员账号仍然走路径 1。

**ClickHouse Cloud**：数据库用户同样用 SQL 创建，所以路径 1 可用；X.509 和 LDAP 不可用；JWT 认证需要 Enterprise 计划；没有原生的 Vault 集成。

## Couchbase

Couchbase 企业版是这几个系统里最适合 Vault 动态凭据的。内置插件支持动态角色、静态角色、根轮换和用户名模板，RBAC 用户在集群范围内生效，权限可以细化到 collection。社区版只适合静态角色：最多 20 个本地用户，只有 3 个角色。

**本机实测**（couchbase:community-7.6.2 三节点 + Vault 2.2.2 dev，2026-12-02）

| 场景 | 结果 |
| --- | --- |
| 用 `hosts="couchbase://cb1,cb2,cb3"` 配置连接 | 成功 |
| 签发动态用户（`bucket_full_access[demo]`） | 用户在所有节点立即可见且可登录；修改集群设置返回 403 |
| 吊销 lease | 用户在所有节点同时消失（管理接口查询返回 404，登录返回 401） |
| 用内置 `Administrator` 做 `rotate-root` | 失败：`Unknown user.`，内置管理员不是 RBAC 本地用户 |
| 用专用本地用户 `vault`（admin 角色）做 `rotate-root` | 成功，初始密码立即失效 |
| 社区版上签发 `data_reader` 角色 | 被拒，社区版只有 `admin`、`ro_admin`、`bucket_full_access` |
| 3 节点集群停掉 1 个节点后签发 | 正常 |
| 2 节点集群停掉 1 个节点后签发 | 超时（`ambiguous timeout`），原因未确认 |

**要点**

- **用户在集群范围生效**：集群管理器通过 gossip 异步复制用户信息，实测中各节点立即可见。签发后第一次认证失败时应该重试。
- **撤销语义**：删除用户不会关闭已有的 KV 连接，但之后的操作都会被拒绝（来自 kv\_engine 源码，文档未说明）。改密码时，已有连接继续使用旧凭据。
- **客户端切换**：Java 3.10、Go v2.12、Python 4.6 都能在运行中更换 authenticator，但已有 KV 连接要重建后才用新凭据。动态用户每次都是新用户名，所以做法和 demo-app 一样：用新凭据新建一个 Cluster 对象，切换过去后关闭旧的，并且要在旧 lease 到期前完成。
- **Vault 的管理账号**：用专用本地用户，引导后立即执行 `rotate-root`。
  - 8.0 起可以用权限更小的 `user_admin_local`，但它不能授予 Full Admin 或 Read-Only Admin。插件的默认创建语句用的是 `ro_admin`，所以必须改写。
  - 在 `user_admin_local` 下 `rotate-root` 是否可行，需要实测确认。
- **TLS**：开启 `tls=true` 时必须使用 `couchbases://` 协议头并提供 `base64pem`。API 文档写的是 `couchbase://`，但代码会拒绝。
- **Autonomous Operator 会删除 Vault 创建的用户**：`spec.security.rbac.managed: true` 时，没有定义成 Kubernetes 资源的用户都会被删掉。和 Vault 共存时必须设为 `false`。
- **可用性**：生产环境至少 3 个节点，并开启自动故障转移。`hosts` 里列出多个节点，只用于引导连接。

**其他认证方式**

- X.509 客户端证书：可以从 CN 或 SAN 里取出用户名，映射到已有用户；Vault PKI 的 CA 需要加入集群信任库。文档没有提到 CRL。
- LDAP：只有企业版支持。
- JWT：Java SDK 的 `JwtAuthenticator` 标注为 Couchbase 8.5 起可用；服务端支持情况未经确认。

**Capella（托管版）**

- 内置插件用不了，因为 Capella 没有用户管理角色。
- Couchbase 官方提供了一个外部插件 `vault-plugin-database-couchbasecapella`，通过 v4 管理 API 创建数据库凭据。它只发布过 v1.0.0（2023-11）。
- 该插件需要 Organization Owner 或 Project Owner 级别的 API key，这个 key 本身就是高权限凭据（默认 180 天过期）。
- 管理 API 限流为每个 key 每分钟 100 次请求，大规模按 Pod 签发时需要评估。

**建议**

- 自建企业版：用内置插件做每个 Pod 一个的动态用户，角色细化到 scope / collection。
- 自建社区版：用静态角色定期轮换少量应用账号的密码，不要用动态角色。
- Capella：先评估 Capella 插件的维护状况和高权限 API key 的风险，再决定是否采用。

## 共性最佳实践

动态凭据靠不靠得住，不取决于插件，而取决于四件事：TTL 足够短，应用能热切换，清楚撤销对已有连接的影响，管理账号本身也被轮换。各系统撤销语义的差异见开头的一览表。

**凭据粒度与寿命**

- 应用：数据库插件做到每个 Pod 一个账号；PKI 或云 IAM 做到每个应用一个身份加短期证书或令牌。`default_ttl` 取分钟级，`max_ttl` 取小时级。
- 人员：OIDC 登录 Vault 后按需申请，默认只读，30–60 分钟。高权限账号按需临时发放（JIT），例如 demo 里 30 分钟的 `dba-admin`；新增这类角色必须经过 MR 评审。

**应用端切换**

- 凭据由 Vault Agent 写入 tmpfs 上的文件，应用监听文件变化并重建连接池（demo-app 的做法）；或者使用客户端的 credentials provider，直接在现有连接上重新认证。
- 顺序是先切换到新凭据，再让旧凭据失效。Vault Agent 会在 lease 到期前签发新凭据；连接最长寿命要短于新旧凭据并存的这段时间。
- 遇到认证失败（例如数据库重启或故障切换导致账号丢失）时，应用应该主动重新申请凭据，而不是等到 lease 到期。

**管理账号**

- 每个后端使用一个专用管理账号，只授予创建和删除用户所需的权限。引导完成后立即执行 `rotate-root`，初始密码只放在一次性 Secret 里，用完删除。
- 不要把内置超级用户交给 Vault，它通常无法被轮换。Couchbase 实测：内置 Administrator 执行 `rotate-root` 失败，换成专用本地用户后成功。

**配置分层**（沿用 demo 的 Layer 0 / Layer 1）

- Layer 0，只能经 break-glass 修改：数据库连接与管理账号、自定义插件的注册（固定 sha256）、PKI 根 CA 和中间 CA、云 secrets 引擎的根凭据。
- Layer 1，通过 MR 修改：角色的权限语句和 TTL，以及谁能申请哪个角色的策略。

**插件供应链**

- 第三方或自研插件：先审查源码，再内部构建、做漏洞扫描，然后用 sha256 和语义化版本注册，并按版本升级。
- 插件二进制必须部署到每个 Vault 节点上，它不包含在 Raft 快照里。

**审计与追溯**

- Vault 审计日志记录谁（哪个 GitLab 用户或 Pod 的服务账号）签发了哪个账号；数据库侧日志记录这个账号做了什么。两者通过用户名关联，所以用户名里要能看出角色和来源。
- 数据库侧的日志来源：MySQL 审计插件（企业版或 Percona）、ClickHouse `system.query_log`、Kafka authorizer 日志。Redis 没有原生审计，`ACL LOG` 只记录被拒绝的操作。

**网络**

- 用 NetworkPolicy 只允许应用和 Vault 访问数据端口；Vault 到后端的连接走 TLS。

## 落地建议

建议在现有 demo 上按投入产出分 5 步扩展。每一步都复用现有的两层配置、OIDC 登录和 `make verify`，并为新增的安全属性补上验证。

1. **Redis 单实例 + 官方插件**（改动最小）
   - Layer 0：连接加 `rotate-root`。Layer 1：角色 `cache-rw`（应用用）和 `cache-ro`（人员用）。
   - demo-app 增加一个计数器。
   - 验证：每个 Pod 的账号不同；撤销后连接被断开；Redis 重启后应用能自动重新申请凭据。
2. **Couchbase + 内置插件**
   - 演示环境用社区版跑通流程（受 20 个用户的上限约束），正式方案按企业版的 collection 级角色设计。
   - 验证：用户在集群范围生效；专用管理账号已轮换。
3. **Redis Cluster 方案 D**（Vault 渲染 aclfile + 双密码轮换）
   - 验证：节点重启和故障切换后用户仍在；轮换过程中应用不中断。
4. **Kafka（单节点 KRaft）+ Vault PKI 客户端证书**
   - ACL 用 Terraform 管理，同样走 MR。
   - 验证：证书过期后无法建立新连接，并实测已有连接是否保留；删除 ACL 后后续请求立即被拒；Java 客户端在证书到期前滚动重启，不丢消息。
5. **ClickHouse 插件**（工作量最大）
   - fork 社区实现并审查，在 CI 里构建和扫描，用 sha256 注册到 Layer 0。
   - 单节点演示；集群版的 Keeper 复制用户目录在正式方案里验证。

**需要先确认的问题**

- [ ] 生产环境里这几个系统各自是自建还是云托管？Redis 是单实例、Sentinel 还是 Cluster？
- [ ] Couchbase 和 Redis 是否有商业版授权（Couchbase 企业版、Redis Software）？
- [ ] 应用账号要做到每个 Pod 一个，还是每个应用一个加短期凭据就够？
- [ ] 团队是否愿意维护自定义 Vault 插件（ClickHouse，可能还有 Redis Cluster）？

## 来源

本机实测：Vault 2.2.2 二进制内置插件清单（在 `vault-0` Pod 中检索），以及 Docker 中的 redis:7.4、couchbase:community-7.6.2 实验（2026-12-02）。

**Vault**

- [Database secrets engine 总览](https://developer.hashicorp.com/vault/docs/secrets/databases) · [Redis 插件](https://developer.hashicorp.com/vault/docs/secrets/databases/redis) · [Couchbase 插件](https://developer.hashicorp.com/vault/docs/secrets/databases/couchbase) · [Couchbase API](https://developer.hashicorp.com/vault/api-docs/secret/databases/couchbase)
- [自定义 database 插件](https://developer.hashicorp.com/vault/docs/secrets/databases/custom) · [插件注册](https://developer.hashicorp.com/vault/docs/plugins/register) · [dbplugin v5](https://pkg.go.dev/github.com/hashicorp/vault/sdk/database/dbplugin/v5)
- [AWS](https://developer.hashicorp.com/vault/docs/secrets/aws) · [GCP](https://developer.hashicorp.com/vault/docs/secrets/gcp) · [Azure](https://developer.hashicorp.com/vault/docs/secrets/azure) · [LDAP](https://developer.hashicorp.com/vault/docs/secrets/ldap) secrets 引擎

**Redis**

- [Redis ACL](https://redis.io/docs/latest/operate/oss_and_stack/management/security/acl/) · [ACL DELUSER](https://redis.io/docs/latest/commands/acl-deluser/) · [ACL SETUSER](https://redis.io/docs/latest/commands/acl-setuser/) · [ACL SAVE](https://redis.io/docs/latest/commands/acl-save/) · [Valkey ACL](https://valkey.io/topics/acl/)
- [redis#7988 集群 ACL 同步](https://github.com/redis/redis/issues/7988) · [redis discussion #10262](https://github.com/redis/redis/discussions/10262)
- [vault-plugin-database-redis](https://github.com/hashicorp/vault-plugin-database-redis)（[issue #46](https://github.com/hashicorp/vault-plugin-database-redis/issues/46)、[issue #25](https://github.com/hashicorp/vault-plugin-database-redis/issues/25)、[PR #68](https://github.com/hashicorp/vault-plugin-database-redis/pull/68)）
- [Redis Inc. Vault 插件](https://github.com/RedisLabs/vault-plugin-database-redis-enterprise) · [Redis Software ACL](https://redis.io/docs/latest/operate/rs/security/access-control/redis-acl-overview/) · [Redis Enterprise Operator ACL](https://redis.io/docs/latest/operate/kubernetes/security/access-control/manage-acls/)
- [ElastiCache IAM](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/auth-iam.html) · [MemoryDB IAM](https://docs.aws.amazon.com/memorydb/latest/devguide/auth-iam.html) · [Memorystore Cluster IAM](https://docs.cloud.google.com/memorystore/docs/cluster/about-iam-auth) · [Memorystore Valkey IAM](https://docs.cloud.google.com/memorystore/docs/valkey/about-iam-auth) · [Azure Managed Redis Entra ID](https://learn.microsoft.com/en-us/azure/redis/entra-for-authentication)
- [OT redis-operator](https://github.com/OT-CONTAINER-KIT/redis-operator) · [go-redis options](https://github.com/redis/go-redis/blob/master/options.go) · [Lettuce](https://redis.github.io/lettuce/user-guide/connecting-redis/) · [redis-py credentials](https://github.com/redis/redis-py/blob/master/redis/credentials.py)

**Kafka**

- [HashiCorp validated pattern：Securing Kafka with Vault](https://developer.hashicorp.com/validated-patterns/vault/vault-securing-kafka) · [Zendesk 的 mTLS 实践（Confluent 博客）](https://www.confluent.io/blog/how-zendesk-secures-kafka-with-mtls-authentication-system/)
- [Kafka 授权与 ACL](https://kafka.apache.org/44/security/authorization-and-acls/) · [broker 配置](https://kafka.apache.org/44/configuration/broker-configs/) · [SASL 认证](https://kafka.apache.org/44/security/authentication-using-sasl/) · [升级说明](https://kafka.apache.org/44/getting-started/upgrade/) · [Admin API](https://kafka.apache.org/44/javadoc/org/apache/kafka/clients/admin/Admin.html) · [KafkaPrincipal](https://kafka.apache.org/44/javadoc/org/apache/kafka/common/security/auth/KafkaPrincipal.html)
- [KIP-368 重认证](https://cwiki.apache.org/confluence/display/KAFKA/KIP-368%3A+Allow+SASL+Connections+to+Periodically+Re-Authenticate) · [KIP-554 SCRAM API](https://cwiki.apache.org/confluence/display/KAFKA/KIP-554%3A+Add+Broker-side+SCRAM+Config+API) · [KIP-768 OIDC](https://cwiki.apache.org/confluence/pages/viewpage.action?pageId=186877575) · [KIP-1288 客户端 SSL 热加载](https://cwiki.apache.org/confluence/display/KAFKA/KIP-1288%3A+SSL+Hot+Reload+for+Kafka+Clients) · [KAFKA-3700 CRL](https://issues.apache.org/jira/browse/KAFKA-3700)
- [Kafka 4.1.0 发布说明](https://kafka.apache.org/blog/2025/09/04/apache-kafka-4.1.0-release-announcement/) · [Kafka 4.3.0 发布说明](https://kafka.apache.org/blog/2026/05/22/apache-kafka-4.3.0-release-announcement/)
- [librdkafka #2868](https://github.com/confluentinc/librdkafka/issues/2868) · [franz-go](https://github.com/twmb/franz-go) · [Go crypto/tls Config](https://pkg.go.dev/crypto/tls#Config)
- [Vault identity token](https://developer.hashicorp.com/vault/docs/secrets/identity/identity-token) · [identity token API](https://developer.hashicorp.com/vault/api-docs/secret/identity/tokens) · [Vault OIDC provider](https://developer.hashicorp.com/vault/docs/concepts/oidc-provider) · [Vault AWS API](https://developer.hashicorp.com/vault/api-docs/secret/aws)
- [Strimzi 部署文档](https://strimzi.io/docs/operators/latest/deploying) · [Strimzi + Vault（2018）](https://strimzi.io/blog/2018/11/16/using-vault-with-strimzi/) · [strimzi-kafka-oauth](https://github.com/strimzi/strimzi-kafka-oauth)
- [palkx/vault-plugin-secrets-kafka](https://github.com/palkx/vault-plugin-secrets-kafka) · [Mongey/vault-plugin-secrets-kafka](https://github.com/Mongey/vault-plugin-secrets-kafka) · [Terraform kafka\_acl](https://github.com/Mongey/terraform-provider-kafka/blob/master/docs/resources/acl.md)
- [MSK IAM](https://docs.aws.amazon.com/msk/latest/developerguide/iam-access-control.html) · [aws-msk-iam-auth](https://github.com/aws/aws-msk-iam-auth) · [Confluent Cloud 插件](https://confluentinc.github.io/confluent-cloud-secrets-engine/guides/administrator) · [Event Hubs for Kafka](https://learn.microsoft.com/en-us/azure/event-hubs/azure-event-hubs-apache-kafka-overview)

**ClickHouse**

- [访问控制](https://clickhouse.com/docs/operations/access-rights) · [CREATE USER](https://clickhouse.com/docs/sql-reference/statements/create/user) · [user\_directories](https://clickhouse.com/docs/reference/settings/server-settings/settings/user#user_directories) · [CHANGELOG](https://github.com/ClickHouse/ClickHouse/blob/master/CHANGELOG.md)
- [X.509 认证](https://clickhouse.com/docs/operations/external-authenticators/ssl-x509) · [JWT 认证（Cloud）](https://clickhouse.com/docs/operations/external-authenticators/jwt) · [Cloud 数据库用户](https://clickhouse.com/docs/cloud/security/manage-database-users)
- [Altinity：Keeper 中的用户](https://kb.altinity.com/altinity-kb-setup-and-maintenance/users_in_keeper/) · [ContentSquare 插件](https://github.com/ContentSquare/vault-plugin-database-clickhouse) · [clickvault](https://github.com/emiliano-go/clickvault)

**Couchbase**

- [RBAC REST API](https://docs.couchbase.com/server/current/rest-api/rbac.html) · [角色](https://docs.couchbase.com/server/current/learn/security/roles.html) · [元数据管理](https://docs.couchbase.com/server/current/learn/clusters-and-availability/metadata-management.html) · [密码策略](https://docs.couchbase.com/server/current/rest-api/rest-set-password-policy.html) · [证书认证](https://docs.couchbase.com/server/current/learn/security/certificates.html)
- [vault-plugin-database-couchbase](https://github.com/hashicorp/vault-plugin-database-couchbase) · [kv\_engine RBAC](https://github.com/couchbase/kv_engine/blob/master/docs/rbac.md)
- [Capella 管理 API](https://docs.couchbase.com/cloud/management-api-reference/index.html) · [Capella Vault 插件](https://github.com/couchbasecloud/vault-plugin-database-couchbasecapella)
- [Operator 用户 RBAC](https://docs.couchbase.com/operator/current/concept-user-rbac.html) · [Java SDK 发布说明](https://docs.couchbase.com/java-sdk/current/project-docs/sdk-release-notes.html) · [gocb cluster.go](https://github.com/couchbase/gocb/blob/master/cluster.go)
