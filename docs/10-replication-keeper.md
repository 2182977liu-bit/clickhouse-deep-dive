# 10 · 副本与 ClickHouse Keeper

> 副本解决高可用与读扩展。理解"复制的是日志不是数据"这一句话，就理解了 ReplicatedMergeTree。

## 1. 架构

```
        ClickHouse Keeper（Raft，存协调元数据）
       /            |             \
   副本 ch01     副本 ch02      副本 ch03
   （各自持有完整数据 part，互为对等，无主从）
```

- **Keeper**：ClickHouse 自研的 ZooKeeper 兼容协调服务（C++、Raft），存复制日志、block 去重记录、DDL 队列、mutation 状态。**不存业务数据**。生产 3 或 5 节点；也可继续用 ZooKeeper，但新项目一律 Keeper。
- **多主对等**：任何副本都能写。写入副本 A 后，A 在 Keeper 登记"新 part 日志"，其他副本看到日志后**从 A 拉取 part 文件**（HTTP 端口 9009）。
- **复制单位是 part**（物理文件），不是 SQL 语句 → 各副本字节级一致，合并各副本独立做但结果确定（也可协调合并）。

## 2. 建副本表

```sql
CREATE TABLE events ON CLUSTER lab_cluster
(
    ts DateTime, uid UInt64, event String
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/events', '{replica}')
PARTITION BY toYYYYMM(ts)
ORDER BY (ts, uid);
```

- 第一个参数：Keeper 路径。**同一分片的所有副本必须相同**；不同分片必须不同（用 `{shard}` 宏区分）。
- 第二个参数：副本名，每副本唯一（用 `{replica}` 宏 = 主机名）。
- `ON CLUSTER`：DDL 通过 Keeper 队列发到集群所有节点执行（分布式 DDL）。
- 26.x 支持 `ReplicatedMergeTree()` 零参数写法，路径按表 UUID 自动生成（`default_replica_path`），推荐新表使用，避免手滑写错路径。

## 3. 写入与一致性

- INSERT 只写**本地副本**，登记日志后返回；其他副本异步拉取 → **副本间最终一致**。
- 需要写多副本确认：`insert_quorum = 2, insert_quorum_timeout = 60000`（多数副本落盘才返回）。
- 读想读到最新：`select_sequential_consistency = 1`（只查参与 quorum 的副本，有性能代价）。
- **block 去重在 Keeper 记账** → 向任何副本重试同一批都不会写重（09 篇幂等的底层）。

## 4. 副本运维

```sql
-- 延迟与队列
SELECT database, table, is_readonly, absolute_delay,
       queue_size, inserts_in_queue, log_pointer
FROM system.replicas;

-- 复制队列明细（卡住时看 last_exception）
SELECT * FROM system.replication_queue WHERE last_exception != '' LIMIT 5;

-- 副本坏了：从其他副本重新同步该表
SYSTEM RESTORE REPLICA events;
SYSTEM SYNC REPLICA events;              -- 阻塞等待追平

-- 只读状态（Keeper 连不上）排查
SELECT * FROM system.zookeeper WHERE path = '/clickhouse/tables';
```

常见故障模式：

| 症状 | 原因 | 处置 |
|---|---|---|
| `is_readonly = 1` | Keeper 会话丢失 | 查 Keeper 集群健康、网络 |
| `absolute_delay` 持续涨 | 拉取带宽不足 / 合并积压 | 看 replication_queue 异常、磁盘 |
| 两副本数据不一致 | 曾手动 DETACH/文件损坏 | `SYSTEM RESTORE REPLICA` |
| DDL 卡住 | 某节点离线，队列等它 | `system.distributed_ddl_queue` 查状态 |

## 5. Keeper 运维要点

```bash
echo mntr | nc keeper 9181     # 指标：zk_followers、zk_outstanding_requests...
echo ruok | nc keeper 9181     # imok = 活着
```

- 3 节点容忍 1 挂，5 节点容忍 2 挂。**Keeper 磁盘必须低延迟**（fsync 敏感），别和重负载 CH 同盘。
- 快照与日志自动管理；26.8 起支持 Keeper 数据落盘格式改进与更快恢复（见发布说明）。
- 备份 Keeper = 备份 CH 集群的"户口本"，与数据备份同等重要（clickhouse-backup 支持）。

## 6. 副本 ≠ 分片

副本：同一份数据的拷贝，抗宕机、扩读。
分片：数据切开各存一部分，扩容量与写/算吞吐。
两者组合 = 下一篇的分布式集群。

## 动手

`sql/08_cluster_lab.sql` 前半：在 2×2 集群上建 Replicated 表，写 ch01 查 ch02，杀掉一个副本观察行为。

## 下一篇

[11 分片与分布式查询](11-distributed-cluster.md)
