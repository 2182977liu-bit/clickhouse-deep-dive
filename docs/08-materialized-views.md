# 08 · 物化视图：ClickHouse 的实时预计算

> MV 是 ClickHouse 最有特色也最容易被误解的功能。它不是"缓存的查询结果"，而是**插入触发器**。

## 1. 两种物化视图（先分清）

| | 增量 MV（经典） | Refreshable MV（23.12+） |
|---|---|---|
| 触发 | 源表每次 INSERT | 定时（EVERY ...） |
| 计算范围 | **只算新插入的那个 block** | 全量重跑查询 |
| 适合 | 流式聚合、数据搬运、ETL | 复杂 JOIN、周期性快照 |
| 历史数据 | 不回填（只处理创建后的写入） | 每次刷新都是全量 |

```sql
-- Refreshable：每小时重算一次，结果原子替换
CREATE MATERIALIZED VIEW mv_hourly
REFRESH EVERY 1 HOUR
ENGINE = MergeTree ORDER BY day
AS SELECT toDate(ts) day, count() FROM events GROUP BY day;

SELECT * FROM system.view_refreshes;    -- 刷新状态
```

下文说 MV 默认指增量 MV。

## 2. 增量 MV 的真实语义

```sql
CREATE MATERIALIZED VIEW mv TO target AS SELECT ... FROM source;
```

执行模型：**source 每收到一个 INSERT block，MV 的 SELECT 就对这个 block（且仅对这个 block）执行一次，结果写进 target。**

由此推出全部关键性质：

1. **SELECT 里的 GROUP BY 只聚合"本批插入"**，不是全表。所以 target 通常用 Summing/Aggregating 引擎，靠后续合并把各批的部分聚合再聚起来。
2. **JOIN 的右表是查全表**（左表是插入块）→ 右表必须是缓慢变化的维表。
3. **不回填历史**。建 MV 前源表已有的数据不会进 target，需要手动 `INSERT INTO target SELECT ... FROM source` 补历史（注意与增量写入的时间边界，避免重复/丢失）。
4. **MV 看不到源表的 mutation/合并去重**。Replacing 源表去重了，MV 里的旧值不会撤销。
5. 删除/修改源表数据不影响 target —— 一致性要自己设计。
6. 默认 MV 写入失败会导致源表 INSERT 报错（同批原子性，`materialized_views_ignore_errors` 可改）。

## 3. 标准模式：Summing + MV 实时报表

```sql
-- 源表
CREATE TABLE events (ts DateTime, page String, uid UInt64)
ENGINE = MergeTree ORDER BY ts;

-- 目标：按 天+页面 预聚合
CREATE TABLE page_daily
(
    day Date, page String,
    hits UInt64,
    uv AggregateFunction(uniq, UInt64)
)
ENGINE = AggregatingMergeTree ORDER BY (day, page);

-- MV：注意 -State
CREATE MATERIALIZED VIEW mv_page_daily TO page_daily AS
SELECT toDate(ts) AS day, page,
       count() AS hits,
       uniqState(uid) AS uv
FROM events
GROUP BY day, page;

-- 查询：-Merge 收尾
SELECT day, page, sum(hits) AS hits, uniqMerge(uv) AS uv
FROM page_daily GROUP BY day, page ORDER BY day DESC;
```

为什么 target 查询还要 GROUP BY？因为不同批次产生的同键行尚未合并。**但行数已从亿级降到 天数×页面数 级**，聚合成本可忽略。

`TO target` 显式目标表是生产推荐写法（默认隐式 `.inner.*` 表难以管理、REPLACE MV 时容易丢数据）。

## 4. 级联 MV：数据流水线

MV 的 target 也是表，它的插入可以再触发下一层 MV：

```
raw_events ──MV1(清洗/解析)──► clean_events ──MV2(聚合)──► stats
                                        └──MV3(过滤告警)──► alerts
```

Kafka 摄入的标准三件套就是这个结构：

```sql
CREATE TABLE kafka_queue (raw String) ENGINE = Kafka SETTINGS ...;

CREATE MATERIALIZED VIEW mv_parse TO events AS
SELECT JSONExtractUInt(raw, 'uid') AS uid,
       JSONExtractString(raw, 'event') AS event,
       JSONExtract(raw, 'ts', 'DateTime') AS ts
FROM kafka_queue;
-- Kafka 引擎表被 MV 消费后自动 commit offset
```

注意：26.2 起 MV 写入默认开启 block 去重（`deduplicate_insert`），级联链路重试语义更干净；旧版本要显式设置。

## 5. MV 的运维

```sql
-- 改 MV 逻辑：改 SELECT 不影响已有数据
ALTER TABLE mv MODIFY QUERY SELECT ...;

-- 暂停/恢复某 MV（25.11+ 支持）
-- 常见做法：DETACH TABLE mv;  ... ATTACH TABLE mv;

-- 查看依赖链
SELECT dependency_database, dependency_table
FROM system.tables WHERE name = 'events';

-- 回填历史的标准姿势：
-- 1) 记下当前最大 ts 边界 T
-- 2) 建 MV（此后新写入自动进 target）
-- 3) INSERT INTO target SELECT ... FROM source WHERE ts < T（分批按分区跑）
```

## 6. 什么时候不要用 MV

- 需要精确一致（源表会 UPDATE/DELETE/去重）→ 用 Refreshable MV 周期全量重算。
- 聚合逻辑含大表 JOIN → Refreshable 或查询时现算。
- 链路超过 3 层 → 排查成本陡增，考虑外部流处理（Flink）。

## 动手

`sql/06_mv_lab.sql`：完整走一遍 Summing MV、Aggregating MV、级联、回填、Refreshable。

## 下一篇

[09 写入与数据管道](09-ingestion.md)
