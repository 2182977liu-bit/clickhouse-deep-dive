# ClickHouse 从入门到内核

一套完整的 ClickHouse 中文教程 + 可运行实验代码。基于 **ClickHouse 26.11**（撰写时最新稳定版，2026-11-28 发布 v26.11.5.8-stable）；生产环境建议 **26.8 LTS**。

- 版本依据：官方 [Changelog](https://clickhouse.com/docs/whats-new/changelog) 与 GitHub Releases
- 与本人其他仓库无关联，纯 ClickHouse 学习项目

## 学习路线

| 阶段 | 文档 | 配套实验 |
|---|---|---|
| ① 认识它 | [01 为什么是 ClickHouse](docs/01-why-clickhouse.md) | — |
| ② 跑起来 | [02 安装与基本操作](docs/02-install-and-basics.md) | `sql/01_basics.sql` |
| ③ 类型系统 | [03 数据类型详解](docs/03-data-types.md) | `sql/02_types.sql` |
| ④ 存储内核 | [04 MergeTree 存储引擎内幕](docs/04-mergetree-storage.md) | `sql/03_mergetree_lab.sql` |
| ⑤ 引擎家族 | [05 表引擎全家族](docs/05-engines.md) | `sql/04_engines_lab.sql` |
| ⑥ SQL 能力 | [06 SQL 进阶](docs/06-sql-essentials.md) | `sql/05_query_lab.sql` |
| ⑦ 索引与查询内核 | [07 索引设计与查询执行](docs/07-indexes-and-query.md) | `sql/05_query_lab.sql` |
| ⑧ 物化视图 | [08 物化视图](docs/08-materialized-views.md) | `sql/06_mv_lab.sql` |
| ⑨ 数据摄入 | [09 写入与数据管道](docs/09-ingestion.md) | `sql/07_ingestion_lab.sql`、`python/` |
| ⑩ 副本 | [10 副本与 Keeper](docs/10-replication-keeper.md) | `sql/08_cluster_lab.sql` |
| ⑪ 分布式 | [11 分片与分布式查询](docs/11-distributed-cluster.md) | `sql/08_cluster_lab.sql` |
| ⑫ 调优 | [12 性能调优](docs/12-performance-tuning.md) | `sql/09_tuning_lab.sql`、`python/benchmark.py` |
| ⑬ 生命周期 | [13 TTL 与冷热分层](docs/13-ttl-and-tiering.md) | — |
| ⑭ 运维 | [14 运维、监控与备份](docs/14-operations.md) | — |
| ⑮ 源码 | [15 内核源码导读](docs/15-internals-source.md) | — |

建议顺序读完 ①–⑧ 再动手做实验；⑩⑪ 需要集群环境（`docker compose --profile cluster up -d`）。

## 快速开始

```bash
# 单机环境（默认）
docker compose up -d

# 进入客户端
docker compose exec ch clickhouse-client

# 跑第一个实验
docker compose exec -T ch clickhouse-client --multiquery < sql/01_basics.sql

# 集群环境（2 分片 × 2 副本 + Keeper，内存要求较高）
docker compose --profile cluster up -d
```

Python 示例：

```bash
pip install -r python/requirements.txt
python python/batch_insert.py      # 批量写入 100 万行
python python/benchmark.py         # 编码/压缩/排序键性能对比
```

## 目录

```
├── docs/            15 篇教程（Markdown）
├── sql/             9 个可执行 SQL 实验（带注释与预期结果说明）
├── python/          批量写入、异步写入、基准测试脚本
├── config/          单机与集群 server 配置
├── docker-compose.yml
└── Makefile         常用命令
```

## 诚实声明

- 文档中的原理描述基于官方文档与发布说明；**SQL 实验和脚本在本仓库编写时未实际运行**（编写环境无 Docker），首次运行如遇报错请提 Issue 或反馈。
- 涉及性能数字的地方均注明出处或标注"示意"，不要当作你机器上的实测结果。
- ClickHouse 迭代极快，涉及"默认值/是否实验特性"的表述以 26.11 为准，其他版本请查对应 changelog。
