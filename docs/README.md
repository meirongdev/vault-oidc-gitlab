# 文档

| 文件 | 内容 |
| --- | --- |
| [design.md](design.md) | 设计文档：架构、身份与权限模型、动态凭据、扩展组件（Redis、Couchbase、ClickHouse、Kafka）、实施中的关键调整、生产化差距、验证结果 |
| [proposal-dynamic-creds.md](proposal-dynamic-creds.md) | 方案调研：Redis / Redis Cluster、Kafka、ClickHouse、Couchbase 动态凭据的业界做法、本机实测和推荐方案 |

两份文档都在 Claude Docs 中编写，这里是 2026-12-02 的快照。修改设计时先改在线文档，再重新导出到这里。

例外：design.md 在导出后，本地直接修改了「统一授权组树」相关内容，尚未合回线上（见 design.md 开头的说明）。
