# 07 · 索引设计与查询执行内核

> 上篇讲了存储怎么排，这篇讲查询怎么找：排序键设计方法论、跳数索引、Projection，以及查询在引擎里的执行流水线。

## 1. 排序键设计方法论（最重要的一次设计决策）

`ORDER BY`（默认即 `PRIMARY KEY`）决定物理顺序 + 稀疏索引。设计三步：

1. **列出高频查询的 WHERE 条件**，按出现频率排序。
2. **基数从低到高排列键列**。低基数列在前，让相同前缀的数据物理连续，裁剪更狠。
   - 例：查询几乎都带 `tenant_id`，常带 `event_date`，偶尔 `user_id` → `ORDER BY (tenant_id, event_date, user_id)`
3. **时间列通常放第二位**（租户/业务线之后），配合分区裁剪。

```sql
-- 主键可以是排序键的前缀（省索引内存，排序仍按完整键）
CREATE TABLE t (...)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
PRIMARY KEY (tenant_id)          -- 索引只存 tenant_id
ORDER BY (tenant_id, ts, uid);   -- 物理排序含三列
```

**反模式**：把高基数列（uid、uuid）放第一位而查询很少按它过滤——索引完全失效，全表扫描。

补救手段（改不了排序键时）：跳数索引 / Projection / 复制一张不同排序的表（用 MV 同步）。

## 2. 跳数索引（Data Skipping Index）

粒度 = 每 `GRANULARITY N` 个 granule 汇总一份统计，查询时按统计**排除不可能命中的块**：

```sql
ALTER TABLE events ADD INDEX idx_url url TYPE bloom_filter(0.01) GRANULARITY 4;
ALTER TABLE events MATERIALIZE INDEX idx_url;   -- 对历史数据生效（mutation）
```

| 类型 | 适用 | 原理 |
|---|---|---|
| `minmax` | 数值/时间与排序键相关性弱但局部有序 | 每块存 min/max，范围查询裁剪 |
| `set(N)` | 低基数列等值查询 | 每块存去重集合（超 N 个失效） |
| `bloom_filter(p)` | 高基数等值（uid、url、trace_id） | 布隆过滤器，p 为误判率 |
| `tokenbf_v1 / ngrambf_v1` | LIKE '%xx%' 文本子串 | 分词/ngram 布隆 |
| `text` | 全文检索（26.2 起 production） | 倒排索引，支持 `searchAny/searchAll` |

**清醒认识**：跳数索引只能"跳过"，不能"定位"。数据随机分布时 bloom_filter 每块都可能命中 → 白建。**它适合"写入时局部聚集"的列**（如按时间进来的数据里 trace_id 天然分段聚集）。建完必须用 `EXPLAIN indexes=1` 验证真的跳过了块。

## 3. Projection：表内的第二排序

```sql
CREATE TABLE events
(
    tenant UInt32, uid UInt64, ts DateTime, event String,
    PROJECTION by_uid (SELECT * ORDER BY uid)          -- 完整重排副本
)
ENGINE = MergeTree ORDER BY (tenant, ts);

ALTER TABLE events MATERIALIZE PROJECTION by_uid;
```

查询 `WHERE uid = 42` 时优化器自动改读 projection（数据按 uid 排好了）。

- 代价：存储翻倍（该 projection 的列集）、写入放大。
- **26.11 新能力：轻量 projection 当二级索引用**——只存 `_part_offset` 一列：

```sql
PROJECTION uid_idx (SELECT _part_offset ORDER BY uid)
-- 不复制整行，按 uid 排序的"行号索引"，命中后回主表取行
```

- projection 与 MV 的取舍：projection 对查询**透明**（自动路由）、同事务一致；MV 是显式另一张表、可跨表聚合。单表换个排序查 → projection；预聚合/宽表 → MV。

## 4. 查询执行流水线（内核视角）

26.x 默认使用 **analyzer** 新查询管线：

```
SQL
 └─ Parser → AST
 └─ Analyzer：名字解析、类型推导、生成 QueryTree
 └─ 优化（QueryTree passes）：
     谓词下推 / 常量折叠 / 投影裁剪 / JOIN reorder（26.x 默认）
     分区裁剪 / 主键区间分析 / 跳数索引分析 / projection 匹配
 └─ QueryPlan（物理计划）→ Pipeline（处理器图）
 └─ 执行：Processors 拉/推模型
     MergeTreeSource(多线程, 按 granule 分任务)
       → FilterTransform → ExpressionTransform
       → AggregatingTransform(并行哈希聚合, 两级哈希表)
       → MergingSortedTransform / LimitTransform ...
```

要点：

- **拉模型 + morsel 调度**：读线程按 granule 范围领任务，`max_threads` 控制并行度（默认=核数）。
- **聚合是两阶段**：各线程本地哈希表 → 按 key 哈希分桶合并（26.8 引入自适应算法融合 merging/splitting 两种策略；小 key GROUP BY 并行 merge 自 25.11）。
- **GROUP BY + ORDER BY + LIMIT 融合**（26.7/26.8）：TopN 聚合只保留堆内 N 个组，5 亿行 5 亿 key 的 TopN 从 20GB 内存降到 MB 级（官方 26.8 发布数据）。
- 向量化贯穿始终：处理器间传递的是列式 Block（默认 ~65k 行）。

## 5. EXPLAIN 全家桶（调优必会）

```sql
EXPLAIN SELECT ...;                     -- 物理计划
EXPLAIN indexes = 1 SELECT ...;         -- ★ 各级索引裁剪明细：分区→主键→跳数
EXPLAIN PIPELINE SELECT ...;            -- 处理器流水线与并行度
EXPLAIN ESTIMATE SELECT ...;            -- 预估读多少 part/行/字节
EXPLAIN PLAN actions = 1 SELECT ...;    -- 每步的表达式细节
EXPLAIN QUERY TREE SELECT ...;          -- analyzer 的查询树
```

`indexes = 1` 输出示例（示意）：

```
ReadFromMergeTree
  Parts: 12/48          ← 分区裁剪掉 36 个 part
  Granules: 340/12207   ← 主键裁掉 97% granule
  Skip
    Name: idx_url
    Granules: 96/340    ← 跳数索引再砍
```

**调优的第一步永远是看这三个数字**，而不是急着改 SQL。

## 6. 查询缓存与结果复用

```sql
SET use_query_cache = 1;
SELECT ... SETTINGS query_cache_ttl = 60;   -- 60 秒内同查询直接返回缓存
```

另有 mark cache / uncompressed cache（`system.asynchronous_metrics` 观察命中率），默认开启，一般不用动。

## 动手

`sql/05_query_lab.sql` 后半段 + `sql/09_tuning_lab.sql`：建 bloom_filter 前后对比 `EXPLAIN indexes=1` 与 `query_log.read_rows`。

## 下一篇

[08 物化视图](08-materialized-views.md)
