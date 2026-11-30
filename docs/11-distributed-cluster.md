# 11 · 分片与分布式查询

> 单机能扛百 TB 级分析，分片是为了更大容量与更高吞吐。先想清楚"要不要分片"，再学"怎么分"。

## 1. 拓扑与角色

本仓库集群：**2 分片 × 2 副本**（`config/cluster-node.xml`）：

```
shard 1: ch01 ─ ch02   （互为副本）
shard 2: ch03 ─ ch04   （互为副本）
```

`remote_servers` 配置声明拓扑；`internal_replication=true` 表示"分片内交给 ReplicatedMergeTree 自己复制，Distributed 只写一个副本"。**配 Replicated 表必须 true**，否则 Distributed 写所有副本 + 引擎再复制 = 数据翻倍。

## 2. 本地表 + Distributed 表

```sql
-- 每个节点建本地表（ON CLUSTER 一次搞定）
CREATE TABLE events_local ON CLUSTER lab_cluster
(
    ts DateTime, uid UInt64, event String
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/events_local', '{replica}')
PARTITION BY toYYYYMM(ts) ORDER BY (ts, uid);

-- 路由视图：本身不存数据
CREATE TABLE events ON CLUSTER lab_cluster AS events_local
ENGINE = Distributed(lab_cluster, currentDatabase(), events_local, rand());
--                     集群名        库                本地表        分片键
```

- **写 `events`**：按分片键把每行路由到对应分片（`rand()` 均匀打散；`cityHash64(uid)` 让同 uid 落同分片）。
- **读 `events`**：向所有分片发子查询，各分片在本地表上算，发起节点汇总。

分片键选择：

| 分片键 | 效果 | 适用 |
|---|---|---|
| `rand()` | 均匀，无本地性 | 通用日志 |
| `cityHash64(uid)` | 同用户同分片 | 用户维度聚合可分片内完成、colocated JOIN |
| 常量/手动 | 手动控制 | 按业务线分片 |

## 3. 分布式查询的执行与优化

```
客户端 ──► 发起节点（initiator）
            ├─► shard1: SELECT ... FROM events_local WHERE ...
            └─► shard2: SELECT ... FROM events_local WHERE ...
            发起节点合并部分结果（聚合状态、排序归并、LIMIT）
```

- **两阶段聚合天然支持**：分片返回 `-State` 中间态，发起节点 `-Merge`。`uniq/quantile` 等近似聚合跨分片结果仍正确。
- `distributed_product_mode`、`GLOBAL IN/JOIN`：右表广播，避免 N×N 子查询。
- **`prefer_localhost_replica`**、副本选择策略 `load_balancing`（random/nearest_hostname/round_robin…）。
- **并行副本（parallel replicas）**：把"一个分片内的扫描"再切给多副本并行——副本从"只扩读 QPS"变成"扩单查询速度"。25.11 按 granule 范围切分任务，26.12 引入自动模式；26.8 LTS 为 plan-based 实验特性。

```sql
SELECT count() FROM events
SETTINGS allow_experimental_parallel_reading_from_replicas = 2,
         parallel_replicas_mode = 'read_tasks';
```

## 4. 分布式写入的两种姿势

1. **写 Distributed 表**：简单；发起节点暂存转发（异步 `distributed_foreground_insert=0` 默认），节点宕机可能丢未转发数据；大批量时发起节点成瓶颈。
2. **客户端直写各分片本地表**（推荐大规模摄入）：LB/客户端自己按分片键哈希路由，无中转、无暂存风险。Kafka 多消费者各写各分片同理。

```sql
-- Distributed 异步写的积压观察
SELECT * FROM system.distribution_queue;
```

## 5. 集群 DDL 与扩缩容

```sql
-- ON CLUSTER 依赖 Keeper 的 DDL 队列
SELECT * FROM system.distributed_ddl_queue ORDER BY entry DESC LIMIT 5;

-- 扩容分片后老数据不会自动搬家：
-- 方案 A：新数据落新分片，老数据等 TTL 过期（日志场景最省事）
-- 方案 B：按分区手动搬运
ALTER TABLE events_local DETACH PARTITION '202610';
-- 复制到新节点目录后 ATTACH，或用 clickhouse-copier / INSERT SELECT remote()
SELECT * FROM remote('newnode', lab.events_local) ...;
```

**ClickHouse 没有自动 rebalance**，这是与 Elasticsearch 等的显著差异，容量规划要提前。

## 6. 要不要分片？决策清单

- 单机（+副本）能装下、查询延迟达标 → **不分片**。运维复杂度差一个量级。
- 需要分片的信号：磁盘容量到顶 / 写入吞吐超单机 / 单查询扫描量太大需要横向并行。
- 26.x 单机能力参考：官方演示单机可到 PB 级压缩存储、数十亿行秒级聚合（硬件相关，仅作量级参考）。

## 动手

`sql/08_cluster_lab.sql`：建集群表、验证数据分布（`clusterAllReplicas` / `_shard_num`）、GLOBAL JOIN、杀副本读不受影响。

```bash
docker compose --profile cluster up -d
docker compose exec ch04 clickhouse-client --user lab --password lab123 --multiquery < sql/08_cluster_lab.sql
```

## 下一篇

[12 性能调优](12-performance-tuning.md)
