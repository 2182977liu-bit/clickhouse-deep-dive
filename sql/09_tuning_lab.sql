-- 09_tuning_lab.sql · 配套 docs/07、12
-- 排序键裁剪对比 + PREWHERE + query_log 诊断闭环

SELECT '== 两张同数据不同排序键的表 ==';
DROP TABLE IF EXISTS lab.t_by_time;
DROP TABLE IF EXISTS lab.t_by_user;

CREATE TABLE lab.t_by_time (ts DateTime, uid UInt64, url String, dur UInt32)
ENGINE = MergeTree ORDER BY ts;

CREATE TABLE lab.t_by_user (ts DateTime, uid UInt64, url String, dur UInt32)
ENGINE = MergeTree ORDER BY (uid, ts);

INSERT INTO lab.t_by_time
SELECT toDateTime('2026-11-01 00:00:00') + number * 3, number % 200000,
       concat('/p/', toString(number % 1000)), rand() % 3000
FROM numbers(2000000);
INSERT INTO lab.t_by_user SELECT * FROM lab.t_by_time;

SELECT '== 按 uid 点查：排序键匹配的表裁剪掉绝大多数 granule ==';
EXPLAIN indexes = 1 SELECT count() FROM lab.t_by_time WHERE uid = 123456;
EXPLAIN indexes = 1 SELECT count() FROM lab.t_by_user WHERE uid = 123456;

SELECT '== 用 query_log 量化差距 ==';
SELECT count() FROM lab.t_by_time WHERE uid = 123456;
SELECT count() FROM lab.t_by_user WHERE uid = 123456;
SYSTEM FLUSH LOGS;
SELECT table_hint, read_rows, query_duration_ms FROM (
    SELECT
        if(query LIKE '%t_by_time%', 'by_time', 'by_user') AS table_hint,
        read_rows, query_duration_ms
    FROM system.query_log
    WHERE type = 'QueryFinish' AND query LIKE 'SELECT count() FROM lab.t_by_%'
    ORDER BY event_time DESC LIMIT 2
) ORDER BY table_hint;
-- 预期：by_user 的 read_rows 远小于 by_time

SELECT '== 时间范围查询：反过来 by_time 赢 ==';
EXPLAIN indexes = 1
SELECT count() FROM lab.t_by_time
WHERE ts >= '2026-11-15 00:00:00' AND ts < '2026-11-16 00:00:00';
EXPLAIN indexes = 1
SELECT count() FROM lab.t_by_user
WHERE ts >= '2026-11-15 00:00:00' AND ts < '2026-11-16 00:00:00';

SELECT '== PREWHERE：先读过滤列 ==';
EXPLAIN PLAN actions = 1
SELECT url, dur FROM lab.t_by_user PREWHERE uid = 123456 WHERE dur > 100;

SELECT '== 谓词包函数 vs 范围写法 ==';
EXPLAIN indexes = 1 SELECT count() FROM lab.t_by_time WHERE toDate(ts) = '2026-11-15';
EXPLAIN indexes = 1 SELECT count() FROM lab.t_by_time
WHERE ts >= '2026-11-15 00:00:00' AND ts < '2026-11-16 00:00:00';

SELECT '== 内存与溢写（把限额压到很小观察外部聚合）==';
SET max_memory_usage = 300000000,
    max_bytes_before_external_group_by = 100000000;
SELECT uid, count() FROM lab.t_by_time GROUP BY uid ORDER BY count() DESC LIMIT 3;
SET max_memory_usage = 0, max_bytes_before_external_group_by = 0;

DROP TABLE lab.t_by_time; DROP TABLE lab.t_by_user;
