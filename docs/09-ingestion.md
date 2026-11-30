# 09 · 写入与数据管道

> ClickHouse 的性能一半在建表，另一半在写入方式。核心纪律只有一条：**少批次、大批量**。

## 1. 写入路径回顾与批量纪律

每次 INSERT = 每分区一个新 part（04 篇）。官方建议：

- **每秒不超过 1 次 INSERT，每批 1 万~100 万行**（或几十 MB）。
- 客户端攒批：内存队列 + 定时/定量 flush。
- 做不到攒批 → async_insert 或 Buffer 表。

```sql
-- 服务端攒批：async_insert（推荐，26.x 已非常成熟）
SET async_insert = 1,
    wait_for_async_insert = 1;   -- 1=等到真正落盘才返回（可靠）；0=进缓冲即返回（快但可能丢）
INSERT INTO events VALUES (...);  -- 单行写也安全了
```

原理：服务端把多个客户端的小 INSERT 拼成大 block 再落盘。自适应模式（`async_insert_use_adaptive_busy_timeout`）按流量自动调 flush 间隔。

**去重保障**：同一批数据重试不会写重——MergeTree 按 block 哈希去重（`deduplicate_insert`，26.2 起所有插入路径默认开启；Replicated 表按 Keeper 里的 block 记录，非 Replicated 表本地记录）。**这使"至少一次投递 + 重试"天然幂等**，但注意：只有"完全相同的批"才去重，重新攒批后重试会重复。

## 2. 写入格式与工具

```bash
# 一切格式皆可 INSERT：CSV/JSONEachRow/Parquet/Arrow/Native...
clickhouse-client --query "INSERT INTO t FORMAT CSV" < data.csv
curl -u lab:lab123 'http://localhost:8123/?query=INSERT+INTO+t+FORMAT+JSONEachRow' --data-binary @data.jsonl

# Native 格式最快（列式二进制，clickhouse 之间导数据）
clickhouse-client -q "SELECT * FROM t FORMAT Native" > t.native
clickhouse-client -q "INSERT INTO t FORMAT Native" < t.native

# 直接从文件/URL/S3 导入（服务端执行，不经客户端）
INSERT INTO t SELECT * FROM file('data.parquet');
INSERT INTO t SELECT * FROM s3('https://.../data*.csv', CSV);
INSERT INTO t SELECT * FROM url('https://.../data.jsonl', JSONEachRow);
```

`INSERT SELECT` 是**服务端内部管道**，百万行/秒级；客户端 VALUES 逐条最慢。Python 侧用 `clickhouse-connect` 的 `insert_df` / `insert` 批量接口（见 `python/batch_insert.py`）。

## 3. 从 OLTP 同步（CDC）

主流路线：

```
MySQL binlog ──Debezium──► Kafka ──CH Kafka引擎+MV──► ReplacingMergeTree
PG 逻辑复制  ──PeerDB/clickhouse-postgres──► ReplacingMergeTree
```

- 目标表用 `ReplacingMergeTree(version, is_deleted)`，version 用 binlog 位点/事务时间戳。
- 查询侧 `FINAL` 或 `argMax`（05 篇）。
- 26.x 的 `PostgreSQL`/`MySQL` 表引擎与 `MaterializedPostgreSQL` 库引擎可做轻量直连复制，但生产大规模 CDC 仍推荐 Kafka 路线（解耦、可回放）。

## 4. Kafka 引擎细节

```sql
CREATE TABLE queue (uid UInt64, event String, ts DateTime)
ENGINE = Kafka SETTINGS
    kafka_broker_list = 'kafka:9092',
    kafka_topic_list = 'events',
    kafka_group_name = 'ch',
    kafka_format = 'JSONEachRow',
    kafka_num_consumers = 2,              -- 每表消费线程（≤topic 分区数）
    kafka_max_block_size = 1048576;       -- 攒批大小
```

- Kafka 表本身不存数据，直接 SELECT 会**消费掉消息**（实验时小心），生产永远通过 MV 搬运。
- 消费失败的消息：`kafka_handle_error_mode = 'stream'` 把错误行路由到虚拟列 `_error`/`_raw_message`，配一条 MV 存死信表。
- 多个 MV 挂同一个 Kafka 表 = 每条消息扇出到多个目标。

## 5. 写入相关系统表与排障

```sql
-- 写入被限速/拒绝？看 part 压力
SELECT database, table, count() AS parts, sum(rows)
FROM system.parts WHERE active GROUP BY database, table
ORDER BY parts DESC LIMIT 10;

-- Too many parts 的处置顺序：
-- 1) 客户端改攒批 / async_insert（治本）
-- 2) 检查分区键是否过细（治本）
-- 3) 调大 parts_to_throw_insert（治标，争取时间）
-- 4) 检查合并是否被磁盘满/慢盘卡住：system.merges、system.errors

-- 异步插入的 flush 情况
SELECT * FROM system.asynchronous_inserts;
SELECT * FROM system.asynchronous_insert_log ORDER BY event_time DESC LIMIT 10;
```

## 6. 轻量删除与更新（知道代价再用）

```sql
-- 轻量 DELETE：打删除标记（_row_exists 虚拟列），查询过滤，合并时物理清除
DELETE FROM events WHERE uid = 42;

-- mutation：异步重写涉及的整个 part，重操作
ALTER TABLE events UPDATE status = 'x' WHERE id = 1;
SELECT * FROM system.mutations WHERE NOT is_done;
ALTER TABLE events KILL MUTATION WHERE mutation_id = '...';   -- 卡住可杀

-- 分区级操作：永远优先（元数据操作，秒级）
ALTER TABLE events DROP PARTITION '202601';
ALTER TABLE events DETACH PARTITION '202601';   -- 摘下来放 detached/，可 ATTACH 回
```

优先级：**DROP PARTITION > 轻量 DELETE > mutation UPDATE**。高频行级更新请回头审视选型（01 篇红线）。

## 动手

- `sql/07_ingestion_lab.sql`：async_insert、幂等重试、轻量删除、分区操作
- `python/batch_insert.py`：10 万行一批的批量写入
- `python/async_insert_demo.py`：单行高频写入的正确姿势

## 下一篇

[10 副本与 Keeper](10-replication-keeper.md)
