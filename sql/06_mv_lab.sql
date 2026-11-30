-- 06_mv_lab.sql · 配套 docs/08
-- 增量 MV 全流程：建链 → 验证"只算新块" → 回填 → Refreshable

SELECT '== 源表与目标表 ==';
DROP TABLE IF EXISTS lab.src;
DROP TABLE IF EXISTS lab.page_daily;
DROP VIEW IF EXISTS lab.mv_daily;

CREATE TABLE lab.src (ts DateTime, page String, uid UInt64)
ENGINE = MergeTree ORDER BY ts;

CREATE TABLE lab.page_daily
(
    day Date, page String,
    hits UInt64,
    uv AggregateFunction(uniq, UInt64)
) ENGINE = AggregatingMergeTree ORDER BY (day, page);

SELECT '== 先写历史数据（MV 还没建，不会进目标）==';
INSERT INTO lab.src
SELECT toDateTime('2026-11-29 00:00:00') + number, ['home','list','detail'][1 + number % 3], number % 700
FROM numbers(50000);

SELECT '== 建 MV ==';
CREATE MATERIALIZED VIEW lab.mv_daily TO lab.page_daily AS
SELECT toDate(ts) AS day, page, count() AS hits, uniqState(uid) AS uv
FROM lab.src GROUP BY day, page;

SELECT '== 目标此刻为空：MV 不回填历史！==';
SELECT count() FROM lab.page_daily;

SELECT '== 新写入自动进目标 ==';
INSERT INTO lab.src
SELECT toDateTime('2026-11-30 00:00:00') + number, ['home','list','detail'][1 + number % 3], number % 900
FROM numbers(60000);

SELECT day, page, sum(hits) AS hits, uniqMerge(uv) AS uv
FROM lab.page_daily GROUP BY day, page ORDER BY day, page;
-- 预期：只有 2026-11-30 的行

SELECT '== 手动回填历史（按时间边界避免重复）==';
INSERT INTO lab.page_daily
SELECT toDate(ts) AS day, page, count() AS hits, uniqState(uid) AS uv
FROM lab.src
WHERE ts < toDateTime('2026-11-30 00:00:00')
GROUP BY day, page;

SELECT day, page, sum(hits) AS hits, uniqMerge(uv) AS uv
FROM lab.page_daily GROUP BY day, page ORDER BY day, page;
-- 预期：两天都有了

SELECT '== 级联 MV：目标表再触发下一层 ==';
DROP TABLE IF EXISTS lab.alerts;
DROP VIEW IF EXISTS lab.mv_alert;
CREATE TABLE lab.alerts (day Date, page String, hits UInt64)
ENGINE = MergeTree ORDER BY day;

CREATE MATERIALIZED VIEW lab.mv_alert TO lab.alerts AS
SELECT day, page, hits FROM lab.page_daily WHERE hits > 25000;

INSERT INTO lab.src
SELECT toDateTime('2026-11-30 12:00:00') + number, 'home', number
FROM numbers(30000);

SELECT * FROM lab.alerts;   -- 大块插入触发了告警层

SELECT '== Refreshable MV：周期全量重算 ==';
DROP VIEW IF EXISTS lab.mv_refresh;
CREATE MATERIALIZED VIEW lab.mv_refresh
REFRESH EVERY 1 MINUTE
ENGINE = MergeTree ORDER BY day
AS SELECT toDate(ts) AS day, count() AS total FROM lab.src GROUP BY day;

SELECT sleep(2);
SELECT status, last_success_time FROM system.view_refreshes WHERE view = 'mv_refresh';
SELECT * FROM lab.mv_refresh ORDER BY day;   -- 含全部历史（全量重算）

DROP VIEW lab.mv_refresh; DROP VIEW lab.mv_alert; DROP VIEW lab.mv_daily;
DROP TABLE lab.alerts; DROP TABLE lab.page_daily; DROP TABLE lab.src;
