# 05 · 表引擎全家族

> MergeTree 是根，其他引擎分两类：MergeTree 变体（改合并语义）和功能性引擎（集成/内存/路由）。

## 1. 全景图

```
MergeTree 家族（持久化、支持索引）
├── MergeTree              基础
├── ReplacingMergeTree     按排序键去重
├── SummingMergeTree       按排序键数值求和
├── AggregatingMergeTree   按排序键做任意聚合（聚合状态）
├── CollapsingMergeTree    按 sign 折叠（+1/-1 抵消）
├── VersionedCollapsingMergeTree  带版本的折叠（乱序安全）
├── GraphiteMergeTree      监控数据专用降采样
└── Replicated*            以上全部有副本版（加 Keeper 协调）

功能性引擎
├── Distributed            分片路由（本身不存数据）
├── Buffer                 内存攒批（写入缓冲）
├── Memory / Set / Join    内存表 / IN 右侧集合 / JOIN 右表缓存
├── Merge                  多表联合读（正则匹配表名）
├── Dictionary             字典的表形态
├── Kafka / RabbitMQ / NATS  消息队列消费
├── MySQL / PostgreSQL / MongoDB  外部库直读/联邦查询
├── S3 / URL / File / HDFS  外部文件
├── Iceberg / DeltaLake / Hudi   数据湖表格式
└── Log / TinyLog / StripeLog    无索引小表（实验/临时）
```

## 2. ReplacingMergeTree：最常用的"更新"方案

```sql
CREATE TABLE user_profile
(
    uid        UInt64,
    name       String,
    version    UInt64,          -- 版本号（也可用 DateTime）
    is_deleted UInt8 DEFAULT 0 -- 删除标记（23.2+）
)
ENGINE = ReplacingMergeTree(version, is_deleted)
ORDER BY uid;
```

语义：**合并时**，排序键相同的多行只保留 version 最大的一行（is_deleted=1 则删除）。

三个必须知道的坑：

1. **去重发生在合并时，时间不确定**。查询时可能同时看到新旧两行。
2. 查询要正确结果需 `SELECT ... FINAL`（读时归并，26.x 已大幅优化，支持并行与分区裁剪）或自己写 `argMax` 聚合：
   ```sql
   SELECT uid, argMax(name, version) AS name
   FROM user_profile GROUP BY uid;
   ```
3. **去重范围 = 同一分区内**。跨分区的相同键不会去重 → 分区键必须让同键落同分区（或干脆不分区）。

用途：CDC 同步、维表快照、幂等写入。**它是"最终去重"，不是唯一约束**。

## 3. SummingMergeTree：预聚合入门

```sql
CREATE TABLE counters
(
    day   Date,
    page  String,
    hits  UInt64,
    bytes UInt64
)
ENGINE = SummingMergeTree          -- 默认加总所有非键数值列
ORDER BY (day, page);
-- 也可指定：SummingMergeTree((hits, bytes))
```

合并时同键行的数值列相加。**查询仍要 `GROUP BY` + `sum`**（因为合并未完成时有多行），但数据量已大幅缩小。几乎总是配合物化视图使用（08 篇）。

## 4. AggregatingMergeTree：任意聚合的预计算

```sql
CREATE TABLE daily_stats
(
    day  Date,
    page String,
    hits AggregateFunction(sum, UInt64),
    uv   AggregateFunction(uniq, UInt64)
)
ENGINE = AggregatingMergeTree
ORDER BY (day, page);

-- 写入用 -State 组合器：存"聚合中间状态"而不是结果
INSERT INTO daily_stats
SELECT today(), 'home', sumState(1), uniqState(rand()) FROM numbers(1000);

-- 读取用 -Merge 组合器：把状态合并出最终值
SELECT day, page, sumMerge(hits), uniqMerge(uv)
FROM daily_stats GROUP BY day, page;
```

`AggregateFunction(uniq, UInt64)` 存的是 HyperLogLog 草图——**可合并的中间状态**是 ClickHouse 预聚合体系的灵魂：uniq、quantile、topK 都能增量化。

## 5. Collapsing 家族：用追加表达"改"

```sql
ENGINE = CollapsingMergeTree(sign)   -- sign Int8: +1 有效行 / -1 抵消行
```

更新一行 = 插入旧值的 `-1` 行 + 新值的 `+1` 行，合并时相互抵消。适合"状态翻转"流水。乱序到达用 `VersionedCollapsingMergeTree(sign, version)`。实际工程中多数场景已被 Replacing 取代，了解即可。

## 6. Replicated*：加一个前缀获得副本

```sql
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/user_profile', '{replica}')
```

两个参数：Keeper 里的表路径（同表所有副本相同）+ 副本名（每副本唯一）。`{shard}`/`{replica}` 来自配置 macros。原理见 10 篇。**单 Keeper 单副本也能用 Replicated 引擎**——副本数=1 时照样有复制日志，为将来加副本铺路。

## 7. 功能性引擎速览

### Buffer：写入攒批

```sql
CREATE TABLE events_buf AS events
ENGINE = Buffer(lab, events, 16, 5, 30, 10000, 1000000, 10000000, 100000000);
-- 16 个缓冲分片；5~30 秒 / 1万行 / 100万字节 触发刷入底表
```

写 `events_buf`，读它=缓冲+底表联合。**缺点：内存缓冲断电丢失、不支持 ALTER 底表结构联动**。26.x 下多数场景更推荐 async_insert（09 篇）。

### Merge：分表联合读

```sql
ENGINE = Merge('lab', '^events_2026')   -- 正则匹配的所有表当一张读
```

### Kafka：把 topic 当表消费

```sql
CREATE TABLE queue (raw String)
ENGINE = Kafka SETTINGS
    kafka_broker_list = 'kafka:9092',
    kafka_topic_list = 'events',
    kafka_group_name = 'ch-consumer',
    kafka_format = 'JSONEachRow';
-- 配合 MV 把数据从 queue 搬进 MergeTree（08 篇给完整链路）
```

### 外部数据直查（无需建表）

```sql
SELECT * FROM url('https://example.com/data.parquet', Parquet) LIMIT 10;
SELECT * FROM s3('https://bucket.s3.amazonaws.com/data/*.csv', CSV);
SELECT * FROM file('local.csv');                    -- clickhouse-local 里最好用
SELECT * FROM mysql('host:3306', 'db', 'tbl', 'user', 'pwd');
SELECT * FROM iceberg('https://bucket/warehouse/tbl');
```

## 8. 选型决策树

```
要持久化分析数据？
├─ 是 → 需要副本/集群？
│       ├─ 是 → Replicated 前缀 + 下面选择
│       └─ 否 ↓
│   数据会"更新"？ → ReplacingMergeTree(version)
│   纯追加 + 预聚合？ → Summing / Aggregating（配 MV）
│   其他一切 → MergeTree
└─ 否 → 临时中间结果 Memory；外部数据用表函数直查
```

## 动手

`sql/04_engines_lab.sql`：同一批"更新流"写进 MergeTree / Replacing / Summing，对比查询结果与 FINAL 行为。

## 下一篇

[06 SQL 进阶](06-sql-essentials.md)
