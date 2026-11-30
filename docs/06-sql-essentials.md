# 06 · SQL 进阶：ClickHouse 的分析武器库

> 标准 SQL 之外的部分才是 ClickHouse 的生产力：聚合组合器、数组高阶函数、近似计算、ASOF JOIN、窗口函数。

## 1. 聚合函数与组合器（-If / -Array / -State / -Merge）

组合器是后缀，可叠加，把任何聚合函数变出新形态：

```sql
SELECT
    countIf(status = 'error')                          AS errors,     -- 条件聚合
    avgIf(duration, status = 'ok')                     AS ok_avg,
    sumArray(durations)                                AS total,      -- 对数组列逐元素聚合
    uniqCombined(user_id)                              AS uv,         -- 近似去重（HLL）
    quantile(0.99)(duration)                           AS p99,
    quantiles(0.5, 0.9, 0.99)(duration)                AS pcts,
    topK(10)(url)                                      AS hot_urls,
    argMax(status, ts)                                 AS last_status -- 取 ts 最大行的 status
FROM requests;
```

重点函数：

| 函数 | 说明 |
|---|---|
| `uniq / uniqCombined / uniqHLL12` | 近似去重，误差 <1%，内存 O(1)；精确用 `uniqExact`（贵） |
| `quantile / quantileTDigest / quantileExact` | 分位数：默认采样版，TDigest 平衡，Exact 精确但吃内存 |
| `argMax / argMin` | "最新一条"语义的标准解法，替代自 JOIN |
| `groupArray / groupUniqArray` | 聚合成数组 |
| `sumMap / minMap` | Map 按 key 聚合 |
| `count()` | 无参 count 直接读元数据，**近乎零成本** |

`-State/-Merge` 用于预聚合（05/08 篇）。

## 2. 数组与高阶函数

ClickHouse 的数组是一等公民，lambda 表达式让很多"要写 UDF"的需求直接 SQL 化：

```sql
SELECT
    [1, 2, 3] AS a,
    arrayMap(x -> x * 2, a)            AS doubled,
    arrayFilter(x -> x > 1, a)         AS filtered,
    arraySum(a), arrayAvg(a),
    arraySort(a), arrayReverse(a),
    arrayStringConcat(arrayMap(toString, a), ',') AS csv,
    arrayExists(x -> x = 2, a)         AS has_two,
    arrayJoin(a)                       AS exploded;   -- 一行变多行！
```

`arrayJoin` 是行展开算子（类似 UNNEST），出现在 SELECT 里会把每行按数组长度复制展开。**漏斗、路径分析全靠它**。

## 3. 漏斗与留存（实战套路）

```sql
-- 漏斗：每个用户是否依次完成 浏览→加购→下单
SELECT
    countIf(has_view)                    AS step1,
    countIf(has_view AND has_cart)       AS step2,
    countIf(has_view AND has_cart AND has_order) AS step3
FROM (
    SELECT uid,
        max(event = 'view')  AS has_view,
        max(event = 'cart')  AS has_cart,
        max(event = 'order') AS has_order
    FROM events GROUP BY uid
);

-- 严格时序漏斗用 windowFunnel（滑动窗口内按时间序匹配事件链）
SELECT uid, windowFunnel(3600)(ts, event = 'view', event = 'cart', event = 'order') AS level
FROM events GROUP BY uid;

-- 留存：retention 函数
SELECT retention(d1, d2, d7) FROM (
    SELECT uid,
        minIf(toDate(ts), toDate(ts) = '2026-11-01') AS d1,
        ...
);
```

`windowFunnel`、`retention`、`sequenceMatch`（正则事件序列）是 ClickHouse 独有的行为分析三件套。

## 4. JOIN：能力与代价

```sql
-- 支持 INNER/LEFT/RIGHT/FULL/CROSS，以及 ASOF
SELECT a.*, b.rate
FROM orders a
ASOF LEFT JOIN rates b ON a.currency = b.currency AND a.ts >= b.ts;
-- ASOF：取"不晚于订单时刻的最近一条汇率"，时序对齐神器
```

执行方式（`JOIN` 默认 hash join）：

- **右表整表构建成哈希表放内存** → 右表必须小！
- 大右表：26.5 起超过内存阈值自动溢写为 grace hash join（`max_bytes_ratio_before_external_join`）
- 分布式 JOIN 见 11 篇；能用字典（dictionary）替代的小维表 JOIN，用 `dictGet` 更快：

```sql
SELECT dictGet('lab.currency_dict', 'rate', currency) FROM orders;
```

`GLOBAL JOIN`：把右表广播到所有分片（避免每分片各自去查右表的分布式子查询风暴）。

**26.x 默认开启 JOIN reorder 与列统计**，优化器会自动调整 JOIN 顺序，但"小表放右边"仍是好习惯。

## 5. 窗口函数

```sql
SELECT uid, ts, amount,
    sum(amount)  OVER (PARTITION BY uid ORDER BY ts ROWS BETWEEN 6 PRECEDING AND CURRENT ROW) AS rolling7,
    row_number() OVER (PARTITION BY uid ORDER BY ts DESC) AS rn,
    lag(amount, 1) OVER (PARTITION BY uid ORDER BY ts) AS prev
FROM payments;
```

支持 frame（ROWS/RANGE）。注意：窗口在单机内存中计算，超大分区会溢写磁盘；能用 `GROUP BY` 表达的别用窗口。

## 6. CTE、子查询与 QUALIFY

```sql
WITH t AS (SELECT uid, count() c FROM events GROUP BY uid)
SELECT * FROM t WHERE c > 100;

-- QUALIFY：对窗口结果过滤，不用套子查询
SELECT uid, ts, row_number() OVER (PARTITION BY uid ORDER BY ts DESC) rn
FROM events
QUALIFY rn = 1;
```

注意：ClickHouse 的 CTE 是**文本替换**（每次引用重新执行），不是物化缓存。引用两次算两次。

## 7. 其他高频语法

```sql
-- LIMIT BY：每组取前 N（比窗口轻量）
SELECT * FROM events ORDER BY uid, ts DESC LIMIT 3 BY uid;

-- 分数 LIMIT（25.11+）：取前 10%
SELECT * FROM t ORDER BY score DESC LIMIT 0.1;

-- SAMPLE：建表带 SAMPLE BY 时可采样查询
SELECT count() * 10 FROM hits SAMPLE 0.1;

-- FINAL：读时归并（Replacing/Summing 等）
SELECT * FROM user_profile FINAL WHERE uid = 42;

-- 参数化查询（服务端绑定，防注入）
SELECT {uid:UInt64} FROM t WHERE uid = {uid:UInt64};  -- 配 param_uid=42

-- FORMAT：一切结果皆可序列化
SELECT * FROM t FORMAT JSONEachRow;   -- 还有 CSV/Parquet/Arrow/Native...
```

## 8. 与 MySQL 的语法差异速查

| MySQL 习惯 | ClickHouse |
|---|---|
| `AUTO_INCREMENT` | 没有；用 `generateSnowflakeID()`（24.10+）或 UUID |
| `INSERT ... ON DUPLICATE KEY` | ReplacingMergeTree / 幂等 block 去重 |
| `GROUP_CONCAT` | `groupArray` + `arrayStringConcat` |
| `IFNULL` | `ifNull` / `coalesce` |
| `DATE_FORMAT` | `formatDateTime` |
| `LIMIT 10 OFFSET 20` | 相同，也支持 `LIMIT 20, 10` |
| 反引号标识符 | 双引号（反引号也兼容） |
| `NOW()` | `now()` |

## 动手

`sql/05_query_lab.sql`：组合器、arrayJoin 漏斗、ASOF JOIN、窗口、LIMIT BY 全套练习。

## 下一篇

[07 索引设计与查询执行](07-indexes-and-query.md)
