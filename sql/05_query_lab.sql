-- 05_query_lab.sql · 配套 docs/06、07
-- 组合器 / arrayJoin 漏斗 / ASOF JOIN / 窗口 / 跳数索引

SELECT '== 造行为数据 ==';
DROP TABLE IF EXISTS lab.events;
CREATE TABLE lab.events
(
    ts DateTime, uid UInt64, event String, duration UInt32
) ENGINE = MergeTree ORDER BY (uid, ts);

INSERT INTO lab.events
SELECT
    toDateTime('2026-11-30 00:00:00') + number * 7,
    number % 10000,
    ['view', 'cart', 'order', 'pay'][1 + number % 4],
    rand() % 5000
FROM numbers(200000);

SELECT '== 条件聚合 + 分位数 + argMax ==';
SELECT
    countIf(event = 'order')                    AS orders,
    avgIf(duration, event = 'view')             AS view_avg,
    quantiles(0.5, 0.9, 0.99)(duration)         AS pcts,
    uniqCombined(uid)                           AS uv,
    topK(3)(event)                              AS top_events,
    argMax(event, ts)                           AS last_event
FROM lab.events;

SELECT '== windowFunnel 严格时序漏斗（1 小时窗口）==';
SELECT level, count() AS users FROM (
    SELECT uid, windowFunnel(3600)(ts, event = 'view', event = 'cart', event = 'order') AS level
    FROM lab.events GROUP BY uid
) GROUP BY level ORDER BY level;

SELECT '== LIMIT BY：每个用户最近 3 条 ==';
SELECT uid, ts, event FROM lab.events
ORDER BY uid, ts DESC
LIMIT 3 BY uid
LIMIT 12;

SELECT '== ASOF JOIN：给每笔事件对齐"当时生效的汇率" ==';
DROP TABLE IF EXISTS lab.rates;
CREATE TABLE lab.rates (ts DateTime, rate Float64)
ENGINE = MergeTree ORDER BY ts;
INSERT INTO lab.rates VALUES
    ('2026-11-30 00:00:00', 7.10),
    ('2026-11-30 06:00:00', 7.15),
    ('2026-11-30 12:00:00', 7.08);

SELECT e.ts, e.event, r.rate
FROM lab.events AS e
ASOF LEFT JOIN lab.rates AS r ON e.ts >= r.ts
LIMIT 5;

SELECT '== 窗口函数：滚动求和与去重取最新 ==';
SELECT uid, ts, duration,
       sum(duration) OVER (PARTITION BY uid ORDER BY ts ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) AS rolling3
FROM lab.events WHERE uid < 3 ORDER BY uid, ts LIMIT 10;

SELECT uid, event FROM lab.events
QUALIFY row_number() OVER (PARTITION BY uid ORDER BY ts DESC) = 1
LIMIT 5;

SELECT '== 跳数索引前后对比 ==';
EXPLAIN indexes = 1
SELECT count() FROM lab.events WHERE duration = 4321;

ALTER TABLE lab.events ADD INDEX idx_dur duration TYPE minmax GRANULARITY 1;
ALTER TABLE lab.events MATERIALIZE INDEX idx_dur;
SELECT sleep(2);   -- 等 mutation；未完成可查 system.mutations

EXPLAIN indexes = 1
SELECT count() FROM lab.events WHERE duration = 4321;
-- 对比两次输出的 Granules 数字（duration 随机分布，minmax 收益有限——这正是 07 篇说的"只能跳过不能定位"）

DROP TABLE lab.events; DROP TABLE lab.rates;
